// Native half of win32.zig. Windows has no
// fork, socketpair, poll, termios or SIGWINCH, so the child is an OpenSSH
// process wired to two overlapped named pipes, the terminal is a VT console
// handle pair, and readiness comes from WaitForMultipleObjects.
#define WIN32_LEAN_AND_MEAN
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <windows.h>
#include <bcrypt.h>

// Matches wire.Window, io.Event and the exports in win32.zig.
struct winsize {
    uint16_t rows, cols, x, y;
};
enum result { OK, LOST, INVALID, END, LOCAL_EOF, LOCAL_ERROR };
extern void set_size(const struct winsize *);
extern size_t source_buf(char **), sink_buf(const char **), receive_buf(char **);
extern size_t poll_transmit(const char **, int64_t, int *);
extern void sourced(size_t), consumed(size_t), transmitted(size_t);
extern int received(size_t, struct winsize *);
extern bool disconnect_requested(void);

#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008
#endif

struct link {
    HANDLE rx, tx;
};

// One outstanding operation per direction. The rx side also carries the
// single-byte handshake reader, so nothing else may touch it meanwhile.
typedef struct {
    OVERLAPPED ov;
    HANDLE ev, h;
    DWORD bytes;
    bool pending, done, failed;
} chan;

static chan rxio, txio;
static unsigned char rx_byte;

static volatile LONG stop;
static HANDLE con_in, con_out, con_err;
static DWORD in_mode, out_mode;
static UINT in_cp, out_cp;
static bool in_saved, out_saved, cp_saved;
static bool raw;
static HANDLE proc, thread;
static HANDLE errors; // file holding what a reconnecting ssh printed
static const char prog[] = "zzh";
static void say(const char *text) { fprintf(stderr, "%s: %s\n", prog, text); }
static struct link channel;
static struct winsize size = {24, 80, 0, 0};

int64_t os_millis(void) { return (int64_t)GetTickCount64(); }

static bool console_of(HANDLE h) {
    DWORD mode;
    return h && h != INVALID_HANDLE_VALUE && GetConsoleMode(h, &mode);
}

static BOOL WINAPI console_event(DWORD type) {
    switch (type) {
    case CTRL_C_EVENT:
    case CTRL_BREAK_EVENT:
    case CTRL_CLOSE_EVENT:
    case CTRL_LOGOFF_EVENT:
    case CTRL_SHUTDOWN_EVENT:
        InterlockedExchange(&stop, 1);
        return TRUE;
    default:
        return FALSE;
    }
}

static void chan_init(chan *c) {
    c->ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    c->h = NULL;
    c->pending = c->done = c->failed = false;
    c->bytes = 0;
}

static void chan_cancel(chan *c) {
    if (c->pending && c->h) {
        CancelIoEx(c->h, &c->ov);
        // The OVERLAPPED and its buffer stay owned by the kernel until the
        // cancelled operation reports completion.
        DWORD got = 0;
        GetOverlappedResult(c->h, &c->ov, &got, TRUE);
    }
    c->pending = c->done = c->failed = false;
    c->bytes = 0;
}

// A named pipe instance can be opened twice with different flags, so the
// parent keeps an overlapped handle and the child a synchronous, inheritable
// one. CreatePipe cannot do that, and a plain anonymous pipe would block the
// event loop.
static bool pipe_pair(HANDLE *ours, HANDLE *theirs, bool we_write) {
    unsigned char noise[8];
    if (BCryptGenRandom(NULL, noise, sizeof noise, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
        return false;
    char name[96];
    snprintf(name, sizeof name, "\\\\.\\pipe\\zzh-%lu-%02x%02x%02x%02x%02x%02x%02x%02x",
             (unsigned long)GetCurrentProcessId(), noise[0], noise[1], noise[2], noise[3], noise[4],
             noise[5], noise[6], noise[7]);
    DWORD open = (we_write ? PIPE_ACCESS_OUTBOUND : PIPE_ACCESS_INBOUND) | FILE_FLAG_OVERLAPPED |
                 FILE_FLAG_FIRST_PIPE_INSTANCE;
    HANDLE h = CreateNamedPipeA(
        name, open, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1,
        65536, 65536, 0, NULL);
    if (h == INVALID_HANDLE_VALUE)
        return false;
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    HANDLE c = CreateFileA(name, we_write ? GENERIC_READ : GENERIC_WRITE, 0, &sa, OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    if (c == INVALID_HANDLE_VALUE) {
        CloseHandle(h);
        return false;
    }
    *ours = h;
    *theirs = c;
    return true;
}

static bool chan_arm(chan *c, HANDLE h, void *buf, DWORD n, bool writing) {
    memset(&c->ov, 0, sizeof c->ov);
    c->ov.hEvent = c->ev;
    ResetEvent(c->ev);
    c->h = h;
    c->bytes = 0;
    c->pending = c->done = c->failed = false;
    DWORD got = 0;
    if (writing ? WriteFile(h, buf, n, &got, &c->ov) : ReadFile(h, buf, n, &got, &c->ov)) {
        c->done = true;
        c->bytes = got;
        return true;
    }
    if (GetLastError() != ERROR_IO_PENDING)
        return false;
    c->pending = true;
    return true;
}

// A settled operation must not be replayed as a second result by the next
// consumer of the same channel.
static void chan_clear(chan *c) {
    if (!c->pending)
        c->done = c->failed = false, c->bytes = 0;
}

static void chan_harvest(chan *c) {
    DWORD got = 0;
    if (GetOverlappedResult(c->h, &c->ov, &got, FALSE)) {
        c->done = true;
        c->bytes = got;
    } else {
        c->failed = true;
    }
    c->pending = false;
}

// Stock Windows OpenSSH. The path is probed so a missing optional feature
// cannot silently launch something else from PATH.
static char *ssh_exe(void) {
    static char path[MAX_PATH];
    UINT n = GetSystemDirectoryA(path, MAX_PATH);
    if (n && n + sizeof("\\OpenSSH\\ssh.exe") <= MAX_PATH) {
        memcpy(path + n, "\\OpenSSH\\ssh.exe", sizeof("\\OpenSSH\\ssh.exe"));
        if (GetFileAttributesA(path) != INVALID_FILE_ATTRIBUTES)
            return path;
    }
    return NULL;
}

static bool inheritable(HANDLE source, HANDLE *copy) {
    return DuplicateHandle(GetCurrentProcess(), source, GetCurrentProcess(), copy, 0, TRUE,
                           DUPLICATE_SAME_ACCESS);
}

void os_hangup(void) {
    chan_cancel(&rxio);
    chan_cancel(&txio);
    if (channel.rx)
        CloseHandle(channel.rx);
    if (channel.tx)
        CloseHandle(channel.tx);
    channel.rx = channel.tx = NULL;
    if (proc) {
        if (WaitForSingleObject(proc, 100) == WAIT_TIMEOUT) {
            TerminateProcess(proc, 255);
            WaitForSingleObject(proc, 2000);
        }
        CloseHandle(thread);
        CloseHandle(proc);
        proc = thread = NULL;
    }
}

bool os_spawn(const char *exe, char *line, bool silent) {
    HANDLE ours_rx = NULL, ours_tx = NULL, child_in = NULL, child_out = NULL;
    if (!pipe_pair(&ours_rx, &child_out, false) || !pipe_pair(&ours_tx, &child_in, true)) {
        if (ours_rx) {
            CloseHandle(ours_rx);
            CloseHandle(child_out);
        }
        return false;
    }
    HANDLE err = NULL, quiet = INVALID_HANDLE_VALUE;
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    // Never splice diagnostic text into an interrupted VT sequence. Keep it to
    // learn why a reconnect failed. A file cannot fill up and stall ssh.
    if (errors)
        CloseHandle(errors);
    errors = NULL;
    char dir[MAX_PATH], path[MAX_PATH];
    if (silent && GetTempPathA(sizeof dir, dir) && GetTempFileNameA(dir, "zzh", 0, path)) {
        HANDLE file = CreateFileA(path, GENERIC_READ | GENERIC_WRITE | DELETE,
                                  FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &sa,
                                  CREATE_ALWAYS,
                                  FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
        if (file != INVALID_HANDLE_VALUE)
            errors = file;
        else
            DeleteFileA(path);
    }
    if (silent && !errors)
        quiet = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                            OPEN_EXISTING, 0, NULL);
    HANDLE source = errors                         ? errors
                    : quiet != INVALID_HANDLE_VALUE ? quiet
                    : con_err != INVALID_HANDLE_VALUE ? con_err
                                                      : NULL;
    if (!source)
        source = quiet = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                                     OPEN_EXISTING, 0, NULL);
    bool duplicated = source != INVALID_HANDLE_VALUE && inheritable(source, &err);
    if (quiet != INVALID_HANDLE_VALUE)
        CloseHandle(quiet);
    if (!duplicated) {
        CloseHandle(ours_rx);
        CloseHandle(ours_tx);
        CloseHandle(child_in);
        CloseHandle(child_out);
        return false;
    }

    HANDLE list[3] = {child_in, child_out, err};
    SIZE_T bytes = 0;
    STARTUPINFOEXA si = {0};
    si.StartupInfo.cb = sizeof si;
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = child_in;
    si.StartupInfo.hStdOutput = child_out;
    si.StartupInfo.hStdError = err;
    PROCESS_INFORMATION pi = {0};
    bool ok = false;
    if (InitializeProcThreadAttributeList(NULL, 1, 0, &bytes) ||
        GetLastError() == ERROR_INSUFFICIENT_BUFFER) {
        si.lpAttributeList = malloc(bytes);
        if (si.lpAttributeList &&
            InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &bytes) &&
            UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                      list, sizeof list, NULL, NULL))
            ok = CreateProcessA(exe, line, NULL, NULL, TRUE,
                                EXTENDED_STARTUPINFO_PRESENT | CREATE_NEW_PROCESS_GROUP, NULL, NULL,
                                &si.StartupInfo, &pi);
        if (si.lpAttributeList) {
            DeleteProcThreadAttributeList(si.lpAttributeList);
            free(si.lpAttributeList);
        }
    }
    // The parent must drop its copies or the pipes never report EOF.
    CloseHandle(child_in);
    CloseHandle(child_out);
    CloseHandle(err);
    if (!ok) {
        CloseHandle(ours_rx);
        CloseHandle(ours_tx);
        return false;
    }
    proc = pi.hProcess;
    thread = pi.hThread;
    chan_cancel(&rxio);
    chan_cancel(&txio);
    channel.rx = ours_rx;
    channel.tx = ours_tx;
    return true;
}

size_t os_errors(char *buf, size_t n) {
    DWORD got = 0, wrote;
    if (errors && SetFilePointer(errors, 0, NULL, FILE_BEGIN) == 0)
        ReadFile(errors, buf, (DWORD)n, &got, NULL);
    if (got && !console_of(con_err))
        WriteFile(con_err, buf, got, &wrote, NULL);
    return got;
}

// Blocking write of an exact byte count, used for the upload and the initial
// state. The read side stays armed so a dying child cannot wedge us.
bool os_write(const void *buf, size_t n) {
    const char *p = buf;
    int64_t until = os_millis() + 120000;
    while (n) {
        DWORD chunk = n > 1 << 20 ? 1 << 20 : (DWORD)n;
        if (!chan_arm(&txio, channel.tx, (void *)p, chunk, true))
            return false;
        while (txio.pending) {
            if (stop || os_millis() >= until) {
                chan_cancel(&txio);
                return false;
            }
            if (WaitForSingleObject(txio.ev, 100) != WAIT_TIMEOUT)
                chan_harvest(&txio);
        }
        if (txio.failed || !txio.bytes)
            return false;
        p += txio.bytes;
        n -= txio.bytes;
    }
    chan_clear(&txio);
    return true;
}

// Queue input even during authentication and backoff. Ctrl-] cancels only
// while offline; a healthy link never steals an application key.
static bool key_ready(void);
int os_wait(unsigned char *byte, int timeout) {
    int64_t end = os_millis() + timeout;
    for (;;) {
        int64_t left = end - os_millis();
        if (stop || left <= 0)
            return -1;
        if (byte && !rxio.pending && !rxio.done && !rxio.failed &&
            !chan_arm(&rxio, channel.rx, &rx_byte, 1, false))
            return -1;
        if (rxio.failed)
            return -1;
        if (rxio.done) {
            if (!rxio.bytes)
                return -1;
            *byte = rx_byte;
            chan_clear(&rxio);
            return 1;
        }
        char *source;
        size_t cap = source_buf(&source);
        HANDLE objs[2];
        int n = 0, stdin_index = -1;
        if (byte)
            objs[n++] = rxio.ev;
        if (raw && cap && con_in) {
            objs[n++] = con_in;
            stdin_index = n - 1;
        }
        if (!n) {
            Sleep((DWORD)(left > 100 ? 100 : left));
            continue;
        }
        DWORD w = WaitForMultipleObjects((DWORD)n, objs, FALSE, (DWORD)(left > 100 ? 100 : left));
        if (w == WAIT_TIMEOUT)
            continue;
        if (w == WAIT_FAILED)
            return -1;
        if (stdin_index >= 0 && (int)w == stdin_index) {
            if (!key_ready())
                continue;
            DWORD got = 0;
            if (!ReadFile(con_in, source, (DWORD)cap, &got, NULL))
                got = 0;
            if (!got || (got == 1 && *source == 29)) {
                stop = 1;
                return 0;
            }
            sourced(got);
            if (disconnect_requested()) {
                stop = 1;
                return 0;
            }
            if (!byte)
                return 0;
        } else {
            chan_harvest(&rxio);
        }
    }
}

bool os_stopped(void) { return stop != 0; }
// 0 always, 1 only on a console, 2 only into a log.
void os_report(const char *msg, int where) {
    if (where && console_of(con_err) != (where == 1))
        return;
    fprintf(stderr, "%s%s\n", *msg == '\r' ? "" : "zzh: ", msg);
}
void os_geometry(struct winsize *out) {
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (GetConsoleScreenBufferInfo(con_out, &info)) {
        int rows = info.srWindow.Bottom - info.srWindow.Top + 1;
        int cols = info.srWindow.Right - info.srWindow.Left + 1;
        if (rows > 0 && cols > 0 && (size.rows != rows || size.cols != cols)) {
            size.rows = (uint16_t)rows;
            size.cols = (uint16_t)cols;
            set_size(&size);
        }
    }
    if (out) {
        *out = size;
        set_size(&size);
    }
}

static bool enter_raw(void) {
    if (!console_of(con_in))
        return false;
    if (!GetConsoleMode(con_in, &in_mode))
        return false;
    in_saved = true;
    DWORD mode = in_mode & ~(ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | ENABLE_PROCESSED_INPUT |
                             ENABLE_INSERT_MODE | ENABLE_QUICK_EDIT_MODE);
    // Special keys must arrive as the escape sequences a POSIX terminal sends.
    if (!SetConsoleMode(con_in, mode | ENABLE_VIRTUAL_TERMINAL_INPUT) &&
        !SetConsoleMode(con_in, mode))
        return false;
    if (console_of(con_out) && GetConsoleMode(con_out, &out_mode)) {
        out_saved = true;
        if (!SetConsoleMode(con_out, out_mode | ENABLE_PROCESSED_OUTPUT |
                                         ENABLE_VIRTUAL_TERMINAL_PROCESSING |
                                         DISABLE_NEWLINE_AUTO_RETURN))
            return false;
    }
    in_cp = GetConsoleCP();
    out_cp = GetConsoleOutputCP();
    cp_saved = true;
    SetConsoleCP(65001);
    SetConsoleOutputCP(65001);
    return true;
}

static void leave_raw(void) {
    if (!in_saved)
        return;
    SetConsoleMode(con_in, in_mode);
    if (out_saved)
        SetConsoleMode(con_out, out_mode);
    if (cp_saved) {
        SetConsoleCP(in_cp);
        SetConsoleOutputCP(out_cp);
    }
    in_saved = out_saved = cp_saved = false;
}

// A signalled console input handle can still hold only mouse, focus or
// resize records, and ReadFile would then block. Drop those first.
static bool key_ready(void) {
    for (;;) {
        INPUT_RECORD record;
        DWORD got = 0;
        if (!PeekConsoleInputW(con_in, &record, 1, &got) || !got)
            return false;
        if (record.EventType == KEY_EVENT && record.Event.KeyEvent.bKeyDown)
            return true;
        if (!ReadConsoleInputW(con_in, &record, 1, &got) || !got)
            return false;
    }
}

// The remote owns every byte; a full journal disables only source reads.
enum result os_pump(bool want_input, int timeout) {
    if (want_input)
        os_geometry(NULL);
    if (!want_input)
        stop = 1;
    char *source, *rx;
    const char *sink, *tx;
    size_t s = source_buf(&source), d = sink_buf(&sink);
    size_t r = receive_buf(&rx), t = 0;
    t = poll_transmit(&tx, os_millis(), &timeout);
    if (want_input && !console_of(con_in))
        return LOCAL_EOF;
    if (!r) {
        DWORD avail = 0;
        if (!PeekNamedPipe(channel.rx, NULL, 0, NULL, &avail, NULL))
            return LOST;
    }
    // Everything that can proceed right now happens before any wait: a sink
    // byte, a settled operation, a new frame. Waiting first would charge one
    // timeout to every single step.
    if (rxio.pending && WaitForSingleObject(rxio.ev, 0) == WAIT_OBJECT_0)
        chan_harvest(&rxio);
    if (txio.pending && WaitForSingleObject(txio.ev, 0) == WAIT_OBJECT_0)
        chan_harvest(&txio);
    bool worked = false;
    if (d) {
        // Console output has no readiness signal; a slow console is backpressure.
        DWORD wrote = 0;
        if (stop)
            wrote = (DWORD)d;
        else if (!WriteFile(con_out, sink, (DWORD)d, &wrote, NULL) || !wrote)
            return LOCAL_ERROR;
        consumed(wrote);
        worked = true;
    }
    if (txio.done || txio.failed) {
        if (txio.failed || !txio.bytes)
            return LOST;
        transmitted(txio.bytes);
        chan_clear(&txio);
        worked = true;
    } else if (t && !txio.pending) {
        if (!chan_arm(&txio, channel.tx, (void *)tx, (DWORD)t, true))
            return LOST;
        worked = true;
    }
    if (rxio.done || rxio.failed) {
        if (rxio.failed || !rxio.bytes)
            return LOST;
        struct winsize w;
        switch (received(rxio.bytes, &w)) {
        case 0:
            break;
        case 1:
            return INVALID;
        case 2:
            return END;
        default:
            return INVALID;
        }
        chan_clear(&rxio);
        worked = true;
    } else if (r && !rxio.pending) {
        if (!chan_arm(&rxio, channel.rx, rx, (DWORD)r, false))
            return LOST;
        worked = true;
    }
    if (s && want_input && con_in && !stop && key_ready()) {
        DWORD got = 0;
        if (ReadFile(con_in, source, (DWORD)s, &got, NULL) && got) {
            sourced(got);
            worked = true;
        } else if (!got) {
            return LOCAL_EOF;
        }
    }
    if (worked)
        return OK;
    HANDLE objs[3];
    int n = 0;
    if (rxio.pending)
        objs[n++] = rxio.ev;
    if (txio.pending)
        objs[n++] = txio.ev;
    if (s && want_input && con_in)
        objs[n++] = con_in;
    if (n) {
        if (WaitForMultipleObjects((DWORD)n, objs, FALSE, (DWORD)timeout) == WAIT_FAILED)
            return LOCAL_ERROR;
    } else {
        Sleep((DWORD)timeout);
    }
    return OK;
}

bool os_raw(void) { return raw = enter_raw(); }
void os_cooked(void) {
    leave_raw();
    raw = false;
}
void os_finish(bool drain) {
    leave_raw();
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (drain) {
        chan_cancel(&txio);
        CloseHandle(channel.tx);
        channel.tx = NULL;
        chan_cancel(&rxio);
        char discard[16384];
        int64_t until = os_millis() + 1500;
        while (os_millis() < until && chan_arm(&rxio, channel.rx, discard, sizeof discard, false)) {
            if (rxio.pending && WaitForSingleObject(rxio.ev, 100) == WAIT_TIMEOUT) {
                chan_cancel(&rxio);
                continue;
            }
            if (rxio.pending)
                chan_harvest(&rxio);
            if (rxio.failed || !rxio.bytes)
                break;
            chan_clear(&rxio);
        }
    }
    os_hangup();
}

bool os_tty(void) {
    con_in = GetStdHandle(STD_INPUT_HANDLE);
    con_out = GetStdHandle(STD_OUTPUT_HANDLE);
    con_err = GetStdHandle(STD_ERROR_HANDLE);
    return console_of(con_in) && console_of(con_out);
}
int os_setup(unsigned char id[16], const char **exe) {
    if (BCryptGenRandom(NULL, id, 16, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
        return 1;
    *exe = ssh_exe();
    if (!*exe) {
        say("Windows OpenSSH client not installed");
        return 255;
    }
    chan_init(&rxio);
    chan_init(&txio);
    SetConsoleCtrlHandler(console_event, TRUE);
    return 0;
}

// Win32 has no exec. Keep the original argument tail, console and inheritable
// handles. The child handles console interrupts and determines the exit code.
static BOOL WINAPI interrupt(DWORD event) {
    return event == CTRL_C_EVENT || event == CTRL_BREAK_EVENT;
}

int stock_ssh(void) {
    wchar_t path[32768], search[32768], line[32768];
    DWORD n = GetEnvironmentVariableW(L"PATH", search, 32768);
    if (!n || n >= 32768)
        return 127;
    n = SearchPathW(search, L"ssh.exe", NULL, 32768, path, NULL);
    if (!n || n >= 32768) {
        fputs("zzh: ssh.exe not found on PATH\n", stderr);
        return 127;
    }
    const wchar_t *tail = GetCommandLineW();
    BOOL quoted = FALSE;
    while (*tail) {
        if (*tail == L'"')
            quoted = !quoted;
        if (!quoted && (*tail == L' ' || *tail == L'\t'))
            break;
        ++tail;
    }
    if (wcslen(tail) + 4 > 32768)
        return 126;
    wcscpy(line, L"ssh");
    wcscat(line, tail);
    STARTUPINFOW start = {0};
    start.cb = sizeof(start);
    PROCESS_INFORMATION process;
    SetConsoleCtrlHandler(console_event, FALSE); // only installed after a refused session
    SetConsoleCtrlHandler(interrupt, TRUE);
    if (!CreateProcessW(path, line, NULL, NULL, TRUE, 0, NULL, NULL, &start, &process))
        return 126;
    CloseHandle(process.hThread);
    DWORD status = 126;
    if (WaitForSingleObject(process.hProcess, INFINITE) == WAIT_OBJECT_0)
        GetExitCodeProcess(process.hProcess, &status);
    CloseHandle(process.hProcess);
    ExitProcess(status);
}

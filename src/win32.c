// Native Windows client. Same wire.zig/bundle.zig ABI, same remote bootstrap
// and SSH rules as src/client.c; only the local half differs. Windows has no
// fork, socketpair, poll, termios or SIGWINCH, so the child is an OpenSSH
// process wired to two overlapped named pipes, the terminal is a VT console
// handle pair, and readiness comes from WaitForMultipleObjects.
#define WIN32_LEAN_AND_MEAN
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <bcrypt.h>

#include "bootstrap.h"
#include "route.h"

#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008
#endif

// Exported by src/wire.zig and src/bundle.zig, identical to src/io.h's view.
struct window {
    uint16_t rows, cols, x, y;
};
extern void reconnect(void), start_close(void), exited(int), set_size(const struct window *);
extern size_t source_buf(char **), sink_buf(const char **), receive_buf(char **);
extern size_t transmit_buf(const char **, bool);
extern void sourced(size_t), consumed(size_t), transmitted(size_t);
extern int received(size_t, struct window *), completion(void);
extern bool ack_needed(void), peer_synced(void);

enum result { OK, LOST, INVALID, END, LOCAL_EOF, LOCAL_ERROR };
struct link {
    HANDLE rx, tx;
    int64_t ack_at;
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
static bool have_byte;

static volatile LONG stop;
static HANDLE con_in, con_out, con_err;
static DWORD in_mode, out_mode;
static UINT in_cp, out_cp;
static bool in_saved, out_saved, cp_saved;
static bool raw;
static HANDLE proc, thread;
static const char prog[] = "zzh";
static void say(const char *text) { fprintf(stderr, "%s: %s\n", prog, text); }
static char session[33];
static struct window size = {24, 80, 0, 0};

static int64_t millis(void) { return (int64_t)GetTickCount64(); }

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

static bool quote(char **out, const char *arg) {
    size_t len = strlen(arg);
    if (len && !strpbrk(arg, " \t\"")) {
        char *p = *out;
        memcpy(p, arg, len + 1);
        *out = p + len;
        return true;
    }
    char *p = *out;
    *p++ = '"';
    for (size_t i = 0; i < len; i++) {
        size_t slash = 0;
        while (i < len && arg[i] == '\\')
            slash++, i++;
        if (i == len) {
            for (size_t k = 0; k < slash * 2; k++)
                *p++ = '\\';
            break;
        }
        for (size_t k = 0; k < (arg[i] == '"' ? slash * 2 + 1 : slash); k++)
            *p++ = '\\';
        *p++ = arg[i];
    }
    *p++ = '"';
    *p = 0;
    *out = p;
    return true;
}

// Stock Windows OpenSSH. The path is probed so a missing optional feature
// cannot silently launch something else from PATH.
static const char *ssh_exe(void) {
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

static void hangup(struct link *link) {
    chan_cancel(&rxio);
    chan_cancel(&txio);
    have_byte = false;
    if (link->rx)
        CloseHandle(link->rx);
    if (link->tx)
        CloseHandle(link->tx);
    link->rx = link->tx = NULL;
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

// Windows OpenSSH has no ControlMaster multiplexing, and an unknown ssh_config
// option is fatal there, so those two suppressors are dropped; every other
// option matches src/client.c.
static bool connect_ssh(bool resume, struct link *link) {
    char script[2048];
    int n = bootstrap(script, sizeof script, session, resume);
    if (n < 0 || (size_t)n >= sizeof script)
        return false;
    const char *args[128];
    int a = 0;
    args[a++] = ssh_exe();
    if (!args[0]) {
        fputs("zzh: Windows OpenSSH client not installed\n", stderr);
        return false;
    }
    args[a++] = "-T";
    args[a++] = "-e";
    args[a++] = "none";
    args[a++] = "-oRemoteCommand=none";
    args[a++] = "-oServerAliveInterval=3";
    args[a++] = "-oServerAliveCountMax=3";
    if (resume) {
        args[a++] = "-oBatchMode=yes";
        args[a++] = "-oConnectTimeout=5";
        args[a++] = "-oStrictHostKeyChecking=yes";
    }
    for (int i = 0; i < count && a < 126; i++)
        args[a++] = options[i];
    args[a++] = "--";
    args[a++] = host;
    args[a++] = script;
    args[a] = NULL;

    size_t room = 1;
    for (int i = 0; i < a; i++)
        room += strlen(args[i]) * 2 + 3;
    char *line = malloc(room), *cursor = line;
    if (!line)
        return false;
    for (int i = 0; i < a; i++) {
        if (i)
            *cursor++ = ' ';
        quote(&cursor, args[i]);
    }
    *cursor = 0;

    HANDLE ours_rx = NULL, ours_tx = NULL, child_in = NULL, child_out = NULL;
    if (!pipe_pair(&ours_rx, &child_out, false) || !pipe_pair(&ours_tx, &child_in, true)) {
        free(line);
        if (ours_rx) {
            CloseHandle(ours_rx);
            CloseHandle(child_out);
        }
        return false;
    }
    HANDLE err = NULL, quiet = INVALID_HANDLE_VALUE;
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    // Never splice diagnostic text into an interrupted VT sequence.
    if (resume && console_of(con_err))
        quiet = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                            OPEN_EXISTING, 0, NULL);
    HANDLE source = quiet != INVALID_HANDLE_VALUE
                        ? quiet
                        : (con_err && con_err != INVALID_HANDLE_VALUE ? con_err : NULL);
    if (!source)
        source = quiet = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                                     OPEN_EXISTING, 0, NULL);
    bool duplicated = source != INVALID_HANDLE_VALUE && inheritable(source, &err);
    if (quiet != INVALID_HANDLE_VALUE)
        CloseHandle(quiet);
    if (!duplicated) {
        free(line);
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
            ok = CreateProcessA(args[0], line, NULL, NULL, TRUE,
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
    free(line);
    if (!ok) {
        CloseHandle(ours_rx);
        CloseHandle(ours_tx);
        return false;
    }
    proc = pi.hProcess;
    thread = pi.hThread;
    chan_cancel(&rxio);
    chan_cancel(&txio);
    have_byte = false;
    link->rx = ours_rx;
    link->tx = ours_tx;
    link->ack_at = 0;
    return true;
}

// Blocking write of an exact byte count, used for the upload and the initial
// state. The read side stays armed so a dying child cannot wedge us.
static bool transfer(HANDLE h, const void *buf, size_t n) {
    const char *p = buf;
    int64_t until = millis() + 120000;
    while (n) {
        DWORD chunk = n > 1 << 20 ? 1 << 20 : (DWORD)n;
        if (!chan_arm(&txio, h, (void *)p, chunk, true))
            return false;
        while (txio.pending) {
            if (stop || millis() >= until) {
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
static int fill(HANDLE pipe, bool want_input, int timeout) {
    int64_t end = millis() + timeout;
    for (;;) {
        int64_t left = end - millis();
        if (stop || left <= 0)
            return 0;
        if (have_byte)
            return 1;
        if (pipe && !rxio.pending && !rxio.done) {
            if (!chan_arm(&rxio, pipe, &rx_byte, 1, false))
                return -1;
        }
        if (rxio.done) {
            chan_harvest(&rxio);
            if (rxio.failed || !rxio.bytes)
                return -1;
            have_byte = true;
            return 1;
        }
        char *source;
        size_t cap = source_buf(&source);
        HANDLE objs[2];
        int n = 0, stdin_index = -1;
        if (pipe)
            objs[n++] = rxio.ev;
        if (want_input && cap && con_in) {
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
        } else {
            chan_harvest(&rxio);
            if (rxio.failed || !rxio.bytes)
                return -1;
            have_byte = true;
            return 1;
        }
    }
}

static int handshake(HANDLE rx, HANDLE tx, bool resume) {
    char last[10] = {0};
    bool sent = false;
    int64_t until = millis() + (resume ? 12000 : 120000);
    for (int i = 0; i < 4096 && !stop; i++) {
        int64_t left = until - millis();
        if (left <= 0)
            return 0;
        if (fill(rx, raw, (int)left) != 1)
            return 0;
        have_byte = false;
        chan_clear(&rxio);
        memmove(last, last + 1, 9);
        last[9] = (char)rx_byte;
        if (!resume && !sent && !memcmp(last, "ZZH1:skip\n", 10))
            return STOCK_ONLY;
        if (!memcmp(last, "ZZH1:gone\n", 10))
            return -1;
        const struct payload *upload = requested(last);
        if (!sent && upload) {
            if (!transfer(tx, upload->data, upload->length))
                return 0;
            sent = true;
        }
        if (resume && !memcmp(last, "ZZH1:live\n", 10))
            return 1;
        if (!resume && !memcmp(last, "ZZH1:init\n", 10)) {
            char term[128] = {0}, color[64] = {0};
            // Windows has no TERM; a VT console is xterm-256color by contract.
            snprintf(term, sizeof(term), "%s",
                     (getenv("TERM") && *getenv("TERM")) ? getenv("TERM") : "xterm-256color");
            snprintf(color, sizeof(color), "%s", getenv("COLORTERM") ? getenv("COLORTERM") : "");
            uint32_t len = (uint32_t)strlen(command);
            return transfer(tx, &size, sizeof(size)) && transfer(tx, term, sizeof(term)) &&
                   transfer(tx, color, sizeof(color)) && transfer(tx, &len, sizeof(len)) &&
                   transfer(tx, command, len);
        }
    }
    return 0;
}

static void geometry(void) {
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (GetConsoleScreenBufferInfo(con_out, &info)) {
        int rows = info.srWindow.Bottom - info.srWindow.Top + 1;
        int cols = info.srWindow.Right - info.srWindow.Left + 1;
        if (rows > 0 && cols > 0) {
            size.rows = (uint16_t)rows;
            size.cols = (uint16_t)cols;
            size.x = size.y = 0;
        }
    }
    set_size(&size);
}

static bool resized(void) {
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (!GetConsoleScreenBufferInfo(con_out, &info))
        return false;
    int rows = info.srWindow.Bottom - info.srWindow.Top + 1;
    int cols = info.srWindow.Right - info.srWindow.Left + 1;
    return rows > 0 && cols > 0 && (size.rows != rows || size.cols != cols);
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
static enum result pump(struct link *link, bool want_input, int timeout) {
    char *source, *rx;
    const char *sink, *tx;
    size_t s = source_buf(&source), d = sink_buf(&sink);
    size_t r = receive_buf(&rx), t = 0;
    if (link->tx) {
        int64_t now = millis();
        if (!link->ack_at && ack_needed())
            link->ack_at = now + 15;
        t = transmit_buf(&tx, link->ack_at && now >= link->ack_at);
        if (!ack_needed())
            link->ack_at = 0;
        if (link->ack_at && link->ack_at > now && link->ack_at - now < timeout)
            timeout = (int)(link->ack_at - now);
    }
    // A redirected stdin behaves like /dev/null: EOF on the first read.
    if (want_input && !console_of(con_in))
        return LOCAL_EOF;
    if (!r) {
        DWORD avail = 0;
        if (!PeekNamedPipe(link->rx, NULL, 0, NULL, &avail, NULL))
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
        if (!chan_arm(&txio, link->tx, (void *)tx, (DWORD)t, true))
            return LOST;
        worked = true;
    }
    if (rxio.done || rxio.failed) {
        if (rxio.failed || !rxio.bytes)
            return LOST;
        struct window w;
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
        if (!chan_arm(&rxio, link->rx, rx, (DWORD)r, false))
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

static int session_loop(void) {
    struct link channel = {NULL, NULL, 0};
    int status = 255;
    bool resume = false, want_input = true;
    int64_t retry_until = 0, sync_until = 0;
    int backoff = 250;
    bool normal = false, warned = false;
    geometry();
    while (!stop) {
        if (!channel.rx) {
            if (retry_until && millis() >= retry_until)
                break;
            if (!connect_ssh(resume, &channel))
                break;
            int ok = handshake(channel.rx, channel.tx, resume);
            if (ok != 1) {
                hangup(&channel);
                if (ok == STOCK_ONLY && !stop)
                    return STOCK_ONLY;
                if (ok < 0 || !resume)
                    break;
                fill(NULL, raw, backoff);
                if (backoff < 8000)
                    backoff *= 2;
                continue;
            }
            if (!resume && console_of(con_in) && !(raw = enter_raw()))
                break;
            sync_until = millis() + 12000;
            resume = true;
            reconnect();
            geometry();
        }
        if (resized())
            geometry();
        enum result r = pump(&channel, want_input, 500);
        if (!peer_synced() && millis() >= sync_until)
            r = LOST;
        if (peer_synced()) {
            retry_until = 0;
            backoff = 250;
        }
        int end = completion();
        if (end >= 0) {
            status = end;
            normal = true;
            break;
        }
        if (r == LOCAL_ERROR) {
            stop = 1;
            break;
        }
        if (r == LOCAL_EOF) {
            if (raw) {
                stop = 1;
                break;
            }
            char *p;
            if (source_buf(&p)) {
                *p = 4;
                sourced(1);
            }
            want_input = false;
        } else if (r == LOST) {
            hangup(&channel);
            if (!retry_until) {
                retry_until = millis() + 1800000;
                if (!warned && !console_of(con_err)) {
                    say("reconnecting (Ctrl-] cancels during retry)");
                    warned = true;
                }
            } else {
                fill(NULL, raw, backoff);
                if (backoff < 8000)
                    backoff *= 2;
            }
        } else if (r != OK)
            break;
    }
    if (stop && channel.rx && peer_synced()) {
        start_close();
        int64_t until = millis() + 1000;
        while (completion() < 0 && millis() < until)
            if (pump(&channel, false, 20) != OK)
                break;
    }
    leave_raw();
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (channel.rx && completion() >= 0) {
        chan_cancel(&txio);
        CloseHandle(channel.tx);
        channel.tx = NULL;
        chan_cancel(&rxio);
        char discard[16384];
        int64_t until = millis() + 1500;
        while (millis() < until && chan_arm(&rxio, channel.rx, discard, sizeof discard, false)) {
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
    hangup(&channel);
    if (!normal && !stop)
        say("session ended or unavailable");
    return status;
}

int main(int argc, char **argv) {
    con_in = GetStdHandle(STD_INPUT_HANDLE);
    con_out = GetStdHandle(STD_OUTPUT_HANDLE);
    con_err = GetStdHandle(STD_ERROR_HANDLE);
    if (!console_of(con_in) || !console_of(con_out) || !terminal_request(argc, argv))
        return stock_ssh(argc, argv);
    unsigned char id[16];
    if (BCryptGenRandom(NULL, id, sizeof(id), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
        return 1;
    for (int i = 0; i < 16; i++)
        snprintf(session + 2 * i, 3, "%02x", id[i]);
    if (!*command)
        login_escapes();
    load_images();
    chan_init(&rxio);
    chan_init(&txio);
    SetConsoleCtrlHandler(console_event, TRUE);
    int result = session_loop();
    if (result != STOCK_ONLY)
        return result;
    SetConsoleCtrlHandler(console_event, FALSE);
    return stock_ssh(argc, argv);
}

#define _GNU_SOURCE
#include "io.h"
#include <stdio.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>

static volatile sig_atomic_t stop, resized;
static void signal_event(int sig) {
    if (sig == SIGWINCH)
        resized = 1;
    else
        stop = 1;
}
static int ssh = -1;
static struct termios original;
static bool raw;
static struct link channel = {-1, -1};
static struct winsize size = {24, 80, 0, 0};

void os_hangup(void) {
    if (channel.rx >= 0)
        close(channel.rx);
    channel.rx = channel.tx = -1;
    if (ssh > 0) {
        if (waitpid(ssh, NULL, WNOHANG) == 0) {
            kill(ssh, SIGTERM);
            for (int i = 0; i < 20; i++) {
                if (waitpid(ssh, NULL, WNOHANG) == ssh) {
                    ssh = -1;
                    return;
                }
                usleep(5000);
            }
            kill(ssh, SIGKILL);
        }
        while (waitpid(ssh, NULL, 0) < 0 && errno == EINTR) {
        }
        ssh = -1;
    }
}

bool os_connect(char **args, bool resume) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair))
        return false;
    ssh = fork();
    if (ssh == 0) {
        if (dup2(pair[1], 0) < 0 || dup2(pair[1], 1) < 0)
            _exit(126);
        close(pair[0]);
        close(pair[1]);
        if (resume && isatty(2)) {
            // Never splice diagnostic text into an interrupted VT sequence.
            int null = open("/dev/null", O_WRONLY);
            if (null < 0 || dup2(null, 2) < 0)
                _exit(126);
            close(null);
        }
        signal(SIGHUP, SIG_IGN); // Keep the channel open to deliver stop on terminal loss.
        signal(SIGPIPE, SIG_DFL);
        execvp("ssh", args);
        perror("zzh: ssh");
        _exit(127);
    }
    close(pair[1]);
    if (ssh < 0) {
        close(pair[0]);
        return false;
    }
    channel = (struct link){pair[0], pair[0]};
    return true;
}

static int offline(int fd, int timeout) {
    // Queue input even during authentication and backoff. Ctrl-] cancels
    // only while offline; do not steal an application key on a healthy link.
    int64_t end = millis() + timeout;
    for (;;) {
        char *data;
        size_t cap = source_buf(&data);
        struct pollfd fds[] = {{fd, POLLIN, 0}, {raw && cap ? 0 : -1, POLLIN, 0}};
        int64_t left = end - millis();
        if (stop || left <= 0)
            return 0;
        int n = poll(fds, 2, (int)left);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return 0;
        if (fds[0].revents)
            return 1;
        if (fds[1].revents) {
            ssize_t k = read(0, data, cap);
            if (k < 0 && again())
                continue;
            if (k <= 0 || (k == 1 && *data == 29)) {
                stop = 1;
                return 0;
            }
            sourced(k);
            if (disconnect_requested()) {
                stop = 1;
                return 0;
            }
        }
    }
}

int64_t os_millis(void) { return millis(); }
bool os_stopped(void) { return stop; }
void os_report(const char *msg, bool quiet) {
    if (!quiet || !isatty(2))
        fprintf(stderr, "zzh: %s\n", msg);
}
int os_wait(unsigned char *byte, int timeout) {
    if (!offline(byte ? channel.rx : -1, timeout))
        return -1;
    return read(channel.rx, byte, 1);
}
bool os_output(const void *p, size_t n) { return transfer(1, (void *)p, n, true); }
bool os_write(const void *p, size_t n) { return transfer(channel.tx, (void *)p, n, true); }
int os_exit_status(void) {
    close(channel.rx);
    int result;
    while (waitpid(ssh, &result, 0) < 0)
        if (errno != EINTR || stop)
            return 255;
    return WIFEXITED(result) ? WEXITSTATUS(result) : 255;
}
bool os_modes(struct tty_modes *modes) {
    if (tcgetattr(0, &original))
        return false;
    const cc_t *cc = original.c_cc;
    *modes = (struct tty_modes){1,          _POSIX_VDISABLE, 0,         !!(original.c_iflag & IXON),
                                cc[VERASE], cc[VINTR],       cc[VKILL], cc[VEOF],
                                cc[VSUSP]};
#ifdef IUTF8
    modes->utf8 = !!(original.c_iflag & IUTF8);
#endif
    return true;
}
bool os_nonblock(void) { return !nonblock(channel.rx); }
bool os_raw(void) {
    struct termios t = original;
    cfmakeraw(&t);
    raw = !tcsetattr(0, TCSANOW, &t);
    return raw;
}

static void geometry(void) {
    resized = 0;
    struct winsize w;
    if (!ioctl(0, TIOCGWINSZ, &w) && w.ws_row && w.ws_col)
        size = w;
    set_size(&size);
}

void os_geometry(struct winsize *out) {
    geometry();
    *out = size;
}
enum result os_pump(bool active, int timeout) {
    if (resized && active)
        geometry();
    return pump(&channel, active ? 0 : -1, active ? 1 : -1, -1, timeout);
}
void os_finish(bool drain) {
    if (raw)
        while (tcsetattr(0, TCSANOW, &original) < 0 && errno == EINTR) {
        }
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (drain) {
        shutdown(channel.rx, SHUT_WR);
        struct pollfd end = {channel.rx, POLLIN, 0};
        char discard[16384];
        int64_t until = millis() + 1500;
        while (millis() < until) {
            int r = poll(&end, 1, 50);
            if (r < 0 && errno != EINTR)
                break;
            if (r <= 0)
                continue;
            ssize_t n = read(channel.rx, discard, sizeof(discard));
            if (n == 0 || (n < 0 && !again()))
                break;
        }
    }
    os_hangup();
}

// Ask OpenSSH to resolve Include, Host and Match instead of copying its
// config grammar. Only inspect candidates that already have a local tty.
bool os_config(char **argv, char *host) {
    int fds[2];
    if (pipe(fds))
        return false;
    int pid = fork();
    if (!pid) {
        close(fds[0]);
        if (dup2(fds[1], 1) < 0)
            _exit(1);
        close(fds[1]);
        int null = open("/dev/null", O_WRONLY);
        if (null < 0 || dup2(null, 2) < 0)
            _exit(1);
        close(null);
        char *args[110] = {"ssh", "-G"};
        int n = 2;
        while (*++argv != host) {
            if (n >= 107)
                _exit(1);
            args[n++] = *argv;
        }
        args[n] = host;
        execvp("ssh", args);
        _exit(1);
    }
    close(fds[1]);
    if (pid < 0) {
        close(fds[0]);
        return false;
    }
    FILE *f = fdopen(fds[0], "r");
    bool ok = f != NULL;
    char line[4096];
    while (ok && fgets(line, sizeof(line), f))
        ok = config_line(line);
    if (f && ferror(f))
        ok = false;
    if (f)
        fclose(f);
    else
        close(fds[0]);
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return false;
    return ok && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

bool os_tty(void) { return isatty(0) && isatty(1); }
void os_restore_signals(void) { signal(SIGPIPE, SIG_DFL); }
int os_setup(unsigned char id[16], const char **exe) {
    *exe = "ssh";
    int rng = open("/dev/urandom", O_RDONLY);
    if (rng < 0)
        return 1;
    bool ok = transfer(rng, id, 16, false);
    close(rng);
    if (!ok)
        return 1;
    struct sigaction action = {.sa_handler = signal_event};
    sigaction(SIGWINCH, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    return 0;
}

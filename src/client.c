#define _GNU_SOURCE
#include "bootstrap.h"
#include "io.h"
#include "route.h"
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
static char session[33];
static struct winsize size = {24, 80, 0, 0};

static void hangup(struct link *link) {
    if (link->rx >= 0)
        close(link->rx);
    link->rx = link->tx = -1;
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

static int connect_ssh(bool resume) {
    char script[2048];
    if (bootstrap(script, sizeof(script), session, resume) < 0)
        return -1;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair))
        return -1;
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
        char *args[128];
        int a = 0;
        args[a++] = "ssh";
        args[a++] = "-T";
        args[a++] = "-e";
        args[a++] = "none";
        args[a++] = "-oRemoteCommand=none";
        args[a++] = "-oControlPath=none";
        args[a++] = "-oControlMaster=no";
        args[a++] = "-oServerAliveInterval=3";
        args[a++] = "-oServerAliveCountMax=3";
        if (resume) {
            args[a++] = "-oBatchMode=yes";
            args[a++] = "-oConnectTimeout=5";
            args[a++] = "-oStrictHostKeyChecking=yes";
        }
        for (int i = 0; i < count; i++)
            args[a++] = options[i];
        args[a++] = "--";
        args[a++] = host;
        args[a++] = script;
        args[a] = NULL;
        signal(SIGHUP, SIG_IGN); // Keep the channel open to deliver stop on terminal loss.
        signal(SIGPIPE, SIG_DFL);
        execvp("ssh", args);
        perror("zzh: ssh");
        _exit(127);
    }
    close(pair[1]);
    if (ssh < 0) {
        close(pair[0]);
        return -1;
    }
    return pair[0];
}

// A fresh bootstrap never resubmits a command after a failed launch.
// Once the first sync has arrived every subsequent attempt is resume-only.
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

// A forced command may answer in place of the bootstrap. Return its output
// and status once, not a second invocation of an unknown command.
#define NO_PROTOCOL (-3)
static int handshake(int fd, bool resume) {
    char banner[4096];
    bool sent = false;
    int64_t until = millis() + (resume ? 12000 : 120000);
    for (size_t i = 0; !stop; i++) {
        if (i == sizeof(banner)) {
            // Preserve a partial marker split across two chunks.
            if (!resume && !sent && !transfer(1, banner, i - 9, true))
                return 0;
            memmove(banner, banner + i - 9, 9);
            i = 9;
        }
        int64_t left = until - millis();
        if (left <= 0)
            return 0;
        if (!offline(fd, (int)left))
            return 0;
        ssize_t got = read(fd, banner + i, 1);
        if (!got && !resume && !sent) {
            if (!transfer(1, banner, i, true))
                return 0;
            return NO_PROTOCOL;
        }
        if (got != 1)
            return 0;
        if (i < 9)
            continue;
        const char *last = banner + i - 9;
        if (!resume && !memcmp(last, "ZZH1:skip\n", 10))
            return STOCK_ONLY;
        if (!memcmp(last, "ZZH1:gone\n", 10))
            return -1;
        const struct payload *upload = requested(last);
        if (!sent && upload) {
            if (!transfer(fd, (void *)upload->data, upload->length, true))
                return 0;
            sent = true;
        }
        if (resume && !memcmp(last, "ZZH1:live\n", 10))
            return 1;
        if (!resume && !memcmp(last, "ZZH1:init\n", 10)) {
            char term[128] = {0}, color[64] = {0};
            snprintf(term, sizeof(term), "%s",
                     (getenv("TERM") && *getenv("TERM")) ? getenv("TERM") : "xterm-256color");
            snprintf(color, sizeof(color), "%s", getenv("COLORTERM") ? getenv("COLORTERM") : "");
            if (tcgetattr(0, &original))
                return 0;
            const cc_t *cc = original.c_cc;
            struct tty_modes modes = {
                1,          _POSIX_VDISABLE, 0,         !!(original.c_iflag & IXON),
                cc[VERASE], cc[VINTR],       cc[VKILL], cc[VEOF],
                cc[VSUSP]};
#ifdef IUTF8
            modes.utf8 = !!(original.c_iflag & IUTF8);
#endif
            uint32_t len = strlen(command);
            struct winsize initial = size;
            uint32_t wire_len = len;
            config_order(&initial, &wire_len);
            return transfer(fd, &initial, sizeof(initial), true) &&
                   transfer(fd, &modes, sizeof(modes), true) &&
                   transfer(fd, term, sizeof(term), true) &&
                   transfer(fd, color, sizeof(color), true) &&
                   transfer(fd, &wire_len, sizeof(wire_len), true) &&
                   transfer(fd, command, len, true);
        }
    }
    return 0;
}

static void geometry(void) {
    resized = 0;
    struct winsize w;
    if (!ioctl(0, TIOCGWINSZ, &w) && w.ws_row && w.ws_col)
        size = w;
    set_size(&size);
}

static int session_loop(void) {
    struct link channel = {-1, -1, 0};
    int status = 255;
    bool resume = false;
    int64_t retry_until = 0, sync_until = 0;
    int backoff = 250;
    bool normal = false, warned = false;
    geometry();
    while (!stop) {
        if (channel.rx < 0) {
            if (retry_until && millis() >= retry_until)
                break;
            int fd = connect_ssh(resume);
            if (fd < 0)
                break;
            channel = (struct link){fd, fd, 0};
            int ok = handshake(fd, resume);
            if (ok == NO_PROTOCOL) {
                close(fd);
                int result;
                while (waitpid(ssh, &result, 0) < 0)
                    if (errno != EINTR || stop)
                        return 255;
                return WIFEXITED(result) ? WEXITSTATUS(result) : 255;
            }
            if (ok != 1 || nonblock(fd)) {
                hangup(&channel);
                if (ok == STOCK_ONLY && !stop)
                    return STOCK_ONLY;
                if (ok < 0 || !resume)
                    break;
                offline(-1, backoff);
                if (backoff < 8000)
                    backoff *= 2;
                continue;
            }
            if (!resume) {
                struct termios t = original;
                cfmakeraw(&t);
                if (tcsetattr(0, TCSANOW, &t))
                    break;
                raw = true;
            }
            sync_until = millis() + 12000;
            resume = true;
            reconnect();
            geometry();
        }
        if (resized)
            geometry();
        enum result r = pump(&channel, 0, 1, -1, 500);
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
        if (disconnect_requested() || r == LOCAL_ERROR || r == LOCAL_EOF) {
            stop = 1;
            break;
        }
        if (r == LOST) {
            hangup(&channel);
            if (!retry_until) {
                retry_until = millis() + 1800000;
                if (!warned && !isatty(2)) {
                    fprintf(stderr, "zzh: reconnecting (Ctrl-] cancels during retry)\n");
                    warned = true;
                }
            } else {
                offline(-1, backoff);
                if (backoff < 8000)
                    backoff *= 2;
            }
        } else if (r != OK)
            break;
    }
    if (stop && channel.rx >= 0 && peer_synced()) {
        start_close();
        const int64_t until = millis() + 1000;
        while (completion() < 0 && millis() < until)
            if (pump(&channel, -1, -1, -1, 50) != OK)
                break;
    }
    if (raw)
        while (tcsetattr(0, TCSANOW, &original) < 0 && errno == EINTR) {
        }
    // Let OpenSSH flush the exit acknowledgement before reaping it.
    if (channel.rx >= 0 && completion() >= 0) {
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
    hangup(&channel);
    if (!normal && !stop)
        fprintf(stderr, "zzh: session ended or unavailable\n");
    return status;
}

// Ask OpenSSH to resolve Include, Host and Match instead of copying its
// config grammar. Only inspect candidates that already have a local tty.
static bool shell_config(char **argv) {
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
    bool ok = f != NULL, tty = false;
    if (f) {
        char line[4096];
        while (fgets(line, sizeof(line), f)) {
            if (!strchr(line, '\n'))
                ok = false;
            line[strcspn(line, "\r\n")] = 0;
            if (!strcmp(line, "requesttty auto") || !strcmp(line, "requesttty true") ||
                !strcmp(line, "requesttty force") || !strcmp(line, "requesttty yes"))
                tty = true;
            static const char *const features[] = {"remotecommand ",  "controlpath ",
                                                   "localforward ",   "remoteforward ",
                                                   "dynamicforward ", "localcommand "};
            for (size_t i = 0; i < sizeof(features) / sizeof(*features); i++)
                if (!strncmp(line, features[i], strlen(features[i])))
                    ok = false;
            if (!strcmp(line, "escapechar ~"))
                enable_escapes();
            if (!strcmp(line, "userknownhostsfile /dev/null") ||
                !strcmp(line, "userknownhostsfile none") ||
                (!strncmp(line, "sessiontype ", 12) && strcmp(line, "sessiontype default")) ||
                !strcmp(line, "stdinnull yes") || !strcmp(line, "forkafterauthentication yes") ||
                !strcmp(line, "forwardx11 yes") ||
                (!strncmp(line, "forwardagent ", 13) && strcmp(line, "forwardagent no")) ||
                (!strncmp(line, "escapechar ", 11) && strcmp(line, "escapechar ~") &&
                 strcmp(line, "escapechar none")))
                ok = false;
        }
        if (ferror(f))
            ok = false;
        fclose(f);
    } else
        close(fds[0]);
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return false;
    return ok && tty && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

int main(int argc, char **argv) {
    if (!isatty(0) || !isatty(1) || !terminal_request(argc, argv) || !shell_config(argv))
        return stock_ssh(argc, argv);
    unsigned char id[16];
    int rng = open("/dev/urandom", O_RDONLY);
    if (rng < 0 || !transfer(rng, id, sizeof(id), false))
        return 1;
    close(rng);
    for (int i = 0; i < 16; i++)
        snprintf(session + 2 * i, 3, "%02x", id[i]);
    load_images();
    struct sigaction action = {.sa_handler = signal_event};
    sigaction(SIGWINCH, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    int result = session_loop();
    if (result != STOCK_ONLY)
        return result;
    signal(SIGPIPE, SIG_DFL);
    return stock_ssh(argc, argv);
}

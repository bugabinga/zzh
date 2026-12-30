// The only executable uploaded. No network listener, protocol interpreter for
// shell commands, or installed service. The user's login shell owns argv policy.
#include "io.h"
#if defined(__FreeBSD__)
#include <dlfcn.h>
#include <libutil.h>
// Zig's FreeBSD 14 stubs link libutil.so.9. FreeBSD 15 ships .10.
// Resolve only forkpty, using the base system library for the running OS.
static __typeof__(&forkpty) system_forkpty(void) {
    void *lib = dlopen("/lib/libutil.so.10", RTLD_NOW | RTLD_LOCAL);
    if (!lib)
        lib = dlopen("/lib/libutil.so.9", RTLD_NOW | RTLD_LOCAL);
    return lib ? (__typeof__(&forkpty))dlsym(lib, "forkpty") : NULL;
}
#elif defined(__NetBSD__) || defined(__OpenBSD__) || (defined(__APPLE__) && __has_include(<util.h>))
#include <util.h>
#elif defined(__APPLE__)
// Zig's Darwin libSystem stub exports forkpty but omits Apple's util.h.
extern pid_t forkpty(int *, char *, struct termios *, struct winsize *);
#else
#include <pty.h>
#endif
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>

struct startup {
    uint8_t dimensions[8];
    struct tty_modes modes;
    char term[128], color[64];
    uint8_t length[4];
};
_Static_assert(sizeof(struct startup) == 213, "unexpected startup padding");
extern int decode_start(const struct startup *, struct winsize *);

#define SAY(s) (write(2, "zzh: " s "\n", sizeof("zzh: " s "\n") - 1) < 0)
static struct sockaddr_un address;
static int child;
static struct link channel = {0, 1};
static int attachment = -1;

// Pass the new SSH pipes to the existing owner. The attendant waits on the
// control socket so sshd keeps this channel alive. No relay in the data path.
static int pipes(int s, bool sending, int fd[2]) {
    union {
        struct cmsghdr align;
        char data[CMSG_SPACE(2 * sizeof(int))];
    } control = {0};
    char tag = 'Z';
    struct iovec vec = {&tag, 1};
    struct msghdr m = {.msg_iov = &vec,
                       .msg_iovlen = 1,
                       .msg_control = control.data,
                       .msg_controllen = sizeof(control.data)};
    struct cmsghdr *c = CMSG_FIRSTHDR(&m);
    if (sending) {
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(2 * sizeof(int));
        memcpy(CMSG_DATA(c), fd, 2 * sizeof(int));
        return sendmsg(s, &m, 0) == 1 ? 0 : -1;
    }
    if (recvmsg(s, &m, 0) != 1 || tag != 'Z' || !(c = CMSG_FIRSTHDR(&m)) ||
        c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS ||
        c->cmsg_len != CMSG_LEN(2 * sizeof(int)))
        return -1;
    memcpy(fd, CMSG_DATA(c), 2 * sizeof(int));
    return 0;
}

static void drop(void) {
    if (channel.rx >= 0)
        close(channel.rx);
    if (channel.tx >= 0)
        close(channel.tx);
    if (attachment >= 0)
        close(attachment);
    channel = (struct link){-1, -1};
    attachment = -1;
    reconnect();
}

static void attach(int listener) {
    int peer = accept(listener, NULL, NULL), fds[2];
    if (peer < 0)
        return;
    struct pollfd p = {peer, POLLIN, 0};
    if (poll(&p, 1, 2000) <= 0 || pipes(peer, false, fds) < 0) {
        close(peer);
        return;
    }
    drop();
    channel = (struct link){fds[0], fds[1]};
    attachment = peer;
    if (nonblock(fds[0]) || nonblock(fds[1]))
        drop();
}

static void child_event(int sig) { (void)sig; }

static void run(int listener, int master) {
    int64_t deadline = 0;
    int status = 0;
    size_t final_bytes = 0;
    if (nonblock(master) || nonblock(0) || nonblock(1))
        return;
    signal(SIGCHLD, child_event);
    for (;;) {
        if (deadline && millis() >= deadline)
            break;
        if (child && waitpid(child, &status, WNOHANG) == child)
            child = 0;
        if (!child && master >= 0) {
            // A background descendant may keep the slave open indefinitely.
            // Drain the foreground child's queued tail, not future writes.
            char *p;
            size_t cap = source_buf(&p);
            if (cap) {
                ssize_t n = read(master, p, cap);
                if (n > 0) {
                    sourced(n);
                    final_bytes += n;
                }
                if ((!n || (n < 0 && errno != EINTR)) || final_bytes >= 131072) {
                    close(master);
                    master = -1;
                } else
                    continue;
            }
        }
        if (!child && master < 0)
            exited(WIFEXITED(status) ? WEXITSTATUS(status) : 255);
        enum result r = pump(&channel, child ? master : -1, child ? master : -1, listener, 500);
        switch (r) {
        case OK:
            break;
        case ACCEPT:
            attach(listener);
            deadline = channel.rx >= 0 ? 0 : millis() + 1800000;
            break;
        case INVALID:
        case LOST:
            drop();
            deadline = millis() + 1800000;
            break;
        case LOCAL_EOF:
            close(master);
            master = -1;
            break;
        default:
            goto quit;
        }
    }
quit:
    if (master >= 0)
        close(master);
    drop();
}

static cc_t control(const struct tty_modes *modes, uint8_t c) {
    return c == modes->disabled ? _POSIX_VDISABLE : c;
}

static int owner(int listener, struct winsize *w, const struct tty_modes *modes, char *cmd,
                 const char *term, const char *color) {
    // Stay a non-leader while opening the slave. Only the child should own it.
    int master;
    char name[4096];
#ifdef __FreeBSD__
    __typeof__(&forkpty) create = system_forkpty();
    child = create ? create(&master, name, NULL, w) : -1;
#else
    child = forkpty(&master, name, NULL, w);
#endif
    if (child < 0) {
        (void)SAY("cannot create PTY");
        return 1;
    }
    if (!child) {
        close(listener);
        if (modes->present) {
            struct termios t;
            if (tcgetattr(0, &t))
                _exit(126);
            t.c_iflag = (t.c_iflag & ~IXON) | (modes->ixon ? IXON : 0);
#ifdef IUTF8
            t.c_iflag = (t.c_iflag & ~IUTF8) | (modes->utf8 ? IUTF8 : 0);
#endif
            t.c_cc[VERASE] = control(modes, modes->erase);
            t.c_cc[VINTR] = control(modes, modes->intr);
            t.c_cc[VKILL] = control(modes, modes->kill);
            t.c_cc[VEOF] = control(modes, modes->eof);
            t.c_cc[VSUSP] = control(modes, modes->susp);
            if (tcsetattr(0, TCSANOW, &t))
                _exit(126);
        }
        setenv("SSH_TTY", name, 1);
        const char *home = getenv("HOME"), *shell = getenv("SHELL");
        if (!home || chdir(home))
            _exit(126);
        if (!shell || !*shell)
            shell = "/bin/sh";
        const char *tmp = getenv("ZZH_TMPDIR");
        if (tmp)
            setenv("TMPDIR", tmp, 1);
        else
            unsetenv("TMPDIR");
        unsetenv("ZZH_TMPDIR");
        const char *mask = getenv("ZZH_UMASK");
        if (mask)
            umask(strtoul(mask, NULL, 8) & 0777);
        unsetenv("ZZH_UMASK");
        setenv("TERM", term, 1);
        if (*color)
            setenv("COLORTERM", color, 1);
        const char *base = strrchr(shell, '/');
        base = base ? base + 1 : shell;
        if (*cmd)
            execl(shell, base, "-c", cmd, (char *)0);
        else {
            char *login = malloc(strlen(base) + 2);
            if (!login)
                _exit(126);
            login[0] = '-';
            strcpy(login + 1, base);
            execl(shell, login, (char *)0);
        }
        _exit(127);
    }
    struct rlimit zero = {0, 0};
    setrlimit(RLIMIT_CORE, &zero);
    signal(SIGPIPE, SIG_IGN);
    close(2);
    if (setsid() >= 0)
        run(listener, master);
    // Closing the master sends HUP. Do not kill an editor during recovery.
    if (child > 0)
        kill(child, SIGHUP);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "probe")) {
#ifdef __FreeBSD__
        if (!system_forkpty())
            return 1;
#endif
        return write(1, "zzh", 3) != 3;
    }
    if (argc != 3 || strlen(argv[2]) != 32 || strspn(argv[2], "0123456789abcdef") != 32)
        return 64;
    address.sun_family = AF_UNIX;
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
    address.sun_len = sizeof(address);
#endif
    strcpy(address.sun_path, argv[2]);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0)
        return 65;
    if (!strcmp(argv[1], "resume")) {
        if (connect(s, (void *)&address, sizeof(address))) {
            (void)write(1, "ZZH1:gone\n", 10);
            return 66;
        }
        int fds[] = {0, 1};
        if (write(1, "ZZH1:live\n", 10) != 10 || pipes(s, true, fds))
            return 67;
        char byte;
        while (read(s, &byte, 1) < 0 && errno == EINTR) {
        }
        return 0;
    }
    if (strcmp(argv[1], "start"))
        return 64;
    struct stat st;
    if (stat(".", &st) || st.st_uid != geteuid() || (st.st_mode & 077)) {
        (void)SAY("unsafe session directory");
        return 68;
    }
    if (write(1, "ZZH1:init\n", 10) != 10)
        return 69;
    // Command contents never pass through the bootstrap shell.
    struct winsize w;
    struct startup start;
    if (!transfer(0, &start, sizeof(start), false))
        return 70;
    int len = decode_start(&start, &w);
    if (len < 0)
        return 70;
    char *cmd = malloc(len + 1);
    if (!cmd || !transfer(0, cmd, len, false))
        return 71;
    cmd[len] = 0;
    umask(077);
    if (bind(s, (void *)&address, sizeof(address)) || listen(s, 2))
        return 72;
    int worker = fork();
    if (!worker) {
        int code = owner(s, &w, &start.modes, cmd, start.term, start.color);
        unlink(address.sun_path);
        return code;
    }
    if (worker < 0) {
        unlink(address.sun_path);
        return 73;
    }
    close(s);
    close(0);
    close(1);
    close(2);
    int status;
    while (waitpid(worker, &status, 0) < 0 && errno == EINTR) {
    }
    return 0;
}

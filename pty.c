// Two-attachment fixture, not a command server. Run in a private directory.
#include <errno.h>
#include <pty.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

extern int render(int, int);

ssize_t receive(int fd, void *buf, size_t cap) {
    ssize_t n;
    do n = read(fd, buf, cap); while (n < 0 && errno == EINTR);
    return fd && n < 0 && errno == EIO ? 0 : n;
}

int emit(const void *p, size_t n) {
    return fwrite(p, 1, n, stdout) == n && fflush(stdout) == 0 ? 0 : 13;
}

static int relay(int fd) {
    char buf[4096];
    ssize_t n;
    while ((n = receive(fd, buf, sizeof(buf))) > 0)
        if (emit(buf, n)) return 1;
    return n < 0;
}

static int owner(int listener, const char *line) {
    // Under ssh -T the launching process can be a session leader. Cosmo 5.1
    // opens the slave without O_NOCTTY. Fork before forkpty, setsid AFTER it.
    int fd, status;
    char name[4096];
    struct winsize size = {.ws_row = 24, .ws_col = 80};
    int pid = forkpty(&fd, name, NULL, &size);
    if (pid < 0) { perror("forkpty"); return 1; }
    if (!pid) {
        close(listener);
        execl("/bin/sh", "sh", "-c",
              "test -t 0 && test -t 1 && read -r first </dev/tty && "
              "printf 'ready:%s:%s\\n' \"$first\" \"$$\" && read -r gate </dev/tty || exit 1; "
              // More than the PTY can buffer. No resume until the entire burst drains.
              "i=0; while [ $i -lt 2048 ]; do printf '\\r%064d' $i; i=$((i+1)); done; "
              "printf '\\r\\033[2Koffline\\n'; read -r second </dev/tty && "
              // Stop halfway through a Unicode scalar on the alternate screen.
              "printf 'key:%s:%s\\033[?1049h\\033[Halt:\\360\\237' \"$second\" \"$$\"", (char *)0);
        _exit(127);
    }
    if (setsid() < 0) return 2;
    alarm(15); // Abandoned proof must not leave a shell behind.
    struct termios term;
    if (tcgetattr(fd, &term)) return 3;
    term.c_lflag &= ~ECHO;
    if (tcsetattr(fd, TCSANOW, &term) || write(fd, line, 3) != 3) return 4;
    int result = render(fd, listener);
    close(fd);
    if (waitpid(pid, &status, 0) != pid || status != 0) return 8;
    return result;
}

// The shell waits after each line. Both barriers run only after the Zig
// stream has consumed the preceding output, never in the middle of a read.
int detached(int fd) {
    if (getchar() != EOF) return 5;
    if (!freopen("/dev/null", "r", stdin) || !freopen("/dev/null", "w", stdout) ||
        !freopen("/dev/null", "w", stderr)) return 6;
    return write(fd, "go\n", 3) != 3;
}

int reattach(int fd, int listener) {
    // Test-only barrier observable without a second SSH connection.
    FILE *marker = fopen("drained", "wx");
    if (!marker || fclose(marker)) return 7;
    int peer = accept(listener, NULL, NULL);
    close(listener);
    unlink("session");
    char next[3];
    if (peer < 0 || recv(peer, next, 3, MSG_WAITALL) != 3 ||
        write(fd, next, 3) != 3 || dup2(peer, STDOUT_FILENO) < 0) return 7;
    close(peer);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    if (!strcmp(argv[1], "vt")) return render(0, -1);
    char line[3];
    if (fread(line, 1, sizeof(line), stdin) != sizeof(line) ||
        line[0] < '0' || line[0] > '9' || line[1] < '0' || line[1] > '9' ||
        line[2] != '\n') return 65;
    struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_path = "session"};
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return 66;
    if (!strcmp(argv[1], "resume")) {
        if (connect(s, (void *)&addr, sizeof(addr)) || write(s, line, 3) != 3) return 67;
        return relay(s);
    }
    if (strcmp(argv[1], "start")) return 64;
    if (bind(s, (void *)&addr, sizeof(addr)) || listen(s, 1)) return 68;
    int worker = fork();
    if (worker < 0) return 69;
    if (!worker) return owner(s, line);
    close(s);
    // Keep the first channel alive so the harness can deliberately kill it.
    int status;
    if (waitpid(worker, &status, 0) != worker || !WIFEXITED(status)) return 70;
    return WEXITSTATUS(status);
}

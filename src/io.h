// Both ends use the same Zig journal and framing engine. All borrowed buffers
// expire at the end of one poll iteration. Link input and output are distinct.
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

extern void reconnect(void), start_close(void), exited(int), set_size(const struct winsize *);
extern size_t source_buf(char **), sink_buf(const char **), receive_buf(char **);
extern size_t transmit_buf(const char **, bool);
extern void sourced(size_t), consumed(size_t), transmitted(size_t);
extern int received(size_t, struct winsize *), completion(void);
extern bool ack_needed(void), peer_synced(void);

// Only byte-sized values cross ABIs. A zero first byte requests PTY defaults.
struct tty_modes {
    uint8_t present, disabled, utf8, ixon, erase, intr, kill, eof, susp;
};
_Static_assert(sizeof(struct tty_modes) == 9, "unexpected tty mode padding");

// The bootstrap predates framed records and uses little-endian fields.
static inline void config_order(struct winsize *w, uint32_t *len) {
    _Static_assert(sizeof(*w) == 8, "unexpected winsize layout");
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    w->ws_row = __builtin_bswap16(w->ws_row);
    w->ws_col = __builtin_bswap16(w->ws_col);
    w->ws_xpixel = __builtin_bswap16(w->ws_xpixel);
    w->ws_ypixel = __builtin_bswap16(w->ws_ypixel);
    *len = __builtin_bswap32(*len);
#else
    (void)len;
#endif
}

static int64_t millis(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static int nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags < 0 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}
static bool again(void) { return errno == EINTR || errno == EAGAIN; }
static bool transfer(int fd, void *buf, size_t n, bool writing) {
    char *p = buf;
    while (n) {
        ssize_t r = writing ? write(fd, p, n) : read(fd, p, n);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            return false;
        p += r;
        n -= r;
    }
    return true;
}

enum result { OK, LOST, INVALID, END, LOCAL_EOF, LOCAL_ERROR, ACCEPT };
struct link {
    int rx, tx;
    int64_t ack_at;
};

// A reader can be stalled independently of the opposite direction. A full
// journal disables only source reads: peer ACKs and keypresses still flow.
static enum result pump(struct link *link, int src, int dst, int listener, int timeout) {
    char *source, *rx;
    const char *sink, *tx;
    size_t s = source_buf(&source), d = sink_buf(&sink);
    // After PTY exit there is no sink. Retire queued type-ahead so that
    // it cannot obscure the final receipt or EOF behind a full record.
    if (dst < 0 && d) {
        consumed(d);
        d = 0;
    }
    size_t r = receive_buf(&rx), t = 0;
    if (link->tx >= 0) {
        int64_t now = millis();
        if (!link->ack_at && ack_needed())
            link->ack_at = now + 15;
        t = transmit_buf(&tx, link->ack_at && now >= link->ack_at);
        if (!ack_needed())
            link->ack_at = 0;
        if (link->ack_at && link->ack_at > now && link->ack_at - now < timeout)
            timeout = link->ack_at - now;
    }
    struct pollfd fds[] = {
        {s ? src : -1, POLLIN, 0},       {d ? dst : -1, POLLOUT, 0}, {link->rx, r ? POLLIN : 0, 0},
        {t ? link->tx : -1, POLLOUT, 0}, {listener, POLLIN, 0},
    };
    int ret = poll(fds, 5, timeout);
    if (ret < 0)
        return errno == EINTR ? OK : LOCAL_ERROR;
    if (fds[4].revents)
        return ACCEPT;
    if (!r && fds[2].revents)
        return LOST;
    if (fds[1].revents) {
        ssize_t n = write(dst, sink, d);
        if (n > 0)
            consumed(n);
        else if (listener >= 0 && n < 0 && errno == EIO)
            return LOCAL_EOF;
        else if (!n || !again())
            return LOCAL_ERROR;
    }
    if (fds[3].revents) {
        ssize_t n = write(link->tx, tx, t);
        if (n > 0)
            transmitted(n);
        else if (!n || !again())
            return LOST;
    }
    if (fds[2].revents) {
        ssize_t n = read(link->rx, rx, r);
        if (n > 0) {
            struct winsize w;
            switch (received(n, &w)) {
            case 0:
                break;
            case 1:
                if (listener < 0)
                    return INVALID;
                if (dst >= 0)
                    ioctl(dst, TIOCSWINSZ, &w);
                break;
            case 2:
                return END;
            default:
                return INVALID;
            }
        } else if (!n || !again())
            return LOST;
    }
    if (fds[0].revents) {
        ssize_t n = read(src, source, s);
        if (n > 0)
            sourced(n);
        else if (!n || (n < 0 && errno == EIO))
            return LOCAL_EOF;
        else if (!again())
            return LOCAL_ERROR;
    }
    return OK;
}

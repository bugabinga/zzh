#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
struct winsize {
    uint16_t rows, cols, x, y;
};
#endif

// Matches client.zig Event. Only the owner accepts attachments.
enum result { OK, LOST, INVALID, END, LOCAL_EOF, LOCAL_ERROR, ACCEPT };

// wire.zig. One set of buffer, receipt and framing rules on every platform.
extern void set_size(const struct winsize *);
extern size_t source_buf(char **), sink_buf(const char **), receive_buf(char **);
extern size_t poll_transmit(const char **, int64_t, int *);
extern void sourced(size_t), consumed(size_t), transmitted(size_t);
extern int received(size_t, struct winsize *);
extern void reconnect(void), exited(int);
extern bool disconnect_requested(void);

bool config_line(const char *line);

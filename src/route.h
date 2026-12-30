#pragma once
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

extern void enable_escapes(void);
extern bool disconnect_requested(void);
int stock_ssh(int argc, char **argv);

// Recognize only the interactive subset we can transport. This is not a
// validator. On any ambiguity OpenSSH gets the *original*, untouched argv.
static char *options[100], *host, *command;
static int count;
static bool terminal_request(int argc, char **argv) {
    bool tty = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-') {
        char *arg = argv[i++];
        if (!strcmp(arg, "--"))
            break;
        if (!arg[1] || count > 98)
            return false;
        if (!strcmp(arg, "-t") || !strcmp(arg, "-tt")) {
            tty = true;
            continue;
        }
#ifndef _WIN32
        if (!strcmp(arg, "-enone"))
            continue;
        if (!strcmp(arg, "-e") && i < argc && !strcmp(argv[i], "none")) {
            i++;
            continue;
        }
#endif
        options[count++] = arg;
        for (const char *p = arg + 1; *p; ++p) {
            if (strchr("46aCkqx", *p))
                continue;
            if (!strchr("BbcFIiJlmopP", *p))
                return false;
            const char *value = p + 1;
            if (!*value) {
                if (i == argc)
                    return false;
                value = options[count++] = argv[i++];
            }
            // Avoid consuming special inputs (notably -F -) twice during
            // configuration inspection. OpenSSH owns all such invocations.
            if (!*value || !strcmp(value, "-"))
                return false;
#ifdef _WIN32
            if (*p == 'o')
                return false;
#endif
            break;
        }
    }
    if (i == argc || !*argv[i] || argv[i][0] == '-')
        return false;
    host = argv[i++];
    // OpenSSH also parses switches after the destination. Never turn one
    // into remote shell text. Ordinary commands do not allocate a PTY.
    if (i < argc && (!tty || argv[i][0] == '-' || !argv[i][0]))
        return false;
    size_t n = 0;
    for (int j = i; j < argc; j++)
        n += strlen(argv[j]) + 1;
    if (n > 65537 || !(command = calloc(n + 1, 1)))
        return false;
    char *tail = command;
    for (int j = i; j < argc; j++) {
        if (j != i)
            *tail++ = ' ';
        size_t len = strlen(argv[j]);
        memcpy(tail, argv[j], len);
        tail += len;
    }
    return true;
}

// No ssh subprocess. Test only the decision to delegate and the argv boundary.
#include "../src/route.h"
#include <assert.h>
#include <stdio.h>

static bool route(int argc, char **args) {
    // Production parses once, before exec. Re-arm only the per-process inputs.
    count = 0;
    host = NULL;
    free(command);
    command = NULL;
    return terminal_request(argc, args);
}
#define ROUTE(...)                                                                                 \
    route(sizeof((char *[]){"zzh", __VA_ARGS__}) / sizeof(char *), (char *[]){"zzh", __VA_ARGS__})

int main(void) {
    assert(ROUTE("host") && !*command);
    assert(ROUTE("-tt", "-F", "a b", "-p2222", "--", "user@host", "printf", "'%s'", "'a b'"));
    assert(count == 3 && !strcmp(options[0], "-F") && !strcmp(options[1], "a b") &&
           !strcmp(options[2], "-p2222"));
    assert(!strcmp(host, "user@host") && !strcmp(command, "printf '%s' 'a b'"));
    char *transport[TRANSPORT_ARGS];
    int n = transport_args(transport, "ssh", "bootstrap", false);
    assert(!transport[n] && !strcmp(transport[n - 2], host) &&
           !strcmp(transport[n - 1], "bootstrap"));
    assert(ROUTE("-oStrictHostKeyChecking=no", "host"));
    n = transport_args(transport, "ssh", "bootstrap", true);
    int strict = n, override = n;
    for (int i = 0; i < n; i++) {
        if (!strcmp(transport[i], "-oStrictHostKeyChecking=yes"))
            strict = i;
        if (!strcmp(transport[i], "-oStrictHostKeyChecking=no"))
            override = i;
    }
    assert(strict < override && override < n);
    assert(!ROUTE("host", "echo"));
    assert(!ROUTE("-tt", "host", "-N"));
    assert(!ROUTE("-F", "-", "host"));
    assert(!ROUTE("-p"));
    assert(!ROUTE("--"));
    assert(!ROUTE(""));
    for (const char *p = "AGKLMNOQRSTVWXYfgnsvw"; *p; p++) {
        char arg[] = {'-', *p, 0};
        assert(!ROUTE(arg, "host"));
    }
    char *args[102] = {"zzh"};
    for (int i = 1; i < 100; ++i)
        args[i] = "-q";
    args[100] = "host";
    assert(route(101, args) && count == 99);
    args[100] = "-q";
    args[101] = "host";
    assert(!route(102, args));
    char text[65538];
    memset(text, 'x', sizeof(text));
    text[65537] = 0;
    assert(!ROUTE("-t", "host", text));
    text[65536] = 0;
    assert(ROUTE("-t", "host", text) && strlen(command) == 65536);
    free(command);
    puts("route: delegation, quoting, option and command boundaries");
}

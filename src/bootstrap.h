#pragma once
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

// Only a positive refusal *before* command submission permits a stock retry.
#define STOCK_ONLY (-2)

extern size_t bundle(size_t, const unsigned char **, char *);
struct payload {
    const char *request;
    const unsigned char *data;
    size_t length;
    char hash[65];
};
static struct payload images[] = {
    {.request = "ZZH1:send\n"},
#ifndef ZZH_NATIVE_OWNER
    {.request = "ZZH1:fb64\n"},
    {.request = "ZZH1:fbar\n"},
#endif
};
static void load_images(void) {
    for (size_t i = 0; i < sizeof images / sizeof *images; i++)
        images[i].length = bundle(i, &images[i].data, images[i].hash);
}
static const struct payload *requested(const char *marker) {
    for (size_t i = 0; i < sizeof images / sizeof *images; i++)
        if (!memcmp(marker, images[i].request, 10))
            return images + i;
    return NULL;
}

static inline int bootstrap(char *script, size_t capacity, const char *session, bool resume) {
    // Only hex values and a decimal byte count enter remote shell syntax.
    // The user's actual command is sent separately over the encrypted channel.
    int n = snprintf(
        script, capacity,
        "exec sh -c 'set -eu; skip() { echo ZZH1:skip; exit 0; }; "
        "f=h-%s; n=%zu; request=send; "
#ifndef ZZH_NATIVE_OWNER
        "case $(uname -s):$(uname -m) in "
        "FreeBSD:amd64|FreeBSD:x86_64) f=h-%s; n=%zu; request=fb64;; "
        "FreeBSD:arm64|FreeBSD:aarch64) f=h-%s; n=%zu; request=fbar;; "
        "*:x86_64|*:amd64|*:arm64|*:aarch64) :;; *) skip;; esac; "
#endif
        "for u in head wc gzip stat id chmod mv; do command -v $u >/dev/null || skip; done; "
        "export ZZH_UMASK=$(umask); umask 077; d=\"$HOME/.cache/zzh\"; "
        "mkdir -p \"$d\" 2>/dev/null || skip; if test -L \"$d\"; then skip; fi; cd \"$d\" || skip; "
        "mode=$(stat -c %%u:%%a . 2>/dev/null || stat -f %%u:%%Lp .) || skip; "
        "test \"$mode\" = \"$(id -u):700\" || skip; test -w . || skip; "
        "if test \"${TMPDIR+x}\"; then export ZZH_TMPDIR=\"$TMPDIR\"; else unset ZZH_TMPDIR; fi; "
        "export TMPDIR=\"$PWD\"; "
        "if test -x \"$f\"; then :; else "
        "echo ZZH1:$request; t=incoming-$$; trap \"rm -f $t $t.gz; echo ZZH1:skip\" EXIT; "
        "head -c $n >$t.gz; test $(wc -c <$t.gz) -eq $n; "
        "gzip -dc $t.gz >$t; chmod 700 $t; test -x $t; mv -f $t \"$f\"; rm -f $t.gz; trap - EXIT; "
        "fi; "
        "set -- %s %s; "
#ifndef ZZH_NATIVE_OWNER
        "if test $request = send; then exec /bin/sh \"$PWD/$f\" \"$@\"; fi; "
#endif
        "exec \"$PWD/$f\" \"$@\"'",
        images[0].hash, images[0].length,
#ifndef ZZH_NATIVE_OWNER
        images[1].hash, images[1].length, images[2].hash, images[2].length,
#endif
        resume ? "resume" : "start", session);
    return n < 0 || (size_t)n >= capacity ? -1 : n;
}

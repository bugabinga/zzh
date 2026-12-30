// The delegated path must not reinterpret even one SSH option.
// A shell alias is expanded before exec; PATH lookup here cannot re-expand it.
#ifndef _WIN32
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int stock_ssh(int argc, char **argv) {
    if (!argc || !strcmp(argv[0], "ssh")) {
        fputs("zzh: keep the original ssh executable on PATH; use a shell alias, not a symlink "
              "named ssh\n",
              stderr);
        return 126;
    }
    argv[0] = "ssh";
    execvp(argv[0], argv);
    int code = errno == ENOENT ? 127 : 126;
    perror("zzh: ssh");
    return code;
}
#else
#define WIN32_LEAN_AND_MEAN
#include <stdio.h>
#include <wchar.h>
#include <windows.h>

// Win32 has no exec. Keep the original argument tail, console and inheritable
// handles. The child handles console interrupts and determines the exit code.
static BOOL WINAPI interrupt(DWORD event) {
    return event == CTRL_C_EVENT || event == CTRL_BREAK_EVENT;
}

int stock_ssh(int argc, char **argv) {
    (void)argc;
    (void)argv;
    wchar_t path[32768], search[32768], line[32768];
    DWORD n = GetEnvironmentVariableW(L"PATH", search, 32768);
    if (!n || n >= 32768)
        return 127;
    n = SearchPathW(search, L"ssh.exe", NULL, 32768, path, NULL);
    if (!n || n >= 32768) {
        fputs("zzh: ssh.exe not found on PATH\n", stderr);
        return 127;
    }
    const wchar_t *tail = GetCommandLineW();
    BOOL quoted = FALSE;
    while (*tail) {
        if (*tail == L'"')
            quoted = !quoted;
        if (!quoted && (*tail == L' ' || *tail == L'\t'))
            break;
        ++tail;
    }
    if (wcslen(tail) + 4 > 32768)
        return 126;
    wcscpy(line, L"ssh");
    wcscat(line, tail);
    STARTUPINFOW start = {0};
    start.cb = sizeof(start);
    PROCESS_INFORMATION process;
    SetConsoleCtrlHandler(interrupt, TRUE);
    if (!CreateProcessW(path, line, NULL, NULL, TRUE, 0, NULL, NULL, &start, &process))
        return 126;
    CloseHandle(process.hThread);
    DWORD status = 126;
    if (WaitForSingleObject(process.hProcess, INFINITE) == WAIT_OBJECT_0)
        GetExitCodeProcess(process.hProcess, &status);
    CloseHandle(process.hProcess);
    ExitProcess(status);
}
#endif

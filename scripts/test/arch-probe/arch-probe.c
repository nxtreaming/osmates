#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>
int main(int argc, char **argv) {
    BOOL inJob = FALSE;
    IsProcessInJob(GetCurrentProcess(), NULL, &inJob);
    TOKEN_ELEVATION elevation = {0};
    HANDLE token = NULL;
    DWORD size = 0;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        GetTokenInformation(token, TokenElevation, &elevation, sizeof elevation, &size);
        CloseHandle(token);
    }
#if defined(_M_ARM64EC)
    const char *code = "arm64ec";
#elif defined(_M_ARM64)
    const char *code = "arm64";
#elif defined(_M_X64)
    const char *code = "x64";
#endif
    char line[64];
    snprintf(line, sizeof line, "%s in-job=%d elevated=%d\n", code, inJob ? 1 : 0, elevation.TokenIsElevated ? 1 : 0);
    fputs(line, stdout);
    // An elevated program's output reaches no caller, so each file it writes names the ones it could not open.
    enum { most = 8 };
    FILE *files[most] = {0};
    char failures[1024] = "";
    int count = argc - 1 < most ? argc - 1 : most;
    int failed = 0;
    for (int index = 0; index < count; index++) {
        files[index] = fopen(argv[index + 1], "w");
        if (files[index] == NULL) {
            int number = errno;
            DWORD error = GetLastError();
            size_t used = strlen(failures);
            snprintf(failures + used, sizeof failures - used, "not written %s: errno %d, Windows error %lu\n",
                     argv[index + 1], number, (unsigned long)error);
            failed = 1;
        }
    }
    fputs(failures, stderr);
    for (int index = 0; index < count; index++) {
        if (files[index] == NULL) {
            continue;
        }
        if (fputs(line, files[index]) < 0 || fputs(failures, files[index]) < 0) {
            failed = 1;
        }
        if (fclose(files[index]) != 0) {
            failed = 1;
        }
    }
    return failed;
}

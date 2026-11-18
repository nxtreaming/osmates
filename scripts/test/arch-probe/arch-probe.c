#include <stdio.h>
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
    // A program Run as administrator starts has no output the caller reads, so it can write the line to a file.
    if (argc > 1) {
        FILE *file = fopen(argv[1], "w");
        if (file == NULL || fputs(line, file) < 0 || fclose(file) != 0) {
            return 1;
        }
    }
    return 0;
}

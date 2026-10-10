#include <stdio.h>
#include <windows.h>
int main(void) {
    BOOL inJob = FALSE;
    IsProcessInJob(GetCurrentProcess(), NULL, &inJob);
#if defined(_M_ARM64EC)
    const char *code = "arm64ec";
#elif defined(_M_ARM64)
    const char *code = "arm64";
#elif defined(_M_X64)
    const char *code = "x64";
#endif
    printf("%s in-job=%d\n", code, inJob ? 1 : 0);
    return 0;
}

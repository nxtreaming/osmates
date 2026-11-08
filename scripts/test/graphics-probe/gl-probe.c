// What IntegrationTests.Windows' graphics step runs, built for x64 and Arm64 (ADR-0114): a legacy WGL context, then the
// highest core context wglCreateContextAttribsARB gives; GL_VENDOR, GL_RENDERER, GL_VERSION, the code it runs and the
// modules that serve OpenGL; a topmost window cleared magenta (x64) or cyan (Arm64). One JSON line per finding.
// SetProcessDpiAwarenessContext is Windows 10 1703's.
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <psapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <GL/gl.h>

#define WGL_CONTEXT_MAJOR_VERSION_ARB 0x2091
#define WGL_CONTEXT_MINOR_VERSION_ARB 0x2092
#define WGL_CONTEXT_PROFILE_MASK_ARB 0x9126
#define WGL_CONTEXT_CORE_PROFILE_BIT_ARB 0x00000001
#define GL_SHADING_LANGUAGE_VERSION 0x8B8C
typedef HGLRC(WINAPI *CreateContextAttribs)(HDC, HGLRC, const int *);

#if defined(_M_ARM64EC)
static const char *code = "arm64ec";
#elif defined(_M_ARM64)
static const char *code = "arm64";
#elif defined(_M_X64)
static const char *code = "x64";
#else
static const char *code = "other";
#endif

static void esc(const char *n, char *out, size_t size) {
    size_t j = 0;
    if (!n) n = "(null)";
    for (size_t i = 0; n[i] && j + 2 < size; i++) {
        unsigned char c = (unsigned char)n[i];
        if (c == '"' || c == '\\') out[j++] = '\\';
        out[j++] = c < 0x20 ? ' ' : (char)c;
    }
    out[j] = 0;
}

static void strings(const char *label) {
    char v[512], r[512], ver[512], sl[512];
    esc((const char *)glGetString(GL_VENDOR), v, sizeof v);
    esc((const char *)glGetString(GL_RENDERER), r, sizeof r);
    esc((const char *)glGetString(GL_VERSION), ver, sizeof ver);
    esc((const char *)glGetString(GL_SHADING_LANGUAGE_VERSION), sl, sizeof sl);
    printf("{\"probe\":\"gl\",\"code\":\"%s\",\"context\":\"%s\",\"vendor\":\"%s\",\"renderer\":\"%s\","
           "\"version\":\"%s\",\"glsl\":\"%s\",\"error\":\"0x%X\"}\n",
           code, label, v, r, ver, sl, (unsigned)glGetError());
}

static void modules(void) {
    HMODULE mods[1024];
    DWORD needed = 0;
    printf("{\"probe\":\"gl\",\"code\":\"%s\",\"modules\":[", code);
    if (EnumProcessModules(GetCurrentProcess(), mods, sizeof mods, &needed)) {
        int first = 1;
        for (DWORD i = 0; i < needed / sizeof(HMODULE); i++) {
            char name[MAX_PATH], lower[MAX_PATH], path[MAX_PATH * 2];
            if (!GetModuleFileNameA(mods[i], name, sizeof name)) continue;
            size_t k = 0;
            for (; name[k] && k + 1 < sizeof lower; k++) lower[k] = (char)tolower((unsigned char)name[k]);
            lower[k] = 0;
            const char *base = strrchr(lower, '\\');
            base = base ? base + 1 : lower;
            if (strstr(base, "gl") || strstr(base, "on12") || strstr(base, "d3d") || strstr(base, "dxil") ||
                strstr(base, "dxgi")) {
                esc(name, path, sizeof path);
                printf("%s\"%s\"", first ? "" : ",", path);
                first = 0;
            }
        }
    }
    printf("]}\n");
}

int main(int argc, char **argv) {
    int hold = argc > 2 && strcmp(argv[1], "--hold") == 0 ? atoi(argv[2]) : 0;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WNDCLASSW wc;
    memset(&wc, 0, sizeof wc);
    wc.style = CS_OWNDC;
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"osmates-gl-probe";
    RegisterClassW(&wc);
    int x = strcmp(code, "x64") == 0 ? 100 : 400;
    HWND h = CreateWindowExW(WS_EX_TOPMOST, L"osmates-gl-probe", L"gl-probe", WS_POPUP | WS_VISIBLE, x, 400, 240, 240,
                             NULL, NULL, wc.hInstance, NULL);
    ShowWindow(h, SW_SHOWNOACTIVATE);
    HDC dc = GetDC(h);
    PIXELFORMATDESCRIPTOR pfd;
    memset(&pfd, 0, sizeof pfd);
    pfd.nSize = sizeof pfd;
    pfd.nVersion = 1;
    pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
    pfd.iPixelType = PFD_TYPE_RGBA;
    pfd.cColorBits = 32;
    pfd.cDepthBits = 24;
    pfd.iLayerType = PFD_MAIN_PLANE;
    int format = ChoosePixelFormat(dc, &pfd);
    PIXELFORMATDESCRIPTOR got;
    memset(&got, 0, sizeof got);
    int count = DescribePixelFormat(dc, format, sizeof got, &got);
    BOOL set = SetPixelFormat(dc, format, &pfd);
    printf("{\"probe\":\"gl\",\"code\":\"%s\",\"pixelFormat\":%d,\"formats\":%d,\"flags\":\"0x%lX\","
           "\"generic\":%d,\"genericAccelerated\":%d,\"set\":%d}\n",
           code, format, count, (unsigned long)got.dwFlags, (got.dwFlags & PFD_GENERIC_FORMAT) ? 1 : 0,
           (got.dwFlags & PFD_GENERIC_ACCELERATED) ? 1 : 0, set ? 1 : 0);
    HGLRC legacy = wglCreateContext(dc);
    if (!legacy || !wglMakeCurrent(dc, legacy)) {
        printf("{\"probe\":\"gl\",\"code\":\"%s\",\"context\":\"legacy\",\"failed\":%lu}\n", code,
               (unsigned long)GetLastError());
        modules();
        return 1;
    }
    strings("legacy");
    CreateContextAttribs create = (CreateContextAttribs)(void *)wglGetProcAddress("wglCreateContextAttribsARB");
    HGLRC core = NULL;
    int versions[][2] = {{4, 6}, {4, 5}, {4, 4}, {4, 3}, {4, 2}, {4, 1}, {4, 0}, {3, 3}, {3, 2}};
    char label[32] = "none";
    if (create) {
        for (size_t i = 0; i < sizeof versions / sizeof versions[0] && !core; i++) {
            int attributes[] = {WGL_CONTEXT_MAJOR_VERSION_ARB,    versions[i][0], WGL_CONTEXT_MINOR_VERSION_ARB,
                                versions[i][1], WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB,
                                0};
            core = create(dc, NULL, attributes);
            if (core) snprintf(label, sizeof label, "core %d.%d", versions[i][0], versions[i][1]);
        }
    }
    if (core && wglMakeCurrent(dc, core)) {
        strings(label);
    } else {
        printf("{\"probe\":\"gl\",\"code\":\"%s\",\"context\":\"core\",\"createContextAttribs\":%d,\"failed\":%lu}\n",
               code, create ? 1 : 0, (unsigned long)GetLastError());
        wglMakeCurrent(dc, legacy);
    }
    if (strcmp(code, "x64") == 0)
        glClearColor(1, 0, 1, 1);
    else
        glClearColor(0, 1, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    SwapBuffers(dc);
    modules();
    fflush(stdout);
    ULONGLONG end = GetTickCount64() + (ULONGLONG)hold * 1000, next = 0;
    while (GetTickCount64() < end) {
        MSG m;
        while (PeekMessageW(&m, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
        if (GetTickCount64() >= next) {
            next = GetTickCount64() + 500;
            glClear(GL_COLOR_BUFFER_BIT);
            SwapBuffers(dc);
        }
        Sleep(15);
    }
    printf("{\"probe\":\"gl\",\"code\":\"%s\",\"done\":true}\n", code);
    return 0;
}

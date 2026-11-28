// ce-lab：以"驱动桥接"方式启动 Cheat Engine CLI。
//
// 作用：启动 ce-cli.exe（挂起）→ 注入 ce-driver-bridge.dll → 恢复运行 → 转发退出码。
// 之后 ce-cli 的所有进程内存访问都走本靶场配对驱动，靶标侧看不到 PROCESS_VM_* 句柄，
// 也不会加载 CE 自己的 dbk 内核驱动。
//
// 用法（参数原样转发给 ce-cli）：
//   ce-lab.exe version
//   ce-lab.exe memory read --read-only --pid 1234 --address 'game.exe+123456' --count 16
//   ce-lab.exe --read-only aob scan --process game.exe --module game.exe --pattern '48 8B ?? ?? 89'
//
// 环境变量：
//   CE_CLI_EXE     指定 ce-cli.exe
//   CE_BRIDGE_DLL  指定 ce-driver-bridge.dll
//   CE_BRIDGE_SYS  指定 drivermemrw.sys
//   CE_BRIDGE_VERBOSE=1  桥接层逐条记录内存访问
#define NOMINMAX
#include <windows.h>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static void Fail(const wchar_t* message) {
    fwprintf(stderr, L"ce-lab: %ls (win32=%lu)\n", message, GetLastError());
}

static bool FileExists(const std::wstring& path) {
    DWORD attr = GetFileAttributesW(path.c_str());
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

static std::wstring DirOf(const std::wstring& path) {
    size_t slash = path.find_last_of(L"\\/");
    return slash == std::wstring::npos ? std::wstring() : path.substr(0, slash);
}

static std::wstring ExeDir() {
    wchar_t buffer[MAX_PATH]{};
    GetModuleFileNameW(nullptr, buffer, MAX_PATH);
    return DirOf(buffer);
}

static std::wstring Env(const wchar_t* name) {
    wchar_t buffer[32768]{};
    DWORD n = GetEnvironmentVariableW(name, buffer, (DWORD)_countof(buffer));
    return n ? std::wstring(buffer, n) : std::wstring();
}

static std::wstring ResolveCli() {
    std::wstring fromEnv = Env(L"CE_CLI_EXE");
    if (!fromEnv.empty() && FileExists(fromEnv)) return fromEnv;
    std::wstring local = ExeDir() + L"\\ce-cli.exe";
    if (FileExists(local)) return local;
    std::wstring codex = Env(L"CODEX_HOME");
    if (codex.empty()) {
        wchar_t profile[MAX_PATH]{};
        if (GetEnvironmentVariableW(L"USERPROFILE", profile, MAX_PATH))
            codex = std::wstring(profile) + L"\\.codex";
    }
    std::wstring published = codex + L"\\tools\\ce-cli\\ce-cli.exe";
    if (FileExists(published)) return published;
    const wchar_t* repo = L"D:\\Projects\\LiqiuGameMod\\CheatEngineCli\\engine\\Cheat Engine\\bin\\ce-cli.exe";
    return FileExists(repo) ? std::wstring(repo) : std::wstring();
}

static std::wstring ResolveBridge() {
    std::wstring fromEnv = Env(L"CE_BRIDGE_DLL");
    if (!fromEnv.empty() && FileExists(fromEnv)) return fromEnv;
    std::wstring local = ExeDir() + L"\\ce-driver-bridge.dll";
    if (FileExists(local)) return local;
    return std::wstring();
}

// 取命令行中第一个参数之后的部分（保留原样引号）
static std::wstring ArgumentsTail() {
    const wchar_t* line = GetCommandLineW();
    const wchar_t* cursor = line;
    if (*cursor == L'"') {
        ++cursor;
        while (*cursor && *cursor != L'"') ++cursor;
        if (*cursor == L'"') ++cursor;
    } else {
        while (*cursor && *cursor != L' ' && *cursor != L'\t') ++cursor;
    }
    while (*cursor == L' ' || *cursor == L'\t') ++cursor;
    return std::wstring(cursor);
}

static std::wstring Quote(const std::wstring& value) {
    std::wstring out = L"\"";
    out += value;
    out += L"\"";
    return out;
}

int wmain() {
    SetConsoleOutputCP(CP_UTF8);
    const std::wstring cli = ResolveCli();
    if (cli.empty()) {
        fwprintf(stderr, L"ce-lab: ce-cli.exe not found (set CE_CLI_EXE)\n");
        return 2;
    }
    const std::wstring bridge = ResolveBridge();
    if (bridge.empty()) {
        fwprintf(stderr, L"ce-lab: ce-driver-bridge.dll not found next to ce-lab.exe (set CE_BRIDGE_DLL)\n");
        return 2;
    }

    std::wstring commandLine = Quote(cli);
    std::wstring tail = ArgumentsTail();
    if (!tail.empty()) { commandLine += L" "; commandLine += tail; }
    std::wstring workingDir = DirOf(cli);

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> mutableLine(commandLine.begin(), commandLine.end());
    mutableLine.push_back(0);

    if (!CreateProcessW(cli.c_str(), mutableLine.data(), nullptr, nullptr, TRUE,
            CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT, nullptr,
            workingDir.empty() ? nullptr : workingDir.c_str(), &si, &pi)) {
        Fail(L"CreateProcessW failed");
        return 3;
    }

    // 注入：目标是我们自己的 ce-cli 进程，不接触靶标。
    const DWORD pathBytes = (DWORD)((bridge.size() + 1) * sizeof(wchar_t));
    void* remotePath = VirtualAllocEx(pi.hProcess, nullptr, pathBytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    bool injected = false;
    if (remotePath) {
        SIZE_T written = 0;
        if (WriteProcessMemory(pi.hProcess, remotePath, bridge.c_str(), pathBytes, &written) && written == pathBytes) {
            HMODULE kernel32 = GetModuleHandleW(L"kernel32.dll");
            auto loadLibrary = (LPTHREAD_START_ROUTINE)GetProcAddress(kernel32, "LoadLibraryW");
            HANDLE thread = CreateRemoteThread(pi.hProcess, nullptr, 0, loadLibrary, remotePath, 0, nullptr);
            if (thread) {
                WaitForSingleObject(thread, 20000);
                DWORD moduleBase = 0;
                GetExitCodeThread(thread, &moduleBase);
                CloseHandle(thread);
                injected = moduleBase != 0;
                if (!injected) fwprintf(stderr, L"ce-lab: LoadLibraryW in target failed\n");
            }
        }
        VirtualFreeEx(pi.hProcess, remotePath, 0, MEM_RELEASE);
    }
    if (!injected) {
        fwprintf(stderr, L"ce-lab: bridge injection failed; refusing to run CE without the driver bridge\n");
        TerminateProcess(pi.hProcess, 4);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        return 4;
    }

    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exitCode = 1;
    GetExitCodeProcess(pi.hProcess, &exitCode);
    CloseHandle(pi.hProcess);
    return (int)exitCode;
}

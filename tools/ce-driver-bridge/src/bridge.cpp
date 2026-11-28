// ce-driver-bridge：把 Cheat Engine CLI 的进程内存访问改道到本靶场配对驱动。
//
// 背景：CE CLI 直接用 ReadProcessMemory / WriteProcessMemory / VirtualQueryEx 打开靶标，
// 需要 PROCESS_VM_* 句柄；靶标反作弊据此判定并结束靶标进程。
// 本 DLL 注入 ce-cli.exe 后：
//   * OpenProcess 只保留 PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE（没有任何 VM 权限）
//   * 读 / 写 / 区域查询 / 改保护 / 分配 / 释放 全部改走 driver_sdk 的 driver_memory
//   * 拦截 CreateService / StartService 里 dbk*.sys 的加载（不让 CE 自己的内核驱动进系统）
// 这样 CE 的引擎、扫描、AOB、Lua 都还能用，但靶标侧看不到任何 VM 句柄与 CE 驱动。
//
// 只对本进程（ce-cli.exe）生效；不接触靶标句柄以外的任何进程。
#define NOMINMAX
#include <windows.h>
#include <cstdio>
#include <cstdarg>
#include <cstring>
#include <string>
#include <vector>

#include "memrw_api.h"

static HMODULE g_self = nullptr;

// driver_sdk 的客户端需要一个 NTSTATUS -> Win32 错误码转换器（hd2lab 里同名实现）。
extern "C" ULONG NTAPI MemRwStatusToError(LONG status) {
    using Convert = ULONG(NTAPI*)(LONG);
    static const Convert convert = [] {
        HMODULE module = GetModuleHandleW(L"ntdll.dll");
        return module ? reinterpret_cast<Convert>(GetProcAddress(module, "RtlNtStatusToDosError")) : nullptr;
    }();
    return convert ? convert(status) : ERROR_PROC_NOT_FOUND;
}

// ---------------------------------------------------------------------------
// 日志：CE CLI 进程里 %TEMP% 可能不可用，按候选目录逐个尝试，
// 每行单独 opening/appending/closing，避免文件被本进程长期占用。
// ---------------------------------------------------------------------------
static void CandidateLogPaths(std::vector<std::wstring>& out) {
    wchar_t buffer[MAX_PATH]{};
    if (GetEnvironmentVariableW(L"TEMP", buffer, MAX_PATH)) out.push_back(std::wstring(buffer) + L"\\ce-driver-bridge.log");
    if (GetEnvironmentVariableW(L"LOCALAPPDATA", buffer, MAX_PATH)) out.push_back(std::wstring(buffer) + L"\\Temp\\ce-driver-bridge.log");
    wchar_t module[MAX_PATH]{};
    if (GetModuleFileNameW(nullptr, module, MAX_PATH)) {
        std::wstring host(module);
        size_t slash = host.find_last_of(L"\\/");
        if (slash != std::wstring::npos) out.push_back(host.substr(0, slash) + L"\\ce-driver-bridge.log");
    }
    if (GetModuleFileNameW(g_self, module, MAX_PATH)) {
        std::wstring self(module);
        size_t slash = self.find_last_of(L"\\/");
        if (slash != std::wstring::npos) out.push_back(self.substr(0, slash) + L"\\ce-driver-bridge.log");
    }
    out.push_back(L"C:\\Windows\\Temp\\ce-driver-bridge.log");
}

static HANDLE OpenLogFile(std::wstring& used) {
    static std::vector<std::wstring> paths;
    static std::wstring chosen;
    if (paths.empty()) CandidateLogPaths(paths);
    auto tryOpen = [](const std::wstring& path) -> HANDLE {
        return CreateFileW(path.c_str(), FILE_APPEND_DATA,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
            OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    };
    if (!chosen.empty()) {
        HANDLE h = tryOpen(chosen);
        if (h != INVALID_HANDLE_VALUE) { used = chosen; return h; }
        chosen.clear();
    }
    for (const auto& path : paths) {
        HANDLE h = tryOpen(path);
        if (h != INVALID_HANDLE_VALUE) { chosen = path; used = path; return h; }
    }
    return INVALID_HANDLE_VALUE;
}

static void LogRaw(const wchar_t* text) {
    std::wstring used;
    HANDLE file = OpenLogFile(used);
    if (file == INVALID_HANDLE_VALUE) return;
    char utf8[8192]{};
    int bytes = WideCharToMultiByte(CP_UTF8, 0, text, -1, utf8, (int)sizeof(utf8) - 1, nullptr, nullptr);
    if (bytes > 1) {
        DWORD written = 0;
        WriteFile(file, utf8, (DWORD)(bytes - 1), &written, nullptr);
        WriteFile(file, "\r\n", 2, &written, nullptr);
    }
    CloseHandle(file);
}

static void LogLine(const wchar_t* fmt, ...) {
    static LONG initialized = 0;
    if (InterlockedExchange(&initialized, 1) == 0) {
        SYSTEMTIME st{}; GetLocalTime(&st);
        wchar_t header[256]{};
        swprintf_s(header, L"\r\n=== bridge attach %04u-%02u-%02u %02u:%02u:%02u pid=%lu ===",
            st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, GetCurrentProcessId());
        LogRaw(header);
    }
    wchar_t line[8192]{};
    va_list a; va_start(a, fmt);
    _vsnwprintf_s(line, _countof(line), _TRUNCATE, fmt, a);
    va_end(a);
    LogRaw(line);
}

static bool Verbose() {
    static int cached = -1;
    if (cached < 0) { wchar_t v[8]{}; cached = GetEnvironmentVariableW(L"CE_BRIDGE_VERBOSE", v, 8) && v[0] == L'1'; }
    return cached != 0;
}

// ---------------------------------------------------------------------------
// 驱动上下文（首次使用时懒加载，失败则全部回退真实 API）
// ---------------------------------------------------------------------------
static MEMRW_CONTEXT g_ctx{};
static MEMRW_DRIVER_INSTANCE g_inst{};
static SRWLOCK g_driverLock = SRWLOCK_INIT;
static LONG g_driverState = 0;   // 0=未初始化 1=就绪 -1=失败
static DWORD g_readLimit = 0x10000;
static DWORD g_writeLimit = 0x1000;

static bool FileExistsW(const wchar_t* path) {
    if (!path || !*path) return false;
    DWORD attr = GetFileAttributesW(path);
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

static bool ResolveSysPath(wchar_t* out, size_t cch) {
    out[0] = 0;
    DWORD n = GetEnvironmentVariableW(L"CE_BRIDGE_SYS", out, (DWORD)cch);
    if (n && n < cch && FileExistsW(out)) return true;

    wchar_t dll[MAX_PATH]{};
    if (GetModuleFileNameW(nullptr, dll, MAX_PATH)) {
        // ce-cli.exe 通常位于 ...\tools\ce-cli\ce-cli.exe 或 CheatEngineCli\engine\Cheat Engine\bin
        const wchar_t* candidates[] = {
            L"..\\..\\juediqianbing2\\driver_sdk\\resources\\drivermemrw.sys",
            L"..\\..\\..\\juediqianbing2\\driver_sdk\\resources\\drivermemrw.sys",
            L"..\\..\\..\\..\\juediqianbing2\\driver_sdk\\resources\\drivermemrw.sys",
        };
        std::wstring base(dll);
        size_t slash = base.find_last_of(L"\\/");
        if (slash != std::wstring::npos) base.resize(slash);
        for (const wchar_t* rel : candidates) {
            std::wstring probe = base + L"\\" + rel;
            if (FileExistsW(probe.c_str())) {
                wcsncpy_s(out, cch, probe.c_str(), _TRUNCATE);
                return true;
            }
        }
    }
    const wchar_t* fixed =
        L"D:\\Projects\\LiqiuGameMod\\juediqianbing2\\driver_sdk\\resources\\drivermemrw.sys";
    if (FileExistsW(fixed)) {
        wcsncpy_s(out, cch, fixed, _TRUNCATE);
        return true;
    }
    return false;
}

static bool DriverReady();

// 串行执行一次驱动调用
template <typename Fn>
static auto WithDriver(Fn&& fn) -> decltype(fn()) {
    AcquireSRWLockExclusive(&g_driverLock);
    auto result = fn();
    ReleaseSRWLockExclusive(&g_driverLock);
    return result;
}

static bool DriverInit() {
    wchar_t sysPath[MAX_PATH]{};
    if (!ResolveSysPath(sysPath, MAX_PATH)) {
        LogLine(L"driver: drivermemrw.sys not found (set CE_BRIDGE_SYS)");
        return false;
    }
    if (!MemRwInstallRandom(sysPath, &g_inst)) {
        LogLine(L"driver: install failed win32=%lu sys=%ls", GetLastError(), sysPath);
        return false;
    }
    if (!MemRwOpenDevice(&g_ctx, g_inst.device_name)) {
        LogLine(L"driver: handshake failed win32=%lu", GetLastError());
        MemRwUninstall(&g_inst);
        return false;
    }
    if (g_ctx.info.read_limit) g_readLimit = g_ctx.info.read_limit;
    if (g_ctx.info.write_limit) g_writeLimit = g_ctx.info.write_limit;
    LogLine(L"driver: ready service=%ls device=%ls protocol=%lu read_limit=0x%lX write_limit=0x%lX caps=0x%lX",
        g_inst.service_name, g_inst.device_name, g_ctx.info.version, g_readLimit, g_writeLimit, g_ctx.info.capabilities);
    return true;
}

static bool DriverReady() {
    LONG state = g_driverState;
    if (state == 1) return true;
    if (state == -1) return false;
    AcquireSRWLockExclusive(&g_driverLock);
    if (g_driverState == 0) g_driverState = DriverInit() ? 1 : -1;
    state = g_driverState;
    ReleaseSRWLockExclusive(&g_driverLock);
    return state == 1;
}

// ---------------------------------------------------------------------------
// 句柄 -> PID 映射（我们返回给 CE 的是真实但只带查询权限的句柄）
// ---------------------------------------------------------------------------
struct HandleEntry { HANDLE handle; DWORD pid; };
static HandleEntry g_handles[1024]{};
static SRWLOCK g_handleLock = SRWLOCK_INIT;

static void RememberHandle(HANDLE h, DWORD pid) {
    if (!h || h == INVALID_HANDLE_VALUE) return;
    AcquireSRWLockExclusive(&g_handleLock);
    for (auto& e : g_handles) {
        if (!e.handle) { e.handle = h; e.pid = pid; break; }
    }
    ReleaseSRWLockExclusive(&g_handleLock);
}

static DWORD PidOfHandle(HANDLE h) {
    AcquireSRWLockShared(&g_handleLock);
    DWORD pid = 0;
    for (const auto& e : g_handles) if (e.handle == h) { pid = e.pid; break; }
    ReleaseSRWLockShared(&g_handleLock);
    if (!pid) pid = GetProcessId(h);   // 真实句柄兜底
    return pid;
}

static void ForgetHandle(HANDLE h) {
    AcquireSRWLockExclusive(&g_handleLock);
    for (auto& e : g_handles) if (e.handle == h) { e.handle = nullptr; e.pid = 0; }
    ReleaseSRWLockExclusive(&g_handleLock);
}

// ---------------------------------------------------------------------------
// 真实 API
// ---------------------------------------------------------------------------
using fnOpenProcess = HANDLE(WINAPI*)(DWORD, BOOL, DWORD);
using fnReadProcessMemory = BOOL(WINAPI*)(HANDLE, LPCVOID, LPVOID, SIZE_T, SIZE_T*);
using fnWriteProcessMemory = BOOL(WINAPI*)(HANDLE, LPVOID, LPCVOID, SIZE_T, SIZE_T*);
using fnVirtualQueryEx = SIZE_T(WINAPI*)(HANDLE, LPCVOID, PMEMORY_BASIC_INFORMATION, SIZE_T);
using fnVirtualProtectEx = BOOL(WINAPI*)(HANDLE, LPVOID, SIZE_T, DWORD, PDWORD);
using fnVirtualAllocEx = LPVOID(WINAPI*)(HANDLE, LPVOID, SIZE_T, DWORD, DWORD);
using fnVirtualFreeEx = BOOL(WINAPI*)(HANDLE, LPVOID, SIZE_T, DWORD);
using fnCloseHandle = BOOL(WINAPI*)(HANDLE);
using fnCreateServiceW = SC_HANDLE(WINAPI*)(SC_HANDLE, LPCWSTR, LPCWSTR, DWORD, DWORD, DWORD, DWORD, LPCWSTR, LPCWSTR, LPDWORD, LPCWSTR, LPCWSTR, LPCWSTR);
using fnStartServiceW = BOOL(WINAPI*)(SC_HANDLE, DWORD, LPCWSTR*);
using fnGetProcAddress = FARPROC(WINAPI*)(HMODULE, LPCSTR);
using fnLdrGetProcedureAddress = LONG(NTAPI*)(HMODULE, const void* /*PANSI_STRING*/, ULONG, PVOID*);

static fnOpenProcess real_OpenProcess = nullptr;
static fnReadProcessMemory real_ReadProcessMemory = nullptr;
static fnWriteProcessMemory real_WriteProcessMemory = nullptr;
static fnVirtualQueryEx real_VirtualQueryEx = nullptr;
static fnVirtualProtectEx real_VirtualProtectEx = nullptr;
static fnVirtualAllocEx real_VirtualAllocEx = nullptr;
static fnVirtualFreeEx real_VirtualFreeEx = nullptr;
static fnCloseHandle real_CloseHandle = nullptr;
static fnCreateServiceW real_CreateServiceW = nullptr;
static fnStartServiceW real_StartServiceW = nullptr;
static fnGetProcAddress real_GetProcAddress = nullptr;
static fnLdrGetProcedureAddress real_LdrGetProcedureAddress = nullptr;

// ---------------------------------------------------------------------------
// Hook 实现
// ---------------------------------------------------------------------------
static bool EnvFlagOn(const wchar_t* name) {
    wchar_t value[8]{};
    DWORD n = GetEnvironmentVariableW(name, value, 8);
    return n > 0 && value[0] == L'1';
}

static HANDLE WINAPI Hook_OpenProcess(DWORD access, BOOL inherit_, DWORD pid) {
    if (!DriverReady()) {
        // 驱动不可用（通常是未提权）。默认 fail-closed：剥掉 VM 权限，宁可用不了也不在靶标侧
        // 留下 PROCESS_VM_* 句柄；确需 r3 语义时显式 CE_BRIDGE_ALLOW_FALLBACK=1。
        static int allowFallback = -1;
        if (allowFallback < 0) allowFallback = EnvFlagOn(L"CE_BRIDGE_ALLOW_FALLBACK") ? 1 : 0;
        if (allowFallback) {
            static LONG warned = 0;
            if (InterlockedExchange(&warned, 1) == 0)
                LogLine(L"OpenProcess passthrough pid=%lu access=0x%lX (driver unavailable, fallback enabled)", pid, access);
            return real_OpenProcess(access, inherit_, pid);
        }
        const DWORD stripped = (access & ~(PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION))
            | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE;
        static LONG warned = 0;
        if (InterlockedExchange(&warned, 1) == 0)
            LogLine(L"OpenProcess fail-closed pid=%lu requested=0x%lX granted=0x%lX (driver unavailable; 提权后才会走驱动)", pid, access, stripped);
        HANDLE h = real_OpenProcess(stripped, inherit_, pid);
        if (h) RememberHandle(h, pid);
        return h;
    }
    // 只申请查询 + 同步权限：没有任何 PROCESS_VM_*，靶标反作弊看不到内存句柄。
    const DWORD safe = PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE;
    HANDLE h = real_OpenProcess(safe, inherit_, pid);
    if (h) {
        RememberHandle(h, pid);
        if (Verbose()) LogLine(L"OpenProcess pid=%lu requested=0x%lX granted=0x%lX handle=%p", pid, access, safe, h);
        return h;
    }
    DWORD queryOnly = access & ~(PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION);
    HANDLE fallback = real_OpenProcess(queryOnly ? queryOnly : safe, inherit_, pid);
    if (fallback) {
        RememberHandle(fallback, pid);
        LogLine(L"OpenProcess fallback pid=%lu access=0x%lX error=%lu", pid, queryOnly, GetLastError());
    } else {
        LogLine(L"OpenProcess failed pid=%lu access=0x%lX error=%lu", pid, access, GetLastError());
    }
    return fallback;
}

static BOOL WINAPI Hook_ReadProcessMemory(HANDLE h, LPCVOID addr, LPVOID buf, SIZE_T size, SIZE_T* read) {
    DWORD pid = PidOfHandle(h);
    if (!pid || size == 0 || !DriverReady()) {
        static LONG warned = 0;
        if (InterlockedExchange(&warned, 1) == 0)
            LogLine(L"ReadProcessMemory passthrough pid=%lu size=%zu (driver unavailable)", pid, size);
        return real_ReadProcessMemory(h, addr, buf, size, read);
    }
    SIZE_T done = 0;
    auto* out = static_cast<BYTE*>(buf);
    const unsigned long long base = (unsigned long long)(uintptr_t)addr;
    while (done < size) {
        DWORD want = (DWORD)std::min<SIZE_T>(size - done, g_readLimit);
        bool ok = WithDriver([&] { return MemRwRead(&g_ctx, pid, base + done, out + done, want) != 0; });
        if (!ok) {
            if (read) *read = done;
            SetLastError(ERROR_PARTIAL_COPY);
            if (Verbose()) LogLine(L"ReadProcessMemory pid=%lu addr=0x%llX done=%zu/%zu failed win32=%lu",
                pid, base, done, size, GetLastError());
            return done != 0 ? FALSE : FALSE;
        }
        done += want;
    }
    if (read) *read = done;
    if (Verbose()) LogLine(L"ReadProcessMemory pid=%lu addr=0x%llX size=%zu ok (driver)", pid, base, size);
    return TRUE;
}

static BOOL WINAPI Hook_WriteProcessMemory(HANDLE h, LPVOID addr, LPCVOID buf, SIZE_T size, SIZE_T* written) {
    DWORD pid = PidOfHandle(h);
    if (!pid || size == 0 || !DriverReady()) return real_WriteProcessMemory(h, addr, buf, size, written);
    SIZE_T done = 0;
    const BYTE* in = static_cast<const BYTE*>(buf);
    const unsigned long long base = (unsigned long long)(uintptr_t)addr;
    while (done < size) {
        DWORD want = (DWORD)std::min<SIZE_T>(size - done, g_writeLimit);
        bool ok = WithDriver([&] { return MemRwWrite(&g_ctx, pid, base + done, in + done, want) != 0; });
        if (!ok) {
            if (written) *written = done;
            SetLastError(ERROR_PARTIAL_COPY);
            LogLine(L"WriteProcessMemory pid=%lu addr=0x%llX done=%zu/%zu failed win32=%lu",
                pid, base, done, size, GetLastError());
            return FALSE;
        }
        done += want;
    }
    if (written) *written = done;
    LogLine(L"WriteProcessMemory pid=%lu addr=0x%llX size=%zu ok (driver)", pid, base, size);
    return TRUE;
}

static SIZE_T WINAPI Hook_VirtualQueryEx(HANDLE h, LPCVOID addr, PMEMORY_BASIC_INFORMATION mbi, SIZE_T len) {
    DWORD pid = PidOfHandle(h);
    if (!pid || !mbi || len < sizeof(MEMORY_BASIC_INFORMATION) || !DriverReady())
        return real_VirtualQueryEx(h, addr, mbi, len);
    MEMRW_REGION_RESP region{};
    bool ok = WithDriver([&] {
        return MemRwRegion(&g_ctx, pid, (unsigned long long)(uintptr_t)addr, &region) != 0 && region.size != 0;
    });
    if (!ok) return real_VirtualQueryEx(h, addr, mbi, len);
    memset(mbi, 0, sizeof(*mbi));
    mbi->BaseAddress = (PVOID)(uintptr_t)region.base;
    mbi->AllocationBase = (PVOID)(uintptr_t)region.allocation_base;
    mbi->AllocationProtect = region.allocation_protect;
    mbi->RegionSize = (SIZE_T)region.size;
    mbi->State = region.state;
    mbi->Protect = region.protect;
    mbi->Type = region.type;
    return sizeof(MEMORY_BASIC_INFORMATION);
}

static BOOL WINAPI Hook_VirtualProtectEx(HANDLE h, LPVOID addr, SIZE_T size, DWORD protect, PDWORD old) {
    DWORD pid = PidOfHandle(h);
    if (!pid || !DriverReady()) return real_VirtualProtectEx(h, addr, size, protect, old);
    DWORD previous = 0;
    bool ok = WithDriver([&] {
        return MemRwProtect(&g_ctx, pid, (unsigned long long)(uintptr_t)addr, size, protect, &previous) != 0;
    });
    if (!ok) return real_VirtualProtectEx(h, addr, size, protect, old);
    if (old) *old = previous;
    LogLine(L"VirtualProtectEx pid=%lu addr=0x%llX size=%zu protect=0x%lX ok (driver)", pid,
        (unsigned long long)(uintptr_t)addr, size, protect);
    return TRUE;
}

static LPVOID WINAPI Hook_VirtualAllocEx(HANDLE h, LPVOID addr, SIZE_T size, DWORD type, DWORD protect) {
    DWORD pid = PidOfHandle(h);
    if (!pid || !DriverReady()) return real_VirtualAllocEx(h, addr, size, type, protect);
    if (addr) {
        MEMRW_ALLOC_RESP out{};
        bool ok = WithDriver([&] {
            return MemRwAllocAt(&g_ctx, pid, (unsigned long long)(uintptr_t)addr, size, type, protect, &out) != 0;
        });
        return ok ? (LPVOID)(uintptr_t)out.address : nullptr;
    }
    unsigned long long allocated = 0;
    bool ok = WithDriver([&] { return MemRwAlloc(&g_ctx, pid, size, protect, &allocated) != 0; });
    return ok ? (LPVOID)(uintptr_t)allocated : nullptr;
}

static BOOL WINAPI Hook_VirtualFreeEx(HANDLE h, LPVOID addr, SIZE_T size, DWORD type) {
    DWORD pid = PidOfHandle(h);
    if (!pid || !DriverReady()) return real_VirtualFreeEx(h, addr, size, type);
    bool ok = WithDriver([&] { return MemRwFree(&g_ctx, pid, (unsigned long long)(uintptr_t)addr) != 0; });
    return ok ? TRUE : FALSE;
}

static BOOL WINAPI Hook_CloseHandle(HANDLE h) {
    ForgetHandle(h);
    return real_CloseHandle(h);
}

static bool LooksLikeCheatEngineDriver(const wchar_t* text) {
    if (!text) return false;
    std::wstring lower(text);
    for (auto& ch : lower) ch = (wchar_t)towlower(ch);
    return lower.find(L"dbk") != std::wstring::npos || lower.find(L"cheatengine") != std::wstring::npos;
}

static SC_HANDLE WINAPI Hook_CreateServiceW(SC_HANDLE mgr, LPCWSTR name, LPCWSTR display, DWORD access,
    DWORD type, DWORD start, DWORD errorControl, LPCWSTR path, LPCWSTR group, LPDWORD tag,
    LPCWSTR depends, LPCWSTR account, LPCWSTR password) {
    if (LooksLikeCheatEngineDriver(name) || LooksLikeCheatEngineDriver(path)) {
        LogLine(L"CreateService blocked name=%ls path=%ls (CE kernel driver not loaded)", name ? name : L"", path ? path : L"");
        SetLastError(ERROR_ACCESS_DENIED);
        return nullptr;
    }
    return real_CreateServiceW(mgr, name, display, access, type, start, errorControl, path, group, tag, depends, account, password);
}

static BOOL WINAPI Hook_StartServiceW(SC_HANDLE service, DWORD argc, LPCWSTR* argv) {
    wchar_t name[256]{}; DWORD need = 0;
    if (service && QueryServiceConfigW(service, nullptr, 0, &need) == FALSE && GetLastError() == ERROR_INSUFFICIENT_BUFFER) {
        std::vector<BYTE> buffer(need);
        auto* cfg = reinterpret_cast<LPQUERY_SERVICE_CONFIGW>(buffer.data());
        if (QueryServiceConfigW(service, cfg, need, &need) && cfg->lpBinaryPathName)
            wcsncpy_s(name, cfg->lpBinaryPathName, _TRUNCATE);
    }
    if (LooksLikeCheatEngineDriver(name)) {
        LogLine(L"StartService blocked path=%ls", name);
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    return real_StartServiceW(service, argc, argv);
}

// ---------------------------------------------------------------------------
// IAT 挂钩
// ---------------------------------------------------------------------------
struct HookPair { const char* name; void* replacement; void** original; };

static FARPROC WINAPI Hook_GetProcAddress(HMODULE module, LPCSTR name);
static LONG NTAPI Hook_LdrGetProcedureAddress(HMODULE module, const void* name, ULONG ordinal, PVOID* address);

static HookPair g_hooks[] = {
    {"OpenProcess", (void*)Hook_OpenProcess, (void**)&real_OpenProcess},
    {"ReadProcessMemory", (void*)Hook_ReadProcessMemory, (void**)&real_ReadProcessMemory},
    {"WriteProcessMemory", (void*)Hook_WriteProcessMemory, (void**)&real_WriteProcessMemory},
    {"VirtualQueryEx", (void*)Hook_VirtualQueryEx, (void**)&real_VirtualQueryEx},
    {"VirtualProtectEx", (void*)Hook_VirtualProtectEx, (void**)&real_VirtualProtectEx},
    {"VirtualAllocEx", (void*)Hook_VirtualAllocEx, (void**)&real_VirtualAllocEx},
    {"VirtualFreeEx", (void*)Hook_VirtualFreeEx, (void**)&real_VirtualFreeEx},
    {"CloseHandle", (void*)Hook_CloseHandle, (void**)&real_CloseHandle},
    {"CreateServiceW", (void*)Hook_CreateServiceW, (void**)&real_CreateServiceW},
    {"StartServiceW", (void*)Hook_StartServiceW, (void**)&real_StartServiceW},
    {"GetProcAddress", (void*)Hook_GetProcAddress, (void**)&real_GetProcAddress},
    {"LdrGetProcedureAddress", (void*)Hook_LdrGetProcedureAddress, (void**)&real_LdrGetProcedureAddress},
};

// 未被 IAT 引用的同名 API 通过动态解析拿到的指针也要换掉，否则 CE 会绕过桥接。
static void* ReplacementFor(const char* name) {
    if (!name) return nullptr;
    for (auto& hook : g_hooks) {
        if (_stricmp(name, hook.name) == 0) {
            if (_stricmp(name, "GetProcAddress") == 0 || _stricmp(name, "LdrGetProcedureAddress") == 0)
                return nullptr;   // 避免解析器自身递归
            return hook.replacement;
        }
    }
    return nullptr;
}

static fnGetProcAddress g_rawGetProcAddress = nullptr;

static FARPROC WINAPI Hook_GetProcAddress(HMODULE module, LPCSTR name) {
    FARPROC real = real_GetProcAddress ? real_GetProcAddress(module, name) : nullptr;
    if (void* replacement = ReplacementFor(name)) {
        LogLine(L"GetProcAddress intercepted %hs (dynamic)", name);
        return (FARPROC)replacement;
    }
    return real;
}

static LONG NTAPI Hook_LdrGetProcedureAddress(HMODULE module, const void* name, ULONG ordinal, PVOID* address) {
    LONG status = real_LdrGetProcedureAddress ? real_LdrGetProcedureAddress(module, name, ordinal, address) : -1;
    if (status >= 0 && name && address) {
        // PANSI_STRING: { USHORT Length; USHORT MaximumLength; PCHAR Buffer; }
        struct AnsiStringLike { USHORT Length; USHORT MaximumLength; const char* Buffer; };
        const auto* text = reinterpret_cast<const AnsiStringLike*>(name);
        if (text->Buffer && text->Length) {
            char buffer[128]{};
            size_t length = text->Length < sizeof(buffer) - 1 ? text->Length : sizeof(buffer) - 1;
            memcpy(buffer, text->Buffer, length);
            if (void* replacement = ReplacementFor(buffer)) {
                LogLine(L"LdrGetProcedureAddress intercepted %hs (dynamic)", buffer);
                *address = replacement;
            }
        }
    }
    return status;
}

static void* ResolveOriginal(const char* name) {
    const char* modules[] = {"kernel32.dll", "KernelBase.dll", "advapi32.dll", "api-ms-win-core-memory-l1-1-0.dll"};
    fnGetProcAddress resolver = g_rawGetProcAddress;
    for (const char* module : modules) {
        HMODULE h = GetModuleHandleA(module);
        if (!h) continue;
        void* proc = resolver ? (void*)resolver(h, name) : (void*)GetProcAddress(h, name);
        if (proc) return proc;
    }
    HMODULE k32 = GetModuleHandleA("kernel32.dll");
    if (!k32) return nullptr;
    return resolver ? (void*)resolver(k32, name) : (void*)GetProcAddress(k32, name);
}

static int PatchIat(const char* wantedName, void* replacement, void** original) {
    HMODULE base = GetModuleHandleW(nullptr);
    if (!base) return 0;
    auto* dos = reinterpret_cast<IMAGE_DOS_HEADER*>(base);
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return 0;
    auto* nt = reinterpret_cast<IMAGE_NT_HEADERS64*>((BYTE*)base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return 0;
    auto& dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    if (!dir.VirtualAddress) return 0;
    int patched = 0;
    auto* desc = reinterpret_cast<IMAGE_IMPORT_DESCRIPTOR*>((BYTE*)base + dir.VirtualAddress);
    for (; desc->Name; ++desc) {
        auto* thunk = reinterpret_cast<IMAGE_THUNK_DATA64*>((BYTE*)base + (desc->OriginalFirstThunk ? desc->OriginalFirstThunk : desc->FirstThunk));
        auto* iat = reinterpret_cast<IMAGE_THUNK_DATA64*>((BYTE*)base + desc->FirstThunk);
        for (; thunk->u1.AddressOfData; ++thunk, ++iat) {
            if (thunk->u1.Ordinal & IMAGE_ORDINAL_FLAG64) continue;
            auto* byName = reinterpret_cast<IMAGE_IMPORT_BY_NAME*>((BYTE*)base + thunk->u1.AddressOfData);
            if (!byName->Name || strcmp((const char*)byName->Name, wantedName) != 0) continue;
            if (!*original) {
                void* resolved = ResolveOriginal(wantedName);
                if (resolved) *original = resolved;
                else { *original = (void*)(uintptr_t)iat->u1.Function; }
            }
            DWORD oldProtect = 0;
            if (VirtualProtect(&iat->u1.Function, sizeof(void*), PAGE_READWRITE, &oldProtect)) {
                iat->u1.Function = (ULONGLONG)(uintptr_t)replacement;
                VirtualProtect(&iat->u1.Function, sizeof(void*), oldProtect, &oldProtect);
                ++patched;
            }
        }
    }
    return patched;
}

static void InstallHooks() {
    // 先抓住未打补丁的 GetProcAddress，再把所有真实地址解析完，最后才改 IAT；
    // 这样解析过程不会命中我们自己的钩子。
    if (!g_rawGetProcAddress) {
        HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
        if (k32) g_rawGetProcAddress = (fnGetProcAddress)GetProcAddress(k32, "GetProcAddress");
    }
    for (auto& hook : g_hooks) {
        if (!*hook.original) {
            void* resolved = ResolveOriginal(hook.name);
            if (resolved) *hook.original = resolved;
        }
    }
    int total = 0;
    for (auto& hook : g_hooks) {
        int n = PatchIat(hook.name, hook.replacement, hook.original);
        if (n) {
            total += n;
            LogLine(L"hook: %hs x%d", hook.name, n);
        }
    }
    LogLine(L"hooks installed total=%d (IAT)", total);
    if (!total) LogLine(L"hooks installed total=0 — 检查是否注入到 ce-cli.exe 进程");
}

// ---------------------------------------------------------------------------
// DllMain
// ---------------------------------------------------------------------------
static DWORD WINAPI InitThread(LPVOID) {
    InstallHooks();
    // 预热驱动：失败只记录，调用时仍会再次尝试；成功后所有内存访问走驱动。
    if (DriverReady()) LogLine(L"init: driver warm-up ok");
    else LogLine(L"init: driver warm-up failed (未提权时属正常，CE 将回退真实 API)");
    return 0;
}

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID) {
    switch (reason) {
    case DLL_PROCESS_ATTACH:
        DisableThreadLibraryCalls(module);
        g_self = module;
        LogLine(L"attach: module=%p", module);
        // IAT 补丁只在主模块，开销极小；驱动安装放到独立线程，避免 loader lock。
        InstallHooks();
        {
            HANDLE thread = CreateThread(nullptr, 0, InitThread, nullptr, 0, nullptr);
            if (thread) CloseHandle(thread);
        }
        break;
    case DLL_PROCESS_DETACH:
        if (g_driverState == 1) {
            MemRwClose(&g_ctx);
            MemRwUninstall(&g_inst);
            LogLine(L"detach: driver removed");
        }
        break;
    }
    return TRUE;
}

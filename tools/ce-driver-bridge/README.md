# ce-driver-bridge · CE CLI 驱动桥接层（CTF-HD2-MEMLAB-01）

给 Cheat Engine CLI 换内存通道用的桥接层：把 CE 的进程内存访问从 `PROCESS_VM_*` 句柄改道到本靶场配对驱动（`driver_sdk` 的 `driver_memory`）。

两个产物：

| 产物 | 用途 |
| --- | --- |
| `bin\ce-driver-bridge.dll` | 桥接 DLL。`ce-cli-k.exe`（新分支版本）启动时自己装载；也可被 `ce-lab.exe` 注入到已有的 `ce-cli.exe` |
| `bin\ce-lab.exe` | 注入式启动器：挂起启动 `ce-cli.exe` → 注入桥接 DLL → 恢复运行 → 转发参数与退出码。用于拿 r3 原版做对照实验 |

配套的新版本在 `..\ce-cli-kernel\`（`ce-cli-k.exe`，分支 `ce-cli-kernel`），r3 原版 `..\CheatEngineCli` 保持不动。

## 桥接做了什么

| CE 侧的 API | 桥接后的行为 |
| --- | --- |
| `OpenProcess` | 只申请 `PROCESS_QUERY_LIMITED_INFORMATION \| SYNCHRONIZE`，**不申请任何 `PROCESS_VM_*`** |
| `ReadProcessMemory` | 按驱动上限（64 KB）分块 `MemRwRead`，部分成功按 Win32 语义返回 |
| `WriteProcessMemory` | 按驱动上限（4 KB）分块 `MemRwWrite` |
| `VirtualQueryEx` | `MemRwRegion` → 填 `MEMORY_BASIC_INFORMATION` |
| `VirtualProtectEx` / `VirtualAllocEx` / `VirtualFreeEx` | 驱动的 protect / alloc（含指定地址）/ free |
| `CreateServiceW` / `StartServiceW` | 拦下 `dbk*.sys`（CE 自带内核驱动），不让它进系统 |
| `GetProcAddress` / `LdrGetProcedureAddress` | 动态解析同名 API 时也返回桥接实现，避免绕过 |

驱动不可用（例如未提权）时，整条链**原样退回真实 API**，不改变 CE 原有行为。

## 构建

```bat
build.bat
```

依赖 `..\juediqianbing2\driver_sdk`；也可 `build.bat <SDK 绝对路径>`。要求 MSVC x64（本机 VS 18 BuildTools 的 `vcvars64`）。

## 用法

```powershell
# 注入方式（对已有的 ce-cli.exe，比如 r3 原版做对照）
$env:CE_CLI_EXE = 'D:\Projects\LiqiuGameMod\CheatEngineCli\engine\Cheat Engine\bin\ce-cli.exe'
.\bin\ce-lab.exe version
.\bin\ce-lab.exe memory read --read-only --pid 2208 --address 'helldivers2.exe+1000' --count 16
```

正式使用请走新版本 `..\ce-cli-kernel\release\ce-cli-k\ce-k.ps1`（启动时自加载桥接，无需注入）。

## 日志

`%TEMP%\ce-driver-bridge.log`，逐行 append（不会被本进程长期占用）。内容包含：装载、IAT 挂钩数量、动态解析拦截、驱动服务名/设备名/协议与限额、每次读写（`CE_BRIDGE_VERBOSE=1` 时逐条）。

## 环境变量

| 变量 | 含义 |
| --- | --- |
| `CE_CLI_EXE` | `ce-lab.exe` 要启动的 `ce-cli.exe` |
| `CE_BRIDGE_DLL` | 桥接 DLL 路径（`ce-lab` 注入与 `ce-cli-k` 自加载都认） |
| `CE_BRIDGE_SYS` | `drivermemrw.sys` 路径（默认按 DLL 相对位置找） |
| `CE_BRIDGE_VERBOSE=1` | 逐条记录每次内存访问 |

## 边界

- 只在宿主进程内挂钩，不接触其它进程；驱动服务名每次随机、用完即卸。
- 不改 CE 的扫描算法、Lua、AOB、Pointer Scan 语义。
- 调试器（断点 / DR 寄存器 / 线程上下文）属于另一类检测面，靶标运行期间不开；需要时按 `AGENTS.md` 在壳层侧做 Hook。

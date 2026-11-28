# CE CLI · 驱动桥接版（ce-cli-k）

**这是 CE CLI 的新分支新版本，不是替代品：r3 原版 `CheatEngineCli` 与它安装的 `tools/ce-cli` 完全不动。**
本版本在同一份 CE 7.51 引擎源码上新增 `ce-cli-kernel` 分支，CLI 启动时装载驱动桥接 DLL，把进程内存访问整体改道到本靶场的配对驱动。

| 版本 | 位置 | 内存通道 | 用途 |
| --- | --- | --- | --- |
| **r3 原版** | `D:\Projects\LiqiuGameMod\CheatEngineCli`（branch `master`） | `PROCESS_VM_*` 句柄直连 | 保留原行为，**不要**对运行中的靶标使用 |
| **驱动桥接版** | 本目录（branch `ce-cli-kernel`） | 配对驱动 `driver_memory` | 对靶标使用这个版本 |

## 它做了什么

`ce-cli-k.exe` = CE CLI 引擎 + `ce-driver-bridge.dll`（启动时自加载）。桥接层接管：

- `OpenProcess`：只申请 `PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE`，**不申请任何 `PROCESS_VM_*`**
- `ReadProcessMemory` / `WriteProcessMemory`：按驱动单次上限（读 64 KB、写 4 KB）分块走 `MemRwRead` / `MemRwWrite`
- `VirtualQueryEx` / `VirtualProtectEx` / `VirtualAllocEx` / `VirtualFreeEx`：走驱动的 region / protect / alloc / free
- `CreateServiceW` / `StartServiceW`：拦下 `dbk*.sys`（CE 自带内核驱动），不让它进系统
- 驱动不可用（例如未提权）时整条链**原样退回 r3 行为**，不会悄悄降级 CE 的能力

日志：`%TEMP%\ce-driver-bridge.log`（装载、挂钩数、驱动服务名、每次读写；`CE_BRIDGE_VERBOSE=1` 逐条记录）。

## 构建

```powershell
# 一次做完：桥接 DLL + CE CLI 分支 + 发布
powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1

# 只重新发布（已构建过）
powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -SkipBuild

# 只重建桥接 DLL
powershell -NoProfile -ExecutionPolicy Bypass -File ..\ce-driver-bridge\build.bat
```

发布产物在 `release\ce-cli-k\`：`ce-cli-k.exe`、`ce-driver-bridge.dll`、`ce-k.ps1`、`release-manifest.json`（含 SHA-256、分支、提交）。

## 使用

```powershell
# 需要管理员（驱动注册）：在提权终端里
.\release\ce-cli-k\ce-k.ps1 version
.\release\ce-cli-k\ce-k.ps1 process find --name helldivers2.exe
.\release\ce-cli-k\ce-k.ps1 memory read --read-only --pid 2208 --address 'helldivers2.exe+1000' --count 16
.\release\ce-cli-k\ce-k.ps1 --read-only aob scan --process helldivers2.exe --module helldivers2.exe --pattern '48 8B ?? ?? 89'
```

参数与 r3 完全一致（同一套 CLI 协议与 Lua 环境），差别只在内存访问走驱动。

**已验证（2026-11-28，未提权环境）**：`version` 正常；`unit.log` 记录 `loaded …\ce-driver-bridge.dll`；桥接日志显示 10 个 API 全部挂钩（`hooks installed total=10 (IAT)`）；驱动注册失败时进入 fail-closed（`OpenProcess` 不再授予 `PROCESS_VM_*`）。

## 日志位置

CE 进程里 `%TEMP%` 可能取不到，桥接日志按候选顺序落盘，实际位置以命中的为准：

1. `%TEMP%\ce-driver-bridge.log`
2. `%LOCALAPPDATA%\Temp\ce-driver-bridge.log`
3. **宿主 exe 同目录 `ce-driver-bridge.log`**（当前实测命中这里）
4. 桥接 DLL 同目录
5. `C:\Windows\Temp\ce-driver-bridge.log`

单元日志：`%TEMP%\ce-kernel-bridge-unit.log`，同时写一份到 `..\unit.log`（工程根）。

## 分支与提交

`CheatEngineCli\engine` 仓库 branch `ce-cli-kernel`：

- `f960b45` 新增 `CeCliKernelBridge.pas`，`CeCliRunner` uses 引入，启动时自加载桥接
- `bb370b0` 改用显式 `*W` API 定位/加载 DLL，并加诊断输出

`master`（r3）分支不包含以上改动；`engine\bin\ce-cli.exe` 已恢复为 r3 发布产物。

## 边界

- 只改内存**访问通道**，不改 CE 的扫描算法、Lua、AOB、Pointer Scan 语义。
- 调试器（断点/DR 寄存器）仍会在靶标侧建立线程上下文，属于另一类检测面：靶标运行期间不开断点，需要时按 `AGENTS.md` 用壳层 Hook。
- 桥接 DLL 只在本进程挂钩，不接触其它进程；驱动服务名每次随机、用完即卸。
- `ce-driver-bridge` 同时提供 `ce-lab.exe`（注入式启动器），用于拿 r3 的 `ce-cli.exe` 做对照实验；正式使用走本目录的 `ce-cli-k.exe`。

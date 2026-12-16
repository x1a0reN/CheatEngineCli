# CE CLI 两版资源的源码构建

两版共用源码构建入口生成 `.rsrc` 前 **4,096 字节全零**的布局（因此前 2 KB 也全零）。资源目录从段内 `+0x1000` 开始，链接器将 `DataDirectory[2].VirtualAddress` 指向该位置；保留全部资源键、语言和数据内容。没有 EXE 回写、加壳、资源压缩或代码段补丁。

之前仅新增 `RCDATA/0x7F01` 的产物不满足此前缀要求；旧版验收日志只证明资源保真，不能证明前 4 KB 已清零。现行发布门禁会拒绝旧布局。

## 资源输入

- `engine/Cheat Engine/cecli-app.rc`、`cecli-app.ico`、`cecli-app.manifest` 及预编译产物 `cecli-app.res`：无头 CLI 专用应用资源（包含 CLI 图标、图标组、清单及版本信息，保持 `FILEVERSION 7,5,0,7712` 与 `getCheatEngineFileVersion()` 兼容）。构建入口每次使用同一 FPC 工具链中的 `fpcres -of res` 从 `.rc` 重新编译 `cecli-app.res`，不依赖旧 EXE 提取。
- `engine/Cheat Engine/cecli-resource.rc`：`RT_RCDATA / 0x7F01 / 0x0000`，128 个小端 WORD，数据恰为 `00..FF` 共 256 字节。
- 构建入口使用同一 FPC 工具链中的 `fpcres -of res` 将 `.rc` 编译为构建目录内的 `cecli-app.res` 与 `cecli-resource.res`，再由 Pascal `$R` 引用；不依赖 windres 对含空格路径的转发，生成的 `cecli-resource.res` 不提交。
- `cheatengine.lpr` 只在 `CECLI` 构建中引用上述 CLI 资源，并跳过无头模式不使用的图形界面 Logo（`Images.res`）和音效（`sounds.res`）；GUI 构建仍保持原样。
- `cheatengine.lpi` 从原工程恢复并纳入版本管理；关闭构建号自增与外部 `.dbg` 调试符号链接，r3 目标为 `ce-cli`，kernel 目标为 `ce-cli-k`。原快照的 `*.lpi` 忽略规则遗漏了这个必要输入，现增加精确例外。

新增项归入已有 type 10。原 8 个顶层类型仍为 `1, 3, 5, 10, 12, 14, 16, 24`，不应伪造第 9 个顶层类型或重复 type 10。

## 资源布局在源码构建阶段完成

1. `scripts/ResourceCompiler.pas` 调用原工具链 `fpcres` 合并全部 `.res`，得到 AMD64 COFF 资源对象。
2. `scripts/resource_object.py` 只重排此链接输入：保留 4 KB 零前缀，按名称／ID 排序目录，所有目录偏移相对新根，资源数据按 4 字节对齐。内容相同的叶子共享同一段只读字节，资源键和数据条目仍独立保留；此共享不属于压缩。原对象大小保持不变，空间不足时停止，不扩大资源段。
3. `scripts/prepare_resource_toolchain.py` 从固定的 FPC 3.2.2 官方源码构建任务私有编译器，只修改 PE 资源数据目录的 RVA／Size 生成逻辑，并保留原编译器 `-iD` 返回的日期标记，避免目标 `.data` 因重新构建编译器而变化。仅当构建进程设置 `CECLI_RSRC_ZERO_PREFIX=4096` 时启用；原 Lazarus/FPC 安装保持只读。
4. 两版固定入口均使用上述资源编译器和私有链接器。最终 EXE 由链接器直接生成，生成后验证器只读检查。

FPC 源码来源：`https://downloads.freepascal.org/fpc/dist/3.2.2/source/fpc-3.2.2.source.tar.gz`，固定 SHA256 为 `D542E349DE246843D4F164829953D1F5B864126C5B62FD17C9B45B33E23D2F44`。首次构建需要下载；后续按源码、工具及产物哈希核对缓存。可提前把该归档放入 `BuildRoot` 离线使用。补丁逻辑随准备脚本版本化，不依赖旧工作区缓存；FPC 上游许可文件随源码保留在构建目录。

## 构建入口

要求 PowerShell 7、Python 3.12（标准库）、Lazarus 4.8 / FPC 3.2.2，以及原 CE CLI 运行库目录。工具链和运行库沿现有外部依赖交付，不从旧工程复制可变源码。内核版需已有配对的 `ce-driver-bridge.dll`，本次资源维护不改变桥接 DLL 或驱动。

设置实际绝对路径后执行：

```powershell
$source = 'C:\Users\x1a0reN\.codex\templates\liqiumod\CheatEngineCli'
$common = @{
    ToolchainRoot = 'D:\Projects\LiqiuGameMod\CheatEngineCli\toolchain'
    RuntimeRoot = 'C:\Users\x1a0reN\.codex\tools\ce-cli'
    BuildRoot = Join-Path $env:USERPROFILE 'AppData\LocalLow\LiqiuBuild\CeCliResources'
}
& "$source\r3\scripts\build.ps1" @common
& "$source\kernel\scripts\build.ps1" @common `
    -BridgeDll 'D:\Projects\LiqiuGameMod\ce-driver-bridge\bin\ce-driver-bridge.dll'
```

两入口共用 `scripts/Build-Cli.ps1`。构建目录按 variant 隔离，只复制当前仓库源码，不删除已有目录，不修改旧工程；每次运行全量编译当前源码，不复用过期 EXE。工具链路径、临时目录和 PATH 在调用时设置，结束后恢复当前进程环境。仍生成 Release 64-Bit / CECLI。

`BuildRoot` 可省略，默认使用用户的 `AppData/LocalLow/LiqiuBuild/CeCliResources`。部分开发目录带有继承的 Low Integrity 标签，放在其中的 Lazarus/FPC 进程也以 Low Integrity 启动，不能写普通完整性级别的临时目录，会报 `Access denied (5)`，即使普通 ACL 允许写入也一样。使用 Windows 现有 LocalLow 目录可匹配编译器级别，无需更改工具链或源码 ACL。中间文件留在该专用子目录；复制到发布目录后继承目标目录权限。该问题的依据见 [Windows Mandatory Integrity Control](https://learn.microsoft.com/en-us/windows/win32/secauthz/mandatory-integrity-control)。

普通版输出为 `RuntimeRoot/ce-cli.exe`，内核版为相邻 `ce-cli-k/ce-cli-k.exe`。可用 `-PublishRoot` 指定目录。原始二进制保留为 `RuntimeRoot/ce-cli.baseline.exe`，只用于构建验收；可用 `-BaselineExe` 显式指定其他独立基线。基线内容不改写，构建开始时即拒绝基线路径与发布路径相同的配置。

旧 `kernel/engine/tools/ce-cli-kernel/publish.ps1` 为迁入前的分支发布脚本，包含旧工作区布局，当前快照统一使用上述 `kernel/scripts/build.ps1`。

## 验证及日志

构建入口先解析链接产物并验证全部旧资源，再复制到发布目录执行三条命令。任何阶段失败即报错，不把旧产物当成本次成功结果。日志：

- `BuildRoot/<variant>/compile.log`：完整编译输出。
- `BuildRoot/<variant>/resources.json`：资源逐叶子 SHA256、Windows API 读取、节区哈希及 PE 差异。
- `BuildRoot/<variant>/previous-output.json`：与发布前同版本产物的资源及节区差异（已有产物时生成）。
- `BuildRoot/resource-toolchain/toolchain.json`：官方源码归档、私有编译器、资源编译器和构建脚本的完整性记录。
- `BuildRoot/<variant>/engine/Cheat Engine/lib/x86_64-win64/cheatengine.layout.json`：COFF 对象的前缀、空间用量、共享节省量和全部资源 SHA256。
- `<输出 EXE>.validation.json`：发布后验证，含原版和新版三条命令的完整 stdout、stderr、退出码及 JSON 结构。
- `<输出 EXE>.build.json`：完成验证后才生成，记录输入、输出及依赖路径。

独立运行验证：

```powershell
python -X utf8 "$source\scripts\verify_resources.py" compare `
    --before "$($common.RuntimeRoot)\ce-cli.baseline.exe" `
    --after "$($common.RuntimeRoot)\ce-cli.exe" `
    --commands --log "$($common.RuntimeRoot)\ce-cli.exe.validation.json"
```

验证包括 `.rsrc` 前 2 KB／4 KB 逐字节全零、目录恰在 `+0x1000`、所有原类型、ID 或字符串名称、语言和数据；数据目录及数据 RVA 范围；排序、对齐、目录在前和零填充；新增项的精确字节；资源段不超过原容量；节区数量与名称顺序；对所有叶子调用 `FindResourceExW/LoadResource/LockResource`，另对 ICON、GROUP_ICON、VERSION、MANIFEST 调用 `FindResourceW`；实际启动 `version`、`process find --name notepad.exe --exact`、`process list --limit 5`，要求 exit=0、`ok:true`、与原版 JSON 格式相同。日志记录前 4 KB 的 SHA256 和两个全零布尔值，任何一项不满足都停止发布。

源码重编译与二进制补丁的验收不同：链接器可以改变节区头中的虚拟大小、时间戳、代码布局及调试信息。验证记录入口点、SizeOfImage、节区表和每节 SHA256 是否相同，以及 `only_rsrc_and_directory_differ` 的真实布尔值；不会为了让该字段通过而修改生成的 PE。资源兼容性 PASS 不代表“旧 EXE 除资源段外逐字节不变”。

格式依据：[Microsoft PE resource directory](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#the-rsrc-section)、[Free Pascal resource directive](https://www.freepascal.org/docs-html/current/prog/progsu67.html)。

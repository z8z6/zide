# Go、Rust、C# 和 TypeScript 语言服务

用 PowerShell 在 Zide 源码根目录运行安装脚本。可以只选需要的服务。编辑器打开文件后会按需启动服务。

```powershell
.\tools\install-lsp.ps1 -Server gopls,rust-analyzer,csharp,typescript
.\tools\install-lsp.ps1 -Server gopls,rust-analyzer,csharp,typescript -VerifyOnly
```

工具安装在 `tools\lsp`，下载与安装缓存位于 `.zig-cache\lsp-downloads`。安装脚本不会修改系统 PATH 或安装全局包。`-VerifyOnly` 检查入口文件、已有下载包的 SHA-256 以及 gopls 的模块信息。运行时仍须有相应的 SDK。

| 文件 | 项目内服务 | 本机准备 |
| --- | --- | --- |
| `.go` | gopls 0.23.0 | Go SDK，源码安装 gopls 需要 Go 1.26 或更新版本 |
| `.rs` | rust-analyzer 2026-12-21 | 在 PATH 中提供 Cargo 和 rustc。分析标准库源码需要 rust-src，格式化需要 rustfmt |
| `.cs`、`.csx` | csharp-ls 0.28.0 | .NET 10 SDK 和目标框架的引用程序集。优先打开含 `.csproj` 或解决方案的文件夹 |
| `.ts`、`.tsx`、`.mts`、`.cts` | typescript-language-server 6.1.0 和 TypeScript 6.0.3 | Node.js 22.22.2 或更新版本 |

## 指定工具位置

安装 gopls 时，脚本会使用配置的 Go SDK 和模块校验服务编译固定版本。如果 Go 不在 PATH 中，传入 `-GoRoot`。首次安装也可以从可信位置复制已有的 Windows x64 版 gopls 0.23.0，避免在线编译。脚本用 `go version -m` 检查模块版本、校验和及平台，不能验证外部可执行文件的来源。

```powershell
.\tools\install-lsp.ps1 -Server gopls -GoRoot 'E:\toolchain\go' -GoplsPath 'E:\toolchain\go\tools\bin\gopls.exe'
```

脚本将 Go SDK 路径记在 `tools\lsp\gopls-0.23.0\go-root.txt`。更换 SDK 后可重新运行 `-Server gopls -GoRoot <目录>`。编译 gopls 时会先复用 `.zig-cache\lsp-downloads\go` 下的模块缓存，缺少模块或校验记录时仍需要访问 Go 官方服务。

运行时可以在启动 Zide 的进程中设置 `ZIDE_LSP_DIR` 改变工具目录。也可以为以下变量指定可信的绝对文件路径。

| 语言 | 服务与运行时 |
| --- | --- |
| Go | `ZIDE_GOPLS` 指向 gopls.exe，`ZIDE_GO` 指向 SDK 的 bin\go.exe |
| Rust | `ZIDE_RUST_ANALYZER` 指向 rust-analyzer.exe |
| C# | `ZIDE_CSHARP_LS` 指向 CSharpLanguageServer.dll 或独立的兼容程序，`ZIDE_DOTNET` 指向 dotnet.exe |
| TypeScript | `ZIDE_NODE` 指向 node.exe，`ZIDE_TYPESCRIPT_LSP` 指向 lib\cli.mjs，`ZIDE_TSSERVER` 指向完整 TypeScript 包中的 lib\tsserver.js |

## 分析范围和缓存

项目默认使用 `.zide\cache\lsp\<服务名>` 存放服务缓存和临时文件。无需先完整构建项目。缺少依赖时，跨包跳转、类型信息和诊断可能不完整。

- Go 使用本机工具链并关闭模块代理下载。已配置的 GOPATH 和 GOMODCACHE 会保留。没有设置 GOPATH 时使用项目缓存。若需要复用已有的依赖，可在启动 Zide 前设置 GOMODCACHE。
- Rust 以离线方式读取 Cargo 元数据，使用 `--locked` 避免为索引改写 Cargo.lock。默认关闭构建脚本、过程宏和保存时的 cargo check，因此依赖代码生成的符号可能不可用。
- C# 通过 MSBuild 读取项目，SDK 风格项目的设计时中间文件写入服务缓存。已有的 `obj\project.assets.json` 可以继续使用。自定义项目目标仍可能执行，建议仅打开可信项目。
- TypeScript 显式指定 tsserver.js，关闭自动类型下载。跨包类型检查需要项目已有的依赖和类型定义。

## 验证

运行 `zig build test-lsp -Dlsp-suite=sdk`，即可在 `.zig-cache\lsp-fixtures\sdk` 下创建 Go、Rust、C#、TypeScript 和 TSX 样例。测试通过真实服务检查定义、引用、补全、符号、悬停、形参提示、格式化以及未保存文档报错和修复后的诊断更新。

手动验证时，可以在函数调用处按 `F12` 跳转到定义，按 `Shift + F12` 查看引用，按 `Ctrl + I` 查看签名，按 `Ctrl + Space` 补全。大型项目首次载入时，语言服务可能先完成初始化，再逐步提供索引结果。

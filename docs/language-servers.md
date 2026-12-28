# 本地语言服务与文件类型

- [C、C++、Python、Zig、Java 的设置与索引](lsp.md)
- [Go、Rust、C# 和 TypeScript 的工具链与缓存](new-language-tools.md)
- [Shell、PowerShell、CSV、Gradle 与 Maven 的内置服务](native-languages.md)
- [全局缩进、语言覆盖与格式化器选择](formatting.md)

在 Zide 中打开本地项目和文件，编辑器会按需启动对应的语言服务。按 `Ctrl + Space` 补全，`F12` 转到定义，`Shift + F12` 查找引用，`Ctrl + I` 查看说明。`Ctrl + T` 优先查询工作区符号，服务不支持或没有结果时可以搜索当前文档的符号。各语言的可用功能取决于服务和光标位置。

## 安装

在 Zide 源码根目录打开 PowerShell，使用 Zig 0.17.1。编译编辑器时会一并生成 `zig-out\bin\zide-lang.exe`。这个纯 Zig 程序按模式提供 JSON、JSONC、Markdown、汇编、Shell、PowerShell、CSV、Gradle、Maven、MLIR、MIR 与 LLVM IR 服务。如果只想更新内置服务，可以单独运行 `zig build lang`。复制编辑器时请把两个程序放在同一目录。

安装本页其余服务并检查入口文件和现有下载缓存。

```powershell
.\tools\install-lsp.ps1 -Server zig-analyzer,taplo,neocmakelsp,lemminx,html,css,yaml
.\tools\install-lsp.ps1 -Server zig-analyzer,taplo,neocmakelsp,lemminx,html,css,yaml -VerifyOnly
```

- 安装目录为 `tools\lsp`，下载缓存为 `.zig-cache\lsp-downloads`。独立发行包校验 SHA-256。脚本不会修改系统 PATH、JAVA_HOME 或全局 npm 包。
- HTML、CSS、YAML 共用一个版本固定的 Node.js 环境目录。请准备 Node.js 22.13 或以上版本和 npm。选择其中一个服务时会一起安装三项。脚本在临时目录执行 `npm ci`，使用[依赖锁文件](../tools/lsp-node/package-lock.json)中的完整性校验，禁用安装脚本。
- XML 使用 JDK 11 或更高版本运行 LemMinX，可以复用 Java 服务的 JDK。CMake 的命令帮助需要系统能找到 `cmake.exe`。打开 `CMakeLists.txt` 时使用语言服务的 `stdio` 模式，不启动项目配置或构建。
- 已有 Zig 服务可直接处理 ZON。远程连接与远程语言服务的配置见[远程开发指南](remote.md)。

## 已验证的编辑功能

下表列出本地真实服务测试覆盖的场景。每项都检查了文档符号、未保存内容的诊断和修复后的诊断更新。

| 文件 | 服务 | 可试用的操作 |
| --- | --- | --- |
| `*.toml` | [Taplo 0.10.0](https://github.com/tamasfe/taplo/releases/tag/0.10.0) | 在 `active = tr` 后补全 `true`，按相邻表中的同类字段补全键，检查缺少值的键 |
| `*.json`、`*.jsonc` | [Zide JSON](../src/languages/json.zig) | 按相邻对象的键名补全，通过 `$ref` 的 JSON Pointer 跳到同文件或工作区内另一文件的对应属性 |
| `*.zon`、`build.zig.zon` | [zig-analyzer 0.9.1](https://github.com/jinzhongjia/zig-analyzer) | 在包描述中补全 `version`，从有类型信息的 ZON 字段跳到 Zig 结构体声明 |
| `*.html`、`*.htm` | [VS Code HTML 语言服务](https://github.com/microsoft/vscode-html-languageservice) | 补全标签，查看标签说明，从样式表链接跳到项目内 CSS 文件。诊断测试覆盖内嵌 CSS |
| `*.css` | [VS Code CSS 语言服务](https://github.com/microsoft/vscode-css-languageservice) | 补全 `background-color`，查看属性说明，从 `var(--brand)` 跳到自定义属性声明 |
| `*.md`、`*.markdown`、`*.mdown`、`*.mkd` | [Zide Markdown](../src/languages/markdown.zig) | 补全标题锚点，从链接跳到同文件或工作区内另一文件的标题，提示无效的本地锚点 |
| `CMakeLists.txt`、`CMakeLists.txt.in`、`*.cmake`、`*.cmake.in` | [neocmakelsp 0.12.1](https://github.com/neocmakelsp/neocmakelsp/releases/tag/v0.12.1) | 从变量引用跳到 `set` 定义，补全变量名，查看命令说明 |
| `*.xml`、`*.xsd`、`*.xsl`、`*.xslt`、`*.svg` | [Eclipse LemMinX 0.40.1](https://github.com/eclipse-lemminx/lemminx) | 补全结束标签，检查标签配对 |
| `*.yaml`、`*.yml` | [YAML Language Server 2.0.0](https://github.com/redhat-developer/yaml-language-server) | 补全已有锚点，从别名跳到锚点并查看说明，检查 YAML 语法 |
| `*.asm`、`*.nasm`、`*.s`、`*.S` | [Zide Assembly](../src/languages/assembly.zig) | 查看常用指令与寄存器说明，补全指令和标签，跳转并查找标签引用，检查重复定义 |

`tsconfig.json`、`jsconfig.json` 和 `*.jsonc` 允许注释及尾随逗号。JSON 与 Markdown 的跨文件跳转优先读取已打开文档中的未保存内容，其他目标文件按需读取，限制在工作区内且不超过 2 MiB。

HTML 和 CSS 通过 [vscode-langservers-extracted 4.10.0](https://github.com/hrsh7th/vscode-langservers-extracted) 启动。TOML 和 YAML 默认不加载远程 schema 目录。服务没有返回候选项时，编辑器会提供 TOML 的常用值、表名与同类表键名，以及当前 YAML 文档里的锚点。XML 默认禁用外部实体解析和外部资源自动下载。

汇编服务解析当前文件，支持 NASM 的局部标签、MASM 的 `PROC`，以及 GAS 的 `1f` 和 `1b` 等方向标签。分析不会运行汇编器，也没有完整的指令合法性检查、宏展开和跨文件链接。`*.inc` 仍按 C++ 处理。

## LLVM 中间表示

三种文件均由独立的 `zide-lang` 进程处理，支持函数和符号搜索、引用、跳转、悬停、常用指令补全以及字符串和括号等结构诊断。可以直接打开尚未构建的中间文件，无需安装 LLVM 或 MLIR。

| 文件 | 例子 |
| --- | --- |
| `.ll` | 从 `ret float %tmp` 跳到 SSA 定义。从分支目标跳到基本块。相同的局部名按函数区分 |
| `.mir` | 识别 `name:`、`bb.1:`、虚拟寄存器和机器指令，从 `%bb.1` 跳转到机器基本块 |
| `.mlir` | 支持 `func.func`、`@符号`、`%值`、块参数和多返回值，补全常见方言操作 |

分析使用当前文件的文本结构。对嵌套区域中的同名值、复杂的方言扩展和非 SSA 机器寄存器，定位可能不唯一。诊断不覆盖 LLVM 类型验证、目标机器约束和完整方言规则。

## 自定义路径

`ZIDE_LSP_DIR` 可指定另一套采用相同目录结构的语言工具。要单独替换某个入口，请在启动编辑器前将下列环境变量设为文件的绝对路径。

| 变量 | 路径 |
| --- | --- |
| `ZIDE_LANG_EXE` | `zide-lang.exe`，支持 `--json`、`--markdown`、`--assembly`、`--shell`、`--powershell`、`--csv`、`--gradle`、`--maven`、`--mlir`、`--mir`、`--llvm_ir` |
| `ZIDE_ZIG_ANALYZER`、`ZIDE_TAPLO`、`ZIDE_NEOCMAKELSP` | 对应服务的 Windows 可执行文件 |
| `ZIDE_JAVA`、`ZIDE_LEMMINX` | `java.exe` 和 LemMinX 的 `uber.jar` |
| `ZIDE_NODE` | `node.exe` |
| `ZIDE_HTML_LSP`、`ZIDE_CSS_LSP`、`ZIDE_YAML_LSP` | 传给 Node 的各服务入口脚本 |

## 复现验证

```powershell
zig build test-lang
.\tools\install-lsp.ps1
zig build test-lsp --summary all
zig build test-lsp -Dlsp-suite=native
zig build test-lsp -Dlsp-suite=semantic
zig build test-lsp -Dlsp-suite=sdk
zig build test-lsp -Dlsp-suite=formatting
zig build test-lsp -Dlsp-suite=ir -Dllvm-root=E:\path\to\llvm-project
```

`native` 独立检查脚本、CSV、构建描述和中间表示。`sdk` 检查 Go、Rust、C#、TypeScript 与 TSX 的真实进程和诊断恢复。`formatting` 检查配置、标记、C/C++、Java 和构建文件的格式化结果。可选的 `ir` 只读取得 LLVM 源码树中的三个回归样例，将副本放在本项目的 `.zig-cache/lsp-fixtures/ir` 中验证。

`test-lang` 覆盖内置服务的解析、定位和增量编辑。`test-lsp` 会运行所有语言的真实服务，还需要原有 C/C++、Java、Python 和 Zig 环境，详见[编辑与语言服务指南](lsp.md)。[测试用例](../src/lsp_check.zig)在 `.zig-cache\lsp-fixtures` 下生成临时文件，可检查补全替换范围、跳转位置以及诊断的出现和消失。

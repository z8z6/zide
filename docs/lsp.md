# 编辑与语言服务

## 代码折叠

把鼠标移到行号与代码之间的空白列，折叠箭头就会出现。点击箭头，或打开「编辑 → 代码折叠」。右键菜单也有此分组。折叠后的第一行保留原行号，`… N` 表示隐藏了 N 行。即使箭头已隐藏，也可以点它展开。点击左侧的行号仍然切换书签。自动折行的续行不重复显示行号和箭头。

| 操作 | 默认按键 |
| --- | --- |
| 折叠包含光标的最内层代码块，或折叠选中的多行 | `Ctrl + Shift + [` |
| 展开当前折叠 | `Ctrl + Shift + ]` |
| 全部折叠，包括内层块 | `Ctrl + Alt + [` |
| 全部展开 | `Ctrl + Alt + ]` |

- 折叠在本机根据词法和缩进计算。支持多行括号、注释、连续导入、C/C++ 条件编译、C++ 原始字符串、Python 缩进块、Python 和 Java 的三引号文本、Zig 多行字符串。复杂宏及尚未配对的分隔符可能需要手动选择范围。
- 手动折叠适用于所有文本。选区终点在下一行行首时，不会把那一行也折进去。展开后恢复原有的语法折叠位置。
- 行末隐藏行数旁的彩色圆点表示块内有诊断或书签。悬停在箭头或行数上可查看数量。
- 展开外层会保留内层的折叠状态。方向键按可见行移动。查找、书签、跳转到行和定义跳转会展开目标的上级代码块。在折叠边界直接删除隐藏文字时，第一次操作只展开。明确选中的范围仍按完整源码处理。
- 折叠状态随当前文档保留。同一工作层的视图共享折叠，关闭文档后清除。折叠不写文件、不产生撤销记录，行号、诊断和语言服务始终基于完整源码。

## 安装并使用本地语言服务

在 Zide 根目录执行。可通过 `-Server clangd` 等参数只安装一个服务。

```powershell
.\tools\install-lsp.ps1
.\tools\install-lsp.ps1 -VerifyOnly
zig build run -- E:\path\to\project
```

[安装脚本](../tools/install-lsp.ps1) 固定发行包和 SHA-256。下载缓存放在 `.zig-cache/lsp-downloads`，安装到 `tools/lsp`。脚本不改系统 PATH。`-VerifyOnly` 核对已有压缩包的摘要和服务入口。普通构建和折叠不依赖安装脚本，也不会自动下载服务。

Zide 使用一套 [LSP](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/) 客户端，按本地工作层、项目根和服务启动子进程。通信通过标准输入输出传递 JSON-RPC，光标位置按 UTF-16 换算。服务按需启动，C 和 C++ 共用同一个 clangd。SSH 工作层仍使用[远程开发指南](remote.md)中的远端 ZLS。

| 语言 | 本项目安装的服务 | 「语言配置」可选项 |
| --- | --- | --- |
| C 与 C++ | clangd 23.1.0 | 分别设置普通头文件目录、系统头文件目录，可添加多个路径 |
| Java | Eclipse JDT LS 1.64.0 | 项目 JDK 根目录、外部 JAR 列表 |
| Python | Pyright 1.1.414 | Python 解释器、模块搜索路径、类型存根目录 |
| Zig 与 ZON | zig-analyzer 0.9.1 | `zig.exe` 和标准库所在的 `lib` 目录，可直接选 `std` |
| Go、Rust、C#、TypeScript 与 TSX | gopls、rust-analyzer、csharp-ls、typescript-language-server | [工具链、安装和缓存](new-language-tools.md) |
| Shell、PowerShell、CSV/TSV、Gradle、Maven | Zide 内置服务 | [静态分析范围和限制](native-languages.md) |
| MLIR、MIR、LLVM IR、汇编、JSON、Markdown 与其他配置文件 | 内置服务及按需安装的工具 | [语言与扩展名列表](language-servers.md) |

打开项目内的源码文件即可触发分析。打开「问题」查看诊断。若手动修改工具路径、编译数据库或环境，可从「编辑」选择「重启语言服务」。修改进程环境变量后重新启动 Zide。

| 操作 | 入口 |
| --- | --- |
| 代码补全 | `Ctrl + Space`，输入 `.`、`->` 或 `::` 也会触发。上下选择，Tab 或 Enter 接受，Esc 关闭 |
| 跳转到定义 | 按住 `Ctrl` 左键单击代码符号，或在光标处按 `F12` |
| 返回上一代码位置 / 前进到下一代码位置 | `Alt + ←` / `Alt + →`，也可以在编辑区使用鼠标后退键 / 前进键 |
| 类型、声明与文档 | 鼠标停在符号上约 350 毫秒，或在光标处按 `Ctrl + I` |
| 查找引用 | `Shift + F12` |
| 重命名变量或函数 | `F2` 或右键选择「重命名符号…」。输入新名称，按 `Enter` 查看预览 |
| 工作区符号 | `Ctrl + T`，或连按两次 Shift。输入查询词后异步加入当前服务返回的结果 |
| 文件搜索 | `Ctrl + P`。可以直接输入目录片段，文件检索独立于服务启动 |
| 依赖图 | 单击定位到导入行，双击尝试跳到定义。能否打开外部库取决于服务返回的源码位置 |

每个视图独立保留最近 128 次代码跳转。用 `Ctrl + 左键` 跳转时，返回位置是点击的字符。用 `F12` 跳转时，返回位置是发起跳转时的光标。定义、引用、声明与实现、符号搜索、大纲、书签、问题位置、可视化节点和 `Ctrl + G` 跳转都会记录起点与终点。普通光标移动、切换标签页、仅打开文件和未命中的查询不会新增记录。后退后发起新的跳转会替换原来的前进记录。历史只保留在本次会话中。

「重构预览」是可停靠和浮动的独立面板，按文件和位置列出修改前后的代码。点击任意一行会跳转至源码。关闭面板后可从「窗口」重新打开，点击「取消」才会丢弃当前计划。确认「应用全部修改」时，已打开的文件沿用编辑器的保存策略，在各自标签页可单独撤销。未打开的文件直接保存。

此功能仅用于本地工作区，需要语言服务同时支持引用查询和重命名。Zide 会核对这两份结果，发现引用缺失、编辑范围重叠、文件变化或修改涉及工作区外文件时停止。覆盖范围取决于项目配置和索引，动态反射、未激活的条件编译分支以及其他项目的调用可能无法识别。可用 `zig build test-lsp -Dlsp-suite=rename` 验证 clangd 和 zig-analyzer 的跨文件重命名。

「Zig 求值阶段与类型标注」用底纹标出编译期代码块中的非空行。在「代码配色 → Zig → 编译期代码块背景」可以调整颜色和不透明度，深浅主题分别保存。默认使用 26% 不透明度的蓝紫色。调至 0% 可只保留行内标注。「编译期关键字」单独控制 `comptime` 的文字样式。

名称后的标注复用大纲图标。变量图标表示值，圆圈里的 `T` 表示类型。紫色圆点表示表达式在编译期求值，但尚不能确定结果是类型还是普通值。按住 Alt 可在原处预览 `@TypeOf`、`@sizeOf`、`@typeInfo` 等单行表达式的求值结果，松开恢复源码。`inline for` 的阶段标注仅表示循环展开。

Zide 还可以从本地源码展开 `@tagName`、`@field`、`@hasField` 和 `std.meta.fieldNames`。例如在 [翻译表](../ui/src/i18n.zig) 的语言循环中，按住 Alt 会将 `@tagName(lang)` 临时显示为 `"zh" | "en"`。名称后的 `×2` 表示有两个不同结果。点击标注或按住 Alt 点击高亮结果，可以查看循环变量与结果的对应关系。`≈` 表示依据同一文件内的具体调用举例，详情会标出调用行号。预览最多列出 16 组，无法推断时保留源码，不执行用户代码。

悬停提示保留当前光标和选区。移出符号、滚动、输入或按 `Esc` 可收起提示。按住 `Ctrl` 时，符号下方会显示提示线，拖动选区不会触发跳转。折行、制表符和内联提示都计入定位，指向标签本身不会发起查询。

编辑器会先在当前文件中查找可识别的声明及相邻注释。本地工作区还会单独请求 `textDocument/hover`，可显示跨文件的类型、签名和文档。结果取决于语言服务的支持。自动查询与补全、定义跳转和手动查看文档分别处理。

悬停和 `Ctrl + I` 使用相同的无边框提示。函数和变量声明按当前文件的语法、编辑器字体与配色显示，注释放在下方。背景边缘渐隐到编辑区，文字下方保持不透明。

「问题」面板只检查当前文件，刷新时也会使用尚未保存的修改。切换标签页后，问题列表跟随当前文件。单击报错正文或行列号跳转到对应位置，单击复制图标或代码中的诊断下划线可复制完整的多行信息。按住 Ctrl 点击下划线上的符号仍可跳转到定义。

「搜索不区分大小写」默认开启，控制查找、搜索及 Zide 对补全候选的筛选。继续输入时仍按同一规则匹配语言服务的过滤文本、候选标签和插入内容。语言服务可能在返回结果前自行筛选。选项不改变文件路径识别和编程语言自身的符号解析规则。

Pyright 需要可用的 Node.js。本版本 JDT LS 使用 JDK 25 或更高版本启动，Zide 会尝试查找已安装的兼容 JDK。用于分析项目的 JDK 可以单独选择。Zig 的标准库建议与所选编译器配套。

默认从本项目的 `tools/lsp` 查找服务。单独分发时在程序旁保留 `tools/lsp`，或设置 `ZIDE_LSP_DIR`。进程级覆盖项有 `ZIDE_CLANGD`、`ZIDE_ZIG_ANALYZER`、`ZIDE_NODE`、`ZIDE_JAVA`（可执行文件）、`ZIDE_PYRIGHT`（`langserver.index.js`）和 `ZIDE_JDTLS`（安装目录）。

## 行号旁的导航图标

在本地源文件中直接单击行号右侧的图标即可跳转，无需按住 Ctrl。交互参考 [CLion 源码导航](https://www.jetbrains.com/help/clion/navigating-through-the-source-code.html)。从左到右依次是断点、书签与行号、导航图标、折叠列和 Git 改动标记。折行时仅在第一行显示图标。紧贴代码左侧的绿色和蓝色竖条分别表示新增和修改，红色短横线表示删除。

| 图标 | 单击后的目标 |
| --- | --- |
| 绿色右箭头 | C/C++ 函数的实现，或前置声明对应的类型定义 |
| 蓝色左箭头 | C/C++ 函数的声明 |
| 尾部带圆点的箭头 | 虚函数的重写方法，或重写方法对应的基类方法 |
| 圆形 C、I | 类、结构体或接口的直接子类与实现。没有子类时可返回已解析的父类型 |
| 圆角 T | C++ 主模板、特化或相应实现，右下角带点表示特化 |

仅有一个目标时直接打开并居中。多个目标会列出符号、文件和行列号，支持用名称或路径筛选、方向键选择、Enter 打开、Esc 取消。点击后切换文件、编辑或移动光标，会放弃过期的查询。

类型导航和[类继承图](visualization.md#类继承图)共享索引。C/C++ 函数按名字、所属类、参数类型和成员限定符匹配，优先读取已打开的缓冲区。在大型工作区中优先检查已打开文件与同名头文件、实现文件，未找到时询问语言服务。图标标识可以发起的查询，复杂宏、别名或未完成索引的代码可能查不到目标。

## 浏览 Zig 标准库和项目模块

在 Zide 工程的 `src/editor/file_index.zig` 中，按住 `Ctrl` 点击 `std.hash_map` 的 `hash_map`，可以打开 `lib/std/hash_map.zig`。继续点 `HashMap` 即可查看定义。也可以把光标移到符号上按 `F12`。用 `Alt + ←` 逐步返回调用处，`Alt + →` 再次前进。

从本地工程跳到工程外的标准库或 SDK 时，文件沿用发起跳转的工作区目录和语言配置，不需要添加新目录。进入头文件后可以继续查找类型、宏和包含的文件。Zide 不会因此在 SDK 中新建 `.zide`。

如果 zig-analyzer 没有返回定义，Zide 会尝试解析 `build.zig` 中字面量形式的 `addModule`、`build.zig.zon` 中位于工程内的本地路径依赖和简单的 `pub const` 转发。这个步骤不执行构建脚本，也不下载依赖。动态计算的模块名和有歧义的映射可能无法定位。

对于 `error.Name`，语言服务没有返回定义时，Zide 会先查当前文件的显式错误集，再沿字面量 `@import` 逐层查找。例如点击 `src/main.zig` 的 `error.WindowFailed`，会跳到 `ui/src/win/diagnostics.zig` 中的 `error{WindowFailed}`。同一层的多个模块都声明了该名称时，Zide 不会任选一个。如果只有推断出的错误集，也可能没有可跳转的声明。每次查找最多跟踪 128 个 Zig 源文件，额外读取的源码和构建脚本合计不超过 8 MiB。

## 从 Zig 跳转到 C

在本地工作区中，对 `@cImport` 引入的函数、`extern fn` 或相应的简单别名使用 `Ctrl + 左键` 或 `F12`。点击 `@cInclude("gain.h")` 中的路径可打开头文件。对同名候选会优先考虑与引用的头文件对应的实现，找不到实现时可以定位到声明。工作区中的未保存缓冲区优先于磁盘文件。

Zide 会识别常见的 `addTranslateC` 与 `addImport` 字面量映射，以及直接导入的 Zig 文件中的 `extern` 声明。多个模块使用相同的导入名时，会优先匹配与当前文件目录一致的头文件。查找在后台进行，不执行构建脚本。

同一个 C `typedef` 可以声明多个别名。比如在 `ui/src/win/window.zig` 中点击 `win.WNDCLASSEXW`，会定位到 `winuser.h` 的 `WNDCLASSEXW`，与同一行的指针别名 `PWNDCLASSEXW` 分开定位。

在「语言配置」中可以指定 C/C++ 头文件目录、系统目录和 Zig 工具链。对于包装头文件，Zide 也会沿字面量 `#include` 查找声明，支持 Zig 附带的 Windows 头文件和 `VULKAN_SDK/Include`。当 Zig 项目未提供编译数据库或 `compile_flags.txt`，且未指定相应语言的编译器或系统目录时，clangd 的推断命令也会使用这些 SDK 目录。一次查找最多追踪 5 层、192 个头文件，累计读取达到 24 MiB 时停止继续读取。只有二进制库时无法跳到函数体。动态构建映射和复杂宏可能无法解析，同名候选无法区分时交回 Zig 语言服务。

从定义、搜索或可视化面板定位时，编辑区展开包含目标的折叠范围，按折行后的屏幕行尽量居中。继续用方向键移动光标时保留正常滚动行为。

## 语义高亮

打开文件或编辑时，本地分词器立即提供基础颜色。C/C++ 的 `#include <sys/types.h>`、`#include "app.hpp"` 和 `#include_next` 中的路径视为一个字面量，扩展名沿用路径颜色。语言服务尚未启动、没有返回结果或不支持[语义高亮协议](https://github.com/microsoft/language-server-protocol/blob/gh-pages/_specifications/lsp/3.17/language/semanticTokens.md)时，基础颜色仍然可用。

服务返回的符号分类会自动用于对应文本。例如在 `input.sampleRate` 中，服务可以分别标出形参和字段。「设置 → 文本编辑器 → 代码配色」可调整变量、形参、只读变量、枚举成员、宏定义和命名空间名称等样式，也可以按语言覆盖。关闭内联提示不影响高亮。

本地语言服务的更新策略如下。

- 首次请求完整结果。支持增量的服务返回结果标识后，后续优先使用 `full/delta`。如果服务直接返回完整结果，编辑器会用它更新缓存。若服务拒绝旧标识或增量无效，编辑器会重新请求一次完整结果。
- 连续输入时，编辑器在最后一次修改约 100 毫秒后请求更新。修改涉及的行先使用基础颜色，保留未改行的语义颜色。切换文件、撤销或再次修改后，旧版本的回复不会覆盖当前页面。
- 完整结果可在滚动、缩放和折叠时复用。服务支持范围查询时，超过 512 KiB 的文件优先查询可见行及前后各 64 行。若服务无法增量更新，阈值为 96 KiB。仅支持范围查询的服务始终使用该方式。

远程 Zig 文件的同步时机见[远程开发](remote.md#操作)。

## 内联提示

按 `Ctrl + ,` 打开「设置 → 文本编辑器」。以下两个选项默认开启，可以分别关闭。已有偏好设置继续生效。

- **内联显示推断类型**在语言服务指定的位置显示类型。例如 Zig 的 `const count = toFrames(1, 48000);` 可以显示为 `const count: u32 = toFrames(1, 48000);`。已在 Zig、C++、Java、Go、Rust、C#、TypeScript（含 TSX）中验证。具体位置和语法由各语言服务决定，部分服务也会返回推断的函数返回类型。
- **内联显示形参名**在实参前显示名称。例如 LLVM 中的 `setValueSubclassDataBit(14, false)` 可以显示为 `setValueSubclassDataBit(Bit: 14, On: false)`。支持上述语言及 C。Python 在 Pyright 未提供内联提示时使用 `textDocument/signatureHelp` 查询形参，每次最多处理 32 个调用，每个调用最多 24 个位置实参。跳过命名实参、无法确定位置的展开参数和同名的重复提示。

两个选项共用本地语言服务的 `textDocument/inlayHint` 查询。Zide 优先查询可见代码，接近边界时预取相邻区间，跳过大段折叠的内容。每个文件按源码行分段缓存，每段 128 行，Python 为 32 行。滚回已缓存的区间时直接显示提示，不再等待语言服务。

输入、换行和撤销时，已有提示跟随对应的代码移动。删除声明或手动标注类型后，对应的推断提示会收起。连续输入暂停后，编辑器向语言服务查询最新结果。如果刚编辑完就收到缺少类型的结果，编辑器会再确认一次，避免代码尚未写完时提示反复消失。

每份文档最多缓存 32 段、4,096 条提示。查询失败时保留已有提示，确认无提示时只清除对应区间。编辑后会忽略旧版本的结果。关闭某类提示不会清除另一类提示。

提示只参与显示、折行和鼠标定位，不会加入源码、剪贴板或撤销记录。开启折行且窗口过窄时，会隐藏占用超过行宽三分之一的提示。

## 格式化、配色和路径

`Alt + Shift + F` 格式化当前文档。默认按两个空格缩进。进入「设置 → 文本编辑器 → 格式化与缩进」修改全局偏好，在语言页单独覆盖。参见[选择内置、语言服务或外部格式化器](formatting.md)。

从「设置 → 文本编辑器」或「视图」打开「代码配色」和「语言配置」。二者都是可停靠面板，也可以在命令面板搜索。设置按当前数据目录保存，在各工作层共享。

- **代码配色**使用参考 [Rider 配色方案](https://www.jetbrains.com/help/rider/Configuring_Colors_and_Fonts.html?keymap=primary_resharper) 的明暗两套默认值。选中「通用」或具体语言，再选择语法类别。可分别启用「加粗」和「斜体」，或同时启用两项。拖动色板和色相条即可改色，也可以输入 `#RGB`、`#RRGGBB` 后回车确认。Esc 取消输入。深浅主题分别保存在 `config/preferences.json` 的 `code_colors`，已有的纯颜色配置仍可读取。
- **颜色、粗体和斜体分别继承**。例如仅给 C++ 的 `template` 加粗，它仍会跟随 C++ 关键字、通用关键字和当前主题的颜色。重置单项可移除该项的全部覆盖。界面会实时预览，源码与悬停签名使用相同的字形，切换样式不改变列宽。
- **工具链**。选择语言后切换到工具链页，按需要设置编译器、解释器、SDK、构建工具和语言服务程序。Zig 和 ZON 共用 Zig 工具。Java 的项目 JDK 和启动 JDT LS 的 Java 可以分别配置。C 与 C++ 的编译器分别用于推断缺失的编译命令，已有编译数据库中的命令优先。JavaScript 和 TypeScript 共用 TypeScript 语言服务，Vue 文件按 HTML 处理，暂不提供完整的 Vue 单文件组件分析。
- **语言配置**。通过自绘路径选择器添加、替换或移除路径。路径保存在 `config/languages.json`，修改后只重新加载对应服务。以 C++ 为例，添加的系统路径应是能直接找到 `#include <lighting.hpp>` 中 `lighting.hpp` 的文件夹。使用标准库和多个 SDK 时可分别添加各自的根目录。

## 无完整构建时的分析范围

「问题」只列当前文件。语言服务可按文件所在的子项目分别启动，沿父目录识别 CMake、Zig、Java、Python、Go、Rust 和 JS/TS 等项目配置。直接打开源码文件也会向上寻找配置。子项目的分析缓存留在工作区内。

- **C/C++**。可用 `ZIDE_COMPILE_COMMANDS_DIR` 指定编译数据库。默认依次查找项目根、配置的 Debug 和 Release 目录（当前配置优先）、`build`、`.zide` 和相邻的 `../build`，最后一种只提取本项目的编译单元。Zide 在缓存内维护分析副本，不执行数据库里的命令。
  - 缺少数据库时，优先从已有 CMake File API 回复按目标提取编译器、宏、头文件目录和编译选项。在外部重新配置后，可在「问题」面板刷新 C/C++ 分析环境。
  - 未配置时读取根目录的 `compile_flags.txt`（每行一个参数）。没有此文件时，尝试识别根 `CMakeLists.txt` 中直接列出的源文件、头文件目录、宏和 C++ 标准。条件分支、生成器表达式和跨目标依赖需要实际配置。
- **Java**。支持现有 Eclipse 工程和普通源码目录，识别 `src/main/java`、`src/test/java` 或 `src`。关闭自动构建和 Maven、Gradle 自动导入。缺少的依赖可在面板中指定本地 JAR。
- **Python**。通过解释器和搜索路径解析导入，可选择虚拟环境中的 `python.exe`，不会自动安装项目依赖。
- **Zig**。关闭构建脚本、子项目自动执行和编译器诊断。语法检查、普通相对导入和标准库导航不依赖 `build.zig` 成功。仅由构建脚本注册的命名模块或生成文件可能无法解析。

Zide 不会为语言分析完整构建项目。实际的宏定义、目标平台参数和生成头文件会影响结果。LLVM 的 TableGen 产物等需要单独准备或使用已有的构建目录。

## 缓存与 LLVM 验收

大型本地项目先显示部分条目，后台载入快照并扫描目录校正增删。单根项目的文件快照在 `.zide/cache/index/files.bin`。C/C++、Python 和 Zig 服务使用项目的 `.zide/cache/lsp`。Eclipse 工作区必须与源码目录分开，Java 使用数据目录下按项目和工作层区分的 `cache/lsp`。如果数据目录位于 Java 项目内部，请在「数据与缓存」选择项目外的目录。

```powershell
zig build test
zig build test-lsp
zig build test-lsp -Dlsp-suite=semantic
zig build smoke-lsp
zig build smoke-preferences
```

`test-lsp` 使用真实服务验证跨文件定位、补全、引用、语义高亮、形参名与推断类型的位置、诊断恢复和自定义路径。用 `-Dlsp-suite=semantic` 可单独检查 clangd 和 zig-analyzer 的完整结果、编辑后的增量、范围查询（若支持）及重新打开文件。`smoke-lsp` 还会在 Zig 和 C++ 长文件中向下滚动再返回，检查每个位置的内联类型、实际绘制文字和重复请求。窗口测试截图位于 `.zig-cache/proofs`。

在 LLVM 单仓库上可分别运行文件索引测试、语义索引测试和原生窗口测试。以下命令使用项目本身的 `.zide`。省略 `-Dproject-cache=true` 时，验收使用 Zide 下的 `.zig-cache/llvm-bench` 隔离缓存。

```powershell
$root = "E:/project/llvm-project"
zig build test-lsp "-Dllvm-root=$root" -Doptimize=fast -Dproject-cache=true -Dfiles-only=true
zig build test-lsp "-Dllvm-root=$root" -Doptimize=fast -Dproject-cache=true -Dwait-index=true
zig build smoke-llvm "-Dllvm-root=$root" -Doptimize=fast -Dproject-cache=true
zig build smoke-llvm-visualization "-Dllvm-root=$root" -Doptimize=fast -Dproject-cache=true
zig build run-llvm "-Dllvm-root=$root" -Doptimize=fast -Dproject-cache=true
```

在本次指定的 LLVM 源码树中，`.zide/compile_commands.json` 是从相邻构建目录筛出的分析快照。补齐的生成头文件在 `.zide/cache/lsp/clangd/generated`。原始构建目录的配置或源码版本变化后，应重新生成快照或通过 `ZIDE_COMPILE_COMMANDS_DIR` 指向更新后的完整数据库。窗口验收查找 `llvm/lib/IR/Function.cpp`，检查折叠与定位，跳转到 `SmallVector.h`，并查找未打开的 `LoopVectorizePass`。冷索引、快照恢复、首次跳转与已预热查询分别计时。

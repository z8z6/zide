# Shell、PowerShell、CSV、Gradle 和 Maven 的内置语言服务

打开本地项目中的相关文件时，Zide 会按需启动随编辑器分发的 `zide-lang.exe`。这五项服务共用一个纯 Zig 可执行程序，通过标准输入输出使用 LSP。它们不需要下载语言服务器，不启动脚本、Gradle 或 Maven，也不解析远程仓库。

## 从编辑器试用

使用 `Ctrl + Space` 请求补全，`Ctrl + I` 查看说明，`F12` 跳转到定义，`Shift + F12` 查看引用。补全和跳转以当前缓冲区为准，可以先修改代码再验证，无需保存或构建。

| 模式 | 文件 | 可以尝试的操作 |
| --- | --- | --- |
| [Shell](../src/languages/script.zig) | `*.sh`、`*.bash`、`*.zsh`、`*.ksh`、`.bashrc`、`.bash_profile`、`.bash_login`、`.profile`、`.zshrc`、`.zprofile` | 从函数调用跳转到 `greet() { … }`，在 `$` 后补全已声明的变量，查看内置命令说明 |
| [PowerShell](../src/languages/script.zig) | `*.ps1`、`*.psm1`、`*.psd1` | 从 `get-greeting` 跳到 `function Get-Greeting`，输入 `get-greeting -Na` 补全该函数的 `-Name` 参数，从 `$name` 跳到 `param([string]$Name)` |
| [CSV 和 TSV](../src/languages/csv.zig) | `*.csv`、`*.tsv` | 在数据单元格上按 `F12` 找到表头，查找同列数据或补全本列已有值，检查重复表头、列数不一致和未闭合的引号 |
| [Gradle](../src/languages/gradle.zig) | `*.gradle`、`*.gradle.kts` | 从 `tasks.named("hello")` 跳到 `tasks.register("hello")`，在 `tasks.` 后补全方法，查看依赖坐标或跳到 `project(":lib")` 的构建脚本 |
| [Maven](../src/languages/maven.zig) | `pom.xml`、`*.pom` | 从 `${lib.version}` 跳到 `<properties>` 中的版本声明，从依赖的 `artifactId` 查找托管版本，补全子元素、结束标签和 `scope` 取值 |

## 文件和索引范围

- 修改时只重建当前文档的索引。查找引用使用已打开的文档，每次最多返回 1,000 个位置。跳转优先使用已打开的版本。需要读取磁盘时，只按需加载当前项目内、属于同一语言服务的 UTF-8 文件，单个目标文件最大 2 MiB。服务不会在启动时遍历项目目录。
- Shell 支持 `source ./lib.sh`、`. ./lib.sh`，PowerShell 支持点源引用和 `Import-Module` 的显式文件路径，包括 `$PSScriptRoot`。查找外部声明时最多检查前 8 个直接导入。已打开的导入文件可以提供补全。动态路径、脚本运行结果和完整的方言语法不在分析范围内。
- CSV 把首条非空记录作为表头，按引号外的逗号、分号或制表符推断分隔符。TSV 固定使用制表符。支持 UTF-8 BOM、双引号转义和带换行的引号字段。同名表头按列号区分。最多索引 4,096 个表头，补全从前 256 条数据记录取样，引用位置按需计算。
- Gradle 识别常见 Groovy 和 Kotlin 构建脚本语法，将 `:lib:core` 映射到项目根目录下的 `lib/core/build.gradle` 或 `lib/core/build.gradle.kts`。支持两种脚本混用。自定义项目目录映射、动态注册的任务和依赖解析需要构建环境，内置服务不会执行这些操作。
- Maven 识别模块目录、`relativePath`、本地父 POM、属性和 `dependencyManagement` 中的依赖坐标。省略父路径时使用 `../pom.xml`，显式的 `<relativePath/>` 会关闭本地父查找。检查 XML 标签配对，不加载外部实体、完整 Maven 模型或仓库元数据。其余 XML 文件继续使用 [LemMinX](language-servers.md)。

## 格式化

Gradle 和 Maven 提供 `textDocument/formatting`。支持空格或制表符缩进、1 至 16 的制表宽度及文件末尾换行选项。新换行沿用文档的 LF 或 CRLF。已有语法诊断或无法安全处理时返回空编辑列表。

- Gradle 仅调整已有行的缩进，可按选项清理行尾空白。多行字符串和块注释内部保持原样。对于无法判断含义的 Groovy 斜杠字符串，跳过整个文档的格式化。
- Maven 在已知的结构元素之间换行并缩进。保留混合文本、CDATA、`xml:space`、属性值和插件 `configuration` 内部的内容。
- Shell、PowerShell 和表格文件的内置服务不提供自动排版，可在编辑器中按语言配置外部格式化器。

## 构建和验证

在仓库根目录运行 `zig build lang` 可单独更新 `zig-out\bin\zide-lang.exe`，运行 `zig build test-lang` 可验证解析、跳转、补全、诊断、跨文件引用和格式化。独立 LSP 客户端可使用 `--shell`、`--powershell`、`--csv`、`--gradle` 或 `--maven` 选择相应服务。

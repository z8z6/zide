# 格式化与缩进

按 `Ctrl + ,`，打开「文本编辑器 → 格式化与缩进 → 全局配置」。也可以在「视图」菜单选择「格式化与缩进」，或连按两次 Shift 搜索命令。

新配置默认每级缩进 **2 个空格**。所有工作层、项目、视图和窗口共享同一份设置。当前文档和其他已打开文档立即采用新规则，已有内容保持原样。

- 缩进宽度可选 1 到 8 列。空格模式下，空选区按 Tab 补到下一个缩进位置，选区按 Tab 整体增加一级。制表符模式插入一个真实 Tab，显示宽度由相同选项决定。
- Shift + Tab 减少一级缩进。回车继承当前行已有的缩进，在 `{`、`[`、`(` 后增加一级。缩进参考线、换行、鼠标定位与光标列数共用相同宽度。
- 左侧选语言，切换至「格式化」。每个选项独立继承全局值。例如只为 C++ 换格式化程序，后续修改全局缩进时 C++ 会一同更新。将更改的单项改回全局值会去掉该覆盖。「恢复全局设置」移除该语言的全部覆盖。「全局 → 恢复默认」只重置全局值。
- 按 `Alt + Shift + F` 或用「编辑 → 格式化文档」处理当前缓冲区。该命令也在编辑器右键菜单中，可以在快捷键设置中重新绑定。一次 `Ctrl + Z` 撤销这次格式化。保存仍使用原来的手动或自动保存策略。

## 选择格式化器

| 选择 | 行为 |
| --- | --- |
| 自动 | 按下表分配内置或语言服务格式化 |
| 内置 | 使用编辑器自身能力，无需启动外部进程 |
| LSP | 请求当前本地语言服务的 `textDocument/formatting`。服务需要支持这个方法 |
| 外部 | 使用选定的本机程序处理标准输入输出 |
| 关闭 | 停用该范围的格式化命令，输入缩进仍有效 |

| 自动分配 | 语言和范围 |
| --- | --- |
| 内置语法格式化 | Zig、ZON 使用 Zig AST 并按所选宽度缩进。JSON、JSONC、ZSS 调整标记间空白，保留注释与字符串 |
| 语言服务 | C、C++、Java、TOML、HTML、CSS、YAML、XML、CMake、Go、Rust、C#、TypeScript/TSX、Gradle、Maven |
| 基础空白处理 | Python、Markdown、汇编、Shell、PowerShell、CSV/TSV、LLVM IR、MIR、MLIR 和纯文本。按需启用行尾清理或文件末尾换行。可选外部程序做完整语法格式化 |

默认保留行尾空白，为非空文件补齐末尾换行。内置清理保留 Markdown 的两个硬换行空格和 CSV 单元格内的空白。外部工具与语言服务也可能自行调整空白。例如 gofmt 和 clang-format 的项目样式可能优先于通用偏好。内置 Zig 使用所选缩进宽度，如需遵循标准 `zig fmt` 固定的缩进，可选本机 `zig.exe` 并填写 `fmt --stdin`。

「语言服务格式化选项」接受单行 JSON 对象，值限字符串、布尔值和整数，例如 `{"printWidth":100}`。服务决定是否采用自定义字段。`tabSize`、`insertSpaces`、`trimTrailingWhitespace`、`insertFinalNewline` 由面板生成，请使用对应的控件修改。对于无本地语言服务的远程文档或草稿，可选择内置格式化或显式配置读取标准输入的外部工具。

## 外部程序

选择可信的本机 `.exe` 文件，再填写参数。程序读取 UTF-8 标准输入，输出完整的 UTF-8 文件到标准输出，诊断写入标准错误。请勿启用覆盖原文件的选项。参数先按 Windows 引号规则分组，随后在各参数内替换占位符。编辑器直接启动程序，不通过命令解释器拼接命令。

| 占位符 | 含义 |
| --- | --- |
| `{file}` | 文档路径或草稿名 |
| `{filename}` | 文件名 |
| `{root}` | 文件所属的工作区根目录，远程层使用本机数据目录作为工作目录 |
| `{config}` | 面板所选配置文件的绝对路径，只有在参数中引用才会传给工具 |
| `{indent}` | 缩进宽度 |
| `{language}` | 编辑器语言标识，例如 `cpp`、`typescript`、`llvm_ir` |

假设已经安装相应程序，可为 C++ 选择 `clang-format.exe`，参数填 `--style=file:{config} --assume-filename={file}`，并选择自己的 `.clang-format`。为 Python 选择 `ruff.exe` 时可以使用 `format --stdin-filename {file} -`。远程文档的文本会传给选定的本机程序，远程路径不能当成本地磁盘文件读取。

## 持久化与保护

配置保存在当前数据目录的 `config/formatters.json`，默认位置是程序旁的 `data/config/formatters.json`。第一次明确修改设置时写入。更改数据目录时，优先加载目标已有配置，否则迁移当前配置。项目中的同名文件不能指定外部可执行程序。手动编辑文件后重启 Zide 生效。

```json
{
  "global": {
    "indent": 2,
    "spaces": true,
    "provider": "auto",
    "trim_trailing": false,
    "final_newline": true
  },
  "languages": {
    "python": { "indent": 4 },
    "go": { "spaces": false },
    "cpp": {
      "provider": "external",
      "executable": "E:\\Tools\\clang-format.exe",
      "arguments": "--style=file:{config} --assume-filename={file}",
      "config_file": "E:\\Style\\.clang-format"
    }
  }
}
```

每层最多同时处理一个格式化请求。返回前检查文档身份、路径与编辑版本。失败、过期、覆盖非空文本的空结果、无效 UTF-8、重叠编辑和超过 4 MiB 的结果均不会替换正文。保存时沿用文档原有的 BOM 和换行类型。运行 `zig build smoke-format` 可在独立的测试配置下验证真实窗口、三种格式化路径、撤销和持久化。

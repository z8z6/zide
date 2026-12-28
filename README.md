<p align="center">
  <img src="assets/icons/zide.png" width="76" alt="Zide">
</p>

<h1 align="center">Zide</h1>

<p align="center">用 Zig 编写的 Windows 原生 IDE，基于 Win32 和 Vulkan。</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="docs/README.md">使用手册</a> ·
  <a href="ui/README.md">Zide UI</a> ·
  <a href="LICENSE">MIT 许可证</a>
</p>

![Zide 打开自身的 main.zig，左侧是模块依赖图，右侧是源码与大纲，下方是文件浏览器](docs/screenshots/workbench.png)

Zide 把源码和代码结构放在同一个工作台上。阅读陌生项目时，可以从依赖图跳到对应的 `@import`，从类继承图找到实现，或在调试暂停时对照源码、变量值和当前指令。

## 主要功能

| 功能 | 使用方式 |
| --- | --- |
| **工作区与布局** | 一个工作区可以包含多个目录。不同项目可放在独立工作层，同一层的多个视图共享已打开的文档。面板支持停靠、分组和拖出为独立窗口。 |
| **编辑与导航** | 在 Zig、C/C++、Java、Python、Go、Rust、TypeScript 等语言中使用补全、语义高亮、悬停文档和跳转历史。具体能力取决于[语言服务](docs/lsp.md)。 |
| **代码可视化** | 根据当前文件和光标位置展示模块依赖、类继承、字段内存布局或 LLVM IR、MIR、MLIR 基本块。也可预览 Markdown、图片和 PE、ELF 文件。 |
| **构建与调试** | 从 CMake、Zig Build、Gradle 或自定义命令管理目标。构建、运行和调试共用目标选择，支持从行号旁启动程序或测试，使用 LLDB 调试。 |
| **Git 与远程开发** | 浏览分支图和提交差异，用节点编排 Git 操作，确认执行计划后运行。支持三栏冲突合并、多个终端和 SSH 远程工作区。 |

## 界面预览

| 工作层总览 | Git 三栏合并 |
| :---: | :---: |
| [![侧视角排列的三个项目工作层](docs/screenshots/layers.png)](docs/screenshots/layers.png) | [![对照当前版本和传入版本，在中间编辑合并结果](docs/screenshots/git-merge.png)](docs/screenshots/git-merge.png) |
| **LLDB 调试与反汇编** | **Markdown 实时预览** |
| [![调试暂停时的行内变量值、调用栈和反汇编](docs/screenshots/debugger.png)](docs/screenshots/debugger.png) | [![并排显示 Markdown 源码、渲染结果和标题大纲](docs/screenshots/markdown.png)](docs/screenshots/markdown.png) |

## 快速开始

在 **Windows x64** 上准备 **Zig 0.17.1**、**Vulkan SDK** 和支持 Vulkan 的显卡驱动。将 `zig` 加入 `PATH`，确认 `VULKAN_SDK` 指向 SDK 根目录。以下命令使用 PowerShell。

```powershell
git clone https://github.com/z8z6/zide.git
Set-Location zide
zig build run -Doptimize=fast
```

直接启动、打开文件夹或加载工作区时，编辑区显示开始页。可以从这个仓库的入口文件开始体验 Zide。

1. 按 `Ctrl + P`，输入 `src/main.zig`，按回车打开文件。
2. 按 `Ctrl + 3` 并排查看依赖图和源码。单击依赖节点，编辑器会定位到对应的导入语句。
3. 连按两次 `Shift` 搜索文件、符号和命令。按 `F9` 查看已打开的工作层。

只构建程序可运行 `zig build -Doptimize=fast`，生成的可执行文件位于 `zig-out\bin\zide.exe`。外部语言服务器和 LLDB 可按需安装，基本编辑功能无需安装这些工具。

## 文档与开发

- [使用手册](docs/README.md) · [快捷键](docs/README.md#常用操作) · [工作区](docs/README.md#多文件夹工作区) · [数据目录](docs/README.md#缓存与数据目录)
- [语言服务与导航](docs/lsp.md) · [语言服务器配置](docs/language-servers.md) · [代码格式化](docs/formatting.md) · [可视化](docs/visualization.md)
- [构建、测试和运行](docs/build.md) · [LLDB 调试](docs/debugging.md) · [Git 面板](ui/src/components/git/README.md) · [远程开发](docs/remote.md)
- [源码导览](docs/README.md#修改代码时从哪里入手) · [Zide UI 组件库](ui/README.md) · [ZSS 样式](ui/STYLING.md) · [测试指南](docs/README.md#验证)

编辑器位于 [`src/`](src)，独立的 UI 库位于 [`ui/`](ui)。两个 Zig 项目通过本地路径关联。运行 `zig build test test-lang` 可检查编辑器、UI 组件和内置语言服务。

## 许可证

Zide 采用 [MIT 许可证](LICENSE)。第三方图标的来源和授权信息见[语言图标说明](ui/src/components/languages/README.md)。

![Zide — A native Windows IDE built with Zig](assets/zide-social-preview.jpg)

<p align="center">
  <strong>高性能 Windows 原生 IDE，专为多项目开发与代码可视化设计。</strong>
</p>

<p align="center">
  <a href="README.en.md" lang="en">English</a> ·
  <a href="docs/README.md#启动">开始使用</a> ·
  <a href="docs/README.md">使用手册</a> ·
  <a href="LICENSE">MIT 许可证</a>
</p>

> 目前，Zide 的代码主要由 Codex 编写，我正在逐步审查代码并进行手动测试，力求为大家带来良好的使用体验。

**流畅编辑**　开启语义高亮和代码缩略图，在 2,202 行源码中连续滚动，本机实测平均每帧 **0.815 ms**。

| Zig · 类型推断与形参名内联 | 流畅 Dock · 拖动、预览与停靠 |
| :--- | :--- |
| ![Zig 变量旁显示推断类型，函数调用处显示形参名](docs/screenshots/zig-inlay-hints.png) | ![拖动大纲面板，预览左右停靠位置，松手后拖动分隔条调整宽度](docs/screenshots/dock.png) |

**光影与材质**　[磨砂与云母](docs/README.md#界面主题)均支持深浅配色。动态光照随焦点滑过磨砂界面的拟物控件，代码区保持原色。

![Zide 深色磨砂与浅色云母工具栏，动态光照加速演示](docs/screenshots/toolbar.png)

| 多层切换 | 代码可视化 |
| :--- | :--- |
| <picture><source media="(prefers-reduced-motion: reduce)" srcset="docs/screenshots/layers.png"><img src="docs/screenshots/layers.webp" alt="在侧视总览中从 Zide 源码切换到 UI 库的依赖图，再返回原工作层"></picture> | ![在依赖图中选中模块，右侧定位到对应源码](docs/screenshots/workbench.png) |
| 按 `F9` 展开侧视总览，用方向键选层，按 `Enter` 进入。最多 8 个工作层，各自保留布局、标签和未保存的修改。 | 从依赖图直达源码，查看类继承与内存布局。用[控制流图](docs/visualization.md#基本块控制流)追踪 LLVM IR、MLIR 和 MIR 的分支与循环。 |
| **Git 可视化合并** | **二进制分析与反汇编** |
| ![在 Git 分支图上连接节点，预览执行计划](docs/screenshots/git-plan.jpg) | ![PE 文件的反汇编指令与十六进制字节同步高亮](docs/screenshots/disassembly.jpg) |
| 在分支图上连线规划合并，执行前预览 Git 命令。遇到冲突时，在[三栏视图](docs/screenshots/git-merge.png)中对照两侧版本，编辑中间的合并结果。 | 浏览 [PE 与 ELF](docs/visualization.md#可执行文件和库) 的依赖、节和符号。点击一条指令，十六进制视图同步高亮对应字节。 |

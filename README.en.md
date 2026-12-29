![Zide — A native Windows IDE built with Zig](assets/zide-social-preview.jpg)

<p align="center">
  <strong>A high-performance native Windows IDE for working across projects and visualizing code.</strong>
</p>

<p align="center">
  <a href="README.md" lang="zh-CN">简体中文</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="docs/README.md">User guide (Chinese)</a> ·
  <a href="LICENSE">MIT License</a>
</p>

> Codex wrote most of Zide’s current code. I’m reviewing it in stages and testing the IDE by hand to make it a pleasure to use.

**Smooth editing** &ensp; On my machine, Zide averaged **0.815 ms per frame** while scrolling continuously through 2,202 lines of source code with semantic highlighting and the minimap enabled.

| Zig · Inferred types and parameter names | Docking · Drag, preview, and snap into place |
| :--- | :--- |
| ![Zig code with inferred types beside variables and parameter names at call sites](docs/screenshots/zig-inlay-hints.png) | ![Dragging the Outline panel to preview docking on either side, then resizing it with the divider](docs/screenshots/dock.png) |

**Light and materials** &ensp; [Matte and Mica](docs/README.md#界面主题) both come in light and dark variants. In Matte, light follows your focus across tactile controls while the code keeps its original colors.

![Dark Matte and light Mica toolbars with a sped-up demonstration of dynamic lighting](docs/screenshots/toolbar.png)

| Workspace layers | Code visualization |
| :--- | :--- |
| <picture><source media="(prefers-reduced-motion: reduce)" srcset="docs/screenshots/layers.png"><img src="docs/screenshots/layers.webp" alt="Switching from Zide’s source code to the UI library’s dependency graph and back using the side-on layer overview"></picture> | ![Selecting a module in the dependency graph reveals its source code on the right](docs/screenshots/workbench.png) |
| Switch between up to eight layers, each with its own layout, tabs, and unsaved edits. Press `F9` for a side view, choose a layer with the arrow keys, and press `Enter`. | Jump from the dependency graph to source code, explore class hierarchies, and inspect memory layouts. Trace branches and loops in LLVM IR, MLIR, and MIR with [control-flow graphs](docs/visualization.md#基本块控制流). |
| **Visual Git merges** | **Binary analysis and disassembly** |
| ![Connecting nodes in the Git branch graph to preview an execution plan](docs/screenshots/git-plan.jpg) | ![A selected instruction in a PE file and its corresponding bytes highlighted in the hex view](docs/screenshots/disassembly.jpg) |
| Connect nodes on the branch graph to plan a merge and preview the Git commands before running them. Resolve conflicts in a [three-way merge editor](docs/screenshots/git-merge.png) with both versions side by side and the editable result in the middle. | Inspect dependencies, sections, and symbols in [PE and ELF files](docs/visualization.md#可执行文件和库). Click an instruction to highlight its bytes in the hex view. |

## Getting started

Install Zig 0.17.1, the Vulkan SDK, and a Vulkan-capable graphics driver on Windows. With `zig` on your `PATH` and `VULKAN_SDK` pointing to the SDK root, run `zig build run` in PowerShell from the repository root. See the [user guide](docs/README.md#启动) for more launch options in Chinese.

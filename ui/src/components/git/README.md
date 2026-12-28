# GitPanel

`@import("zide_ui").GitPanel` 可独立使用。宿主提供本地工作目录、输入事件和 Canvas。组件保留分支状态、文件列表、提交历史、差异以及单行提交信息。

## 本地 Git

默认从 `PATH` 的绝对目录查找 Git。也可以通过进程环境变量 `ZIDE_GIT_EXE` 指定完整的可执行文件路径。程序直接传递参数数组，无需 shell 或额外的 Zig 依赖。

组件第一次显示、从隐藏恢复、点击刷新或完成修改时读取仓库。点击文件只更新差异。当前目录可以是仓库内的子目录，列表展示当前工作树中的所有变更。滚轮分别滚动左侧列表和右侧差异。可用空间不足时，点击条目进入差异页，按左上角的返回键回到列表。

- **更改**分为冲突、已暂存、未暂存和未跟踪四组。部分暂存的文件会同时出现在两组中。双击文件或点打开按钮将绝对路径交回宿主。
- **暂存**按钮只处理所在行的文件。对于冲突文件，手动暂存表示已解决。取消暂存保留工作区内容。嵌套仓库应单独打开。
- **提交**只处理已暂存内容。输入提交信息，按按钮或 `Ctrl+Enter` 进入确认，再次明确确认才提交。写操作前会重新核对工作树、分支、索引对象和变更列表。如有变动，刷新后重新检查。Git 自身的身份、签名和提交钩子仍生效。
- **历史**首次读取当前分支最近的 20 条本地提交。向下滚动到列表末尾会异步追加最多 20 条，保留选中项、滚动位置和差异预览。滚动右侧差异不会翻页。标题中的数字表示已加载条数，`+` 表示可能还有更早的提交。所有页都以首次读取时的提交 ID 为起点，刷新或重新打开面板后从新的 HEAD 开始。浅克隆只显示本地可用历史。
- **限制**包括单次状态输出 8 MiB、每页历史 2 MiB 和差异 3 MiB。预览最多保留 24,000 行，每行最多 2,048 字节，并在截断时显示提醒。二进制文件和非 UTF-8 内容不尝试以源代码渲染。远程工作区传入 `null`。

## 分支图和执行计划

首次切换到分支图时按拓扑顺序加载前 20 个节点。在分支图的提交列表底部可以手动展开更多节点，画布上的滚轮仍用于缩放。刷新或重新打开面板时恢复到首批 20 个节点。如果有待执行的计划，则保留已展开的范围，避免丢失计划引用的节点。

从左侧列表拖入操作节点，也可以右键画布添加。移动节点只调整显示位置。连线形成执行计划，可以检查每一步对应的 Git 命令，确认后才会改动仓库。

- **新建分支**从指定提交创建本地分支。后续的合并可以将该分支用作目标。
- **合并**允许多个不同的输入和一个目标分支。**拣选**使用单个非合并提交。**变基**在操作前以原提交的前 12 位创建 `zide/backup-<hash>` 分支，使用 `--rebase-merges` 保留合并结构。
- 计划需要干净的工作树。执行前重新检查仓库、分支与提交，按需切换到目标分支。出现冲突或命令失败时停止，已成功的步骤不会自动回滚。组件不执行推送或拉取。

## 三栏合并

发现冲突时，宿主可根据 `reveal_merge` 打开面板并清除此标志。`merge_open` 表示合并界面已打开，`mergeSession()` 在文件就绪后返回会话。左右两栏只读，中间保留 Git 自动合并的内容和冲突块之外的本地编辑。用 `F7` 和 `Shift+F7` 在未解决的冲突间移动，`Ctrl+左/右` 接受一侧，`Ctrl+Enter` 确认手动编辑的当前块，`Ctrl+Z/Y` 撤销和重做。也可以按块保留两侧内容。

应用时重新校验磁盘内容和索引，写入结果并暂存该文件。提交以及继续变基、拣选等操作由用户完成。文本须为 UTF-8，单个输入最多 4 MiB、160,000 个换行和 4,096 个冲突块。不支持的冲突如二进制文件可以在外部解决后刷新。

## 宿主接入

在每个独立工作区保留一份 `GitPanel`，为 `Action` 增加对应的分支。以下片段分别放在宿主的模型、帧循环和事件处理位置。

```zig
const UI = @import("zide_ui");
const GitPanel = UI.GitPanel;
const Action = union(enum) {
    git: GitPanel.Action,

    pub fn focusable(self: Action) bool {
        return self.git.focusable();
    }
};
fn map(action: GitPanel.Action) Action {
    return .{ .git = action };
}
```

```zig
var panel: GitPanel = .{};
defer panel.deinit(init.gpa, init.io);

// 隐藏时仍调用 poll 以接收已经启动的后台任务。
if (try panel.poll(init.gpa, init.io, init.environ_map, absolute_folder, visible))
    requestRedraw();
if (visible) try panel.paint(canvas, bounds, map);
```

```zig
panel.press(action.git, pointer, shift);
panel.drag(pointer);
if (!try panel.release(init.gpa, pointer)) {
    if (panel.activate(action.git, double_click)) |file| try openFile(file);
}
_ = panel.contextMenu(action.git, pointer);
panel.wheel(pointer, delta);
if (panel.hasFocus()) {
    _ = try panel.key(init.gpa, window, key_event);
    try panel.typeText(init.gpa, utf8_text);
}
```

把 `press`、`drag`、`release` 分别接到按下、拖动、释放事件。仅在释放未被消费且构成点击时调用 `activate`。右键调用 `contextMenu`，点击外部时调用 `blur`。滚轮、按键和文本输入各自处理。绘制、事件和状态读取在界面线程执行。Git 子进程和解析运行在后台，需传入支持并发的分配器和 `std.Io`。

宿主检测到 Git 索引变化时可调用 `panel.checkConflicts()`，这样终端发起的合并也能触发面板。合并期间让 `poll` 继续指向同一目录。如果编辑器里有该文件的未保存内容或正在自动保存，应在绘制和应用前设置 `merge_blocked`。应用后仅同步未修改的编辑器缓冲区。

`status()`、`preview()`、`errorMessage()` 以及 `activate()` 返回的路径均为借用值。在下一次改变状态或调用 `poll` 前完成使用，需要长期持有的数据由宿主复制。`loading()` 表示有排队或执行中的任务。`mutating()` 表示即将执行或正在执行写操作。

## 验证

在 UI 库目录运行 `zig build test -Dnative=false`。测试包含状态和差异解析、深浅主题、窄面板布局，以及一个使用临时仓库的真实 Git 测试。测试仓库隔离 Git 配置，测试结束后由 Zig 测试框架清理。找不到 Git 时只跳过真实进程用例。

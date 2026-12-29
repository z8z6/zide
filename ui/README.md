# Zide UI

可独立构建的 Zig 界面库，无需链接 Zide 编辑器或安装第三方控件包。[组件示例](examples/gallery/main.zig) 展示数据图表、表单、弹窗与通知、文件浏览器、性能监控、终端、工具栏菜单、设置面板和图节点。[停靠示例](examples/dock.zig) 演示如何接入应用自己的面板。

## 构建

使用 Zig 0.17.1。在此目录运行 `zig build test -Dnative=false` 可单独测试控件和布局。Windows 原生示例需要 Vulkan SDK 和显卡驱动。设置 `VULKAN_SDK` 后运行以下命令。

```powershell
zig build test
zig build
zig build gallery
zig build smoke-gallery
zig build run
```

`zig build gallery` 打开交互示例，按 `Ctrl + 1` 到 `Ctrl + 9` 按上述顺序切换页面。`Ctrl + 0` 进入颜色选择器。`zig build smoke-gallery` 验证实际窗口和本地终端，把渲染帧保存到 `.zig-cache/proofs` 并退出。`zig build run` 保留给停靠示例。

## 在其他项目中使用

[examples/gallery](examples/gallery) 本身就是一个可独立构建的项目。进入该目录执行 `zig build run` 或 `zig build smoke`。复用时在 [build.zig.zon](examples/gallery/build.zig.zon) 的 `.dependencies` 中设置 `.zide_ui = .{ .path = "你的 UI 库相对路径" }`，再参考 [build.zig](examples/gallery/build.zig) 添加模块。

```zig
const ui = b.dependency("zide_ui", .{
    .target = target, .optimize = optimize, .native = true,
});
for ([_][]const u8{ "zide_ui", "win", "vulkan", "zide_renderer" }) |name| {
    exe.root_module.addImport(name, ui.module(name));
}
```

已有自己的窗口和渲染器时，可用 `.native = false` 只导入 `zide_ui`。控件布局、事件分发、图表和绘制列表可独立使用。原生终端、独立弹窗和进程采样依赖 Windows。自定义渲染器需要处理 [Draw.Command](src/draw_list.zig) 中的绘制指令，包括曲线填充、线段、扇区和三角形。

`canvas.fillBatch(bounds, batch)` 用一条 `.rect_batch` 指令提交一组纯色矩形。`UI.Draw.RectBatch.Item.bounds` 相对整组左上角定位，`color` 是调色板下标。渲染器按原顺序绘制，裁剪到整组和画布的交集，将颜色的透明度乘以 `opacity`，跳过越界下标。矩形和调色板切片需要保留至本帧绘制结束。

## 通用组件

通用控件集中在 [src/components](src/components)，应用通过 [src/root.zig](src/root.zig) 导出的接口使用它们。

| 文件 | 职责 |
| --- | --- |
| [search_box.zig](src/components/search_box.zig) | 支持中文、选区、清空与剪贴板的搜索框 |
| [GitPanel](src/components/git/README.md) | 本地变更、差异、暂存、提交历史、分支图、执行计划和三栏冲突合并 |
| [slider.zig](src/components/slider.zig) | 滑块 `Slider`、推子 `Fader` 和旋钮 `Knob`，共用数值范围、步长与键盘操作 |
| [keycap.zig](src/components/keycap.zig) | 独立键帽、按钮键面、按压行程和明暗主题材质 |
| [toggle_group.zig](src/components/toggle_group.zig) | 横向或竖向按钮组，单选、多选与只读选中索引 |
| [key_binding.zig](src/components/key_binding.zig) | 快捷键录入、冲突反馈、清除和重置 |
| [color_picker.zig](src/components/color_picker.zig) | HSV 色板、色相条、十六进制输入和键盘微调 |
| [toolbar_menu/](src/components/toolbar_menu) | 图标、分组、快捷键、子菜单和可选搜索 |
| [settings_panel/](src/components/settings_panel) | 分类导航、过滤、共享滚动区和响应式设置行 |
| [status_bar.zig](src/components/status_bar.zig) | 横向与竖向状态栏、组件展示和统一命中区域 |
| [graph_node.zig](src/components/graph_node.zig) | 分层标题、连接端口、选中与悬停效果 |
| [charts/](src/components/charts) | 面积图、柱状图、折线图、饼图、雷达图、径向图 |
| [form.zig](src/components/form.zig) | 输入框、开关、复选、单选、分段选择、下拉框、滑块、进度条和按钮 |
| [file_browser/](src/components/file_browser) | 目录树、地址导航、筛选和网格或列表视图 |
| [image/](src/components/image) | `Image` 持有 RGBA 像素，`ImageView` 处理平移、缩放和适应窗口 |
| [audio_spectrum.zig](src/components/audio_spectrum.zig) | 独立频谱竖条，可接收归一化频带或 Windows 的播放设备分析结果 |
| [performance.zig](src/components/performance.zig) | 帧时间、CPU、内存、渲染统计和紧凑曲线 |
| [picker/](src/components/picker)、[confirmation.zig](src/components/confirmation.zig) | 路径选择和自绘确认框 |
| [notifications.zig](src/components/notifications.zig)、[toasts.zig](src/components/toasts.zig) | 消息历史和定时消失的独立通知 |
| [terminal/](src/components/terminal) | Windows 终端、会话列表、上下分屏、键盘输入和文本选择 |
| `widget.zig`、`context.zig` | 面板、标签、按钮、控件树和事件分发 |
| `controls.zig` | 控件绘制、命中测试和交互状态 |
| [list_highlight.zig](src/components/list_highlight.zig) | 列表项滑动高亮与悬停过渡 |
| `dock.zig`、`dock_view.zig` | 停靠树、标签、分隔条和拖放交互 |
| `icons.zig`、[languages](src/components/languages/README.md)、`roller.zig` | 矢量图标、内嵌彩色语言图标和翻转动画 |

### 图表

通过 `const UI = @import("zide_ui");` 导入。下表链接到各类图表的 shadcn/ui 设计参考，原生实现见 [charts/root.zig](src/components/charts/root.zig)，交互和配色见 [示例源码](examples/gallery/charts.zig)。

| 图表 | 组件 | 常用设置 |
| --- | --- | --- |
| [面积图](https://ui.shadcn.com/charts/area#charts) | `UI.Charts.AreaChart` | `.stacked`、`.opacity`、`.fade` 渐变和 `.curve` |
| [柱状图](https://ui.shadcn.com/charts/bar#charts) | `UI.Charts.BarChart` | 分组、正负堆叠、`.horizontal`、`.bar_radius` 和 `.show_values` |
| [折线图](https://ui.shadcn.com/charts/line#charts) | `UI.Charts.LineChart` | `.linear`、`.smooth`、`.step` 和 `.dots` |
| [饼图](https://ui.shadcn.com/charts/pie#charts) | `UI.Charts.PieChart` | `.hole` 控制内半径比例，支持中心文字和 `.label = .percent` 等扇区标签 |
| [雷达图](https://ui.shadcn.com/charts/radar#charts) | `UI.Charts.RadarChart` | 至少三个轴，`.levels` 控制网格层数，`.circular` 切换圆形网格 |
| [径向图](https://ui.shadcn.com/charts/radial#charts) | `UI.Charts.RadialChart` | 多同心环或 `.stacked` 单环，`.max` 设置满量程，`.angle` 使用弧度 |

示例默认打开图表页。「常规」和「组合」展示两套数据与样式。点击图例隐藏或恢复系列，点击数据点固定或取消选择。上下键切换图表，左右键切换数据点，`Home` 和 `End` 前往第一张和最后一张图，`Esc` 清除选择。

在绘制回调中传入画布和逻辑像素区域。`paint` 会绘制悬停提示并返回 `?UI.Charts.Hit`。在鼠标点击事件中处理 `.legend` 或 `.point`，由应用保存显隐和选中状态。为直角坐标图和雷达图设置 `.options.selected` 和 `.options.pin_tooltip = true` 可让选中点的数值常驻。

```zig
const chart = UI.Charts.LineChart{
    .labels = &.{ "周一", "周二", "周三", "周四" },
    .series = &.{
        .{ .name = "读取", .values = &.{ 3.1, 6.5, 4.2, 7.6 } },
        .{ .name = "写入", .values = &.{ 1.4, 4.2, 2.8, 3.5 } },
    },
    .curve = .smooth,
    .options = .{ .unit = " ms", .decimals = 1 },
};
const hit = try chart.paint(canvas, bounds);
```

面积、柱状、折线和雷达图接收 `[]const UI.Charts.Series`。每组数据通过下标与标签对应，缺项和非有限值表示空缺。饼图和径向图接收 `[]const UI.Charts.Value`，忽略负数和非有限值。`.hidden` 保留图例，隐藏对应数据。`.options.progress` 为 0 到 1 的入场进度。图表借用输入切片，画布的帧分配器和文字内容需保持有效，直到渲染器消费完绘制列表。

### 表单

[示例](examples/gallery/forms.zig) 将控件状态保存在 `UI.Form` 中。用 `add` 返回的 ID 读取值，继续增加字段时不要保留节点指针。

```zig
var form = try UI.Form.init(allocator, .{});
defer form.deinit();
const name = try form.add("名称", .{ .input = .{ .placeholder = "输入名称" } }, .{ .required = true });
const sound = try form.add("声音", .{ .toggle = .{ .checked = true } }, .{});
const volume = try form.add("音量", .{ .slider = .{ .max = 100, .step = 1, .value = 80 } }, .{});
try form.setText(name, "预设");
form.setDisabled(volume, !form.control(sound).toggle.checked);
```

在窗口回调中调用 `try form.handleWindow(window, event, scale)`，根据结果的 `changed`、`activated`、`committed` 和 `redraw` 更新应用。自定义输入后端可用 `dispatch` 发送按键和指针事件，用 `typeText` 发送 UTF-8 文字。在绘制回调调用 `try form.paint(canvas, bounds)`。提交前调用 `form.validate()`，校验失败时会滚动到首个错误。`form.control(name).input.value()` 返回输入框拥有的切片。标签、选项和提示字符串由调用方持有。

Windows 输入法定位由 `Surface.present` 统一提交。自绘输入控件获得焦点时，每帧在裁剪后的画布调用 `canvas.textCaret(x, y, line_height)`。传入窗口内的逻辑坐标和行高，光标闪烁时也要调用。内置输入框、终端和合并编辑区已处理定位。

支持行内预编辑的宿主用 `window.ime.setTarget` 标识当前文档、版本和选区。收到 `ime_begin` 后调用 `window.ime.begin()` 接管预编辑，用 `window.ime.preview()` 绘制临时文本并更新候选位置。只在 `ime_commit` 时将提交的 UTF-8 文本写入文档，取消输入不会产生撤销记录。未接管的控件继续使用系统输入法窗口。

### ToggleGroup 按钮组

`UI.Slider`、`UI.Fader` 和 `UI.Knob` 都可以放进[表单](examples/gallery/forms.zig)，共享 `min`、`max`、`step`、`value` 和可选的 `readout`。`step = 0` 时连续取值。方向键逐步调整，`Page Up / Down` 调整十步，`Home / End` 跳到端点。独立使用时在按下时保存 `begin(bounds, point, shift)` 返回的手势，拖动时传给 `dragFrom`。按住 Shift 开始拖动可微调。

[ToggleGroup](src/components/toggle_group.zig) 用同一套控件支持单选、多选、图标、禁用项和水平或垂直布局。示例中按 `Ctrl + 0` 进入[颜色预览](examples/gallery/colors.zig)，可以独立切换文字、描边和色阶。

```zig
const Action = enum { letters, outline, shades };
const Group = UI.ToggleGroup(Action);
var items = [_]Group.Item{
    .{ .action = .letters, .label = "文字", .selected = true },
    .{ .action = .outline, .label = "描边" },
    .{ .action = .shades, .label = "色阶", .icon = .palette },
};
const group = Group{ .items = &items, .mode = .multiple };
try group.paint(canvas, bounds);
```

将 `items` 保存在宿主状态里，使用与画布相同的操作类型。点击或按空格时调用 `group.toggle(action)`，用 `group.selected(action)` 查询。方向键通过 `group.adjacent(action, forward)` 跳过禁用项。设置 `.axis = .vertical` 可改为竖排。默认单选模式需要保留一项，多选模式允许全部取消，也可以显式设置 `allow_empty`。已有选中索引的单选设置可用 `Group.paintSingle(canvas, bounds, items, current)` 或 `canvas.segments`。

### 颜色选择器

用 `var picker = UI.ColorPicker.init(0x79b8ff);` 创建组件。`picker.paint(canvas, bounds, focus)` 绘制色板，`UI.ColorPicker.layout(bounds)` 给出各部分区域。宿主负责命中、焦点、剪贴板和何时保存。完整接线见[颜色选择器示例](examples/gallery/colors.zig)和[输入路由](examples/gallery/input.zig)。

- 拖动时将 `.field` 或 `.hue`、整体边界和指针位置交给 `picker.drag`。方向键调用 `picker.key`。`picker.value()` 返回不透明的 sRGB `u24`，用 `picker.set` 从外部同步颜色。
- 编辑 `.hex` 时依次调用 `begin`、`typeHex` 或 `backspace`。`commit` 接受三位或六位十六进制颜色，可带 `#`。`cancel` 放弃本次输入。

### 文件、性能和弹窗

[tools.zig](examples/gallery/tools.zig) 和 [input.zig](examples/gallery/input.zig) 展示如何把宿主的操作类型映射到组件。

- `UI.FileBrowser.Local.load` 同步读取有数量和深度限制的小型目录快照。刷新成功后调用 `browser.reset()`，结束时调用 `local.deinit(allocator)`。已有索引或远程数据可通过 `UI.FileBrowser.SourceFor(T)` 提供深度优先排列的可变条目。`activate` 和 `key` 返回由宿主打开的文件下标。
- `browser.wheelWithControl(point, delta, control)` 使用逻辑滚轮刻度，向下为正。Win32 竖向滚轮传入 `-delta / 120` 和 Ctrl 状态。缩略图区域支持累积细小滚动量，调整后尽量保持指针指向的文件可见。宿主可保存 `thumbnail_percent`，默认 100，范围为 60 到 200。普通滚动仍可调用 `wheel`。
- `UI.Performance.present` 在成功呈现后记录帧统计，`update` 采样本机进程。也可填入 `live.process` 和 `live.frames`，再调用 `summarize`。`strip`、`status`、`paint` 分别用于标题栏曲线、状态栏和完整面板。
- 用 `desktop.dialogs(window)` 创建对话框宿主。`confirm` 返回是否确认，`ask` 还可区分放弃和取消。`UI.FilePicker.pick` 支持打开、保存、选择单个或多个目录。远程文件访问通过 `Provider` 注入。取消返回 `null`，成功时用 `UI.FilePicker.free(allocator, paths)` 释放路径。
- `UI.FilePicker.Options.file_icon` 与文件浏览器的 `file_icon` 接受相同的主题和文件名回调。宿主可复用同一套扩展名映射。未设置回调时使用组件的默认图标。

### 可横排和竖排的状态栏

`UI.StatusBar` 负责分配空间、测量文字、绘制与命中测试。用 `init(bounds)` 创建横栏，或用 `vertical(bounds)` 创建侧栏。`.start` 从左边或上边排起，`.end` 从右边或下边排起。`bar.remaining` 可留给视图切换器。分配不了完整区域时 `take` 返回空矩形，宿主可以先为更多菜单预留位置。

```zig
const Bar = UI.StatusBar;
var bar = if (on_side) Bar.vertical(bounds) else Bar.init(bounds);
try bar.put(canvas, .start, .{ .icon = .terminal, .tip = "终端" }, .terminal);
const metrics = try (Bar.Item{ .tip = "性能监控" }).forComponent(canvas, &monitor);
try bar.put(canvas, .end, metrics, .performance);
```

`Item` 默认使用共享的 `icon`、`label`、`tint` 和 `tip`。只传图标即可。宿主传入自己的操作类型，传 `null` 表示只读。组件可实现 `statusItem(self, canvas, fallback) !Bar.Item` 返回自定义值。`horizontal` 和 `vertical` 各自接受 `Bar.Presentation`，覆盖该方向的显示内容，未指定方向沿用共享值。两个方向共用选中状态、角标和操作。

```zig
const item = Bar.Item{
    .tip = "构建",
    .horizontal = .{ .icon = .tools, .label = "构建中", .secondary = .{ .label = "72%" } },
    .vertical = .{ .icon = .tools, .tip = "构建中 72%" },
};
```

[性能组件](src/components/performance.zig) 横排时显示 FPS 和工作集，竖排时只画图标并把读数放入提示。运行 [设置示例](examples/gallery/settings.zig) 打开「侧边状态栏」可以直接比较。

### 列表高亮

在画完列表背景后创建一个 `UI.ListHighlight`，绘制完各行后调用一次 `paint()`。高亮绘制在文字与图标下方，点击仍使用各行的实际边界。

```zig
const area = canvas.clipped(viewport);
var highlight = area.listHighlight(@src(), .{ .gap = 2, .radius = 4 });
for (items, 0..) |item, i| {
    const row = UI.controls.rect(viewport.x, viewport.y + UI.controls.f(i) * 28, viewport.width, 26);
    _ = try area.listItem(&highlight, row, .{ .select = i }, item.name);
    try area.label(row, item.name, 13, area.colors().ink);
}
try highlight.paint();
```

`@src()` 区分绘制位置。同一处循环绘制多个列表时可用 `.id` 区分实例。已有命中逻辑的行用 `highlight.track(bounds)`，需要键盘导航或子菜单停留时用 `highlight.follow(bounds)` 指定目标。每帧调用 `controls.begin(now)`，时间以秒计，关闭窗口时调用 `controls.deinit()`。启用 `reduce_motion` 后高亮直接定位。

### 工具栏菜单与设置面板

- 通用下拉框用 `choice.paintMenu(c)`，宿主保留按下状态时可用 `choice.paintMenuPressed(c, pressed_index)`。自行管理候选数据时，用 `c.menuSurface(bounds, 5)` 绘制弹层，对可见行调用 `c.menuCandidate(&highlight, row, action, tip, selected, null)`，逐行绘制文字和图标后再调用一次 `highlight.paint()`。磨砂主题下，已选项保留浅凹底座，移动的高亮独立响应按压。可用 `@menu.matte` 和 `@menu-item.matte:hover` 调整配色、圆角与强度。
- [工具栏示例](examples/gallery/toolbar.zig) 使用 `UI.ToolbarMenu(Command)`。菜单项指定 `cmd`、`name` 和 `icon`，每组首项填写 `group`。用 `children` 组织子菜单。两侧空间足够时，可悬停展开。在窄窗口中点击或按 `→` 进入子菜单，点击返回行或按 `←` 返回。`menu.open(items, .{ .show_search = true })` 显示搜索框，默认隐藏。打开后可用 `showSearch(bool)` 切换。独立搜索框可用 `UI.SearchBox` 或 `UI.Form` 的 `.search`。
- `UI.SettingsPanel(Id)` 接收一组 `Section`，每个 `Entry` 描述操作标识、标题、图标、说明、关键词和所需尺寸。左侧分类跳到右侧同一个滚动区。宽度不足时控件换到标题下方。`paint` 返回本帧可见行，只在 `canvas.clipped(panel.viewport)` 中用 `slot.control` 绘制实际控件。
- 宿主保存设置值并负责持久化。将指针、滚轮、键盘和文本分别交给组件，示例见 [input.zig](examples/gallery/input.zig)。菜单、独立搜索框和设置面板持有输入缓冲区，销毁时调用 `deinit(allocator)`。

### 按钮与键帽

普通按钮和工具按钮分别使用 `c.textButton` 和 `c.tool`。键盘提示用 `UI.Keycap`，只绘制键帽，不注册点击区域。自定义按钮用 `buttonFace` 获取随按压移动的矩形，再在矩形内绘制内容。

`UI.ButtonStyle` 提供 `.tactile` 和 `.flat` 两种样式。按钮默认拟物，可通过 `.appearance = .flat` 指定扁平样式。`c.flatTool` 用于面板标题和浮窗角落的操作，平时只显示图标，悬停、按下或键盘聚焦时才显示底色。两种样式可以在一个窗口内混用，无需额外的偏好开关。

```zig
try c.textButton(save_box, .save, .{ .label = "保存", .icon = .save, .style = .primary });
try (UI.Keycap{ .label = "Ctrl + S", .compact = true }).paint(c, hint_box, .{});
const face = try c.buttonFace(reset_box, .reset, "重置字号", .{ .profile = .button, .travel = 1.6 });
try c.center(face, "15 px", 12, c.colors().ink);
```

- `UI.Keycap.surface(c, bounds, options, state)` 允许调用方自行处理命中。行程 `travel` 和圆角 `radius` 以逻辑像素计。`profile` 默认为无外框的 `.key`。`.button` 根据短边自动取半径，正方形显示圆形，宽矩形显示胶囊形，也可显式设定圆角。开关和滑块使用 `.knob`。`dish` 控制键帽凹面程度，`relief` 控制明暗强度，范围均为 0 到 1。`latched` 让已选项保持下沉，`quiet` 让次要按钮平时只显示内容。
- 自行处理输入时，按下调用 `controls.press(action, now)`，松开或失去捕获时清空 `controls.pressed`。每帧调用 `controls.begin(now)`。按下约 48 毫秒，回弹约 105 毫秒，开启 `reduce_motion` 后立即切换。可用 `.pressed = true` 直接绘制按住的键帽。
- `c.matte(panel, radius)` 绘制随主题切换的磨砂底板。用 `c.material(panel, color, radius, .matte, intensity)` 可自定底色和颗粒强度。颗粒按屏幕像素生成，没有贴图和逐帧随机变化。[拟物按钮着色器](src/shaders/matte.zig) 在一次绘制中处理固定外沿、内凹键面、弧形高光和接触阴影。按住按钮时图标与文字一起下沉，命中区保持不变。
- 在组件示例里按 `Ctrl + 7` 进入[工具栏菜单](examples/gallery/toolbar.zig)，按 `Esc` 收起菜单。在较宽的窗口中，图表下方的控制区可切换图表和主题、打开菜单、重置图表、跳到第一个检索结果或聚焦搜索框。
- 紧凑提示会把 `Ctrl + Shift + K` 拆成三枚[键帽](src/shaders/keycap.zig)。开关和滑块使用[圆形倒角反光](src/shaders/lacquer.zig)。保留式按钮可继续用 ZSS 的 `material` 指定其他材质。

### 快捷键绑定

`UI.KeyBinding` 只管理录入过程，命令注册和配置存储由宿主负责。在[组件示例的设置页面](examples/gallery/settings.zig)可把切换主题的默认键 F8 改成其他键并直接试用。

```zig
const Binding = UI.KeyBinding;
const default_key = Binding.Chord{ .key = 0x77 }; // F8
var recorder: Binding = .{};
var value = default_key;
```

- 在宿主的状态对象中保存 `recorder` 与 `value`。`recorder.paint(canvas, bounds, value, default_key, conflict_name, actions)` 对应的操作是 `.record`、`.clear` 和 `.reset`。
- 录入时调用 `begin()`，优先把按键事件传给 `input(event)`，跳过普通快捷键和文本输入。只有得到候选值时才更新绑定。Esc 取消，退格或 Delete 返回空绑定。组合键冲突时调用 `reject(.conflict)`，下一帧传入占用者名称。失去焦点时调用 `cancel()`。
- `Chord.fromKey(event)` 用虚拟键和修饰键生成组合，`eql` 比较组合。用 `Chord.parse("Ctrl+K")` 与 `chord.caption(&buffer)` 读写文本。菜单可通过 `menu.shortcuts` 借用覆盖列表，显示和搜索使用相同的键位。
- `Chord.fromWheel(wheel)` 和 `recorder.inputWheel(wheel)` 支持垂直滚轮，使用 `Wheel Up` 和 `Wheel Down` 作为方向名称。宿主决定允许的修饰键和滚轮步长。

普通通知的默认时长为 2 秒，错误提示为 5 秒。`Toasts.duration_ms` 和 `Toasts.error_duration_ms` 可分别调整。关闭弹窗独立于消息历史。可向对话框宿主提供 `toasts`、`history` 和 `toast_options`，让模态窗口的校验消息也进入同一份历史。`GitPanel.notifier` 接受 `Notifications.Sink`，由宿主统一呈现消息。

### 图节点与停靠标题

[图节点示例](examples/gallery/nodes.zig) 通过 `UI.GraphNode` 描述标题、颜色、图标、输入和输出。`Pin.shape` 支持 `.flow`、`.value`、`.square`。`height()` 按端口行数计算高度，`socket` 和 `anchor` 返回端口与连线位置，`hitPin` 用相同几何区域判断悬停。宿主处理连线、拖动、缩放和选择。用 `canvas.cable(from, to, color, heat)` 绘制有方向的连线，亮段沿曲线按弧长移动，边缘只做抗锯齿。渲染时间为零时连线保持静止。

`UI.GraphCanvas(capacity)` 管理每个视图独立的平移、指针位置缩放、节点偏移和选中项。`UI.FlowLayout.build(arena, count, edges)` 按有向图分层，支持回边和自环。`UI.FlowLayout.hierarchy` 将互相独立的根节点放在同一层，适合多重继承。用 `layout.box(i, metrics)` 取出节点的世界坐标，再通过 `view.place(i, box)` 转为屏幕坐标。竖向连线使用 `canvas.verticalCable(from, to, color, heat)`。

`dock.setTabPosition(group, .left)` 将指定组的标签竖排在左侧。也可传 `.right` 或 `.top`。用 `dock.regions(group, height)` 获取标题区与内容区，绘制和拖放共用这套边界。[停靠示例](examples/dock.zig) 的「…」可以循环切换三个方向。

`DockView.Style.max_rows` 默认为 1。将它设为 2 或更大，顶部标签可根据宽度换行。`paintGroup` 按可用高度限制行数，空间不足时按整行翻页并保留当前标签。绘制组后再调用 `dock.regions` 取得实际内容边界。竖向标签不受这一选项影响。

组标题栏的 × 发出 `.close_group`，参数为组 ID。宿主决定收起整个组或逐项确认并关闭。若可见标签中有 `.closeable = false` 或设置了 `DockView.Style.close_group = false`，组关闭按钮会隐藏。标签本身的 `.close` 和浮窗的 `.return_group` 是单独的动作。

`canvas.divider(seam, axis, action, tip)` 使用至少 13 个逻辑像素的命中区域，`axis` 表示拖动方向。分隔线交叉处优先选择最近的一条。自绘滚动条调用 `canvas.protectedHit` 可以保留边缘的输入区域，用 `canvas.scrollThumb(heat, held)` 获取随主题、悬停和拖动状态变化的滑块颜色。更新指针后，通过 `controls.pointerHit()` 读取正在拖动的分隔线和方向。松手后恢复为鼠标下的控件。

在 `DockView.Label` 中指定 `.width = null`，标签会按图标、文字和关闭按钮所需的宽度排版。设置具体数值可保留固定宽度。较长的工具名可提供 `.short_title`，窄标签将优先使用短标题。将完整路径放在 `.tip` 中，宿主可在悬停时调用 `canvas.tooltip(pointer, tip)` 显示多行提示。

`canvas.font(.ui, size).width(text)` 返回逻辑像素宽度，`canvas.fittedTitle` 在给定矩形内保留标题两端。桌面窗口按当前 DPI 和主窗口的 `ui_zoom` 读取字体度量，测量过程不会向纹理图集添加字形。无渲染器的画布使用字符列宽估算。详见 [text_measure.zig](src/text_measure.zig)。

## 图片查看

`Image` 拥有不可变的 RGBA8 像素，同一张图片可以同时用于浏览器、预览区和独立窗口。`ImageView` 只保存当前窗口的平移和缩放。加载一次，绘制时借用，直到本帧的渲染提交完成后再释放像素。

```zig
var image = try UI.Image.load(allocator, io, file, .{ .max_side = 4096 });
defer image.deinit(allocator);
var view: UI.ImageView = .{};
// 在绘制回调中传入当前画布和可用矩形
try view.paint(canvas, bounds, &image, .{ .checker = .dark });
```

用 `view.zoomAt(pointer, steps)` 围绕指针缩放，`view.panBy(dx, dy)` 平移，`view.activate(.toggle)` 切换适应窗口与实际尺寸。缩略图只需调用 `canvas.image(rect, &image, .{})`。已有像素可以通过 `UI.Image.fromRgba` 复制，编码文件可用 `UI.Image.decode` 在 Windows 上解码。`source_width` 和 `source_height` 保留原图尺寸。自定义渲染器需要支持图片绘制命令。

要带工具栏，调用 `view.paintViewer(canvas, bounds, &image, actions)`。`actions.canvas` 标识可拖动的画布，`actions.map` 把缩放和复位操作映射到宿主动作，可选的 `actions.back` 增加返回按钮。Windows 宿主可把方向键、加减号、`0`、`1` 和 `Home` 交给 `view.handleKey(code)` 处理。在[独立示例](examples/gallery/tools.zig)的文件浏览器中双击图片或按 `Enter` 预览，按 `Esc` 返回原目录。

## 顶栏频谱

`UI.AudioSpectrum` 不依赖音频设备。每帧调用 `spectrum.update(now_ms, reduced_motion, levels)`，传入按频率从低到高排列的 `0…1` 浮点值。传入 `null` 淡出，`opacity()` 给出当前混合权重，`paint(canvas, bounds)` 只绘制竖条。`UI.Performance.strip` 已经使用这个组件，调用方更新 `monitor.spectrum` 即可。

每个频段独立跟踪近期平均值，突出短暂的重拍，同时保留持续音的稳定高度。竖条底部对齐，仅上端随音量变化。减少动画时直接使用采样值，每秒最多刷新四次。

在独立示例的「性能监控」页点击「频谱示例」可预览切换动画。示例只模拟频带数值，不打开音频设备。

需要跟随系统播放时，在稳定地址上初始化 `var playback: Win.PlaybackSpectrum = .{}`，调用 `playback.start()`，退出前调用 `playback.deinit()`。启动后把 `playback.read()` 返回的频带传入组件即可。后台使用 [WASAPI 默认播放端点](src/win/playback_spectrum.zig) 和频谱分析，声音数据留在本机内存。暂停、静音、设备断开或没有持续音调时返回 `null`。设置 `ZIDE_TEST_WASAPI=1` 后运行 `zig build test` 可额外验证端点初始化和释放。

## 终端组件

启用 Windows 原生模块时可用 `@import("zide_ui").Terminal`。组件独立拥有会话和屏幕缓冲区，宿主提供内存分配器、工作目录、窗口及绘制画布。

- 用 `var terminal: ui.Terminal = .{};` 创建组件，退出时调用 `terminal.deinit(allocator)`。
- 调用 `try terminal.activate(allocator, cwd, .{ .open = .powershell })` 创建会话。也可使用 `.cmd`。用 `.split` 切换分屏。
- 事件循环中调用 `poll()`，有新输出时请求重绘。把键盘事件交给 `key`，文字交给 `input`，滚轮交给 `wheel`。
- 用 `paint(canvas, bounds, focused, map)` 绘制，映射函数将 `Terminal.Action` 转为宿主控件的操作类型。按下时记录 `press` 的返回值并在移动时传给 `drag`，点击交给 `activate`。多行粘贴通过 `keyWithPrompt` 注入确认回调。
- 多个视图共用一个终端组件时，切出前调用 `captureView(visible)`，切入后调用 `restoreView(state)`。状态按会话编号记录分屏组合，列表中的位置变化不会改变目标会话。只在当前进程内使用这些编号。

[root.zig](src/components/terminal/root.zig) 提供对外接口，[paint.zig](src/components/terminal/paint.zig) 负责绘制和命中区域。[sessions.zig](src/components/terminal/sessions.zig) 管理进程生命周期与选择状态。[screen.zig](src/components/terminal/screen.zig) 解析终端指令，[grid.zig](src/components/terminal/grid.zig) 处理字符宽度、行列编辑和滚动历史。

在本目录运行 `zig build test-terminal` 可独立验证真实会话和控件绘制。参见[终端测试](src/components/terminal/native_tests.zig)。

## 模块

- [zide_ui](src/root.zig) 提供布局、ZSS 解析、控件状态、停靠树、命中测试、绘制列表和投影。面板内容与命令由调用方定义。
- [win](src/win) 封装 Win32 窗口、输入与桌面服务。[vulkan](src/vulkan) 管理交换链、资源和同步。
- [zide_renderer](src/renderer.zig) 在 Vulkan 上绘制界面，使用 [Zig 着色器](src/shaders)。[desktop.zig](src/desktop.zig) 协调主窗口和独立浮动窗口。
- 按键映射集中在 [keys.zig](src/components/keys.zig)。用 `UI.keyCode(UI.Fader.Key, code)` 将 Win32 虚拟键转换成当前控件支持的操作，未命中的键返回 `null`，可继续交给其他控件。
- [parameters.zig](src/shaders/parameters.zig) 同时定义主机和着色器使用的推送常量布局。全屏采样复用 [sampled_quad.zig](src/shaders/sampled_quad.zig) 的顶点入口、纹理坐标和采样器，[descriptors.zig](src/vulkan/descriptors.zig) 负责对应的描述符布局、分配和更新。

父项目可通过本地 Zig 包依赖导入这些模块。具体接线见 [build.zig](build.zig) 与 [examples/dock.zig](examples/dock.zig)。

### 面板组与原生浮窗

- `DockView` 通过 `.tab` 移动单页，通过 `.group` 移动整个面板组。两种拖放均使用 `Desktop.aim`、`DockView.paintPreview` 和 `DockView.release`。`dragItem(model)` 返回单页或被拖动组的当前页。
- 拖到标签栏合并或排序，拖到内容区中央浮动。内容区左右各 30%（最多 260 个逻辑像素）、上下各 30%（最多 200 个逻辑像素）用于分屏。靠工作区外沿的部分最多 32 个逻辑像素，可将面板停靠到整个工作区的边缘。竖排标签和多行标签均不占用这些范围。
- 在每个窗口的面板内容绘制完后调用 `view.paintPreview(canvas, model, surface.group)`。只有落点所在窗口绘制磨砂区域，标签排序时保留标题和插入线。桌面浮窗预览由 `Desktop.aim` 管理，松手或取消后调用 `desktop.preview.hide()`。示例在事件回调退出前统一处理。
- `canvas.frostedBackdrop(bounds, .{ .tint = ui.alpha(ui.rgb(0x595b5e), 0.24), .radius = 8 })` 会模糊此前绘制的内容，保留裁剪范围外的像素。色彩的透明通道决定染色强度，`.softness` 控制模糊程度，`.opacity` 控制整层淡入。Vulkan 只在首次使用时创建缩小的中间纹理。
- `model.moveGroup(id, drop)` 支持整组分屏、合并、插入标签之间和浮动。保留当前页与隐藏项，禁止将主窗口唯一的根组移走。
- 浮窗绘制前调用 `surface.prepareTool(canvas, model, title)`。面板占满客户区，系统标题只用于窗口切换。空白标题栏保留原生拖动和双击，六点抓手负责整组停靠。把 `model.nodes[id].pinned` 设为 `true` 可在下一次 `Desktop.sync` 将该浮窗置顶，默认值为 `false`。

### 全局语言

[UI.i18n](src/i18n.zig) 管理程序共用的界面语言。默认简体中文 `.zh`，英文为 `.en`。不需要在绘制列表、窗口或每个组件里保存语言。切换后通知应用重绘即可。打开组件示例，按 `Ctrl + 8`，在「外观 → 界面语言」中切换。

```zig
const UI = @import("zide_ui");

const messages = UI.Catalog(.{
    .zh = .{ .preview = "预览", .saved = "已保存 {s}" },
    .en = .{ .preview = "Preview", .saved = "Saved {s}" },
});
const TextId = messages.TextId;

pub fn configure(language: UI.Language) void {
    UI.i18n.setCatalog(messages);
    UI.i18n.setLanguage(language);
}

pub fn draw(c: anytype, box: UI.controls.Rect, path: []const u8) !void {
    const caption = try c.formatText(messages.message(.saved), .{path});
    try c.label(box, caption, 13, c.colors().ink);
}
```

- `UI.Catalog` 返回一个类型。编译器从 `.zh` 的字段名生成 `TextId`，按字段名对齐其他语言，并检查缺失、多余、空字符串或 UTF-8 无效的词条。各语言文件里的字段顺序可以不同。请勿把枚举数值持久化。
- 用 `messages.tr(.preview)` 读取当前语言的文本，用 `messages.get(.en, .preview)` 指定语言。两者均直接按枚举下标访问静态数组。`messages.matches(.preview, query)` 可以跨语言搜索。相同中文可对应多个不同含义的 ID。
- `UI.i18n.setCatalog(messages)` 用于接收动态标题的旧组件。它们通过 `c.tr(source)` 或 `UI.i18n.text(source)` 按原文查找，先查应用，再查[组件内置词条](src/messages.zig)。遇到重复的原文取第一条，找不到时保留原文。调用 `UI.i18n.setCatalog(null)` 可撤销注册。枚举接口无需注册。
- `UI.i18n.Message` 是 `std.EnumArray(UI.Language, []const u8)`。用 `messages.message(.saved).get(lang)` 读取指定语言的模板。各语言共用同一段原文时，用 `UI.i18n.Message.initFill(source)`。新增语言时，在 `Language` 里声明一次并补充各词表，消息和通知缓冲区会自动适配。
- 带参数的消息通过 `messages.message(.saved)` 选择编译期模板，Zig 检查每种语言的格式参数。路径、文件名和用户输入作为参数传入。使用 `history.pushLocalized` 和 `toasts.pushMessage` 可让既有通知随语言刷新。
- [独立示例的词表](examples/gallery/strings.zig) 仅包含示例自己的文本。示例中的[切换操作](examples/gallery/main.zig) 调用 `desk.invalidate()` 和 `toasts.invalidate()` 刷新窗口及通知。

### 主题与材质

在 `surface.begin` 前调用 `surface.list.setAppearance(.{ .theme = .light, .render_style = .matte })`。默认使用深色磨砂。明暗配色与磨砂、云母、极简三种风格独立。控件可通过 `canvas.colors().ink` 读取[主题配色](src/theme.zig)，用 `canvas.resolve(.dropdown, state)` 读取当前交互状态下的颜色、材质、半径和强度。

[磨砂光照](src/shaders/lighting.zig)随窗口共享。通过 `Appearance.light_mode` 选择 `.focus`、`.dynamic`、`.fixed` 或 `.off`。独立 UI 库默认使用每 24 秒往返一次的 `.dynamic`。Zide 默认使用 `.focus`。开启系统高对比度时停用光照。云母和极简风格保持各自的绘制方式。

```zig
surface.list.setAppearance(.{ .theme = .dark, .render_style = .matte, .light_mode = .focus });
surface.renderer.focus_target = .{ 0.8, 0.1 };
```

布局完成后，为每个窗口的 `renderer.focus_target` 赋予归一化目标坐标，如 `.{ 0.8, 0.1 }`。将经过的秒数传给 `renderer.draw`。首次定位直接生效，切换时从当前位置平滑移动 0.5 秒。`null` 表示该窗口没有目标，使用 `light.position` 的固定光源。`surface.begin` 的 `reduced` 参数会让焦点随动直接定位，并让动态光源保持固定。

面板、侧栏列表、文件卡片和选中行等内容表面默认 `light_response = 0`，保留固定的磨砂颗粒。窗口栏使用 `.chrome`，工具栏使用 `c.toolbarSurface(bounds, radius)`。自绘磨砂控件可用 `c.paintRectangle(bounds, .{ .color = tint, .material = .matte, .light_response = 1 })` 接收光照。动态模式下可将鼠标的窗口逻辑坐标写入 `renderer.motion.pointer`，并按指针是否在窗口内将 `renderer.motion.hover` 从 0 过渡到 1，启用近距离反光。

[主题与 ZSS 指南](STYLING.md) 介绍控件角色、样式继承、热重载和覆盖优先级。独立项目可以参考 [gallery.zss](examples/gallery/gallery.zss) 和 [示例入口](examples/gallery/main.zig)。`UI.Style.compile` 只需要样式文本，`UI.Style.apply` 则同时支持保留式布局和组件规则。

`desktop.dialogs(window)` 默认继承主窗口的外观。自定义对话框时，原先分开设置的 `host.theme` 和 `host.render_style` 迁移到 `host.appearance.theme` 和 `host.appearance.render_style`，也可以整体指定 `host.appearance = canvas.appearance()`。

图标通过 `canvas.list.theme.iconColor(icon)` 按功能取色。`UI.IconGroup.of(icon)` 返回默认分组。构建、运行、调试、目标和测试共用 `.execution`，大纲、书签和节点图共用 `.structure`。文件操作、搜索、终端与输出、版本控制、设置分别使用 `.workspace`、`.search`、`.console`、`.vcs`、`.settings`。关闭、加减和方向箭头等辅助操作使用 `.neutral`。警告和危险状态分别使用 `.warning`、`.danger`。选中底色统一使用 `canvas.colors().selected`。`focus` 用于中性描边与拖放目标。

工具按钮、分段选择器、菜单、状态栏和设置项会读取默认分组。图形在不同场景下另有用途时，可以按当前操作指定颜色组。例如，准星通常表示构建目标，在 Git 分支图中也能表示查找提交。

```zig
try canvas.flatToolGroup(box, action, .crosshair, "定位当前提交", false, .search);
try canvas.icon(tab, .log, 16, canvas.list.theme.iconGroupColor(.vcs));
```

ZSS 同时保存两种底色。浅色主题优先使用 `background-light`，未指定时沿用 `background`。切换主题无需重新解析文件或重建控件树。

```css
#editor {
    material: flat;
    background: #101114;
    background-light: #fafbfd;
}
```

保留式布局中的 `material: chrome` 让标题栏、标签栏和状态栏随渲染风格切换。`material: panel` 让正文保持不透明，只在磨砂风格下叠加颗粒。显式指定 `flat`、`mica` 或 `matte` 仍可单独控制某个表面。弹窗调用 `canvas.popup(bounds)`，菜单调用 `canvas.menuSurface(bounds, 5)`，共用 [rectangle.zig](src/shaders/rectangle.zig) 的投影与边框。

[Win32 外观](src/win/appearance.zig) 缓存强调色和窗口在显示器上的位置。[云母着色器](src/shaders/mica.zig) 在整个窗口共用[低频色彩分布](src/shaders/mica_field.zig)，为两种底色分别控制亮度与色彩强度。

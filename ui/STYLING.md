# 主题与 ZSS

[Appearance](src/appearance.zig) 描述一次绘制使用的明暗配色、渲染风格和覆盖规则。控件树、直接绘制的控件和浮窗都读取这套接口。不同窗口可以使用不同的样式表。语言仍由全局 `UI.i18n` 控制。

## 在一个窗口中使用

```zig
const UI = @import("zide_ui");

var diagnostic: UI.Style.Diagnostic = undefined;
var sheet = try UI.Style.compile(allocator, source, &diagnostic);
defer sheet.deinit(allocator);

surface.list.setAppearance(.{
    .theme = .dark,
    .render_style = .matte,
    .sheet = &sheet,
});
```

在 `surface.begin` 前设置外观。`UI.Style.compile` 用于只有组件规则的 ZSS 文本。它只在加载时解析名称和颜色，返回的 `Sheet` 拥有编译后的规则。源文本可以立即释放。`setAppearance` 借用样式表、可选的 `palette` 和 `overrides`，这些数据要覆盖使用它们的绘制周期。不要对同一个 `Sheet` 的多个副本分别调用 `deinit`。

[独立示例](examples/gallery/main.zig) 把 [gallery.zss](examples/gallery/gallery.zss) 嵌入程序。在应用中可以自行读取外部文件，编译成功后替换样式表。将 `theme` 改为 `.light` 时会读取对应的浅色值，无需重建控件或解析文件。

## 给组件设置样式

```css
@palette {
    ink: #e7e7e9;
    ink-light: #202124;
    focus: #bcbcb8;
    focus-light: #585854;
}

@button {
    border-radius: 5dp;
    font-size: 13dp;
}
@dropdown {
    extends: @button;
}
@dropdown.matte:open {
    background: #3a3a37;
    background-light: #ebebe8;
}
@toggle-group.matte {
    background: #1b1b19;
    background-light: #dadad7;
}
@segment.matte:selected {
    background: #52524e;
    background-light: #f7f7f4;
    intensity: 0.91;
}
@menu-item:hover {
    border-radius: 3dp;
}
```

选择器的写法为 `@角色.风格:状态`。风格和状态都可以省略。角色用短横线连接，Zig 枚举中对应下划线。`@palette` 接受 [Palette](src/theme.zig) 的颜色字段，如 `ink`、`sub`、`field`、`menu-selection` 和 `focus`。它不接受风格和状态。宿主传入完整的 `Appearance.palette` 时优先使用宿主配色。

| 用途 | 角色 |
| --- | --- |
| 窗口与容器 | `chrome`、`panel`、`toolbar`、`sidebar`、`footer`、`card`、`badge` |
| 弹出内容和列表 | `dialog`、`popup`、`menu`、`menu-item`、`list-item`、`selection` |
| 按钮与按键 | `button`、`primary-button`、`danger-button`、`tool-button`、`tool-hover`、`key`、`compact-key` |
| 表单 | `field`、`dropdown`、`toggle-group`、`segment`、`toggle`、`indicator`、`knob`、`rail`、`progress` |
| 推子与旋钮 | `fader`、`grip`、`dial`、`dial-tick` |
| 内容 | `chart`、`graph`、`terminal`、`swatch`、`picker`、`hint` |

- `matte` 使用固定在屏幕像素上的颗粒与低浮雕控件。`mica` 给窗口栏加入色调，正文保持不透明。`minimal` 默认使用扁平控件。
- `background`、`color`、`border-color` 使用 `#RRGGBB`，各自可加 `-light`。`border-radius` 的单位是 `dp`，零可以写成 `0`。`intensity` 为 0 到 1，控制材质的颗粒或浮雕强度。
- `font-size` 可设为 `1dp` 到 `256dp`，用于按钮、按键、输入框、选项、开关标签和滑块读数。控件会使用该字号测量文字，固定行高和点击区域保持原值。较大的字号需要配合调整布局高度。
- 组件的 `material` 可选 `flat`、`matte`、`lit`、`satin`、`metal`。只有 `@chrome` 可以显式使用 `mica` 或 `mica-alt`。保留预设按钮的凹凸效果时，只改颜色、半径和强度即可。
- 每个角色只使用实际绘制的属性。例如 `graph` 的 `border-color` 控制网格线，`menu-item` 的悬浮背景随指针滑动。`toggle-group` 管底槽，`segment:selected` 管单选时移动的按钮和多选时的选中项。`dropdown` 管收起和展开的触发器，`menu` 管弹出面板。
- `fader` 管推子轨道，`grip` 管带凹纹的推柄。`dial` 管旋钮本体和指针，`dial-tick:selected` 管已点亮的刻度。普通滑块的滑钮仍使用 `knob`。
- `button-style: flat;` 或 `button-style: tactile;` 可放在 `#控件名` 规则中。宿主直接调用 `c.flatTool` 时保持扁平。快捷键帽仍单独使用 `key` 和 `compact-key`。

## 继承与覆盖顺序

1. 控件先取得当前明暗配色和材质预设的默认值，以及从父级传下来的字号和文字颜色。下面的组件规则可以覆盖这些文字属性。
2. `extends: @其他角色;` 引用其他角色在表中声明的属性。只继承写出来的值，保留当前控件的预设几何形状和交互。允许前向引用。`extends` 只能出现在无状态、无风格限定的基础角色上。
3. 再应用当前角色的规则。同一角色依次处理基础、`selected`、`open`、`hover`、`focus`、`pressed`、`invalid`、`disabled`。同一状态下，指定风格的规则优先。相同优先级时后写的属性生效。禁用时忽略悬浮、按下和焦点。
4. 可以在 Zig 中传入 `Appearance.overrides` 作为按顺序执行的局部覆盖。保留式控件的单个 ID 样式优先级更高。调用方明确指定的绘制参数只影响该控件。

```zig
const custom = [_]UI.Appearance.Rule{
    .{ .role = .segment, .when = .selected, .preset = .matte,
       .patch = .{ .background = UI.controls.rgb(0x52524e), .intensity = 0.85 } },
};
var view = surface.list.appearance();
view.overrides = &custom;
surface.list.setAppearance(view);
```

自定义控件可用 `c.style(.card)` 取得常态，或调用 `c.resolve(.card, .{ .focused = has_focus })`。用 `c.paintStyle(bounds, style, 4)` 画底色，或用 `UI.controls.Surface.frameStyle(c, bounds, style, 4)` 画带边框的表面。最后一个参数是样式没有指定圆角时的默认半径。

## 结合保留式布局

```css
#root {
    color: #dddddb;
    color-light: #282826;
    font-size: 13dp;
    button-style: tactile;
}
#inspector {
    material: panel;
    background: #1b1b1c;
    background-light: #f6f8fc;
    border-radius: 4dp;
}
#output {
    extends: #inspector;
    background: #171718;
    background-light: #f8f9fc;
}
```

`UI.Style.apply(&context, &targets, source, &diagnostic)` 可同时解析 `#控件名` 和 `@角色`。控件树沿父子关系传递文字颜色、字号和按钮风格。布局和背景只在同类型 ID 之间显式使用 `extends: #名称;` 时复用。子级写了通用颜色后，父级的浅色变体不会覆盖它。`material: chrome` 和 `material: panel` 分别选择窗口栏和正文的预设材质。

`context.paint` 会在绘制树时临时使用它的样式表。若同一个窗口还直接绘制工具栏、菜单等控件，在开始绘制时给 `setAppearance` 传入 `.sheet = &context.sheet`。

当容器中的内容由宿主绘制时，`style.scope(canvas)` 会返回继承该容器文字属性和按钮风格的画布。下拉菜单沿用触发控件的文字属性，再应用 `@menu-item` 规则。独立对话框通过 `host.appearance` 接收窗口的完整外观。

Zide 的面板可用 `#editor`、`#inspector` 等 ID 设置独立底色和圆角。面板没有设置圆角时，外轮廓沿用 `#dock-tabs` 的值。为使窗口各栏的磨砂底色一致，`material: chrome` 在磨砂预设下只读取 `@chrome.matte` 的统一色调。其他预设可以分别使用各栏的 ID 底色。

所有规则都成功解析后才更新控件树。删除属性后会重新使用默认值。未知角色、不适用的属性、循环继承或越界数值会返回 `error.InvalidStylesheet`。用 `diagnostic.line`、`diagnostic.column`、`diagnostic.message` 显示错误，旧样式仍然可用。

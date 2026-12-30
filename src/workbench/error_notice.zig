//! Translate command failures into localized history entries. The workbench
//! decides which window presents an entry. This module has no window state.
const translate = @import("../strings.zig").tr;
const std = @import("std");
const messages = @import("../strings.zig").catalog;
const History = @import("zide_ui").components.Notifications;
const Message = History.Message;

fn info(history: *History, comptime source: []const u8) *const Message {
    return history.pushText(false, messages.messageOrSource(source));
}
fn failure(history: *History, comptime source: []const u8) *const Message {
    return history.pushText(true, messages.messageOrSource(source));
}
fn detail(history: *History, comptime source: []const u8, err: anyerror) *const Message {
    return history.pushLocalized(true, messages.messageOrSource(source), .{@errorName(err)});
}

pub fn push(history: *History, err: anyerror) *const Message {
    return switch (err) {
        error.InvalidLanguageSettings => failure(history, "语言配置无效，请检查 languages.json"),
        error.InvalidFormatterSettings, error.InvalidIndentation => failure(history, "格式化配置无效，请检查 formatters.json"),
        error.InvalidFormatterOptions, error.DuplicateFormatterOption => failure(history, "请输入有效的 JSON 对象，不要重复设置标准缩进或换行选项"),
        error.InvalidFormatterPath => failure(history, "请选择本机绝对路径，格式化程序必须是 .exe 文件"),
        error.UnsupportedLanguage, error.LanguageUnavailable => info(history, "当前文档无法使用语言服务，请在语言配置中选择其他格式化器"),
        error.InvalidLanguagePath => failure(history, "请选择有效的本机路径"),
        error.DuplicateLanguagePath => info(history, "路径已在列表中"),
        error.InvalidLanguageExecutable => failure(history, "请选择 .exe 可执行文件"),
        error.InvalidNodeTool => failure(history, "请选择 Node.js 入口脚本"),
        error.InvalidDotnetTool => failure(history, "请选择 .NET 的 .dll 或 .exe 文件"),
        error.InvalidToolchainHome => failure(history, "目录中找不到对应工具，请选择安装根目录"),
        error.MissingToolchainProgram => failure(history, "找不到已配置的工具，请检查语言配置中的工具链"),
        error.InvalidDebugTarget => failure(history, "请选择有效的本地 .exe 或调试配置"),
        error.RemoteDebugUnsupported => info(history, "LLDB 调试仅支持本地工作区"),
        error.InvalidBreakpoint => info(history, "请先保存本地源文件再添加断点"),
        error.LldbNotFound, error.InvalidLldbPath => failure(history, "未找到 LLDB，请运行 tools/install-lldb.ps1 或设置 ZIDE_LLDB_DAP"),
        error.InvalidJavaRuntime => failure(history, "请选择包含 bin/java.exe 和 release 的 JDK 根目录"),
        error.InvalidJavaLibrary => failure(history, "请选择 .jar 文件"),
        error.InvalidZigLibrary => failure(history, "所选目录中找不到 std/std.zig"),
        error.InvalidSyntaxColor => failure(history, "请输入三位或六位十六进制颜色"),
        error.FontUnavailable => failure(history, "找不到所选字体，已保留原字体"),
        error.WslDisconnected, error.MissingWslAgent => failure(history, "WSL 无法读取目录，请检查发行版和挂载路径"),
        error.UnsupportedWslOperation => info(history, "WSL 连接不支持 SSH 端口转发"),
        error.RemoteRequired => info(history, "请先在远程中心打开 SSH / WSL 工作层"),
        error.RemoteLayerOnly => info(history, "远程层使用独立根目录，本地文件夹请在新层打开"),
        error.RemoteOffline => failure(history, "远程连接不可用，草稿已保留。请在远程中心重连"),
        error.RemoteWriteInterrupted => failure(history, "连接中断，写入未确认。草稿已保留，请重连并核对服务器文件"),
        error.RemoteLayerInactive => info(history, "请切换到对应远程工作层，为草稿选择保存位置"),
        error.InvalidTunnel, error.DuplicateTunnel => failure(history, "请检查转发格式及监听端口是否重复"),
        error.InvalidProxy, error.InvalidEndpoint, error.DuplicateProxy => failure(history, "请检查代理名称、协议和端口，密码存入 Windows 凭据管理器"),
        error.DuplicateProfile => failure(history, "连接已存在，可在 remotes.json 中设置不同名称"),
        error.AgentRequired => info(history, "远端性能数据需要连接 Agent"),
        error.ConfigOpen => info(history, "请先保存并关闭 remotes.json，再重新载入 SSH 配置"),
        error.RemoteBusy, error.RemoteSavePending => info(history, "远程操作尚未完成，请稍后重试"),
        error.RemoteDisconnected, error.RemoteTimeout => failure(history, "SSH 连接中断，请用交互终端确认主机指纹、密钥和服务配置"),
        error.InvalidRemoteConfig, error.InvalidProfile, error.UnknownProxy, error.ConflictingProxies => detail(history, "请检查 remotes.json 的连接和代理设置   {s}", err),
        error.InvalidRemotePath, error.OutsideRemoteRoot => failure(history, "远程路径无效，请使用 / 分隔且不要越出项目根目录"),
        error.FileChanged => failure(history, "文件已被其他程序修改，未覆盖。请另存为新文件或重新打开"),
        error.PathAlreadyExists => failure(history, "文件已存在，请使用其他名称"),
        error.SelectRemoteFile => info(history, "请在文件浏览器单击选择一个远程文件"),
        error.RemoteFileOpen, error.FileOpenInEditor => info(history, "请先关闭该文件的编辑标签"),
        error.RemoteZigRequired => info(history, "请打开远程 Zig 文件"),
        error.NoDefinition => info(history, "ZLS 未找到定义"),
        error.LanguageServerUnavailable => failure(history, "请确认远端已安装与 Zig 版本匹配的 ZLS"),
        error.AtomicReplaceUnavailable => failure(history, "服务器不支持原子替换，请使用另存为或 Agent"),
        error.UnsupportedFileFormat => failure(history, "不支持的格式"),
        error.ImageTooLarge => failure(history, "图片过大，无法安全预览"),
        error.BinaryTooLarge => failure(history, "二进制文件超出 128 MiB 编辑上限"),
        error.ReadOnlyImage => info(history, "图片以只读方式打开"),
        error.ReadOnlyRemoteFile => info(history, "远程二进制文件仅支持查看"),
        error.NotUtf8Text => failure(history, "仅支持 UTF-8 文本"),
        error.FileTooLarge, error.StreamTooLong => failure(history, "文件超出 4 MiB 编辑上限"),
        error.NoClipboardText => failure(history, "剪贴板中没有文本"),
        error.BuildInProgress, error.DiscoveryInProgress => failure(history, "请等待当前任务完成"),
        error.InvalidBuildSettings => failure(history, "构建配置无效，请检查 .zide 中的配置文件"),
        error.ConfigureProjectFirst, error.NoCodeModel => failure(history, "请先配置并读取目标"),
        error.NoTestTasks => info(history, "没有可用的测试任务"),
        error.NoBuildEntry => info(history, "请先选择构建入口和目标"),
        error.MissingBuildEntry => failure(history, "找不到配置关联的构建入口，请重新扫描或添加该入口"),
        error.TargetNotFound => failure(history, "关联的目标或用例已不存在，请重新选择"),
        error.AmbiguousTest => failure(history, "有多个同名用例，请从测试列表重新选择"),
        error.ConfigurationChanged => failure(history, "配置已更改，请重新选择"),
        error.PresetRequiresSourceDirectory => failure(history, "CTest 预设需要在源码目录执行，请清空自定义工作目录"),
        error.SelectTest => info(history, "请选择可运行的测试"),
        error.SelectSingleTest => info(history, "调试时请选择单个测试用例"),
        error.TestDisabled => info(history, "该测试已禁用"),
        error.NoAssociatedBuild => info(history, "当前目标没有对应的构建任务，请在配置中指定构建目标"),
        error.NotDebuggable => info(history, "该目标无法直接调试，请在配置中指定本地可执行文件"),
        error.NoGeneratorTargets => info(history, "请重新读取生成器目标"),
        error.InvalidEnvironment => failure(history, "环境变量应为 名称=值，多项用分号分隔"),
        error.MissingCommand => failure(history, "未设置对应的命令"),
        error.BuildTargetFirst => failure(history, "可执行文件不存在，请先构建该目标"),
        error.NotExecutableTarget, error.SelectExecutable => failure(history, "请选择可执行目标"),
        error.LocalBuildOnly => info(history, "构建入口仅支持本地工作区"),
        error.TargetDiscoveryFailed => failure(history, "读取列表失败，请查看输出"),
        error.LayerLimit => failure(history, "最多同时打开 8 个工作层"),
        error.ViewLimit => failure(history, "每层最多创建 9 个视图"),
        error.LastView => info(history, "当前工作层需要保留一个视图"),
        error.InvalidViewName => failure(history, "请输入有效的视图名称，最多 72 字节"),
        error.FolderAlreadyAdded => info(history, "所选文件夹已在当前工作区中"),
        error.LastWorkspaceFolder => failure(history, "请至少保留一个工作区文件夹"),
        error.SelectWorkspaceFolder => failure(history, "请先在文件浏览器选择要移除的文件夹"),
        error.InvalidLayout => failure(history, "布局文件无效，已保留当前布局"),
        error.MissingStateDirectory => failure(history, "请在「缓存」面板选择可写的数据目录"),
        error.DataPathNotWritable => failure(history, "无法写入所选目录，已保留原位置"),
        error.InvalidTargetPreferences => failure(history, "目标目录中的 preferences.json 无效，已保留原位置"),
        error.InvalidDataPath => failure(history, "数据目录无效，请选择其他文件夹"),
        error.InvalidPreferences => failure(history, "偏好设置无效，已使用默认设置"),
        error.InvalidWorkspace, error.EmptyWorkspace => failure(history, "工作区文件无效或没有文件夹"),
        error.InvalidWorkspaceFolder => failure(history, "请选择可访问的文件夹"),
        error.InvalidWorkspaceName => failure(history, "请使用 .zide-workspace 文件名"),
        error.TerminalInputFull => failure(history, "终端输入较长，请分段粘贴或稍后重试"),
        error.TerminalClosed => failure(history, "终端已退出，按回车可重新启动"),
        error.TerminalConsole, error.TerminalLaunch, error.TerminalPipe, error.TerminalAttributes, error.TerminalShell => detail(history, "终端启动失败   {s}", err),
        else => detail(history, "操作失败   {s}", err),
    };
}

test "command errors distinguish guidance from failures and preserve unexpected error names" {
    var history: History = .{};
    try std.testing.expect(!push(&history, error.NoBuildEntry).failed);
    try std.testing.expect(push(&history, error.InvalidLanguageSettings).failed);
    const unsupported = push(&history, error.UnsupportedFileFormat);
    try std.testing.expect(unsupported.failed);
    try std.testing.expectEqualStrings(translate(.unsupported_format), unsupported.text());
    const unknown = push(&history, error.UnexpectedCommandError);
    try std.testing.expect(unknown.failed);
    try std.testing.expect(std.mem.find(u8, unknown.text(), "UnexpectedCommandError") != null);
}

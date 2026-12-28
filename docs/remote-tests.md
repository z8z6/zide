# 远程开发验证

普通 `zig build test` 和 `zig build smoke` 不需要 SSH 服务，也不选择个人 SSH 主机。另有两项显式启用的联调，运行前请准备独立的 WSL 测试工作区。不要把 `probe` 和 `jump` 指向生产主机。

## 单独验证路径选择

`zig build smoke-dialogs -Doptimize=fast` 使用测试快照来验证 Agent 目录和大小写不同的文件名。若已安装 WSL 和 OpenSSH 的 SFTP 子系统，还可传入 WSL 内的 `sftp-server` 路径。以下命令适用于安装到 `/usr/lib/ssh` 的发行版。

```powershell
zig build smoke-dialogs -Dwsl-sftp=/usr/lib/ssh/sftp-server -Doptimize=fast
```

测试通过子进程管道以只读模式运行 SFTP，只浏览当前项目下的测试目录。要求当前盘按 WSL 默认规则挂载到 `/mnt/<盘符>`。无需 SSH 守护进程、密钥或网络监听端口。此测试覆盖协议和自绘选择器，SSH 登录与转发由下方集成测试覆盖。

## 准备条件

- Windows 端使用本机 OpenSSH 客户端和正常的 Zig、Vulkan 构建环境。WSL 端使用 Linux x86_64、OpenSSH 服务、Zig 0.17.1 和兼容的 ZLS。用独立的非 root 测试账号。测试不会替你修改系统 SSH 配置。
- 测试 SSH 服务只需监听回环地址 `127.0.0.1:48222`，允许 SFTP、交互终端和公钥认证。启用 TCP 转发，允许访问 `127.0.0.1:48222`，允许反向转发在 `127.0.0.1:28325` 监听。关闭 GatewayPorts、密码认证和 Agent 转发。主机上需要启用 WSL 的 localhost 转发。Windows 侧的 `28323` 和 `28324` 必须空闲且可绑定。请勿同时执行两个远程测试，它们共用测试转发端口。
- 本地创建 `.zig-cache/remote-check/ssh_config`，用实际测试用户名、临时身份文件及已核验的专用 known_hosts 路径替换示例。两个别名可以指向同一个临时端点。请不要关闭主机密钥校验。

```sshconfig
Host probe jump
    HostName 127.0.0.1
    Port 48222
    User testuser
    IdentityFile "C:/path/to/fixture/test-key"
    UserKnownHostsFile "C:/path/to/fixture/known_hosts"
    IdentitiesOnly yes
    BatchMode yes
    StrictHostKeyChecking yes
    ForwardAgent no
    ConnectTimeout 6
```

在 Windows 的项目根目录执行 `zig build agents -Doptimize=fast`。把 `zig-out/bin/zide-agent-linux-x86_64` 放入测试端点的隔离 PATH，命名为 `zide-agent` 并授予执行权限。确认以下命令可找到三个程序。

```powershell
ssh -F .zig-cache/remote-check/ssh_config probe 'command -v zide-agent && zig version && zls --version'
```

## 建立一次性项目

在 WSL 的测试账号下执行下列代码，将最后一行打印的路径留作 `-Dtest-root` 参数。两个文件名故意只相差大小写。请使用 Linux 原生文件系统，以便区分它们。

```sh
set -eu
root="$(mktemp -d /tmp/zide-check.XXXXXXXX)/project"
mkdir -p "$root/src"
cat > "$root/src/main.zig" <<'EOF'
const std = @import("std");
pub fn main() void { std.debug.print("zide\n", .{}); }
EOF
printf 'case-sensitive fixture\n' > "$root/src/Main.zig"
cat > "$root/build.zig" <<'EOF'
const std = @import("std");
pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "remote-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = .debug,
        }),
    });
    b.installArtifact(exe);
}
EOF
printf '%s\n' "$root"
```

## 在 Windows 端运行

```powershell
$root = '/tmp/zide-check.XXXXXXXX/project'  # 使用上一段输出
zig build test-remote "-Dtest-root=$root" -Doptimize=fast
zig build smoke-remote "-Dtest-root=$root" -Doptimize=fast
```

| 测试 | 覆盖 |
| --- | --- |
| `test-remote` | SFTP 与 Agent 文件操作、100 KB 传输、UTF-8、保存冲突、增量索引、远端检查和构建、真实 ZLS、主动作废连接后自动重连、拒绝重放写入、三种转发、SOCKS5 代理程序和 ProxyJump |
| `smoke-remote` | 通过应用自己的窗口事件操作远程中心、保存与重开、保存过程中继续编辑、切换标签、SSH 终端、补全和定义、构建、搜索、断线保留草稿、端口和性能曲线 |

两项测试强制使用 `.zig-cache/remote-check` 下的配置与状态，生成随机文件名。窗口测试会重建该目录中 `window/config/remotes.json`，并把本程序绘制的帧写入 `.zig-cache/proofs/remote-*.bmp`。测试结束后关闭专用 SSH 服务，清理自行创建的临时项目、测试密钥和测试配置。

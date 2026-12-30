# 在 Zide 中远程开发

## 本机 WSL

1. 按 `Ctrl + Alt + R` 打开远程中心。Zide 会在后台列出本机已安装的 WSL 发行版。安装新发行版后，点击刷新。
2. 双击标有 **WSL** 的发行版，选择 Linux 项目目录。也可以用 `Ctrl + L` 输入路径，例如 `/home/dev/my project`。在项目层中新建终端会进入该目录。
3. 快速连接和添加连接均可输入 `wsl://Ubuntu/home/dev/my project`。将 Ubuntu 换成实际发行版名称。省略路径时打开该发行版的终端。

请将 `zide-agent-linux-x86_64` 保留在 `zide.exe` 旁边。发行版需要能挂载该 Windows 目录并运行其中的 x86-64 Linux 程序。Zide 使用默认 Linux 用户，通过标准输入输出浏览、读写和搜索文件，无需 SSH 服务、代理或端口转发。Zig 构建和 ZLS 分别使用发行版内可用的 `zig` 和 `zls`。

## 第一次连接 SSH

1. 使用 Windows 版 Zide。确认本机的 `%SystemRoot%\System32\OpenSSH\ssh.exe` 可用。安装版需保留 `zide.exe`、`zide-proxy.exe` 和 `layouts`。运行源码可用 `zig build run`。
2. 按 `Ctrl + Alt + R`，或点左下角服务器图标，打开可停靠的远程中心。面板中的“连接”列出保存的连接和 `%USERPROFILE%\.ssh\config` 主文件的具体 Host 别名。通配符和 Include 文件中的别名可以手动输入，实际连接参数交给 OpenSSH 解析。
3. 首次连到陌生主机前，向管理员核实主机指纹。点连接行的终端图标，或用顶部播放按钮输入 `dev@host:22`，在交互终端完成确认。不要把密码粘贴进快速连接框。文件、构建、ZLS 和转发通道使用严格主机校验和非交互认证，需要已知主机和无需弹出密码提示的密钥或 ssh-agent。
4. 点文件夹图标。已配置根目录的连接会直接打开，其他连接可在自绘窗口浏览远程目录，或按 `Ctrl + L` 输入 `/home/dev/project` 后点「打开」。也可以直接用快速连接输入 `dev@host:22 /home/dev/project`。路径包含空格时照常输入，不加引号。使用 IPv6 时写作 `dev@[::1]:2222 /work`。顶栏加号会把连接保存到本机。
5. 连接成功后可在下方文件浏览器打开文件，用 `F9` 在本地和远程工作层间切换。同层的视图共享连接和打开的文档。每个远程层对应一个远程根目录，另一个根目录可开新层。本地的多文件夹工作区保持独立。

双击 Shift 后可以按主机别名或连接名查找。`Ctrl + Shift + P` 打开的命令面板支持输入“远程”、`remote` 或 `SSH`。查看连接状态可点底栏服务器图标。默认 SFTP 模式对端只需要 SSH 和 SFTP 子系统。打开文件不会自动安装程序、启动构建或开启端口。

## 操作

| 操作 | 方法 |
| --- | --- |
| 浏览和打开 | `Ctrl + P` 在索引里筛选，`Ctrl + O` 打开远程文件选择器。可双击文件，或在文件名栏输入项目内的绝对路径或相对当前目录的路径 |
| 新建、保存、另存 | `Ctrl + N`、`Ctrl + S`、`Ctrl + Shift + S`。首次保存和另存为在选择器中指定已有目录和文件名。另存到其他文件名时只允许新建，避免覆盖未经核对的远端内容 |
| 新建目录、改名、删除 | 文件浏览器工具栏或命令面板。改名或删除前关闭文件并单击选中，删除需要确认 |
| 查找当前文件 | `Ctrl + F` |
| 搜索远端内容 | `Ctrl + Shift + F`。区分大小写，点“结果”中的行打开并定位 |
| 新建 SSH 终端 | 远程中心的终端图标，或在远程层按 Ctrl + Shift + 反引号。CMD 按钮始终启动本机终端 |
| 编译与检查 | `Ctrl + Shift + B` 在远端根目录执行 `zig build --summary all`，`Ctrl + F7` 对已保存的 Zig 文件执行 `zig ast-check` |
| 补全和定义 | 远端安装匹配的 ZLS 后按 `Ctrl + Space` 或 `F12`。方向键选择，Tab 或 Enter 接受，Esc 关闭 |
| 中断、断开、重连 | 命令面板中选择“停止远程构建”“断开文件连接和转发”或“重新连接远程工作层” |
| 远端资源曲线 | Agent 模式下点远程中心的 CPU 和 RAM 数值，或使用命令“切换标题栏本机与远程性能曲线”。`SSH` 标记表示远端整机数据。性能监控面板始终统计本机编辑器 |

文件选择器右上角显示 SSH 连接名，浏览时不出示本机盘符。SFTP 模式按需读取单个目录，按 `Ctrl + H` 可查看点文件。Agent 模式使用当前项目的索引快照，未列出的文件仍可在文件名栏直接输入路径。项目内禁止通过 `..` 越过根目录。

在远程层按 `Ctrl + Alt + O` 可在同一主机上选择新项目。该窗口会尝试用 SFTP 浏览主机目录。如果只有 Agent 或需要切换 Windows 盘符，在地址栏输入绝对路径并按 `Ctrl + Enter`，例如 `D:/work/demo`。本地工作区清单和数据目录始终在标有「本机」的窗口选择。

构建和搜索读取服务器上已保存的内容。ZLS 在第一次请求时通过独立 SSH 通道启动，按需同步当前文档的未保存文本。跳转限制在当前项目内部。补全只应用用户选择的文本，不运行语言服务器返回的命令。远程构建及语言工具可能处理项目代码，请在可信工作区使用。停止构建会关闭本机的 SSH 进程，不能保证服务器上已脱离该会话的进程退出。

远程 Zig 文件立即使用本地基础高亮。通过补全或定义跳转同步当前版本后，如果 ZLS 支持语义高亮，Zide 会复用已有通道查询这一版代码的符号分类。后台着色请求不会单独建立 SSH 连接或上传未同步的修改。

## 本机连接配置

远程中心右上角的齿轮打开当前数据目录的 `config/remotes.json`，默认在 `zide.exe` 旁的 `data/config` 下。更改数据目录请在「设置 → 缓存与数据目录」中操作。`ZIDE_STATE` 可指定默认数据目录，`ZIDE_SSH_CONFIG` 可以指定独立 OpenSSH 配置。配置用 UTF-8 JSON，修改后保存，再点右上角刷新。语法错误或重复名称会阻止载入，仍可使用上一次有效的列表。通过面板写入前先关闭已打开的配置文件。已打开的层保留创建时的连接参数，修改连接、代理或常驻转发规则后请新开工作层。SSH 自己的配置文件仍由 SSH 在启动进程时读取。

以下示例中 `build-box`、`bastion` 等均需替换为自己的地址或别名。连接名唯一，主机名和端口分开写，`identity` 是本机私钥的绝对路径，可省略并使用 OpenSSH 配置。

```json
{
  "version": 1,
  "default_proxy": "direct",
  "proxies": [
    { "id": "office", "type": "socks5", "host": "127.0.0.1", "port": 1080 },
    { "id": "gateway", "type": "http", "host": "proxy.example.org", "port": 3128, "credentials": true }
  ],
  "workspace_proxies": [
    { "workspace": "/srv/projects/demo", "proxy": "office" }
  ],
  "connections": [
    {
      "name": "Linux Demo",
      "host": "build-box",
      "user": "dev",
      "port": 22,
      "workspace": "/srv/projects/demo",
      "mode": "agent",
      "agent": "/home/dev/.local/bin/zide-agent",
      "zls": "/home/dev/.local/bin/zls",
      "forwards": [
        { "type": "local", "port": 8080, "host": "127.0.0.1", "target": 3000 },
        { "type": "remote", "port": 9090, "host": "127.0.0.1", "target": 9000 },
        { "type": "dynamic", "port": 1088 }
      ]
    },
    {
      "name": "Staging",
      "host": "stage",
      "jump": "dev@bastion:22",
      "workspace": "/srv/stage"
    },
    {
      "name": "Windows",
      "host": "win-dev",
      "platform": "windows",
      "workspace": "D:/src/demo",
      "proxy": "system"
    }
  ]
}
```

- `mode` 默认为 `sftp`。远端路径统一使用正斜杠，根目录以外的路径末尾不加斜杠。Windows 对端使用 `"platform": "windows"`。省略 `workspace` 时可以只开终端，点文件夹图标时再指定目录。
- 显式的 `jump` 与 `proxy` 二选一。没有显式设置时，按远程根路径精确匹配 `workspace_proxies`，其次使用 `default_proxy`。未设置默认值时跟随 OpenSSH。`direct` 指定直连，`system` 由 WinHTTP 解析当前用户的代理设置和绕过列表。这些选项只影响 Zide 建立的 SSH 通道。
- 在“代理”页点加号，输入 `office socks5 127.0.0.1:1080` 或 `gateway http proxy.example.org:3128 cred`，然后单击列表项选择默认路由。`cred` 等同于 `"credentials": true`。
- 需要代理认证时，在 Windows 凭据管理器中添加普通凭据。目标名按协议和地址填写，例如 `Zide/proxy/http/proxy.example.org:3128` 或 `Zide/proxy/socks5/127.0.0.1:1080`。用户名和密码由桥接进程按需读取。配置文件不接受密码字段。HTTP CONNECT 的 Basic 和 SOCKS5 用户名密码认证在到达代理前没有额外的 TLS 保护，只在可信链路使用。
- “端口”页可单击规则独立启停。加号接受 `L 8080 localhost:3000`、`R 9090 localhost:9000` 或 `D 1088`。这里添加的规则只在本层保留。持久规则写入 `forwards`，仍需手动启动。Zide 请求在 `127.0.0.1` 监听。反向转发的最终绑定由 SSH 服务器的 GatewayPorts 策略决定。运行状态表示转发进程仍在运行，访问目标服务还需要对应的服务和服务器授权。

## 选择并部署 Agent

`zig build agents -Doptimize=fast` 在 `zig-out/bin` 生成 Linux x86_64 和 Windows x86_64 的两个程序。默认完整构建也会生成它们。将与对端匹配的程序复制到自己的服务器，Linux 文件需要执行权限。以下示例假定目标目录已存在，使用已核验的 OpenSSH 别名。

```powershell
scp .\zig-out\bin\zide-agent-linux-x86_64 build-box:/home/dev/.local/bin/zide-agent
ssh build-box "chmod 700 /home/dev/.local/bin/zide-agent"
```

在连接里设置 `"mode": "agent"` 和 `"agent": "/home/dev/.local/bin/zide-agent"`，再新开工作层。Windows 版可使用 `C:/Tools/zide-agent.exe`。工具路径仅接受字母、数字、斜杠、点、下划线、连字符和 Windows 盘符。也可以用远端 PATH 中的命令名，默认是 `zide-agent` 和 `zls`。SSH 非交互环境的 PATH 可能与登录终端不同。

Agent 按连接以 `--stdio` 方式启动，没有额外监听端口。它用带版本与长度的消息交换目录索引差量、文本补丁、搜索结果和整机性能样本。文件修改由共同前后缀确定替换区间，提交前校验原内容摘要。空闲时大约每 2 秒采样一次、每 10 秒刷新一次索引。SFTP 模式可手动刷新，搜索会将候选文本经 SSH 读回内存。两种模式均可单独使用 ZLS。

## 文件与连接边界

- 每层保留一个有序文件队列。打开文件后原始字节、草稿及撤销历史保存在当前进程内存。断线时可继续编辑。关闭工作层或退出程序前需要保存，草稿没有跨重启的磁盘备份。
- 保存先写同目录临时文件，再比较远端当前内容与上次读取的版本。检测到冲突时停止替换，可另存新文件，或保留草稿后重新打开。比较和替换之间存在很短的并发窗口，不提供多用户事务锁。SFTP 覆盖已有文件需要服务器支持 `posix-rename@openssh.com`。符号链接不参与目录遍历。替换会创建新文件，特殊 ACL、扩展属性及硬链接关系不保证保留。
- 回执只确认提交时的版本。等待保存期间继续输入仍显示未保存。写操作未完成时不能断开或关闭对应文档。若关闭时选了保存，请等待确认后再关闭。遇到传输中断会按退避策略尝试重连，最多四次。写入不会自动重放，写入结果不明时先核对远端内容。手动断开会停止转发及远程构建，独立的交互终端保留，关闭所属层会一并释放。
- 单个文件限 4 MiB UTF-8 文本。目录扫描最多 4096 项，深度上限 12，路径总量上限 2 MiB。忽略隐藏项、常见构建目录和未收录的扩展名。可用 `Ctrl + O` 手动打开未列出的文本文件。搜索最多读取 64 MiB 并返回 128 个匹配行，遇到限制会显示部分结果。
- 若连接失败，先用同一条目的终端确认主机指纹、登录方式和访问权限，再检查根目录、Agent 可执行路径或 SFTP 子系统。转发启动失败时检查本地端口是否占用或受系统保留，并检查服务端转发权限。

实现入口见 [连接参数](../src/remote/ssh.zig)、[代理桥接](../src/bridge.zig)、[工作区后端](../src/workspace/backend.zig)、[后台任务](../src/workspace/remote.zig)、[Agent](../src/agent_main.zig) 和 [远程中心](../src/workbench/remote/hub.zig)。联调方法见 [WSL 验证](remote-tests.md)。

协议参考包括 [OpenSSH 客户端配置](https://man.openbsd.org/ssh_config)、[OpenSSH 服务端配置](https://man.openbsd.org/sshd_config)、[WinHTTP 用户代理设置](https://learn.microsoft.com/windows/win32/api/winhttp/nf-winhttp-winhttpgetieproxyconfigforcurrentuser)、[SOCKS5](https://www.rfc-editor.org/rfc/rfc1928)、[用户名密码子协议](https://www.rfc-editor.org/rfc/rfc1929) 和 [LSP 3.17](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/)。

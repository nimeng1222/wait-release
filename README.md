# Wait Monitor Release

Wait Monitor 是一个轻量级自托管服务器监控系统。本仓库是公开分发仓库，提供安装脚本和聚合发布产物；主控服务与 Agent 的源码分别维护在独立仓库中。

- 主控服务发布源：`nimeng1222/wait-monitor`
- Agent 发布源：`nimeng1222/wait-agent`
- 公开安装与镜像下载：`nimeng1222/wait-release`

## 功能概览

- 实时监控：节点在线状态、CPU、内存、磁盘、网络流量。
- 节点探针：Agent 通过长连接上报状态，支持 Linux 和 Windows 产物。
- Web 管理面板：主控二进制内嵌前端，部署后直接访问浏览器管理。
- 告警通知：离线、负载等事件通知。
- 账户安全：登录、会话、2FA、OAuth SSO、审计日志。
- 安装安全：安装脚本下载二进制后执行 SHA-256 校验与 pinned-key ECDSA 签名校验，任一校验失败都会拒绝安装。

## 快速安装主控

支持系统：Linux `amd64` / `arm64`，推荐使用带 systemd 的发行版。

> 需要 root 权限：已是 root 时直接运行 `bash ...` 即可，无需 `sudo`（部分系统未安装 sudo）；非 root 用户请使用 `sudo bash ...` 或先 `su -`。下文示例以非 root 用户配合 `sudo` 为例。

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-wait.sh \
  -o "${tmpdir}/install-wait.sh"
sudo bash "${tmpdir}/install-wait.sh"
rm -rf "${tmpdir}"
```

脚本会打开交互菜单，可选择：

- 安装 `wait-monitor`
- 升级 `wait-monitor`
- 卸载 `wait-monitor`
- 查看状态、日志、重启或停止服务
- 卸载 Agent
- 反向代理管理（可选：Caddy / Nginx，见下文「反向代理（可选）」）
- 重置管理员密码（默认 `admin`，隐藏输入 + 二次确认）

默认安装信息：

| 项目 | 默认值 |
| --- | --- |
| 访问端口 | `25774` |
| 数据目录 | `/opt/wait-monitor`（数据库位于 `/opt/wait-monitor/data`） |
| 二进制路径 | `/usr/local/bin/wait-monitor`（`root:root 0755`） |
| systemd 服务 | `wait-monitor.service` |
| 运行用户 | 专用 `wait-monitor` 用户（创建失败时默认中止，需显式设置 `WAIT_ALLOW_ROOT=1` 才允许回退 `root`） |

安装完成后访问：

```text
http://<server-ip>:25774
```

首次安装会在终端输出初始管理员账号密码。凭据文件位于：

```text
/opt/wait-monitor/data/initial-admin-credentials.json
```

首次成功登录后，服务端会自动删除该初始凭据文件。

如果卸载后保留了数据目录再重装（或首次登录后忘记密码），初始密码**不会**重新生成：
安装脚本会提示已有旧数据、沿用原账户，此时可用「重置管理员密码」重新设置：

```bash
sudo bash install-wait.sh --reset-password           # 默认用户 admin
sudo bash install-wait.sh --reset-password operator  # 指定用户名
```

密码在终端隐藏输入并二次确认（至少 8 位），通过 stdin 传给
`wait-monitor chpasswd --user <user> --password-stdin`，不会出现在命令行参数或 shell 历史中；
重置成功后该用户已有的登录会话会失效，需要用新密码重新登录。

## 安装指定版本

默认安装最新 release。如果需要固定版本：

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-wait.sh \
  -o "${tmpdir}/install-wait.sh"
sudo WAIT_MAIN_RELEASE_VERSION=v0.1.80 bash "${tmpdir}/install-wait.sh"
rm -rf "${tmpdir}"
```

也可以切换下载源：

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-wait.sh \
  -o "${tmpdir}/install-wait.sh"
sudo WAIT_MAIN_RELEASE_REPO_URL="https://github.com/nimeng1222/wait-release/releases" \
  WAIT_MAIN_RELEASE_VERSION="v0.1.80" \
  bash "${tmpdir}/install-wait.sh"
rm -rf "${tmpdir}"
```

## 升级 wait-monitor

交互菜单选择「2) 升级 wait-monitor」时，脚本会先做版本检查再决定是否下载：

- 读取当前已安装版本：优先执行 `wait-monitor version`（新版二进制内置、无需访问 Web）；
  若旧版二进制不支持该子命令，则回退读取本机 `http://127.0.0.1:<端口>/api/version`。
- 查询发布源最新正式 Release 的版本并做 semver 比较（兼容
  `WAIT_MAIN_RELEASE_REPO_URL` 下载源覆盖；设置 `WAIT_MAIN_RELEASE_VERSION` 时按指定版本比较）。
- 已是最新版本：提示 `当前已是最新版本 (vX.Y.Z)` 并直接结束，不下载任何文件。
- 发现新版本：显示 `当前版本 vX.Y.Z → 新版本 vA.B.C` 后再继续下载、验签与安装。
- 远程版本低于当前版本：明确提示并退出，禁止降级。
- 网络/查询失败：给出明确错误提示并询问是否仍要下载升级；交互式默认不继续，
  非交互且未显式 `--yes` 时取消，显式 `--yes` 时继续（下载后仍强制校验 ECDSA 签名与 SHA256）。

升级成功后会清理本次升级的临时/暂存目录与备份文件，并清理本脚本以往遗留的
`wait-monitor-*.` 临时目录及安装目录下的 `wait-monitor.backup` / `wait-monitor.prev` 等
脚本自有残留，同时显示清理项数与释放空间；不会触碰 `/opt/wait-monitor/data` 用户数据。
启动失败需要回滚时会先恢复备份，仅在回滚成功后清理备份；回滚本身失败时保留备份文件并提示路径。

## 反向代理（可选）

面板与 Agent 之间使用 WebSocket 长连接，公开部署建议套一层 HTTPS 反向代理。
反向代理完全是可选的：默认安装流程不会安装任何反代软件，也不会写入任何反代配置。

### 交互菜单

```text
sudo bash install-wait.sh
  → 9) 反向代理管理（可选：Caddy / Nginx）
       1) 配置 / 修改反向代理（Caddy / Nginx）
       2) 查看当前反向代理状态与配置路径
       3) 清除反向代理（仅删除本脚本管理的配置）
       4) 帮助
```

交互式配置会依次询问：

1. 反向代理类型：**Caddy**（推荐，自动申请/续期 HTTPS 证书，原生支持 WebSocket）或
   **Nginx**（适合已经在跑 Nginx 的服务器）。
2. 域名（例如 `monitor.example.com`，严格校验格式，不接受协议、端口、路径或通配符）。
3. 邮箱（可选，用于证书：Caddy 写入站点级 `tls` 指令，certbot 用作 ACME 邮箱）。
4. 上游端口（默认读取 systemd 服务当前端口，读不到用 `25774`）。

### 命令行（非交互）

配置或修改（重复执行同一命令即可改域名/端口/邮箱，幂等，只覆盖本脚本自己的文件）：

```bash
sudo bash install-wait.sh --reverse-proxy caddy --domain monitor.example.com --email admin@example.com --yes
sudo bash install-wait.sh --reverse-proxy nginx --domain monitor.example.com
sudo bash install-wait.sh --reverse-proxy nginx --domain monitor.example.com --certbot --email admin@example.com
```

查看当前反代状态与配置路径：

```bash
sudo bash install-wait.sh --reverse-proxy-status
```

清除反代（只删除本脚本管理的配置文件并 reload 对应服务）：

```bash
sudo bash install-wait.sh --remove-reverse-proxy
sudo bash install-wait.sh --remove-reverse-proxy --restore-public-port
```

卸载主程序（非交互必须带 `--yes`，默认联动清除本脚本管理的反代配置，默认保留数据目录）：

```bash
sudo bash install-wait.sh --uninstall --yes
sudo bash install-wait.sh --uninstall --yes --keep-reverse-proxy   # 保留反代配置
sudo bash install-wait.sh --uninstall --yes --keep-data            # 保留数据目录（默认）
sudo bash install-wait.sh --uninstall --yes --purge-data           # 同时删除 /opt/wait-monitor/data（不可恢复）
```

交互式卸载会明确询问是否同时删除数据目录 `/opt/wait-monitor/data`（数据库、凭证等），默认保留；
`--yes` 不会隐式删除数据。卸载结束会说明保留了哪些、删除了哪些。

参数一览（`sudo bash install-wait.sh --help` 也会打印）：

| 参数 | 说明 |
| --- | --- |
| `--reverse-proxy <caddy\|nginx>` | 配置或修改反向代理；需同时提供 `--domain` |
| `--domain <fqdn>` | 必填，形如 `monitor.example.com` |
| `--email <addr>` | 可选，证书邮箱 |
| `--port <1-65535>` | 上游端口，默认读取 systemd 服务当前端口，读不到用 `25774` |
| `--yes`, `-y` | 确认提示一律回答是：安装 Caddy、向主 Caddyfile 追加 import、启动未运行的反代服务、切换反代类型时先清除旧配置 |
| `--certbot` / `--no-certbot` | Nginx 未找到证书时是否调用 `certbot --nginx`（非交互模式下必须显式加 `--certbot`） |
| `--bind-localhost` / `--no-bind-localhost` | 配置成功后是否把 wait-monitor 改为只监听 `127.0.0.1`（非交互默认不改） |
| `--remove-reverse-proxy` | 清除本脚本管理的反向代理配置 |
| `--restore-public-port` / `--keep-localhost` | 清除后是否把 wait-monitor 恢复为监听 `0.0.0.0`（非交互默认保持） |
| `--reverse-proxy-status` | 查看当前反代状态与配置路径 |
| `--uninstall` | 非交互卸载主程序，必须配合 `--yes` |
| `--keep-reverse-proxy` | 卸载时保留反向代理配置 |
| `--keep-data` / `--purge-data` | 与 `--uninstall` 一起使用：保留（默认）或删除数据目录 `/opt/wait-monitor/data`（不可恢复） |
| `--reset-password [user]` | 重置管理员密码（默认 `admin`）；隐藏输入 + 二次确认，密码经 stdin 传递 |

### 两种反代各自做什么

| | Caddy（推荐） | Nginx |
| --- | --- | --- |
| 本脚本管理的文件 | `/etc/caddy/conf.d/wait-monitor.caddy` | `/etc/nginx/conf.d/wait-monitor.conf`（Debian 布局：`sites-available/wait-monitor.conf` + `sites-enabled` 软链） |
| 主配置 | 只在用户同意后向 `/etc/caddy/Caddyfile` 追加 `# wait-monitor: import added by install-wait.sh` + `import conf.d/*.caddy` 两行；清除时精确移除这一对 | 不动 `nginx.conf` |
| WebSocket | `reverse_proxy` 原生支持 | `map $http_upgrade $wait_monitor_connection_upgrade` + `Upgrade` / `Connection` / `Host` / `X-Real-IP` / `X-Forwarded-For` / `X-Forwarded-Proto` 头 |
| HTTPS | Caddy 自动申请/续期（需域名 DNS 指向本机且 80/443 可达） | 自动检测 `/etc/letsencrypt/live/<域名>/{fullchain,privkey}.pem` 并接入；没有证书时先写 HTTP 80 配置，可经确认（或 `--certbot`）调用 `certbot --nginx` 申请 |
| 未安装时 | 经确认（或 `--yes`）后用官方源安装：apt（Cloudsmith 官方源）或 dnf（官方 COPR）；否则给出手动安装指引 | 未检测到 `nginx` 时直接报错并提示先安装 |

两者的共同行为：

- 写入前先备份，写入后先 `caddy validate` 或 `nginx -t`，通过才 reload；
  校验或 reload（含启动）失败会自动恢复备份并报错退出，不会把坏配置留给正在跑的其他网站。
- 域名已被其他站点占用（Nginx `server_name`、Caddy 站点地址）时明确报错，不抢别人的域名；
  80/443 被非本类型反代进程占用时同样明确报错。
- 目标路径上已存在不含本脚本标记的同名文件时拒绝覆盖。

### 监听地址与安全注意事项

- 套上反代后建议让 wait-monitor **只监听 `127.0.0.1:<port>`**，避免公网绕过反代直接访问
  `http://<IP>:25774`。脚本默认不修改监听地址，只有用户同意（交互确认或 `--bind-localhost`）才会改，
  且只改 systemd unit 里 `ExecStart` 的 `-l` 主机部分，端口、其他参数以及低端口的
  `AmbientCapabilities=CAP_NET_BIND_SERVICE` 逻辑都保持不变。
- **注意**：改成只听 `127.0.0.1` 后，任何直连 `http://<IP>:25774` 的 Agent 都会失联，
  需要改为通过反代域名连接；清除反代时可同意（或 `--restore-public-port`）恢复监听 `0.0.0.0`。
- 清除反代只会删除带 `# Managed by install-wait.sh (wait-monitor reverse proxy). DO NOT EDIT.`
  标记的文件，其他站点配置不动；若 Caddy 是本脚本安装的且没有其他 Caddy 站点配置，
  交互式清除时会询问是否停用并卸载 Caddy（默认保留；非交互模式不会卸载 Caddy）。
- 本脚本不会静默安装系统服务：安装 Caddy、修改主 Caddyfile、启动未运行的反代服务
  在非交互模式下都必须带 `--yes`；调用 certbot 必须带 `--certbot`（或交互确认）。
- 域名、邮箱、端口全部按白名单严格校验，外部命令参数一律加引号，不使用 `eval`。
- 状态记录在 `/etc/wait-monitor/reverse-proxy.state`（`root` 所有），清除反代或卸载主程序时一并移除。

## 安装 Agent

Agent 通常不需要手动拼命令。推荐流程：

1. 先安装并登录 Wait Monitor 主控。
2. 在管理面板中创建或打开节点。
3. 使用页面生成的一键安装命令安装 Agent。

Agent 安装脚本需要主控地址和节点 token：

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-agent.sh \
  -o "${tmpdir}/install-agent.sh"
sudo bash "${tmpdir}/install-agent.sh" --endpoint "https://example.com" --token "YOUR_NODE_TOKEN"
rm -rf "${tmpdir}"
```

Agent 默认信息：

| 项目 | 默认值 |
| --- | --- |
| 安装目录 | `/opt/wait` |
| 二进制路径 | `/opt/wait/agent` |
| 持久状态目录 | `/var/lib/wait-agent`（`AGENT_STATE_DIR`，保存 `auto-discovery.json`） |
| systemd 服务 | `wait-agent.service` |
| 运行用户 | 优先使用 `wait-agent` 专用用户 |

可选参数：

```bash
sudo bash install-agent.sh \
  --endpoint "https://example.com" \
  --token "YOUR_NODE_TOKEN" \
  --install-dir "/opt/wait" \
  --install-service-name "wait-agent"
```

Agent 的 systemd 服务与主控 unit 对齐并更严：`ProtectSystem=strict` 下可写路径仅放开安装
目录（自更新产物）与状态目录 `/var/lib/wait-agent`（`AGENT_STATE_DIR`），并额外启用 `RestrictAddressFamilies`（含 `AF_NETLINK`，网卡
接口枚举与 TCP/UDP 连接计数采集需要）、`RestrictNamespaces`、
`SystemCallArchitectures=native`、`MemoryDenyWriteExecute`。

## 卸载 Agent

远程卸载通道已移除。卸载必须在节点本地以 root 执行，一条命令完成，可重复执行（幂等）：

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-agent.sh \
  -o "${tmpdir}/install-agent.sh"
sudo bash "${tmpdir}/install-agent.sh" --uninstall
rm -rf "${tmpdir}"
```

自定义过安装参数时，须带上与安装时一致的 `--install-dir` / `--install-service-name`。

卸载覆盖范围：

| 项目 | 处理 |
| --- | --- |
| systemd 服务 | stop / disable / 删除 unit 文件 / daemon-reload / reset-failed |
| 安装目录 | 整目录删除：二进制、env（600）、自更新产物（`*.prev`、`*.pending_update`、`*.update_state.json`）、运行状态文件（`auto-discovery.json`） |
| 老版本残留 | 删除 `/var/lib/wait-agent`、`/etc/wait-agent`（含旧版 `net_static.json`） |
| 系统用户 | 确认无 `wait-agent` 用户进程后 `userdel`（有进程则跳过并提示，处理后重跑即可） |
| journald 日志 | `journalctl --rotate`。journald 不支持按 unit 清理（`--vacuum-*` 只作用于归档文件且不能与 `--unit` 组合）；如接受整机范围清理，设置 `WAIT_AGENT_JOURNAL_VACUUM_TIME=1s` 让卸载额外执行 `journalctl --vacuum-time=1s` |

## 环境变量

主控安装脚本：

| 变量 | 说明 |
| --- | --- |
| `WAIT_MAIN_RELEASE_REPO_URL` | 主控二进制下载源，默认使用本仓库 release |
| `WAIT_MAIN_RELEASE_VERSION` | 指定主控版本，例如 `v0.1.80`；为空时使用 latest |

Agent 安装脚本：

| 变量 | 说明 |
| --- | --- |
| `WAIT_AGENT_RELEASE_REPO_URL` | Agent 二进制下载源，默认使用本仓库 release |
| `WAIT_ALLOW_UNSAFE_SKIP` | 安全熔断开关：必须显式设为 `1` 后，`WAIT_AGENT_SKIP_CHECKSUM` 或 `WAIT_AGENT_SKIP_SIGNATURE` 才会生效，否则安装器拒绝跳过校验。 |
| `WAIT_AGENT_SKIP_CHECKSUM` | （已弃用）设置为 `1` 且同时设置 `WAIT_ALLOW_UNSAFE_SKIP=1` 时跳过 SHA-256 完整性校验，不推荐，仅用于紧急排障。旧实现会连带跳过签名校验，现已拆分为独立变量。 |
| `WAIT_AGENT_SKIP_SIGNATURE` | 设置为 `1` 且同时设置 `WAIT_ALLOW_UNSAFE_SKIP=1` 时跳过 ECDSA 签名校验，与 `WAIT_AGENT_SKIP_CHECKSUM` 独立。不推荐，仅用于紧急排障。 |
| `WAIT_AGENT_JOURNAL_VACUUM_TIME` | （仅 `--uninstall`）设置后卸载会额外执行 `journalctl --vacuum-time=<值>` 清理整机 journald 日志；不设置时只 rotate。journald 无按 unit 清理能力，详见「卸载 Agent」。 |

## 常用运维命令

主控服务：

```bash
sudo systemctl status wait-monitor
sudo journalctl -u wait-monitor -f
sudo systemctl restart wait-monitor
sudo systemctl stop wait-monitor
```

Agent 服务：

```bash
sudo systemctl status wait-agent
sudo journalctl -u wait-agent -f
sudo systemctl restart wait-agent
sudo systemctl stop wait-agent
```

重新打开主控安装管理菜单：

```bash
sudo bash install-wait.sh
```

## 发布产物

本仓库 release 聚合提供以下类型产物：

- `wait-linux-amd64`
- `wait-linux-arm64`
<!-- BEGIN GENERATED AGENT TARGETS -->
- `wait-agent-linux-amd64`
- `wait-agent-linux-arm64`
- `wait-agent-windows-amd64.exe`
- `wait-agent-windows-arm64.exe`
<!-- END GENERATED AGENT TARGETS -->
- `wait-agent-targets.tsv` / `wait-agent-targets.tsv.sig`
- `*.sha256`
- `SHA256SUMS.txt`
- `MANIFEST.txt`
- `PROVENANCE.json`
- `SBOM.*`
- `LICENSE.*` / `NOTICE.*`

Agent 的正式发布平台、文件名、安装器和自更新资格以签名的 `wait-agent-targets.tsv` 为唯一声明；README 中的 Agent 资产块由质量门禁逐项核对。安装脚本会先验签该清单，再选择当前平台资产并验证二进制完整性。主控安装脚本在校验通过后才会执行二进制兼容性检查。

## GitHub Actions 发版

正式发版建议使用本仓库的 `Unified Release` workflow，不再从个人电脑直接执行发布。

默认版本策略会先生成 release plan：主控包包含后端和内嵌前端，因此每次正式发布提升
主控补丁版本；Agent 只有在所选源码 commit 与当前 Agent release tag 不同时才提升版本。
前端或后端单独变化时，Agent 保持原版本且不会重复创建 Agent release。确需为未变化源码
创建新 Agent 版本时使用 `force_agent_release`。版本必须单调递增，既有 release 资产不可覆盖。

workflow 使用三个隔离 job：无密钥的测试/构建 job 产出不可变 artifact；不 checkout、
不编译、不执行仓库脚本的签名 job 只对 artifact 摘要和签名；无签名密钥的发布 job 先创建
draft、逐资产下载复核，再公开整个闭包。任一步失败会删除本次创建的 release/tag，避免半发布。

### 必要前置项

1. 前端源码需要在 GitHub 仓库中可 checkout。默认 workflow 使用：

   ```text
   nimeng1222/wait-web-next
   ```

   前端仓库固定为 `nimeng1222/wait-web-next`；workflow 不接受任意仓库名称输入。

2. 在 `nimeng1222/wait-release` 仓库配置以下 Secrets：

   | Secret | 说明 |
   | --- | --- |
   | `WAIT_RELEASE_SIGNING_KEY_PEM` | 仅正式发布需要（建议受 `release-signing` environment 保护）。ECDSA release 签名私钥 PEM 内容，必须匹配安装脚本内置公钥 |
   | `RELEASE_READ_TOKEN` | 必填（最小权限）。仅用于 `build` job 读取源码仓库、tags 与 check-runs 的只读 PAT，无写权限回退 |
   | `RELEASE_GITHUB_TOKEN` | 用于 `publish` job（受 `release-publish` environment 保护）创建四个 GitHub Release（分布在三个仓库）的 token |

   `RELEASE_GITHUB_TOKEN` 至少需要能读取 `wait-monitor`、`wait-agent`、前端仓库，并能对 `wait-monitor`、`wait-agent`、`wait-release` 创建 Release / 上传资产。Fine-grained PAT 推荐授予这些仓库的 `Contents: Read and write` 权限；classic PAT 可使用 `repo` scope。

### 触发方式

进入 GitHub：

```text
nimeng1222/wait-release -> Actions -> Unified Release -> Run workflow
```

常用输入：

| 输入 | 默认值 | 说明 |
| --- | --- | --- |
| `main_ref` | `main` | 要发布的 `wait-monitor` ref |
| `agent_ref` | `main` | 要发布的 `wait-agent` ref |
| `web_ref` | `main` | 要嵌入的前端 ref |
| `publish_releases` | `true` | 设为 `false` 时构建、使用隔离 job 的一次性临时密钥签名并上传 artifact，但不创建 Release |
| `main_version` / `agent_version` | 空 | 显式指定版本时使用，例如 `v0.1.35` |
| `force_agent_release` | `false` | Agent 源码未变化时仍创建一个单调递增的新 Agent release |

workflow 会固定使用 Node 22、Go 1.26.12 和已验证签名的 Zig 0.14.1；正式发布还要求三个所选源码 commit 都已有成功的 `test` check-run。构建完成后会验证 `SHA256SUMS.txt`、主控/Agent 二进制签名和远端 draft 资产，并把 unsigned/signed artifact 短期留档。

## 安全说明

- 请优先使用 HTTPS 下载脚本和 release 资产。
- 不建议跳过 SHA-256 校验。
- 如需使用低于 `1024` 的端口，脚本会通过 systemd 的 `AmbientCapabilities=CAP_NET_BIND_SERVICE` 授权专用服务用户绑定端口。
- 升级主控前脚本会检查当前版本与最新正式 Release：已是最新不下载、禁止降级；
  查询失败时会明确提示并按确认决定是否继续。升级会先备份当前二进制，新版本下载、校验、
  兼容性检查或启动失败时会回滚；成功后清理本次及历史升级临时/残留文件（不触碰用户数据），
  回滚失败时保留备份文件。
- 反向代理功能只在显式使用「反向代理管理」菜单或 `--reverse-proxy` / `--remove-reverse-proxy`
  参数时才生效；写入配置前先备份，`caddy validate` / `nginx -t` 或 reload 失败会自动回滚。
- 套反代后建议配合 `--bind-localhost` 让 wait-monitor 只监听 `127.0.0.1`，避免公网绕过反代。

## English

Wait Monitor is a lightweight self-hosted server monitoring system. This repository is the public distribution repository for installers and release artifacts.

Quick install:

```bash
tmpdir="$(umask 077 && mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/nimeng1222/wait-release/v0.1.80/install-wait.sh \
  -o "${tmpdir}/install-wait.sh"
sudo bash "${tmpdir}/install-wait.sh"
rm -rf "${tmpdir}"
```

The server listens on port `25774` by default. After installation, open:

```text
http://<server-ip>:25774
```

The Agent should normally be installed from the admin panel, which generates the correct endpoint and token command for each node.

Reverse proxy (optional): run `sudo bash install-wait.sh`, choose menu item `9` (反向代理管理), or use
`sudo bash install-wait.sh --reverse-proxy caddy|nginx --domain monitor.example.com [--email you@example.com] [--yes]`.
Remove it with `--remove-reverse-proxy`; uninstalling wait-monitor with `--uninstall --yes` also removes the
reverse-proxy config unless `--keep-reverse-proxy` is given. The script only manages its own marked files,
validates with `caddy validate` / `nginx -t` before reloading, and rolls back on failure. See the Chinese section
「反向代理（可选）」 for details.

## 本地统一质量门禁

`quality-check.sh` 是三端与营销站的本地统一门禁。将相关仓库按
`wait-main/`、`wait-agent-main/`、`wait-web-next/`、`wait-website/`、`wait-release/`
放在同一工作区后，在工作区根目录运行：

```bash
./quality-check.sh
# 或直接执行：./wait-release/quality-check.sh
```

使用前端 `.nvmrc` 指定的 Node 22 工具链；Go 版本由各项目的 `toolchain` 固定。
脚本会提示需要安装的 govulncheck 与 actionlint 版本。门禁逐个检查 Shell 脚本，
并检查 Go race 测试/vet/已知漏洞、前端干净安装/依赖审计/构建/lint/测试及安装 smoke。
根目录的 `quality-check.sh`、`release-unified.sh`、`release-version-plan.sh` 为薄包装脚本，直接委托给 `wait-release/` 下的规范实现。

# Argo 生态联动说明（ecosystem）

> 面向：PCC/运维接手者。说明 argo-project 在整体生态里的位置、与 PCC/Nginx/证书/landing 的关系、以及边界。
> 事实以代码与 `kctl.sh capabilities --json` 为准；示例一律使用占位符（`example.com` / `198.51.100.10`）。

## 1. 子项目 / 目录

| 路径 | 角色 | 说明 |
|---|---|---|
| `kctl.sh` | 机器接口（唯一入口） | 面板与 PCC 都只调它；输出单行 JSON 信封 + 退出码。 |
| `panel/menu.sh` | 终端面板 | 只调 `kctl.sh --json`（安装/卸载例外：直接调 `install.sh`，因安装发生在 kctl 可用前）。 |
| `install.sh` | 安装/卸载 | 安装 cloudflared + systemd unit/timer；卸载清理 unit/timer（不清历史状态除非显式 purge）。 |
| `lib/common.sh` | 公共工具 | 路径、日志、参数/依赖辅助。 |
| `lib/json.sh` | JSON 输出 | 统一信封/字段输出。 |
| `lib/state.sh` | 状态存储 | `/var/lib/argo/` 状态、journal、backoff 等。 |
| `lib/domain.sh` | 域名提取 | 从 cloudflared 日志/状态提取域名事实。 |
| `lib/tunnel.sh` | 单隧道生命周期 | start/stop/restart/domain/sync/rollback/health/logs 等核心动作。 |
| `lib/tunnels.sh` | 多隧道编排 | `--name` 多隧道列表/选择，按隧道隔离配置与状态。 |
| `lib/run.sh` | 运行命令构造 | **唯一**构造 cloudflared 运行参数的位置（避免 token 进 argv 泄露）。 |
| `lib/supervise.sh` | 守护 | systemd 不可用时的等价守护循环。 |
| `lib/kernel.sh` | 内核挂载/attach | 通过内核 kctl 契约（如 `server node set-endpoint`）请求内核改节点 endpoint；不直接改内核配置文件。 |
| `lib/links.sh` | 挂载关系 | kernel-node / local-service 挂载记录与同步状态。 |
| `lib/login.sh` | 网页授权 | `cloudflared tunnel login` 非阻塞状态机（waiting/done/failed/expired）；证书/凭据落盘权限受控。 |
| `tests/` | 离线自检 | smoke/origin-attach/multi-tunnel/cflogin/panel-purity/rate-limit/health-all 等。 |
| `docs/` | 文档 | `PROJECT.md`、`PCC-INTEGRATION.md`、`MAINTAINER.md`。 |

运行时落点（机器上）：`/etc/argo/`（配置、token、cert、tunnels 配置）、`/var/lib/argo/`（state/journal/log/login/attachments/subscription 快照）、`/etc/systemd/system/argo-tunnel*.service` 与 `argo-health.timer`。

## 2. 与 PCC 的关系

- **PCC 只调 kctl**：`bash kctl.sh <cmd> --json`；不读 `/var/lib/argo/*`，不猜能力，不替 Argo 改配置。
- **能力真值**：`capabilities` 的 `supported` 必须反映真实依赖（cloudflared/守护/unit/cert 等）；缺依赖返回 `false + reason`。
- **域名真源**：域名事实只有 Argo 一处；PCC 展示并触发同步链路，但不存第二份域名真源。
- **节点挂载展示**：PCC 可展示“节点 → Argo 入口”关系；关系数据来自 Argo `status/links/tunnels` 与内核侧实际状态。PCC 不替 Argo 修改内核配置。
- **attach 契约**：Argo 通过内核 kctl 调用 `server node set-endpoint`（由内核实现）；内核不支持时返回 `UNSUPPORTED`，Argo/PCC 不假装修改成功。

## 3. 与 Nginx / cert / landing 的关系

### 3.1 Nginx

- Argo 与 Nginx 是**不同入口层**：Nginx 负责本机 HTTP(S)/反代/landing；Argo 负责 Cloudflare Tunnel 把本地 HTTP origin 暴露到公网域名。
- Argo 可把流量指向本机 origin（如 `127.0.0.1:<port>`），该 origin 可以是 Nginx 站点/landing，也可以是其他本地 HTTP 服务；这是“上游 origin”关系，不是 Argo 管理 Nginx。
- **Argo 不管理 Nginx 配置、不管理 Nginx 端口、不管理业务端口**。Nginx 监听/放行/证书由 Nginx/证书链路/PCC 对应能力负责。

### 3.2 cert（证书）

- Argo 不签发、不续期业务站点证书；TLS 终止在 Cloudflare 边缘与/或本地 origin（Nginx）按各自配置处理。
- Argo 自身涉及的凭据是 Cloudflare tunnel token / cert.pem / credentials JSON（权限 0600，受控落盘）；不得写入日志/聊天/文档示例。

### 3.3 landing

- landing 页面属于 Web/站点层（通常由 Nginx 或站点服务承载）。Argo 只负责隧道转发到指定 origin，不负责 landing 内容、模板、部署或端口策略。
- 若 landing 作为 Argo origin 暴露：需确保 origin 本身可用、路径/Host 配置正确；端口开放与安全组仍由对应 owner 处理。

## 4. 端口与防火墙边界（明确）

- **Argo 不直接管理业务端口**：不开放/关闭业务监听端口，不修改 ufw/iptables/nftables，不修改云安全组。
- Argo 仅管理 cloudflared 进程、隧道配置、域名同步与挂载记录。
- 业务端口（Nginx/内核/landing/面板等）的放行与审计应由对应 owner（如 catSafety/PCC/内核 kctl/运维流程）按契约处理；Argo 文档与代码不得引入隐式防火墙写操作。

## 5. 与 Hysteria2 的关系

- Hysteria2 是 UDP/QUIC 服务，**不能通过 Argo/Cloudflare CDN 反代**；Argo 仅适用于 HTTP/HTTPS/WS/gRPC 等 HTTP 语义入口。
- 因此不存在“Hy2 节点走 Argo”的支持路径；PCC/文档应避免把 Argo 当作 Hy2 的入口层。

## 6. 不做的事

- 不直接读写内核配置文件（只走内核 kctl 契约）。
- 不管理 Nginx/证书签发/landing 内容。
- 不管理业务端口或防火墙规则。
- 不在代码/文档/测试产物中暴露真实 token、cert、域名、IP、账号信息。

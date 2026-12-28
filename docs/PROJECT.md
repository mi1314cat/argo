# Argo 项目（`argo`）：它是什么

> 一句话：**把 cloudflared 隧道做成"机器上的一个事实"**——有守护、有状态、有 journal、
> 域名变了会自己回写订阅；终端里用菜单、PCC 里用面板，走的是**同一份 `kctl.sh`**。
>
> 产品定位：**Argo 是四内核（xray / mihomo / sing-box / hysteria2）的"入口层"，不是独立代理。**
> 它自己不产生任何节点协议，只把内核的**本地 HTTP/WS 入站**挂到 Cloudflare 域名上。

- 仓库：`https://github.com/mi1314cat/argo`（新项目，第六个）
- 接口规范：`handoff/design-2026-12-09/ARGO-NEW-PROJECT-CONTRACT.md`
- 调研依据：`handoff/design-2026-12-09/ARGO-AND-PRESET-RESEARCH.md`
- 生态位置：`pcc/proxy-control-center/docs/ECOSYSTEM.md`（**PCC 之下、机器之上**）

## 1. 边界（和四个内核、和 PCC 的分工）

```
                 ┌──────────────────────────────┐
                 │  PCC（proxy-control-center） │  开关 / 展示 / 订阅链路
                 └──────────────┬───────────────┘
                                │ kctl.sh <cmd> --json（schema 1）
                 ┌──────────────▼───────────────┐
                 │  argo（本项目）               │  cloudflared 生命周期 + 域名回写
                 │  kctl.sh ← 唯一机器接口       │
                 └──────────────┬───────────────┘
                                │ systemd / 等价守护
                    cloudflared（quick | named）→ Cloudflare 边缘
```

**argo 负责**：cloudflared 的安装、起停、守护、重连、退避、域名获取与**变更回写**、状态与 journal。
**argo 不负责**：协议节点生成（xray/mihomo/sing-box/hysteria2 的事）、订阅文件本身的编码格式
（只把"当前域名"这个事实原子地交出去）、PCC 的 UI。

这条边界是 PCC `ARCHITECTURE.md` 铁律 1/2 的直接推论：**节点与订阅的真源只有一个**，
argo 只贡献"域名"这一个字段，绝不自己造第二份节点配置。

## 1.5 和四内核怎么配合：入口层，不是代理

```
客户端 ──TLS──► Cloudflare 边缘 ──隧道──► cloudflared ──HTTP──► 127.0.0.1:<内核入站端口>
                 (Argo 域名)              (RN 上的 tunnel)       (xray / mihomo / sing-box 的 ws 入站)
```

**两条物理约束（不是实现选择）：**

1. **只有 HTTP 系传输能挂 Argo**：HTTP / HTTPS / WS / gRPC / XHTTP（xhttp 属 HTTP 语义，需实测）；
   **Reality**（裸 TCP + 伪装 TLS）、**Hysteria2 / TUIC**（UDP/QUIC）、**裸 TCP** 都过不了 CDN；
2. **节点配置的权威在内核**：Argo 不读、不写内核配置文件，只在域名变化时调用契约命令
   `kctl server node set-endpoint --name <node> --server <域名> --sni <域名> --port 443 --json`；
   内核没实现 → `UNSUPPORTED(3)` + reason，**绝不假装改过**。

**配合矩阵：**

| 内核 | 可挂 Argo 的节点形态 | 关键参数 | 备注 |
|---|---|---|---|
| **xray** | `vless-ws`、`vmess-ws`、`trojan-ws`、`vless-xhttp` | `server=Argo域名`、`sni=Argo域名`、`port=443`、`path` | 最成熟；Reality 档**不能**走 Argo |
| **mihomo** | `vless-ws`、`trojan-ws`、CDN 档（`cdn-v-ws`/`cdn-t-ws`） | `FRONT_DOMAIN=Argo域名`、host/path | 它的 CDN 档本来就是为这个场景设计的 |
| **sing-box** | `vless` + `SB_ARG_TRANSPORT=ws` | `transport=ws`、`tr_path`、`server_name=Argo域名` | 已支持 ws 参数 |
| **hysteria2** | ❌ **不能** | — | UDP/QUIC，CDN 不转发；只能直连服务器 IP |

**正确使用顺序：**

1. 内核建一个 ws/http 类入站，只监听 `127.0.0.1:<port>`（公网侧用防火墙挡住直连）；
2. Argo：`kctl.sh tunnel start --origin-port <内核入站端口>`（quick / named 都支持）；
3. Argo：`kctl.sh tunnel attach --node <node_key> --project <kernel>`；
4. 域名变化（quick 隧道重建 / named 换域名）→ `tunnel sync` 会**依次**回写所有已 attach 节点；
   任一失败 → 保留上一份域名 + `sync_failed` + `status.stale=true`。

## 2. 两种入口，一份逻辑

| 入口 | 文件 | 谁用 | 实现方式 |
|---|---|---|---|
| 机器接口 | `kctl.sh` | PCC / 脚本 / CI | 每次输出**一行** JSON，退出码可编程 |
| 终端面板 | `panel/menu.sh` | 人 | **只**调 `kctl.sh --json`，自己不做任何业务判断 |

因此任何"面板里能做的事"，PCC 用同一条命令都能做；反之亦然。面板没有特权路径，
也不允许直接读写 `/root/catmi/argo/state/*`（这条在 `docs/MAINTAINER.md` 里是硬规矩）。

## 3. 两种隧道与三种授权方式

| 方式 | 命令 | 域名 | 需要凭据 | 官方定位 |
|---|---|---|---|---|
| `quick` | `cloudflared tunnel --url http://127.0.0.1:PORT` | **每次重建都变**（`*.trycloudflare.com`） | 无 | 官方明说"仅测试/无可用性保证/200 并发 429" |
| `named` + 面板 token | `cloudflared tunnel run`（`TUNNEL_TOKEN` 走环境变量） | 固定 | Cloudflare 面板复制的 token | 生产推荐；ingress 在远端（remote） |
| `named` + 网页授权 | `tunnel login` → `tunnel create` → `cloudflared --credentials-file X run <uuid>` | 固定 | 浏览器登录一次拿到 `/root/catmi/argo/etc/cert.pem`（账号级）+ 每条隧道 credentials JSON | 推荐；本地 ingress（local）由 Argo 管理 |
| `named` + 手动 creds | `cloudflared tunnel --credentials-file X run <uuid>` | 固定 | 手工签发的 creds JSON | 等价，适合离线签发 |

产品默认值：**推荐 named，quick 作为"没有域名时的应急档"**（PCC 侧 UI 必须把 quick 的限制
写在明面上，见 `docs/PCC-INTEGRATION.md` §6）。

### 3.1 Cloudflare 授权有两种（别混）

- **API token（手动配）**：你自己在 Cloudflare 面板建隧道、配 ingress、复制 token 给 Argo。
  Argo 用 `tunnel start --tunnel named --token T --domain D` 启动；token 只落 `/root/catmi/argo/etc/token.env`（0600），
  不进 argv/日志。此时 ingress 在 Cloudflare 侧（remote），本地 `ingress.yml` **不会被使用**。
- **网页登录（cert.pem）**：`kctl.sh tunnel login` 调 `cloudflared tunnel login`，给一个
  `https://dash.cloudflare.com/argotunnel?...` 链接；浏览器登录一次后 cloudflared 写出**账号级**
  证书 `/root/catmi/argo/etc/cert.pem`（0600）。注意当前 cloudflared 的 `tunnel login` 实际写 `~/.cloudflared/cert.pem`
  且不认 `--origincert`；Argo 在后台 worker 里把 HOME 指到临时目录（0700），成功后把证书原子搬到
  `/root/catmi/argo/etc/cert.pem` 并清理临时目录。之后 `kctl.sh tunnel create --name <n> --hostname <h>` 用这份证书
  调 `cloudflared tunnel create`、`tunnel route dns`，并把该隧道自己的 credentials JSON（`<uuid>.json`，0600）、
  `argo.conf`、`ingress.yml` 落在 `/root/catmi/argo/etc/tunnels/<name>/`；运行时用
  `--credentials-file <uuid>.json`，**不是每次运行都依赖 cert.pem**。
- 登录是人工动作，所以 `tunnel login --json` **非阻塞**：立即返回 `{url,state:"waiting",...}`，
  后台 worker 等回调；`tunnel login --status --json` 查 `waiting|done|failed|expired`。
  超时（默认 300s）→ `expired` + 退出码 6；失败/超时都写原因，绝不假装成功。
- 状态文件 `/root/catmi/argo/state/login.json`（0600）只有 URL/cert/account/zone/状态/时间，
  **没有 cert 内容、私钥、apiToken、tunnel token**。

安全注意：`cert.pem` 与 credentials JSON 都按密钥对待（0600，不进 Git/聊天/日志）；
`/root/catmi/argo/etc` 与 `/root/catmi/argo/state` 为 0750。授权 URL 含一次性回调参数，也按敏感链接对待。

## 4. 目录与落点

```
/root/catmi/argo/                     ← 代码（install.sh 铺）
├── kctl.sh                    ← 唯一机器接口
├── lib/{common,json,state,domain,tunnel,kernel,tunnels,links,login,supervise,run}.sh
├── bin/{cloudflared,argo-run} ← argo-run 是**唯一**构造 cloudflared 命令行的位置
└── panel/menu.sh
/root/catmi/argo/etc/argo.conf            ← 模式/端口/域名/同步钩子（0640）
/root/catmi/argo/etc/token.env            ← TUNNEL_TOKEN（0600；从不进 argv、不进 unit 文件）
/root/catmi/argo/etc/cert.pem             ← 网页授权生成的**账号级**证书（0600；所有隧道共用）
/root/catmi/argo/etc/tunnels/<name>/      ← 命名隧道自己的 argo.conf / ingress.yml / <uuid>.json（credentials 0600）
/root/catmi/argo/state/
├── state.env                  ← running/域名/uptime/重连次数…（status 的事实来源）
├── journal.jsonl              ← 事件流（默认留 200 条；含 node_attach / sync_failed）
├── cloudflared.log            ← 进程输出（5MB 轮转）
├── login.json                 ← 网页授权状态（0600；waiting|done|failed|expired）
├── login.log                  ← cloudflared login 输出（0600；只含授权 URL 等）
├── attachments.list           ← 已挂到本隧道的节点（node/project/server/sni/port/synced_domain）
├── subscription/argo-domain.json(+.prev/时间戳备份)
└── backoff.env                ← 指数退避游标
/etc/systemd/system/argo-tunnel.service     ← Restart=always, RestartSec=5
/etc/systemd/system/argo-health.{service,timer}  ← 60s 一次域名/探活巡检
```

## 5. 保活状态机

```
                 ┌──────────────────────────── 进程层 ────────────────────────────┐
  start ──► [RUNNING] ──(cloudflared 退出)──► systemd Restart=always/RestartSec=5
                 │                                   │（无 systemd 时为 supervise.sh，等价语义）
                 │                                   └──► 每次拉起 reconnects+1，journal 记 tunnel_exit
                 │
                 └────── 域名层（argo-health.timer，60s）──────────────────────────
   [DOMAIN OK] ──(日志里出现新域名)──► [DOMAIN CHANGED] ──► journal domain_changed ──► tunnel sync
        │                                                                              │
        │                                                       sync 失败 ──► 回滚 .prev
        └──(HTTPS 探活连续 N 次失败)──► [DEGRADED] ──► last_error 记录 ──► 重启（带退避）

  退避：60s → 120s → 240s → 480s → 600s（封顶），拿到域名即归零
```

三条硬保证：

1. **不会没人管**：进程守护在 systemd（或等价守护循环），不是 cron、不是 `nohup` 裸跑；
2. **不会静默失效**：域名一变就写 journal 并自动 `sync`；`status` 给 `stale` 和 `domain_age_s`；
3. **不会写坏订阅**：`sync` 是"备份 → 原子写 → 钩子 → 失败恢复上一份"，永远留一份 `.prev`。

## 6. 命令面（详见 `docs/PCC-INTEGRATION.md`）

```
kctl.sh version --json
kctl.sh capabilities --json
kctl.sh status --json                        # 含 origin{port,proto,host,url} / stale / sync.failed
kctl.sh tunnel start [--tunnel quick|named] [--token T|--creds P] [--domain D] [--port N]
                     [--origin-port N] [--origin-proto http|https] [--origin-host 127.0.0.1]
                     [--timeout S] --json
kctl.sh tunnel login [--origincert PATH] [--timeout S] [--force] --json
kctl.sh tunnel login --status --json     # waiting|done|failed|expired
kctl.sh tunnel create --name <t> --hostname <h> [--cert PATH] [--origin-port N] --json
kctl.sh tunnel attach --node NODE --project xray|mihomo|sing-box|hysteria2 [--port 443] --json
kctl.sh tunnel stop|restart|domain|sync|rollback --json
kctl.sh journal [--limit N] --json
kctl.sh logs [--name <t>] [--lines N] --json   # 只读 cloudflared.log：默认 40 行、上限 200
kctl.sh health --json          # 供 argo-health.timer 调用
```

退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到（如无 login 记录）/ `6` 超时。

终端面板 `panel/menu.sh` 的菜单树：1 环境自检 / 2 隧道列表与切换 / 3 新建（quick·named·token·credentials）/
4 当前隧道起停·同步·回滚 / 5 挂载与路由 / 6 健康与日志 / 7 安装·更新·卸载 / 8 诊断 / 0 退出。
面板每屏只调 `kctl.sh --json`；唯一例外是安装/卸载直接调 `install.sh`（安装发生在 kctl 可用之前）。
要日志就调 `kctl.sh logs`，面板**不直读**状态目录里的日志文件。

## 7. 非目标（明确不做）

- 不做第二个节点配置真源：不生成 `xr.json`/`sb.json`/订阅正文；
- **不直接改内核配置**：只调用内核契约命令（`server node set-endpoint`），不落内核文件；
- 不接管协议探测与优选 IP（那是内核与 `xcf` 类工具的事）；
- 不在 PCC 内起 cloudflared（PCC 重启不能连带隧道一起死）；
- 不用 cron 保活（历史证明 `@reboot` + 重跑脚本会漏掉"域名变了但订阅没刷新"这一段）。

## 8. 与历史脚本的关系

`One-click-script/argo` 下四种方案（token / 文件模式 / 临时隧道 / 无交互分支）的经验与本项目的取舍，
见 `handoff/design-2026-12-09/ARGO-PROJECT.md` 的"历史方案对照表"。一句话总结：
**保留"能跑起来"的部分（三档模式、systemd 单元、域名抓取），丢掉"重跑脚本才能刷新域名"的结构性缺陷。**

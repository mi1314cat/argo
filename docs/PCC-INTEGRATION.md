# Argo × PCC 对接说明

> 目标读者：改 PCC 的人、改 argo 的人。
> 契约原文：`handoff/design-2026-12-09/ARGO-NEW-PROJECT-CONTRACT.md`。
> 一句话：**PCC 不需要改代码逻辑，只要加一个 manifest、一个 probe、一个 MCP 工具，就能接管 argo。**
> 多隧道 / 挂载关系（`tunnels`、`links`、`route`）见 §10；设计报告
> `handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md`。

## 1. 铁律

1. PCC **只**通过 `kctl.sh <cmd> --json` 与 argo 对话；不读 `/root/catmi/argo/state/*`、不猜能力、不替 argo 改配置。
2. `capabilities` 的 `supported` 必须是真实判据（没装 cloudflared 就是 `false` + `reason`）。
3. 域名只有一处真源：`argo`。PCC 展示它、把它同步进订阅链路，但**不自己存一份**。
4. 一次调用只读一行 JSON（`--json` 模式下 stdout 只有一行；诊断全部在 stderr）。
5. **Argo 是内核的入口层**：PCC 展示"节点 → Argo 入口"的挂载关系，但节点地址的权威在内核；
   Argo 只通过 `kctl.sh tunnel attach` 请内核改，PCC **不要**替 Argo 改内核配置，也不要存第二份。

## 2. 命令面 ↔ 契约逐条对应

| 契约要求（§2） | 本仓库实现 | 关键 data 字段 | 幂等 |
|---|---|---|---|
| `kctl.sh version --json` | `cmd_version` | `name/version/schema/supervisor/cloudflared{installed,path,version}` | 是 |
| `kctl.sh capabilities --json` | `cmd_capabilities` | `commands.{tunnel.start,tunnel.stop,tunnel.restart,tunnel.domain,tunnel.sync,tunnel.origin,tunnel.attach,tunnel.rollback,tunnel.journal,logs,status,health}` | 是 |
| `kctl.sh status --json` | `cmd_status` | `running/unit_state/mode/domain/domain_age_s/stale/uptime_s/reconnects/last_error{code,message,ts}/next_retry_in/port/pid/sync{...}` | 是 |
| `kctl.sh tunnel start [--tunnel quick\|named] [--token T\|--creds P] [--origin-port N] [--origin-proto http\|https] [--origin-host H] --json` | `cmd_tunnel start` | `mode/running/supervisor/domain/port/origin{port,proto,host,url}/domain_changed/synced` | 否（会重启隧道） |
| （扩展）`kctl.sh tunnel login [--origincert P] [--timeout S] [--force] --json` | `cmd_tunnel login` → `login_cmd_start` | `state/url/cert/expires_in/timeout_s/pid/account/zone/reason/validated` | 是（waiting 复用同一授权；done 不重开） |
| （扩展）`kctl.sh tunnel login --status --json` | `cmd_tunnel login` → `login_cmd_status` | 同上，`state ∈ waiting\|done\|failed\|expired\|none` | 是（只读+对账） |
| （扩展）`kctl.sh tunnel create --name <t> --hostname <h> [--cert P] [--origin-port N] --json` | `tunnel_create_local` | `created/reused/name/tunnel_id/hostname/cert/creds/token_fallback/account/zone/origin/config/ingress/route` | 是（同名同 hostname 复用） |
| （扩展）`kctl.sh tunnel attach --node N --project K [--port 443] --json` | `cmd_tunnel attach` → `tunnel_attach` | `attached/node/project/server/sni/port/reason/message/unsupported` | 是（重复 attach 覆盖登记） |
| `kctl.sh tunnel stop --json` | `cmd_tunnel stop` | `running/unit_state/previous_pid` | **是** |
| `kctl.sh tunnel restart --json` | `cmd_tunnel restart` | 同 start + `restarted:true` | 否 |
| `kctl.sh tunnel domain --json` | `cmd_tunnel domain` | `available/domain/url/mode/running/domain_age_s/stale/obtained_at` | 是（只读，会顺带从日志补抓） |
| `kctl.sh tunnel sync --json` | `cmd_tunnel sync` | `synced/changed/domain/target/path/previous_domain/updated_at` | **是** |
| `kctl.sh journal [--limit N] --json` | `cmd_journal` | `keep/total/count/events[]` | 是 |
| （扩展）`tunnel rollback --json` | `cmd_tunnel rollback` | `rolled_back/domain/previous/path` | 否 |
| （扩展）`health [--name <t>|--all] --json` | 定时器调用 | `running/mode/domain/domain_changed/restarted/actions/reconnects` | 否 |
| （扩展）`tunnels list --json` | `cmd_tunnels` | `count/tunnels[{name,mode,domain,state,origin,uptime_s,reconnects,stale,hosts,routes}]` | 是 |
| （扩展）`route add\|list\|remove --name <t> …` | `cmd_route` | `routes[{host,path,origin_port,origin:{proto,host,url},service,static,static_dir}]`、`config`、`ingress_managed` | add/remove 幂等 |
| （扩展）`links list --json` | `cmd_links` | `count/links[{kind,ref,tunnel,host,path,origin_port,origin,synced_domain,domain}]` | 是 |
| （扩展）`tunnel attach --kind local-service …` | `cmd_tunnel attach` | `attached/kind/ref/tunnel/host/path/origin/route_added` | 是（同 ref 覆盖） |
| （扩展）`logs [--name <t>] [--lines N] --json` | `cmd_logs` → `logs_tail/logs_path_safe` | `tunnel/path/lines[]/count`（只读 `cloudflared.log`，默认 40 行、上限 200；无日志时 `lines:[]` 且仍 `ok:true`） | 是（只读） |

统一信封：

```json
{"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}
```

退出码（PCC 侧按此分支，**不要**解析 message）：

| 码 | 含义 | PCC 应做 |
|---|---|---|
| 0 | 成功 | 正常渲染 |
| 1 | 内部错（写盘失败、sync 回滚等） | 显示红色错误 + 建议看 journal |
| 2 | 参数错（缺 token/非法端口/未 start 就 restart / 未网页授权就 create） | 表单校验提示，不要重试 |
| 3 | 不支持（cloudflared 未装 / unit 未落 / 无守护可用） | 引导先跑 `install.sh --yes` |
| 4 | 未找到（`tunnel login --status` 还没有 login 记录） | 显示"尚未授权"，给"开始网页授权"按钮 |
| 6 | 超时（quick 隧道在 N 秒内没拿到域名 / 网页授权超时 `expired`） | 显示"超时/未授权"，允许重新发起 |

## 3. `capabilities` 的真实判据

```jsonc
{
  "commands": {
    "tunnel.start":  {"supported": true, "since": 1, "modes": ["quick","named"],
                      "named_ready": true, "requires": ["cloudflared","supervisor"]},
    "tunnel.login":  {"supported": true, "since": 3, "default_timeout": 300,
                      "cert": "/root/catmi/argo/etc/cert.pem", "state_file": "/root/catmi/argo/state/login.json",
                      "logged_in": true, "state": "done", "nonblocking": true, "requires": ["cloudflared"]},
    "tunnel.create": {"supported": true, "since": 3, "idempotent": true,
                      "requires": ["cloudflared","cert.pem"], "routes_dns": true,
                      "writes_local_config": true, "account": "…", "zone": "…"},
    "tunnel.domain": {"supported": true, "since": 1},
    "tunnel.sync":   {"supported": true, "since": 1, "target": "pcc-subscription", "idempotent": true,
                      "chains": ["subscription","attachments"]},
    "tunnel.origin": {"supported": true, "since": 1, "proto": ["http","https"], "host_default": "127.0.0.1"},
    "tunnel.attach": {"supported": true, "since": 1,
                      "requires": ["kernel:kctl","capability:server.node.set-endpoint"],
                      "projects": ["xray","mihomo","sing-box"], "excluded": ["hysteria2"],
                      "kernel_kctl": "/opt/xray/kctl.sh"},
    "tunnel.journal":{"supported": true, "since": 1, "keep": 200},
    "status":        {"supported": true, "since": 1}
  },
  "supervisor": "systemd",          // 或 nohup（无 systemd 时的等价守护）
  "unit_installed": true
}
```

规则：
- `tunnel.start.supported = cloudflared 可执行 && (systemd 可用则 unit 必须已落，否则 nohup 守护可用)`；
- 不满足时**必须**带 `reason`（例如 `"cloudflared 未安装（跑 install.sh）"`），PCC 原样展示；
- `tunnel.sync` / `tunnel.domain` / `status` / `journal` 不依赖 cloudflared，恒为 `true`；
- `tunnel.attach.supported = 能找到某个内核 kctl`（`ARGO_KERNEL_KCTL` / `ARGO_KERNEL_DIR` /
  `/opt/<project>/kctl.sh`）；`server.node.set-endpoint` 是否真的支持，在 attach 当时再探，
  不支持就返回 `UNSUPPORTED(3)`。

## 4. PCC 侧四个固定落点（照四内核同款）

### 4.1 `manifests/projects/argo.json`（示例，PCC 侧自行调整动作名）

```json
{
  "id": "argo",
  "name": "Argo 隧道",
  "kind": "machine",
  "kctl": "argo/kctl.sh",
  "actions": [
    {"id": "status",  "label": "状态",   "argv": ["status"],                 "risk": "low"},
    {"id": "domain",  "label": "当前域名","argv": ["tunnel","domain"],         "risk": "low"},
    {"id": "journal", "label": "最近事件","argv": ["journal","--limit","50"],  "risk": "low"},
    {"id": "start_quick", "label": "启动临时隧道", "risk": "medium",
     "argv": ["tunnel","start","--tunnel","quick"],
     "params": [{"name":"port","type":"int","default":8080},
                {"name":"timeout","type":"int","default":45}]},
    {"id": "start_named", "label": "启动命名隧道", "risk": "medium",
     "argv": ["tunnel","start","--tunnel","named","--token","{token}","--domain","{domain}"]},
    {"id": "sync",    "label": "同步订阅", "argv": ["tunnel","sync"],    "risk": "medium"},
    {"id": "restart", "label": "重启",     "argv": ["tunnel","restart"], "risk": "high"},
    {"id": "stop",    "label": "停止",     "argv": ["tunnel","stop"],    "risk": "high"},
    {"id": "rollback","label": "回滚域名", "argv": ["tunnel","rollback"],"risk": "high"}
  ],
  "notes": [
    "quick 隧道域名每次重建都会变，官方不保证可用性、200 并发会 429",
    "named 隧道域名稳定，推荐长期使用"
  ]
}
```

### 4.2 `readers.PROBES`（探测三件事：装没装 / 在不在跑 / 域名是什么）

```python
# 建议形状（与其它内核 probe 一致：一次调用拿全，不要拼三次）
ARGO_PROBE = {
    "id": "argo",
    "kctl": "argo/kctl.sh",
    "installed": ["version", "--json"],        # data.cloudflared.installed
    "argv": ["status", "--json"],
    "map": {
        "running":  "data.running",
        "domain":   "data.domain",
        "uptime":   "data.uptime_s",
        "stale":    "data.stale",
        "error":    "data.last_error.message",
        "reconnects": "data.reconnects",
    },
}
```

### 4.3 展示建议（PCC UI）

- 顶部一条**常驻提示**：`quick` 模式下"域名会在重建后失效，客户端请下拉刷新订阅"；
- 徽标：`domain` + `domain_age_s` + `stale` 红点 + `reconnects` 计数；
- `sync.updated_at` 渲染成"订阅已刷新 · <时间>"；
- `last_error.code` 做映射（`DOMAIN_TIMEOUT` / `PROBE_FAILED` / `SYNC_HOOK_FAILED`）。

### 4.4 MCP 工具（能力驱动，内核不声明就拒绝）

```
pcc.tunnel.status  → kctl.sh status --json
pcc.tunnel.domain  → kctl.sh tunnel domain --json
pcc.tunnel.sync    → kctl.sh tunnel sync --json
pcc.tunnel.start   → kctl.sh tunnel start --tunnel quick|named --json（要参数校验）
pcc.tunnel.stop    → kctl.sh tunnel stop --json
```

## 5. 域名 → 订阅链路（sync 到底写什么）

argo **不生成订阅正文**。`sync` 做的是"把域名这个事实原子地交出去"。

顺序是**节点 → 快照 → hook**（先让内核改完，才推进订阅快照；任一节点失败则快照停在上一份）：

0. **已 attach 的节点**：对 `attachments.list` 里 `synced_domain != 当前域名` 的节点，
   依次调用内核契约命令 `server node set-endpoint --name N --server DOMAIN --sni DOMAIN --port P --json`；
   成功后把该行的 `synced_domain` 更新为当前域名（幂等：域名没变不会重复调）。
   失败 → 当前节点记 `sync_failed`，已改成功的节点**尽力回退**到上一个域名，快照不推进，
   `status.stale=true` + `status.sync.failed=true` + 失败原因，退出码 1；
1. 写 `/root/catmi/argo/state/subscription/argo-domain.json`：

```json
{"schema":1,"project":"argo","target":"pcc-subscription",
 "domain":"tunnel.example.com","url":"https://tunnel.example.com",
 "mode":"quick","port":8080,"generation":3,
 "previous_domain":"old-tunnel.example.com",
 "updated_at":"2026-12-09T10:00:00Z"}
```

2. 若配置了 `SYNC_HOOK`（`/root/catmi/argo/etc/argo.conf`），再执行它一次，域名通过
   `{domain}` 占位符或环境变量 `ARGO_DOMAIN` 传入。典型配置：

```conf
# 让内核重新生成 share/订阅（示例命令，按实际内核填）
SYNC_HOOK=/opt/xray/kctl.sh share export --out /srv/sub
```

3. 任一步失败 → 恢复 `argo-domain.json.prev`，退出码 1 + `code=SYNC_HOOK_FAILED`，
   **不会把订阅写坏**。

幂等判据：`argo-domain.json` 里的 `domain` 与当前域名相同 → `changed:false`，不写盘、不跑钩子。

## 6. 产品默认值与风险提示（PCC 必须照实展示）

| 模式 | 默认？ | 域名稳定 | 限制（官方） |
|---|---|---|---|
| `named`（token，手动配） | **推荐** | 稳定 | 需先在 Cloudflare 侧建隧道并配 ingress；本地 ingress 不生效（remote） |
| `named`（网页授权 cert.pem → credentials） | **推荐** | 稳定 | 浏览器登录一次；`tunnel create` 建隧道 + DNS + 本地 ingress（local） |
| `quick` | 应急 | 每次重建都变 | 无可用性保证；主机名每次变；约 200 并发后 429；不支持 SSE |

argo 的默认动作：**不自动启动 quick**（装完是 `intent=stopped`，health 定时器不会拉起）。

## 7. 验收清单（对应契约 §6，逐条给验证方式）

| # | 契约要求 | 本仓库验证方式 | 状态 |
|---|---|---|---|
| 1 | `capabilities` 如实报 5 个键 | `bash tests/smoke.sh` §1；真机 `kctl.sh capabilities --json` | ✅ 已实现（离线自测通过） |
| 2 | `tunnel start --tunnel quick` 能起来并给域名 | smoke §4（假 cloudflared）；真机需外网 | ✅ 代码路径通；真机待验 |
| 3 | 域名变了写 journal 且 `domain` 可查 | smoke §5（追加新域名到日志 → `health` → 断言） | ✅ |
| 4 | `tunnel sync` 幂等，连调两次结果一致 | smoke §4 | ✅ |
| 5 | 进程被 kill 后自动拉回，`reconnects` 增长 | systemd `Restart=always` + `NRestarts`；无 systemd 时 `supervise.sh` 计数。**真机需做 kill -9 实测** | ⚠️ 单元已定义，真机待验 |
| 6 | `journal` 保留最近 200 条，含失败原因 | smoke §5（KEEP=20 缩小验证）+ `journal_rotate` | ✅ |
| 7 | 卸载/停止后不留残余进程 | `install.sh --uninstall` 内 `argo_kill_leftovers` + 自检；smoke §7 | ✅ 代码路径通；真机待验 |

> 真机验收命令（部署到测试机后跑，不要在生产机试）：
> ```bash
> kctl.sh capabilities --json | jq .                                   # 1
> kctl.sh tunnel start --tunnel quick --port 8080 --timeout 60 --json  # 2
> kctl.sh tunnel domain --json                                         # 3
> kill -9 "$(systemctl show -p MainPID --value argo-tunnel)"; sleep 8
> kctl.sh status --json | jq '.data.reconnects'                        # 5，应 ≥1
> kctl.sh journal --limit 200 --json | jq '.data.count'                # 6，≤200
> kctl.sh tunnel stop --json; pgrep -af cloudflared || echo clean      # 7
> ```

## 8. 部署顺序（PCC 侧发布流程）

1. argo 仓库推 `main`（`kctl.sh`、`lib/`、`panel/`、`install.sh`）；
2. PCC 侧 `bash scripts/sync_vendor_kctl.sh`（把 `vendor/kctl/argo/kctl.sh` 与 `lib/` 一起铺过去
   ——**注意本项目的 kctl 依赖 `lib/*.sh`，vendor 必须整目录同步，不能只拷 `kctl.sh`**）；
3. PCC 加 `manifests/projects/argo.json`、`PROBES`、MCP 工具；
4. 目标机跑一次 `bash install.sh --yes`（装 cloudflared + 落 unit）；
5. 面板点"启动命名隧道" → 看 `status.domain` → 确认订阅刷新。

## SYNC_HOOK 落点（已拍板：R5）

**默认走文件，hook 可选**：

1. 默认：`tunnel sync` 原子写 `/root/catmi/argo/state/subscription/argo-domain.json`
   （`{"domain": "...", "tunnel": "quick|named", "ts": ..., "prev": "..."}`）；
   消费方（PCC 或内核同步脚本）读这个文件即可，**argo 不依赖 PCC 内部实现**；
2. 可选：`SYNC_HOOK=/path/to/cmd`（环境变量或 `/root/catmi/argo/etc/argo.env`）——存在时先写文件、再执行 hook，
    hook 失败按"sync 失败"处理并回滚到 `.prev`；
3. 幂等：同一域名重复 sync → `changed:false`，不写文件、不调 hook。

## 部署注意（R6）

PCC 分发本项目时 **必须整目录同步**（`kctl.sh` 依赖 `lib/*.sh`），不能只拷单文件；
与四个内核的 `vendor/kctl/<project>/` 不同，这里是 `vendor/argo/`（整目录）。

## 9. 入口层：支持矩阵、origin 参数与 attach 流程

### 9.1 cloudflared 能传什么

| 传输 | 走 cloudflared | 说明 |
|---|---|---|
| HTTP / HTTPS | ✅ | 命名隧道 `http://127.0.0.1:PORT`；临时隧道 `--url` 本身就是 http |
| WebSocket | ✅ | HTTP 之上，最常用（VLESS/VMess/Trojan + ws） |
| gRPC / gRPC-web | ✅ | HTTP/2 之上（需服务端支持） |
| HTTPUpgrade / XHTTP | ✅（HTTP 系） | 属 HTTP 语义；**需真机实测**，离线无法证明 |
| 裸 TCP（无 HTTP 封装） | ⚠️ 仅 `tcp://` + `cloudflared access tcp` | 客户端要装 cloudflared，不适合普通用户 |
| UDP / QUIC | ❌ | Hysteria2 / TUIC / WireGuard 全部不能走 CDN |
| Reality（裸 TCP + 伪装 TLS） | ❌ | 需要直连服务器 IP，CDN 会截断 |

### 9.2 四内核配合矩阵

| 内核 | 可挂 Argo 的节点形态 | 关键参数 | attach 支持 |
|---|---|---|---|
| **xray** | `vless-ws`、`vmess-ws`、`trojan-ws`、`vless-xhttp` | `server=Argo域名`、`sni=Argo域名`、`port=443`、`path` | ✅（Reality 档不支持） |
| **mihomo** | `vless-ws`、`trojan-ws`、CDN 档（`cdn-v-ws`/`cdn-t-ws`） | `FRONT_DOMAIN=Argo域名`、host/path | ✅ |
| **sing-box** | `vless` + `transport=ws` | `transport=ws`、`tr_path`、`server_name=Argo域名` | ✅ |
| **hysteria2** | ❌ 无 | — | ❌ 直接返回 `UNSUPPORTED(3)` |

### 9.3 origin 参数化（内核入站 → Argo 入口）

```
kctl.sh tunnel start --tunnel quick --origin-port 18080 --origin-proto http --origin-host 127.0.0.1 --json
kctl.sh tunnel start --tunnel named --token "$T" --domain tunnel.example.com --origin-port 18081 --json
```

- `--origin-port` 与 `--port` 是**同一个端口**（内核本地入站），同时给且不一致 → 退出码 2；
- quick：`--url <origin>`；named：显式给过 origin（`ORIGIN_EXPLICIT=1`）才加 `--url <origin>`，
  用本地 ingress 覆盖 dashboard 的远端 ingress；没给过则行为与旧版完全一致；
- `argo.conf` 落 `ORIGIN_PORT/ORIGIN_PROTO/ORIGIN_HOST/ORIGIN_EXPLICIT`；
- `status.data.origin = {port,proto,host,url}`；`capabilities.commands["tunnel.origin"]` 恒为 true。

### 9.4 attach：内核侧需要补的契约命令

Argo **不直接改内核配置**。它唯一会调用的是：

```bash
<kernel>/kctl.sh server node set-endpoint   --name <node_key> --server <argo-domain> --sni <argo-domain> --port <443> --json
```

内核侧要补两件事（协议约定，schema 1 信封不变）：

1. 实现 `server node set-endpoint`：把该节点的 `server`、`sni`（以及 host/server_name）
   改到给定域名与端口，成功返回 `{"ok":true,...}`；
2. 在 `capabilities --json` 的 `commands` 里声明能力：

```json
{"commands":{"server.node.set-endpoint":{"supported":true,"since":1}}}
```

不支持时请明确返回 `{"supported":false,"reason":"..."}` 或退出码 `3`；Argo 的映射：

| 内核返回 | Argo `tunnel attach` | 是否写 attachments / journal |
|---|---|---|
| `ok:true` / 退出 0 | 0 成功 | 写 `attachments.list` + journal `node_attach` |
| capabilities 声明 `supported:false` / 未声明 | **3 `UNSUPPORTED`（不调用 set-endpoint）** | 只写 `node_attach_failed` |
| 退出 3 / code `UNSUPPORTED`/`UNKNOWN_COMMAND` | 3 | 同上 |
| 其他错误 | 1 `ATTACH_FAILED` | 同上 |
| 超时（默认 20s） | 6 `KERNEL_TIMEOUT` | 同上 |

```json
// 成功：journal 事件（额外字段）
{"ts":"…","event":"node_attach","code":"OK","message":"node endpoint pointed to argo domain",
 "from":"","to":"tunnel.example.com",
 "node":"node1","project":"xray","server":"tunnel.example.com","sni":"tunnel.example.com","port":443}
```

`attachments.list` 每行 6 个 TAB 字段：`node  project  server  sni  port  synced_domain`；
域名变更后 `tunnel sync` 只回写 `synced_domain != 当前域名` 的行（幂等）。

### 9.5 域名变更 → 同步链路（PCC 要能展示）

```
域名变化（quick 重建 / named 换域名）
   └─ health 60s 比对 / start / 手动 sync
        └─ tunnel sync
             ├─ 0) 逐节点 set-endpoint（失败：回退已改节点 → sync_failed → stale=true，退出 1）
             ├─ 1) 原子写 argo-domain.json（先备份 .prev）
             └─ 2) SYNC_HOOK（可选；失败同样回滚）
```

`status.data` 现在包含：

```jsonc
{
  "origin": {"port": 18080, "proto": "http", "host": "127.0.0.1", "url": "http://127.0.0.1:18080"},
  "stale": true,                                  // 上次 sync 失败 或 当前域名与已同步域名不一致
  "sync": {"failed": true, "error": "KERNEL_REFUSED: …", "attachments": 2, "updated_at": "…"},
  "attachments": [{"node":"node1","project":"xray","port":443,"synced_domain":"..."}],
  "attachments_count": 2,
  "last_error": {"code":"KERNEL_REFUSED","message":"…","ts":"…"}
}
```

PCC 展示建议：
- "节点 → Argo 入口"显示为**挂载关系**（节点 ID + 隧道 ID），不复制节点配置；
- 徽标同时看 `domain` + `stale` + `sync.failed`；失败时把 `sync.error` 原样展示；
- 选 hysteria2/Reality 时 UI 直接提示"不能走 CDN"（attach 对 hysteria2 返回 3）。

### 9.6 离线验收（本机可跑，不需要 root/网络/cloudflared）

```bash
bash tests/smoke.sh          # 隧道生命周期 + 域名变更 + 回滚
bash tests/origin-attach.sh  # ①origin 进 url ②attach argv ③不支持不调用 ④sync 逐个回写 ⑤失败保 .prev + stale
```

真机还要补的验证（离线无法替代）：真实 cloudflared 的 gRPC/XHTTP 行为、named+`--url`
是否按版本覆盖远端 ingress、内核实现 set-endpoint 后的端到端连通性。


## 10. 多隧道与挂载关系（schema 2 扩展）

> 设计理由、模型对比与自测见 `handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md`。

### 10.1 一句话

**一个名字 = 一条隧道 = 一个 cloudflared 进程**（`--name`，缺省 `default`）；
每条命名隧道内部用**多条 ingress**（hostname → 本地端口）承载多个服务；
跨隧道的 `links` 表把"内核节点 / 内网服务 ↔ 隧道 ↔ 域名"显式化。
default 沿用旧路径/旧单元/旧输出字段，**旧 PCC 零改动**。

### 10.2 PCC 直接消费的三个出口

```
kctl.sh tunnels list --json   # 所有隧道 + 状态（Web 端"隧道列表/状态灯"）
kctl.sh status --json         # 已含 tunnels[] 与 links[]（联动节点/服务状态）
kctl.sh links list --json     # 只取挂载关系（"谁挂在哪条隧道上"）
```

`status.data` 新增：

```jsonc
{
  "tunnels": [{"name":"home","mode":"named","domain":"t.example.com","state":"running",
               "uptime_s":3600,"reconnects":0,"stale":false,
               "origin":{"port":8080,"proto":"http","host":"127.0.0.1","url":"http://127.0.0.1:8080"},
               "hosts":["node1.example.com","svc.example.com"],"routes":2,"unit":"argo-tunnel@home.service"}],
  "tunnels_count": 2,
  "links": [{"kind":"kernel-node","ref":"xray:node1","tunnel":"home",
             "host":"t.example.com","path":"/","origin_port":443,
             "origin":{"proto":"http","host":"127.0.0.1","url":"http://127.0.0.1:443"},
             "service":null,"static_dir":null,
             "synced_domain":"t.example.com","domain":"t.example.com","updated_at":"…"}],
  "links_count": 2,
  "links_source": "links.json"
}
```

渲染建议：

- 隧道卡片 = `tunnels[]` 一条（`state` 做灯：running 绿 / stopped 灰，`stale:true` 黄点，
  `reconnects` 计数、`uptime_s` 做"已运行"）；
- 挂载关系图 = `links[]`：左列 `ref`（`xray:node1` / `svc:nas`），中间 `tunnel`，右列
  `domain`+`host`；`kind` 决定图标与文案（内核节点 / 内网服务）；
- 域名刷新徽标 = 每条 link 的 `synced_domain` 与所在隧道 `domain` 比：不等 ⇒ 该条没跟上。

### 10.3 写操作（PCC 加动作即可，语义与命令行一致）

```jsonc
{"id":"tunnels",   "argv":["tunnels","list"],  "risk":"low"}
{"id":"links",     "argv":["links","list"],    "risk":"low"}
{"id":"route_add", "argv":["route","add","--name","{tunnel}","--host","{host}",
                           "--origin-port","{port}","--path","{path}"], "risk":"medium"}
{"id":"attach_svc","argv":["tunnel","attach","--kind","local-service","--name","{tunnel}",
                           "--service","{service}","--host","{host}"], "risk":"medium"}
{"id":"route_del", "argv":["route","remove","--name","{tunnel}","--host","{host}"], "risk":"high"}
```

参数校验在 argo 侧（缺 host/端口、非法 path、quick 隧道加 ingress → 2/3），
PCC 只按退出码分支即可，不要自己拼 ingress 文件。

### 10.4 sync 的逐条结果（回答"临时域名换了，客户端配置都换了吗"）

`tunnel sync [--name <t>] --json` 现在返回：

```jsonc
{"synced":true,"changed":true,"domain":"t2.example.com","tunnel":"home",
 "links":[{"kind":"kernel-node","ref":"xray:node1","tunnel":"home","host":"t2.example.com",
           "status":"updated","reason":null,"synced_domain":"t2.example.com"},
          {"kind":"local-service","ref":"svc:nas","tunnel":"home","status":"updated",
           "reason":null,"synced_domain":"t2.example.com"},
          {"kind":"kernel-node","ref":"mihomo:cdn","tunnel":"other",
           "status":"skipped","reason":"other-tunnel","synced_domain":"o.example.com"}],
 "links_updated":2,"links_skipped":1,"links_failed":0}
```

- `kernel-node`：真调内核 `server node set-endpoint`（失败 → `failed` + 原因，快照不推进）；
- `local-service`：**只更新 links**（它没有内核配置），`status=updated`；
- 其它隧道的条目：`skipped/other-tunnel`；
- 幂等重复 sync：`skipped/already-synced`，不再重复调内核。

同时维护两个"一次拿全"的文件：

```
/root/catmi/argo/state/links.json                        # 挂载关系（物化视图）
/root/catmi/argo/state/subscription/tunnels.json         # 所有隧道 + 当前域名 + 同步时间
/root/catmi/argo/state/tunnels/<t>/subscription/argo-domain.json   # 每条命名隧道自己的域名快照
```

### 10.5 能力声明（PCC 按能力开关 UI，不要猜）

```jsonc
"tunnel.tunnels":  {"supported":true,"since":2}
"tunnel.route":    {"supported":true,"since":2,
                    "models":["one-tunnel-many-hostnames","multi-process"],
                    "default_model":"one-tunnel-many-hostnames"}
"tunnel.route.static":{"supported":true,"since":2,"default":false,
                    "modes":["http_status:404","http://127.0.0.1:<port>"]}
"tunnel.links":    {"supported":true,"since":2,"kinds":["kernel-node","local-service"],
                    "path":"/root/catmi/argo/state/links.json"}
"tunnel.attach":   {"…":"…","kinds":["kernel-node","local-service"]}
"tunnel.start":    {"…":"…","name":true,"default_name":"default","named_only_for_multi":true}
```

### 10.6 机器事实（PCC 不用知道，但排障要知道）

- 命名隧道：`/root/catmi/argo/state/tunnels/<name>/{state.env,routes.list,links 不在此,subscription/,…}`
  与 `/root/catmi/argo/etc/tunnels/<name>/{argo.conf,token.env(0600),ingress.yml}`；
- 单元：default `argo-tunnel.service`；命名 `argo-tunnel@<name>.service`（模板单元）；
- `health` 默认仍只查 default；`health --all` 逐条（cron/PCC 定时均可）；
- `ARGO_TUNNEL_NAME=<name>` 是子进程（`argo-run` / `supervise.sh`）唯一的作用域入口。

## 11. Cloudflare 授权：API token 手动配 vs 网页登录（cert.pem）

> 两种都是 named 隧道（域名固定）；区别是"谁在 Cloudflare 侧建隧道/配 ingress"。

| | API token（手动配） | 网页登录（cert.pem） |
|---|---|---|
| 流程 | 用户在 Cloudflare 面板建隧道、配 ingress、复制 token | 浏览器打开 Argo 给的链接登录一次；Argo 用账号证书调 `cloudflared tunnel create` + `route dns` |
| 凭据 | `/root/catmi/argo/etc/token.env`（0600） | `/root/catmi/argo/etc/cert.pem`（0600，账号级）+ 每条隧道 credentials JSON（0600） |
| ingress | Cloudflare 侧（remote），本地 `ingress.yml` 不使用 | Argo 本地 `ingress.yml` + credentials（local） |
| 适用 | 已在面板管理；只有 token | 想少手配、让 Argo 管本地路由；需要长期稳定域名 |

### 11.1 `tunnel login`（非阻塞网页授权）

```json
{"ok":true,"code":"OK","message":"等待浏览器授权","data":{
  "state":"waiting",
  "url":"https://dash.cloudflare.com/argotunnel?aud=&callback=https%3A%2F%2Flogin.cloudflareaccess.org%2F…",
  "cert":"/root/catmi/argo/etc/cert.pem",
  "account":null,"zone":null,"reason":null,"message":null,
  "started_at":"2026-12-15T10:00:00Z","expires_at":"2026-12-15T10:05:00Z",
  "expires_in":299,"timeout_s":300,"pid":1234,"validated":false},
  "meta":{"schema":1,"project":"argo"}}
```

- `--json` 在拿到授权链接后**立即**返回（`state=waiting`），后台 worker 继续等浏览器回调；
- `--timeout` 默认 300s；`--force` 结束旧 worker 重新开；`--origincert` 默认 `/root/catmi/argo/etc/cert.pem`；
- 轮询：`kctl.sh tunnel login --status --json`。状态机与退出码：

| state | 含义 | `--status` 退出码 | 说明 |
|---|---|---|---|
| `waiting` | 等待浏览器登录 | 0 | 回执带 `url`/`expires_in`；重复 `login` 复用同一授权链接 |
| `done` | 已授权并验证 | 0 | cert 存在、可解析、`cloudflared tunnel list` 通过；带 `account`/`zone`/`validated:true` |
| `failed` | 失败 | 1（`UNSUPPORTED` 为 3，`INVALID_ARGUMENT` 为 2） | `reason` ∈ `CLOUDFLARED_FAILED`/`CERT_NOT_CREATED`/`CERT_INVALID`/`CERT_VALIDATE_FAILED`/`URL_TIMEOUT`/`WORKER_GONE`/`UNSUPPORTED` |
| `expired` | 超时 | 6 | `reason=LOGIN_TIMEOUT`；没有写出 cert；状态写原因 |
| `none` | 还没有记录 | 4 | 只有 `--status` 会出现 |

- **不会假装成功**：只有 cert 存在、能解析出 `accountID/zoneID`、且 `cloudflared tunnel list` 成功才写 `done`；
  任何一步失败都写 `failed`/`expired` + `reason`，PCC 按上表分支即可。
- 状态文件 `/root/catmi/argo/state/login.json`（0600）；日志 `/root/catmi/argo/state/login.log`（0600）。
  **不含 cert 内容、私钥、apiToken、tunnel token**；`account`/`zone` 是证书里的 ID，不是密钥。
- 定时器/PCC 都不要反复调 `tunnel login` 发新链接：先查 `--status`，`waiting` 就直接展示已有 `url`。

### 11.2 `tunnel create`（用本地授权建 named 隧道 + DNS + ingress）

```json
{"ok":true,"code":"OK","message":"named tunnel ready","data":{
  "created":true,"reused":false,"name":"home","tunnel_id":"<uuid>",
  "hostname":"tunnel.example.com","cert":"/root/catmi/argo/etc/cert.pem",
  "creds":"/root/catmi/argo/etc/tunnels/home/<uuid>.json","token_fallback":false,
  "account":"<account-id>","zone":"<zone-id>",
  "origin":{"port":8080,"proto":"http","host":"127.0.0.1"},
  "config":"/root/catmi/argo/etc/tunnels/home/argo.conf",
  "ingress":"/root/catmi/argo/etc/tunnels/home/ingress.yml","route":true},
  "meta":{"schema":1,"project":"argo"}}
```

- 幂等：同名隧道已存在就复用（`created:false,reused:true`），DNS 路由同目标重复调用也成功；
  只有 `cloudflared tunnel create` 真的新建时 `created` 才为 true。
- 写什么：`argo.conf`（`MODE=named` / `TUNNEL_ID` / `CREDS` / `DOMAIN` / `ORIGIN_*`）、
  `<uuid>.json`（credentials，0600）、`ingress.yml`（hostname → origin）、`routes.list`；
  并调用 `cloudflared tunnel route dns` 建 CNAME。
- 建完后直接 `kctl.sh tunnel start --tunnel named --name <t>`：会复用已落盘的 credentials，
  不需要再传 `--token`/`--creds`。
- 失败 reason：`NOT_LOGGED_IN`/`CERT_INVALID`/`CREATE_FAILED`/`TUNNEL_LIST_FAILED`/
  `DNS_ROUTE_FAILED`/`ROUTE_FAILED`/`NO_CREDENTIALS`/`UNSUPPORTED`；对应退出码按 §2 表。
- 同名隧道在 Cloudflare 侧已存在但本地没有 credentials 时，会退回取 `cloudflared tunnel token`
  并保存到 0600 的 `token.env`（回执 `token_fallback:true`）；此时 ingress 退回远端管理。
- `--overwrite-dns` 仅在域名被别的记录占用时使用（默认不覆盖别人的 DNS）。

### 11.3 安全注意（PCC 必须照做）

- 不要把 `cert` 路径以外的东西渲染/回传：cert 内容、credentials JSON、token、apiToken 都不在回执里；
  PCC 也不要读取 `/root/catmi/argo/etc/cert.pem` 或 credentials 文件。
- 展示授权链接时提示"这是一次性授权链接，请本人在浏览器打开"；处理完后不要把它写进日志/聊天/工单。
- `cert.pem`、credentials、`token.env` 都是 0600；如果怀疑泄露，到 Cloudflare 侧吊销该隧道并重新
  `tunnel login` + `tunnel create`。

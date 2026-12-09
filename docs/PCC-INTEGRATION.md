# Argo × PCC 对接说明

> 目标读者：改 PCC 的人、改 argo 的人。
> 契约原文：`handoff/design-2026-12-09/ARGO-NEW-PROJECT-CONTRACT.md`。
> 一句话：**PCC 不需要改代码逻辑，只要加一个 manifest、一个 probe、一个 MCP 工具，就能接管 argo。**

## 1. 铁律

1. PCC **只**通过 `kctl.sh <cmd> --json` 与 argo 对话；不读 `/var/lib/argo/*`、不猜能力、不替 argo 改配置。
2. `capabilities` 的 `supported` 必须是真实判据（没装 cloudflared 就是 `false` + `reason`）。
3. 域名只有一处真源：`argo`。PCC 展示它、把它同步进订阅链路，但**不自己存一份**。
4. 一次调用只读一行 JSON（`--json` 模式下 stdout 只有一行；诊断全部在 stderr）。

## 2. 命令面 ↔ 契约逐条对应

| 契约要求（§2） | 本仓库实现 | 关键 data 字段 | 幂等 |
|---|---|---|---|
| `kctl.sh version --json` | `cmd_version` | `name/version/schema/supervisor/cloudflared{installed,path,version}` | 是 |
| `kctl.sh capabilities --json` | `cmd_capabilities` | `commands.{tunnel.start,tunnel.stop,tunnel.restart,tunnel.domain,tunnel.sync,tunnel.rollback,tunnel.journal,status,health}` | 是 |
| `kctl.sh status --json` | `cmd_status` | `running/unit_state/mode/domain/domain_age_s/stale/uptime_s/reconnects/last_error{code,message,ts}/next_retry_in/port/pid/sync{...}` | 是 |
| `kctl.sh tunnel start [--tunnel quick|named] [--token T\|--creds P] --json` | `cmd_tunnel start` | `mode/running/supervisor/domain/port/domain_changed/synced` | 否（会重启隧道） |
| `kctl.sh tunnel stop --json` | `cmd_tunnel stop` | `running/unit_state/previous_pid` | **是** |
| `kctl.sh tunnel restart --json` | `cmd_tunnel restart` | 同 start + `restarted:true` | 否 |
| `kctl.sh tunnel domain --json` | `cmd_tunnel domain` | `available/domain/url/mode/running/domain_age_s/stale/obtained_at` | 是（只读，会顺带从日志补抓） |
| `kctl.sh tunnel sync --json` | `cmd_tunnel sync` | `synced/changed/domain/target/path/previous_domain/updated_at` | **是** |
| `kctl.sh journal [--limit N] --json` | `cmd_journal` | `keep/total/count/events[]` | 是 |
| （扩展）`tunnel rollback --json` | `cmd_tunnel rollback` | `rolled_back/domain/previous/path` | 否 |
| （扩展）`health --json` | 定时器调用 | `running/mode/domain/domain_changed/restarted/actions/reconnects` | 否 |

统一信封：

```json
{"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}
```

退出码（PCC 侧按此分支，**不要**解析 message）：

| 码 | 含义 | PCC 应做 |
|---|---|---|
| 0 | 成功 | 正常渲染 |
| 1 | 内部错（写盘失败、sync 回滚等） | 显示红色错误 + 建议看 journal |
| 2 | 参数错（缺 token/非法端口/未 start 就 restart） | 表单校验提示，不要重试 |
| 3 | 不支持（cloudflared 未装 / unit 未落 / 无守护可用） | 引导先跑 `install.sh --yes` |
| 6 | 超时（quick 隧道在 N 秒内没拿到域名） | 显示"隧道在跑、域名未出"，允许再查 `domain` |

## 3. `capabilities` 的真实判据

```jsonc
{
  "commands": {
    "tunnel.start":  {"supported": true, "since": 1, "modes": ["quick","named"],
                      "named_ready": true, "requires": ["cloudflared","supervisor"]},
    "tunnel.domain": {"supported": true, "since": 1},
    "tunnel.sync":   {"supported": true, "since": 1, "target": "pcc-subscription", "idempotent": true},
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
- `tunnel.sync` / `tunnel.domain` / `status` / `journal` 不依赖 cloudflared，恒为 `true`。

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

argo **不生成订阅正文**。`sync` 做的是"把域名这个事实原子地交出去"：

1. 写 `/var/lib/argo/subscription/argo-domain.json`：

```json
{"schema":1,"project":"argo","target":"pcc-subscription",
 "domain":"tunnel.example.com","url":"https://tunnel.example.com",
 "mode":"quick","port":8080,"generation":3,
 "previous_domain":"old-tunnel.example.com",
 "updated_at":"2026-12-09T10:00:00Z"}
```

2. 若配置了 `SYNC_HOOK`（`/etc/argo/argo.conf`），再执行它一次，域名通过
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
| `named`（token / creds） | **推荐** | 稳定 | 需先在 Cloudflare 侧建隧道并配 ingress |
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

1. 默认：`tunnel sync` 原子写 `/var/lib/argo/subscription/argo-domain.json`
   （`{"domain": "...", "tunnel": "quick|named", "ts": ..., "prev": "..."}`）；
   消费方（PCC 或内核同步脚本）读这个文件即可，**argo 不依赖 PCC 内部实现**；
2. 可选：`SYNC_HOOK=/path/to/cmd`（环境变量或 `/etc/argo/argo.env`）——存在时先写文件、再执行 hook，
    hook 失败按"sync 失败"处理并回滚到 `.prev`；
3. 幂等：同一域名重复 sync → `changed:false`，不写文件、不调 hook。

## 部署注意（R6）

PCC 分发本项目时 **必须整目录同步**（`kctl.sh` 依赖 `lib/*.sh`），不能只拷单文件；
与四个内核的 `vendor/kctl/<project>/` 不同，这里是 `vendor/argo/`（整目录）。

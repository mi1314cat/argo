# argo —— Cloudflare 隧道，机器上的一个事实

给 **PCC（proxy-control-center）** 用的 cloudflared 隧道项目：有守护、有状态、有 journal，
临时隧道域名一变就自动回写订阅；**终端里有菜单，PCC 里有面板，走同一份 `kctl.sh`**。

```
PCC（面板/MCP）  ──kctl.sh <cmd> --json──►  argo  ──systemd──►  cloudflared  ──►  Cloudflare
终端面板 menu.sh ──kctl.sh <cmd> --json──►   ▲
                                             └─ 唯一逻辑与唯一真源
```

## 快速开始

```bash
# 1) 装 cloudflared + 落 systemd 单元（Restart=always / RestartSec=5）
bash install.sh --yes

# 2) 起一条临时隧道（没有域名时最快验证）
./kctl.sh tunnel start --tunnel quick --port 8080 --timeout 60 --json

# 3) 看域名 / 状态 / 最近事件
./kctl.sh tunnel domain --json
./kctl.sh status --json
./kctl.sh journal --limit 20 --json

# 4) 长期使用：命名隧道（域名稳定，推荐）
./kctl.sh tunnel start --tunnel named --token "$CF_TUNNEL_TOKEN" \
  --domain tunnel.example.com --json

# 5) 或者直接用终端面板
./panel/menu.sh
```

## 命令面（契约 schema 1）

| 命令 | 作用 |
|---|---|
| `kctl.sh version --json` | 版本、路径、cloudflared 是否就绪、守护类型 |
| `kctl.sh capabilities --json` | 能力表（`supported` 是真实判据，没装就给 `reason`） |
| `kctl.sh status --json` | `running/domain/uptime_s/last_error/reconnects/stale` |
| `kctl.sh tunnel start [--tunnel quick\|named] [--token T\|--creds P] [--domain D] [--port N] [--origin-port N] [--origin-proto http\|https] --json` | 起隧道（`--origin-*` 指向内核本地入站） |
| `kctl.sh tunnel stop\|restart --json` | 停 / 重启（stop 幂等） |
| `kctl.sh tunnel domain --json` | 当前公网域名（临时隧道会变，必须可查） |
| `kctl.sh tunnel sync --json` | 把域名幂等回写订阅快照 + 已 attach 的内核节点（失败自动回滚） |
| `kctl.sh tunnel attach --node N --project xray\|mihomo\|sing-box [--port 443] --json` | 请内核把节点 server/sni 改到当前域名（内核不支持 → `UNSUPPORTED(3)`） |
| `kctl.sh tunnel rollback --json` | 回到上一份可用域名/订阅快照 |
| `kctl.sh journal [--limit N] --json` | 最近事件（默认留 200 条） |

统一信封：`{"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}`
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `6` 超时。

## 保活（这是本项目的重点）

- **进程守护**：systemd `Restart=always` + `RestartSec=5` + `StartLimitIntervalSec=0`
  （没有 systemd 时用 `lib/supervise.sh` 等价守护，语义一致）；
- **域名变更**：`argo-health.timer` 每 60s 比对日志里的域名 → 变了写 journal →
  立刻 `tunnel sync`；同时做一次 HTTPS 探活，连续失败会重启并记 `last_error`；
- **断线重连**：进程层 5s 起（快速失败退避到 300s），域名层 60s→600s 指数退避；
- **可回滚**：`sync` 永远先备份 `.prev`，失败恢复；`status` 里的 `stale` / `domain_age_s`
  让"域名可能已失效"这件事在 PCC 上看得见。

## 布局

```
kctl.sh              # 唯一机器接口（PCC 调这个）
install.sh           # 装 cloudflared + 落 systemd 单元；--uninstall 干净卸载
panel/menu.sh        # 终端面板（只调 kctl.sh）
lib/                 # common/json/state/domain/tunnel/kernel/supervise/run
docs/PROJECT.md      # 项目是什么、边界、状态机
docs/PCC-INTEGRATION.md  # 与 PCC 契约逐条对应 + manifest/probe 示例 + 验收清单
docs/MAINTAINER.md   # 以后改它看哪里（含踩过的坑）
tests/               # 离线自检：smoke.sh（隧道生命周期）+ origin-attach.sh（origin/attach/sync 回写）
```

## 测试

```bash
bash tests/smoke.sh               # 49 项断言：JSON 合法性、退出码、幂等、域名变更→sync、回滚、停止无残余
bash tests/origin-attach.sh       # 62 项断言：origin 进 url、attach argv、不支持不调用、sync 逐节点回写、失败保 .prev + stale
bash install.sh --yes --dry-run   # 安装演练，不落盘
```

## 安全

- token 只出现在 `/etc/argo/token.env`（0600），由 systemd `EnvironmentFile` 读进
  `TUNNEL_TOKEN` 环境变量——**永不进 argv、不进 unit 文件、不进日志**；
- 示例地址一律用 `example.com` / `198.51.100.10`；
- 仓库里不放任何真实凭据。

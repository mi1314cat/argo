# argo —— Cloudflare 隧道管理（多隧道 / 多入口 ingress / 挂载关系，带保活与可回滚的域名回写）

把机器上的一个本地端口，通过 **Cloudflare Tunnel** 暴露成一个公网域名，并且管好它：
进程会被拉起、域名变了会自动回写、每一步都有 journal、失败可以回滚。

适合搭配自建代理内核使用（把 ws/http 入站挂到 CDN 域名上），也适合任何"需要稳定隧道"的场景。
一台机器可以有多条隧道（`--name`，一个名字 = 一个 cloudflared 进程），每条隧道又能用
**多条 ingress**（hostname → 本地端口）把多个内核节点/内网服务挂上去；
"谁挂在哪条隧道上、当前域名是什么"由 `links.json` + `status`/`tunnels` 直接给出。

```
cloudflared ◄──systemd(Restart=always)── argo(本项目) ──HTTP──► 127.0.0.1:<本地端口>
     │                                      │
     └──► Cloudflare 边缘 ◄── 域名 ──────────┴── journal / 状态 / 回滚
```

## 它解决什么问题

临时隧道（quick）只有 `nohup`，进程挂了没人管；域名每次重建都会变，变了之后订阅与客户端链接就全废；
命名隧道（named）稳定，但没有状态可查、没有回滚。

本项目把这些收成一套：**同一份 `kctl.sh`，终端面板和外部系统都调它**。

## 快速开始

```bash
# 1) 装 cloudflared + 落 systemd 单元（Restart=always / RestartSec=5）
bash install.sh --yes

# 2) 临时隧道（没有域名时最快验证；域名每次都会变）
./kctl.sh tunnel start --tunnel quick --origin-port 8080 --json

# 3) 命名隧道（域名稳定，长期使用推荐）
#    方式 A：网页授权（推荐，浏览器点一次登录；cert.pem 落 /root/catmi/argo/etc/cert.pem）
./kctl.sh tunnel login --json                 # 打开返回的 url 登录一次（非阻塞）
./kctl.sh tunnel login --status --json        # waiting → done
./kctl.sh tunnel create --name home --hostname tunnel.example.com --origin-port 8080 --json
./kctl.sh tunnel start --tunnel named --name home --json

#    方式 B：面板 API token（自己在 Cloudflare 面板建隧道/配 ingress）
./kctl.sh tunnel start --tunnel named --token "$CF_TUNNEL_TOKEN" --domain tunnel.example.com --json

# 4) 查状态
./kctl.sh tunnel domain --json
./kctl.sh status --json
./kctl.sh journal --limit 20 --json
./kctl.sh logs --lines 40 --json

# 5) 终端面板（菜单式，内部只调 kctl.sh）
./panel/menu.sh
```

## 安装布局（统一 /root/catmi）

默认根 `CATMI_ROOT=/root/catmi`，本项目在 `/root/catmi/argo/{代码,etc,state}`，
systemd 单元仍在 `/etc/systemd/system`，命令软链 `/usr/local/bin/{argo,argo-kctl}`。
旧布局 `/opt/argo`、`/etc/argo`、`/var/lib/argo` 在更新时自动迁移（cert/token/login
原样搬移不丢登录态）并留软链兼容；权限：根/项目/etc/state 0750，凭据 0600。
覆盖：`CATMI_ROOT` 改根，`ARGO_PREFIX/ARGO_ETC_DIR/ARGO_STATE_DIR` 单独改。

## 命令面（schema 1，单行 JSON）

| 命令 | 作用 |
|---|---|
| `version --json` | 版本、路径、cloudflared 是否就绪、守护类型 |
| `capabilities --json` | 能力表；`supported` 是真实判据，缺依赖时带 `reason` |
| `status --json` | `running / domain / uptime_s / last_error / reconnects / stale / origin` |
| `tunnel start [--name <t>] [--tunnel quick\|named] [--token T\|--creds P] [--domain D] [--origin-port N] [--origin-proto http\|https] --json` | 起隧道（`--name` 缺省 default）；`--origin-*` 指定被穿透的本地端口；非默认隧道必须 named；named 会复用已落盘的 token/credentials |
| `tunnel login [--origincert PATH] [--timeout S] [--force] --json` | 网页授权（cert.pem）；立即返回 `{url,state:"waiting",...}`，后台等浏览器回调；`--status` 查 `waiting\|done\|failed\|expired` |
| `tunnel create --name <t> --hostname <h> [--cert PATH] [--origin-port N] --json` | 用 cert.pem 建 named 隧道（`cloudflared tunnel create`）+ 路由 DNS + 写本地 ingress；同名已存在则复用 |
| `tunnel stop / restart --json` | 停止 / 重启（stop 幂等） |
| `tunnel domain --json` | 当前公网域名（临时隧道会变，因此必须可查） |
| `tunnel sync [--name <t>] --json` | 把当前域名幂等回写到订阅快照与已挂载对象；**逐条**给 `links[].status/reason`；失败自动恢复上一份 |
| `tunnel attach --node N --project <kernel> [--name <t>] [--port 443] --json` | 请内核把某个节点的 server/sni 指到当前域名（内核不支持时返回 `UNSUPPORTED`） |
| `tunnel attach --kind local-service --service http://127.0.0.1:8080 --host svc.example.com --json` | 把任意内网服务挂到隧道（同时建一条 ingress 路由） |
| `tunnels list --json` | 所有隧道：`name/mode/domain/state/uptime_s/reconnects/stale/origin/hosts` |
| `route add\|list\|remove --name <t> --host a.example.com --origin-port N [--path /x] --json` | 一条隧道多条 ingress；`--static-dir` 开可选静态伪装页（默认关） |
| `links list --json` | 跨隧道的挂载关系：`kind(kernel-node\|local-service)/ref/tunnel/host/synced_domain` |
| `status --json` | 除旧字段外，新增 `tunnels[]` 与 `links[]`（Web 端联动隧道/节点状态） |
| `tunnel rollback --json` | 回到上一份可用域名/快照 |
| `journal [--limit N] --json` | 最近事件（默认保留 200 条） |
| `logs [--name <t>] [--lines N] --json` | 只读隧道日志（默认 40 行、上限 200）；返回 `{tunnel,path,lines[],count}`，没有日志时 `lines:[]` 不报错；不带 `--json` 时直接打印日志正文 |

统一信封：`{"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}`
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时。

### 终端面板（`panel/menu.sh`）

菜单只调 `kctl.sh --json`；**唯一例外**是第 7 项的安装/卸载，它直接调 `install.sh`
（安装发生在 kctl 可用之前，见 `panel/menu.sh` 顶部说明）。

```
1) 快速上手 / 环境自检       —— version + capabilities + login --status + 隧道数量，给下一步建议
2) 隧道列表（切换当前隧道）   —— tunnels list；切换后所有动作自动带 --name
3) 新建隧道                  —— quick / named（网页登录 → 选/填 hostname → tunnel create）/ token / credentials
4) 当前隧道                  —— 启动 / 停止 / 重启 / 同步 / 回滚 / 只看域名
5) 挂载与路由                —— links list / route list·add·remove / attach kernel-node / attach local-service
6) 健康与日志                —— health --all、health --name、journal、logs
7) 安装 / 更新 / 卸载 Argo   —— install.sh --yes / --uninstall（保留状态历史，不执行 --purge）
8) 诊断                      —— version + capabilities 逐条 supported/reason
0) 退出
```

每屏顶部固定显示：运行状态、模式、当前隧道、域名+年龄/stale、守护/unit、重连次数、上次错误、挂载数。
能力为 false 的项不出现按钮，只打印 capabilities 给的 `reason`；网页登录是非阻塞的
（打印授权 URL → 回车刷新 `--status` → `q` 返回）。

## 保活

- **进程层**：systemd `Restart=always` + `RestartSec=5` + `StartLimitIntervalSec=0`
  （无 systemd 时走 `lib/supervise.sh` 的等价守护）；每次拉起都会 `reconnects+1` 并写 journal。
- **域名层**：`argo-health.timer` 每 60s 比对日志里的最新域名 → 变更即写 journal 并立刻 `tunnel sync`；
  同时做 HTTPS 探活，连续失败记 `last_error` 并按 60s→600s 指数退避重启。
- **回滚**：`sync` 永远先写 `.prev` 快照，失败恢复；`status.stale` / `domain_age_s` 让"域名可能已失效"可见。

## Cloudflare 授权有两种

| 方式 | 谁在 Cloudflare 侧建隧道/配 ingress | Argo 怎么用 | 适合 |
|---|---|---|---|
| **API token**（手动配） | 你自己在面板建隧道、配 ingress、复制 token | `tunnel start --tunnel named --token T --domain D`；token 只落 `/root/catmi/argo/etc/token.env`（0600），ingress 是远端（remote），本地 `ingress.yml` 不生效 | 你已经在面板管理隧道；或只有 token 的机器 |
| **网页登录**（cert.pem） | Argo 用账号证书调 `cloudflared tunnel create` / `route dns` | `tunnel login` 浏览器点一次 → 生成 `/root/catmi/argo/etc/cert.pem`（0600）→ `tunnel create` 写 credentials JSON + 本地 ingress，之后 `tunnel start --tunnel named --name <t>` 直接复用 | 想少手配、让 Argo 管本地 ingress；域名长期固定 |

- 网页登录是**账号级一次性授权**：`cert.pem` 只在登录回调后由 cloudflared 写出，之后建多条
  named 隧道共用它；当前 cloudflared 的 `login` 实际写 `~/.cloudflared/cert.pem`（不认 `--origincert`），
  Argo 用临时 HOME 隔离登录进程，成功后搬到 `/root/catmi/argo/etc/cert.pem` 并清理临时目录；
  `cloudflared tunnel create` 会再为每条隧道生成独立 credentials JSON（0600），
  运行隧道时用的是 `--credentials-file <uuid>.json`，不是每次运行都读 cert.pem。
- `tunnel login` 是**非阻塞**的：`--json` 先返回授权 URL（`state:"waiting"`），后台 worker 等回调；
  `tunnel login --status --json` 轮询 `waiting|done|failed|expired`。超时（默认 300s）→ `expired` + 退出码 6；
  失败/超时都**不会**谎报成功，状态文件写原因。
- 状态文件 `/root/catmi/argo/state/login.json`（0600），只记 URL / cert 路径 / account / zone / 时间 / 状态；
  **不写 cert 内容、私钥、apiToken 或 tunnel token**。授权 URL 本身含一次性回调参数，按敏感链接对待。
- cert 内容只在 cloudflared 进程内使用；Argo 只在需要时用 `base64 -d` 读 `ARGO TUNNEL TOKEN` 里的
  `accountID` / `zoneID`（回执用），不输出 `apiToken`。
- 安全注意：cert.pem 与 credentials JSON 都是 0600，`/root/catmi/argo/etc` 与 `/root/catmi/argo/state` 是 0750；
  不要把 cert/credentials 打进日志、聊天或 Git；泄露后到 Cloudflare 吊销隧道并重新登录。

## 安全设计

- 隧道 token 只落在 `/root/catmi/argo/etc/token.env`（权限 0600），由 systemd 的 `EnvironmentFile` 读入环境变量
  `TUNNEL_TOKEN`：不进 argv、不进 unit 文件、不进日志；
- 网页授权的 `cert.pem` 与 named 隧道的 credentials JSON 都是 0600；`login.json` 也是 0600；
- 状态与快照在 `/root/catmi/argo/state/`；卸载（`install.sh --uninstall`）会清理 unit 与 timer，不动 `/root/catmi/argo/state` 里的历史。

## 布局

```
kctl.sh                  # 唯一机器接口
install.sh               # 安装/卸载（cloudflared + unit + timer）
panel/menu.sh            # 终端面板（只调 kctl.sh）
lib/                     # common/json/state/domain/tunnel/kernel/tunnels/links/login/supervise/run
docs/PROJECT.md          # 项目边界与状态机
docs/PCC-INTEGRATION.md  # 与外部系统的接口约定（含 manifest/probe 示例）
docs/MAINTAINER.md       # 维护指引与已知坑
# 多隧道设计与验收：handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md
tests/                   # 离线自检（smoke / origin-attach / multi-tunnel / panel-purity …）
```

## 测试

```bash
bash tests/smoke.sh          # 70 项：JSON 合法性、退出码、幂等、域名变更→sync、回滚、logs、停止无残余
bash tests/origin-attach.sh  # 62 项：origin 进 url、attach argv、不支持不调用、sync 逐节点回写、失败保 .prev
bash tests/multi-tunnel.sh   # 120 项：多隧道列表、ingress 路由/静态页、links 两类挂载、逐条 sync、坏输入
bash tests/cflogin.sh        # 91 项：网页授权状态机（waiting/done/failed/expired）+ cert 建 named + 幂等
bash tests/panel-purity.sh   # 62 项：面板只调 kctl（静态）+ 假 kctl 驱动菜单（不卡死/带 --name/不放假按钮）
bash install.sh --yes --dry-run
```

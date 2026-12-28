# Argo 维护者手册

> 你以后要改 argo 时看这一页。目标是：**任何改动都不破坏"一份逻辑、两个入口"和"域名只有一个真源"。**

## 1. 代码地图（改哪、别碰哪）

| 文件 | 职责 | 改动风险 |
|---|---|---|
| `kctl.sh` | 参数解析 + 信封 + 退出码 + 命令分派 | 高：PCC 直接依赖 |
| `lib/common.sh` | 路径/配置/状态键值/锁/日志/二进制探测/supervisor 选择 | 高：所有命令都过它 |
| `lib/json.sh` | `jesc/jstr/jbool/jnum` + 信封 + TUI 用取值 | 高：输出合法性 |
| `lib/state.sh` | journal、退避、域名记录（current/prev/last_good） | 中 |
| `lib/domain.sh` | 从日志抓域名、格式校验、HTTPS 探活 | 中：日志格式变化只影响这里 |
| `lib/tunnel.sh` | 生命周期全部实现（start/stop/restart/domain/sync/rollback/status/health） | 高 |
| `lib/kernel.sh` | 内核回写适配器：kctl 定位、能力探测、set-endpoint 契约调用、attachments 表、sync 逐节点回写 | 高：唯一会碰内核的代码 |
| `lib/run.sh` | **唯一**构造 cloudflared 命令行的地方（systemd/supervise 都调它） | 高 |
| `lib/supervise.sh` | 无 systemd 时的等价守护（指数退避、reconnects 计数） | 中 |
| `install.sh` | 装二进制、铺代码、写 unit、卸载 | 高 |
| `panel/menu.sh` | 终端面板（只调 kctl） | 低 |
| `tests/smoke.sh` | 离线自检（假 cloudflared，不联网、不 root） | —— |
| `tests/origin-attach.sh` | 离线自检（假 cloudflared + 假内核 kctl，验 origin/attach/sync 回写） | —— |
| `tests/panel-purity.sh` | 面板只调 kctl 的静态断言 + 假 kctl 驱动菜单（不卡死/带 --name/不放假按钮） | —— |

## 2. 四条不能破的规矩

1. **面板不许直接读写状态文件**：`panel/menu.sh` 里只能出现 `"$KCTL" … --json`。
   一旦面板自己 `cat /root/catmi/argo/state/state.env`，两个入口就开始漂移了。
   要看隧道日志就调 `kctl.sh logs --name <t> --lines N --json`（本命令只读 `cloudflared.log`，
   且解析后必须仍在状态目录内），**不许**在面板里 `tail`/`grep` 状态目录。
2. **token 不许进 argv、不许进 unit 文件、不许进 journal**：只落 `/root/catmi/argo/etc/token.env`（0600），
   由 `EnvironmentFile` / `run.sh` 读进环境变量 `TUNNEL_TOKEN`。
   （历史 `token_panel.sh` 把 token 写进 `ExecStart=`，`systemctl cat` 就能看到，别重犯。）
3. **`--json` 模式 stdout 只能有一行**：任何调试输出必须走 stderr 或 `$ARGO_STATE/kctl.log`。
   验收方式：`kctl.sh 某命令 --json | wc -l` 必须是 1。
4. **失败要留退路**：`sync` 必须"备份→原子写→钩子→失败恢复"，`start` 失败必须保留上一份可用域名。
5. **Argo 不许直接改内核配置**：节点地址只能通过契约命令
   `<kernel>/kctl.sh server node set-endpoint --name N --server D --sni D --port P --json` 交给内核去改；
   内核没声明能力就返回 `UNSUPPORTED(3)`，**不写内核文件、不伪造成功**。
   （Argo 只记 `attachments.list`：我请求过哪些节点、上次同步到哪个域名。）

## 3. 常见改动怎么做

### 3.1 新增一个 kctl 子命令

1. `lib/tunnel.sh` 里加实现，只填 `ARGO_OUT_DATA`（**用 `printf '%s'` 拼 JSON**，别手写一长串 `\"`）；
2. `kctl.sh` 的 `cmd_tunnel` case 里加分支 + 退出码映射；
3. `cmd_capabilities` 里**如实**加一条（`supported` 要能算出真实值）；
4. `docs/PCC-INTEGRATION.md` §2 表格补一行；
5. `tests/smoke.sh` 加断言（JSON 合法 + 关键字段 + 退出码）。

### 3.2 改域名抓取逻辑

只动 `lib/domain.sh`。规则：
- 正则匹配 + **取最后一条**命中（cloudflared 重连会重新打印 URL，最后一条才是当前的）；
- 不要学 `awk 'NR==2'`（历史 argosbx 的写法，日志多一行就取错）；
- 抓到后必须过 `domain_valid` 再落盘。

### 3.3 换守护方式 / 改 systemd 单元

- 单元由 `install.sh` 生成，**模板在 `install.sh` 里**（`unit_tunnel` 变量）；
- `ExecStart` 永远指向 `$ARGO_PREFIX/bin/argo-run`，保持单元**静态**：切模式只改 `argo.conf`，
  不重写 unit（少一次 root 写盘，也避免 `daemon-reload` 抖动）；
- `Restart=always` + `RestartSec=5` + `StartLimitIntervalSec=0`（否则连续重启 5 次会被 systemd 放弃）；
- 无 systemd（Alpine/容器）时走 `lib/supervise.sh`：语义对齐（退出即拉起、快速失败退避、计数 reconnects）。

### 3.4 改内核回写契约（attach / sync 链路）

- 适配器在 `lib/kernel.sh`；`kctl.sh tunnel attach` 只做参数校验，然后 `tunnel_attach`：
  1. `kernel_kctl_find <project>`：`ARGO_KERNEL_KCTL` → `ARGO_KERNEL_KCTL_<PROJECT>` →
     `$ARGO_KERNEL_DIR/<project>/kctl.sh` → `/opt/<project>/kctl.sh` → 仓库同级；
  2. `kernel_probe_set_endpoint`：调内核 `capabilities --json`，只有声明
     `commands["server.node.set-endpoint"].supported=true` 才继续；**明确不支持/未声明就直接
     返回 3，不调用**（避免对内核产生盲写）；
  3. `kernel_set_endpoint`：`server node set-endpoint --name ... --sni ... --port ... --json`，
     超时 `ARGO_KERNEL_TIMEOUT`（默认 20s）。
- `attachments.list`（`$ARGO_STATE/attachments.list`）每行 6 个 TAB 字段：
  `node project server sni port synced_domain`。`synced_domain` 是幂等键——等于当前域名就不重复调。
- `attach_sync_pending` 在 `tunnel_sync` 的**最前面**跑（节点→快照→hook）：任一节点失败，
  快照不推进、已改成功的节点**回退到上一个域名**，并且：
    * 回退成功必须 `attach_mark_synced` 把记录也退回旧域名，否则下次 sync 会误判"已同步"而跳过；
    * 写 journal `sync_failed`（含 node/project/server/reason）+ `SYNC_FAILED=1`；
    * `status.stale` 把 `SYNC_FAILED`（以及当前域名与 `SYNC_DOMAIN` 不一致）也算进去，PCC 才看得见；
      域名年龄 `domain_age_s` 只做展示，不参与 stale 判定。
- 改完必须跑 `bash tests/origin-attach.sh`：它用假内核记录 argv，能证明"调了什么、没调什么"。

### 3.5 改退避参数

`lib/state.sh` 的 `backoff_bump`：默认 60→120→240→480→600（`ARGO_BACKOFF_MAX` 可覆盖），
拿到域名即 `backoff_reset`。`supervise.sh` 里另有一套 5→300 的快速失败退避（进程层），两者互不干扰。

### 3.6 删除/卸载

`install.sh --uninstall`（保留 `/root/catmi/argo/etc` 与状态）与 `--purge`（全删）。
卸载后必须 `pgrep -af cloudflared` 为空——`argo_kill_leftovers` 兜底，但**别用 `pkill cloudflared`
这种全局模式**（会误杀别的 cloudflared）。

## 4. 已知坑（都是踩过的）

| 坑 | 现象 | 处理 |
|---|---|---|
| 长串 `\"` 手写 JSON | `bash -n` 报"unexpected EOF matching `"`"，整文件语法崩 | 一律用 `printf '{"k":%s}' "$(jstr ...)"`；改完必跑 `bash -n` + `tests/smoke.sh` |
| `die_arg` 用 `return` | 打了错误 JSON 还继续执行，输出两行、非法参数被当合法 | `die_arg/die_unsup` 里必须 `exit` |
| 守护进程继承锁 fd | 之后所有 `sync`/`health` 卡满 20s 报 LOCK_BUSY | `sup_start` 里 spawn 时加 `9>&-`；`argo_lock` 有 stale owner 自愈 |
| 每命令 fork 太多 | 慢机器上 `status` 要几秒 | 键值读写走纯 bash（`argo_kv_get/set`），`jesc` 不用 `tr`；新代码别在循环里 `$(...)` |
| journal 无限长 | 磁盘涨、`journal --limit` 变慢 | `journal_rotate` 每次 append 后裁剪到 `ARGO_JOURNAL_KEEP`（默认 200） |
| `systemctl` 存在但没有 systemd | 单元写完不生效 | `argo_systemd_ok` 用 `systemctl show-environment` 探 bus，不可达就退化为 nohup 守护 |
| quick 端口写死 | 多实例互踩 | 端口来自 `--port` / `argo.conf PORT`，`/root/catmi/argo/etc` 与 `/root/catmi/argo/state` 都可被 `ARGO_ETC_DIR`/`ARGO_STATE_DIR` 覆盖 |
| 回写失败后"已改节点"没退回 | 一半节点新域名、一半旧域名，客户端部分不通 | `attach_sync_pending` 失败时对已成功节点调 `set-endpoint` 回上一个域名 |
| 回退没更新 attachments | 下次 sync 以为该节点已是新域名而跳过，永久不一致 | 回退成功后必须 `attach_mark_synced`（这里踩过） |
| 先写快照再回写节点 | 节点失败时订阅已推进，客户端拿到坏域名 | 顺序固定：节点 → 快照 → hook；失败时快照停在上一个域名 |
| attach 当成"直接改内核配置" | 两个真源、内核重载后被覆盖 | 只调契约命令；失败如实 `UNSUPPORTED(3)`，附件表只记请求 |
| 面板每屏卡 1s+ | 一屏十几个 `jget` 全走 jq，慢机器/虚拟化上 jq 每次 ~100ms | 面板覆盖成纯 bash 的 `jget/sub_obj`（无 fork），实测整轮菜单 13s→9s（WSL）、真机几百 ms；**别在面板里循环 `$(...)`** |
| 面板先查 `tunnel.create` 再登录 | 没 cert 时 create 恒为 false，永远进不去登录流程 | 先查 `tunnel.login` → 走完登录 → **重新取一次** capabilities 再查 `tunnel.create` |
| 每进一次菜单就新开网页授权 | 旧 worker 被覆盖，用户手上的链接失效 | 面板先 `tunnel login --status`：done 直接用、waiting 复用 URL，只有 none/failed/expired 才新建 |
| quick 默认端口写死 8080 | 实际回源常是 18080，quick 指向没人监听的端口 | 面板默认取 `status.origin.port`（没有才回 8080），并在屏上标明"当前回源端口" |

## 5. 测试

```bash
# 离线（不需要 root、不需要 cloudflared、不联网）
bash tests/smoke.sh
bash tests/origin-attach.sh      # origin 参数 + attach 契约 + sync 逐节点回写 + 失败保 .prev
bash tests/multi-tunnel.sh       # 多隧道 + ingress 路由 + links
bash tests/cflogin.sh            # 网页授权状态机 + cert 建 named
bash tests/panel-purity.sh       # 面板只调 kctl（静态）+ 假 kctl 驱动菜单（不卡死/不放假按钮）

# 语法/静态检查
for f in kctl.sh install.sh panel/menu.sh lib/*.sh tests/*.sh; do bash -n "$f"; done
shellcheck -S error kctl.sh install.sh panel/menu.sh lib/*.sh tests/*.sh

# 安装演练（不落盘、不起服务）
bash install.sh --yes --dry-run
```

真机验收清单见 `docs/PCC-INTEGRATION.md` §7。

## 6. 发布

1. 提交前确认没有把 `/root/catmi/argo/etc/token.env`、`/root/catmi/argo/state/*` 或任何运行期凭据带进仓库；
2. 推 `main`；
3. PCC 侧 `bash scripts/sync_vendor_kctl.sh` —— argo 的 vendor 是**整目录**（`kctl.sh` + `lib/`），
   只同步 `kctl.sh` 会因为缺 lib 直接跑不起来；
4. PCC 发版；目标机 `install.sh --yes`；
5. 真机跑 §5 的验收命令，再交给 PCC 面板点一遍。

## 7. 版本与兼容

- `meta.schema` = `1`，`meta.project` = `"argo"`；**改这两个值等于换协议**，必须同时改契约文档与 PCC。
- `ARGO_VERSION` 在 `lib/common.sh`（单一来源），`version` 与 `capabilities` 都读它。
- 新能力一律"加键"，不改老键语义；`since` 加一。

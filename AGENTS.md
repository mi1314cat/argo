# AGENTS.md — Argo（cloudflared 隧道）

> 项目级规矩。全局规矩（`~/.dsh/AGENTS.md`）优先。示例值一律 `example.com` / `198.51.100.10`。

## 这个仓库是什么
cloudflared 隧道的管理项目：起停/保活/域名回写/多隧道/ingress 路由/挂载关系，kctl 机器接口 + 终端面板。

## 机器接口（PCC 只认这个）
```
bash kctl.sh <命令> --json      # 单行 JSON 信封：{ok,code,message,data,meta:{schema:1}}
```
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时 / `7` 依赖缺失。
**能力表不许撒谎**：`capabilities.data.commands[X].supported` 必须等于"现在真的能用"，做不到就报 false + reason。

## 怎么测
- `bash tests/smoke.sh`（70 项：能力表/起隧道/域名/sync 幂等/回滚/logs/残留）
- `bash tests/panel-purity.sh`（62 项：面板只调 kctl + 假 kctl 驱动菜单不卡死）
- `bash tests/install-fixes.sh`（51 项：安装/卸载/清理）
- `bash tests/multi-tunnel.sh`（120 项：多隧道）
- `bash tests/origin-attach.sh`（62 项：attach 校验）
- `bash tests/rate-limit.sh`（12 项：429 限流识别 + 探测失败不重启）
- `bash tests/cflogin.sh`（91 项：网页授权状态机 waiting/done/failed/expired + cert 建 named + 幂等）
- `bash tests/health-all.sh`（42 项：health --all 多隧道 running/domain 不串台 + stale 语义 + 退避护栏）

真机验证在**测试服务器**上做（`ssh <测试机>`），不要在开发工作站跑批量/长时间测试。

## 架构里不明显的地方
1. **quick 隧道会被 Cloudflare 429 限流**：日志出现 `provisioning failed with status 429` 时要报 `RATE_LIMITED`，而不是笼统的 `DOMAIN_TIMEOUT`；`RestartSec` 不能太短（会把自己刷成持续失败）。
2. **探测失败 ≠ 隧道坏了**：探测是从本机访问自己的公网域名，很多 VPS 出站会挡这条回路（本机 000、外网 200）。默认只记录、不重启。
3. `tunnels` 只有 `list`，**没有删除隧道**的命令 —— 面板不许放假按钮。
4. 模型是 `one-tunnel-many-hostnames`：quick 只有一条，多服务靠 `route add` / `attach` 挂到同一域名下。

## 五个通用黄金规则
1. **验证后才说完成。** 改业务逻辑跑测试，改界面真打开看。
2. **跟随周围代码。** 模仿已有文件的命名与结构。
3. **最小改动。** 不做顺手重构，不新增未经同意的依赖。
4. **大错之前先问。** 改公共接口（kctl 命令/回执形状）、删数据、改安装器 —— 先出计划。
5. **每个绿灯就提交。** 完成一个可验证的小步就 commit。

## 红线
- `git commit -F 文件`（`-m` 里带反引号会被 shell 执行）。
- 提交前跑仓库自己的检查器；示例一律用占位符，**不许**真实 IP/域名/凭据。
- kctl 的`--json` 输出必须单行、可被 `jq` 解析；日志一律走 stderr。

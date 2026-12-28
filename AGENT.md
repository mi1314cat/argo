# AGENT.md — Argo 隧道项目接入指南

Cloudflare Tunnel（cloudflared）管理项目。只做隧道管理，不实现内核协议；
其他项目（统一管理、X Core、SB、Mihomo 等）通过非交互接口调用。

## 三种方案

1. **临时隧道 quick**：免登录，`trycloudflare.com` 随机域名，重启可能变化。
2. **固定隧道 Token**：Cloudflare Dashboard 建隧道后用 token 运行，ingress 在 CF 侧远程管理。
3. **固定隧道证书登录**：`tunnel login` 网页授权得 cert.pem，本地建 named 隧道、DNS 路由与 ingress。

## 一键安装

```bash
bash install.sh --yes            # 非交互安装（cloudflared 官方 latest）
bash install.sh --yes --no-start # 只装不启动
bash install.sh --uninstall      # 卸载保留状态；--purge 连状态凭据删
argo                             # 交互面板（菜单）
```

## 非交互接口（kctl.sh，全部 --json）

```bash
kctl.sh version|capabilities|status --json
kctl.sh tunnel start --tunnel quick --origin-port 8080 --json
kctl.sh tunnel start --tunnel named --token <T> --domain <host> --json
kctl.sh tunnel login --json            # 返回授权 URL；--status 查状态
kctl.sh tunnel create --name <t> --hostname <h> --origin-port <n> --json
kctl.sh tunnel stop|restart|domain|sync|rollback [--name <t>] --json
kctl.sh tunnel attach --node <n> --project xray|mihomo|sing-box --json
kctl.sh tunnels list --json
kctl.sh route add|list|remove --name <t> --host <h> --origin-port <n> --json
kctl.sh links list --json
kctl.sh journal|logs|health --json
```

- 输出统一信封 `{ok,code,message,data,meta}`；退出码 0 成功 / 1 内部 / 2 参数 / 3 不支持 / 6 超时。
- token 只走 EnvironmentFile（0600），不进 argv；cert.pem/credentials 0600。
- attach 让内核自己改节点 server/sni 到当前 Argo 域名（X Core vless+ws+ech 档），Argo 不直接改内核配置；quick 域名变化靠 `tunnel sync` 回写。
- 只承载本地 HTTP/WS 入站；Reality/UDP 不能走 CDN。

## 安全边界

- quick 域名公开可达，随机名不是密码；敏感服务用固定隧道 + Access。
- 不提交 token、cert.pem、credentials、服务器信息。

## 安装布局
默认 `/root/catmi/argo/{代码,etc,state}`（CATMI_ROOT 可改根）；旧 `/opt/argo`、`/etc/argo`、`/var/lib/argo` 更新时迁移+软链兼容，cert/token/login 不丢；systemd 单元在 `/etc/systemd/system`，命令软链 `/usr/local/bin/{argo,argo-kctl}`。

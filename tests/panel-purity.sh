#!/usr/bin/env bash
# tests/panel-purity.sh —— 面板"只调 kctl"的静态 + 行为验证（离线，无 root / 无网络 / 无 systemd）
#
# 两件事：
#   A. 静态：panel/menu.sh 里不许出现直接操作系统/状态文件的命令或路径；
#      唯一允许的非 kctl 调用是 install.sh（安装/卸载），且必须只有那两处。
#   B. 行为：用一个**假 kctl** 驱动菜单（printf 喂输入），断言
#      * 不卡死（timeout 兜底）、正常退出；
#      * 每个隧道相关动作都带 --name；
#      * 能力为 false 的项只打印 reason，不调用对应命令（不放假按钮）；
#      * 网页登录是非阻塞的（打印 URL → 输入 q 立刻返回）。
#
# 用法：bash tests/panel-purity.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PANEL="$REPO_DIR/panel/menu.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-panel-test.XXXXXX")"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP"

# ============================================================
# A. 静态断言（源码层面）
# ============================================================
echo "== A 静态：面板只能调 kctl =="
check "panel/menu.sh 存在" "[ -f '$PANEL' ]"
check "bash -n 语法通过" "bash -n '$PANEL'"

# A1 直接操作系统的命令一律禁止
for bad_cmd in systemctl pkill pgrep killall journalctl; do
  check "不含 $bad_cmd" "! grep -qE '(^|[^a-zA-Z0-9_.-])$bad_cmd([^a-zA-Z0-9_.-]|\$)' '$PANEL'"
done

# A2 不许直接碰状态/配置目录（连字面量都不留）
check "不含 /var/lib/argo" "! grep -qF '/var/lib/argo' '$PANEL'"
check "不含 /etc/argo" "! grep -qF '/etc/argo' '$PANEL'"
check "不含 cloudflared 字面量" "! grep -qF 'cloudflared' '$PANEL'"
check "不含 tail/journalctl 读文件" "! grep -qE '(^|[[:space:]])tail[[:space:]]' '$PANEL'"

# A3 唯一的外部命令：install.sh（安装/卸载两处），不许再有别的
n_install=$(grep -c 'bash "\$INSTALL_SH"' "$PANEL")
chkrc "install.sh 恰好被直接调用 2 次（安装/卸载）" "$n_install" 2
check "install.sh 的例外在注释里写明了" "grep -q '唯一例外' '$PANEL'"

# A4 kctl 只有一个入口函数
check "只通过 kc() 调 kctl（\"\$KCTL\" \"\$@\" 出现 1 次）" \
  "[ \"\$(grep -c '\"\\\$KCTL\" \"\\\$@\"' '$PANEL')\" = 1 ]"
check "所有 kctl 调用带 --json" "[ \"\$(grep -c 'kc() { \"\$KCTL\" \"\$@\" --json' '$PANEL')\" = 1 ]"

# A5 不许自己起停进程
check "不含后台/杀进程语法（nohup/&/kill）" \
  "! grep -qE '(^|[[:space:]])(nohup|kill)[[:space:]]' '$PANEL'"

# ============================================================
# B. 行为：假 kctl 驱动菜单
# ============================================================
echo "== B 行为：假 kctl 驱动菜单 =="

FAKE="$TMP/fake-kctl.sh"
FAKE_LOG="$TMP/invocations.log"
: >"$FAKE_LOG"
FAKE_INSTALL="$TMP/fake-install.sh"
cat >"$FAKE_INSTALL" <<'FI'
#!/usr/bin/env bash
echo "fake install.sh called: $*"
FI
chmod +x "$FAKE_INSTALL"

cat >"$FAKE" <<'FAKE_KCTL'
#!/usr/bin/env bash
# 假 kctl：只认菜单会用到的那几条命令，输出与真 kctl 同形的单行 JSON。
printf '%s\n' "$*" >>"$FAKE_KCTL_LOG"
args=(); for a in "$@"; do [ "$a" = "--json" ] && continue; args+=("$a"); done
cmd="${args[0]:-}"; sub="${args[1]:-}"
no_login="${FAKE_NO_LOGIN:-0}"
login_done_counter() { printf '%s' "$(cat "$FAKE_KCTL_DIR/login_count" 2>/dev/null || echo 0)"; }

caps() {
  local login_entry create_entry
  if [ "$no_login" = "1" ]; then
    login_entry='"tunnel.login":{"supported":false,"reason":"cloudflared 未安装（假环境）","since":3}'
  else
    login_entry='"tunnel.login":{"supported":true,"since":3}'
  fi
  if [ "${FAKE_NO_CREATE:-0}" = "1" ]; then
    create_entry=',"tunnel.create":{"supported":false,"reason":"尚未网页授权：cert.pem 不存在（先 tunnel login）","since":3}'
  else
    create_entry=',"tunnel.create":{"supported":true,"since":3}'
  fi
  printf '%s' '{"ok":true,"code":"OK","message":"argo capabilities","data":{"schema":1,"project":"argo","version":"0.2.0","supervisor":"nohup","cloudflared":{"installed":true,"path":"/fake/bin/cloudflared","version":"2099.1.0"},"unit_installed":false,"commands":{'
  printf '%s' '"tunnel.start":{"supported":true,"since":1,"modes":["quick","named"]},'
  printf '%s' '"tunnel.stop":{"supported":true,"since":1},'
  printf '%s' '"tunnel.restart":{"supported":true,"since":1},'
  printf '%s' '"tunnel.domain":{"supported":true,"since":1},'
  printf '%s' '"tunnel.sync":{"supported":true,"since":1},'
  printf '%s' '"tunnel.rollback":{"supported":true,"since":1},'
  printf '%s' '"tunnel.journal":{"supported":true,"since":1},'
  printf '%s' '"logs":{"supported":true,"since":3,"default_lines":40,"max_lines":200},'
  printf '%s' "$login_entry"
  printf '%s' "$create_entry"
  printf '%s' ',"tunnel.attach":{"supported":false,"since":1,"reason":"未发现内核 kctl"},'
  printf '%s' '"tunnel.route":{"supported":true,"since":2},'
  printf '%s' '"status":{"supported":true,"since":1},'
  printf '%s' '"health":{"supported":true,"since":1}'
  printf '%s' '},"notes":["fake"]},"meta":{"schema":1,"project":"argo"}}'
  printf '\n'
}

case "$cmd" in
  version)
    printf '%s\n' '{"ok":true,"code":"OK","message":"argo version","data":{"name":"argo","version":"0.2.0","schema":1,"project":"argo","code_dir":"/fake/argo","prefix":"/opt/argo","state_dir":"/fake/state","etc_dir":"/fake/etc","supervisor":"nohup","unit":"argo-tunnel.service"},"meta":{"schema":1,"project":"argo"}}' ;;
  capabilities) caps ;;
  status)
    printf '%s' '{"ok":true,"code":"OK","message":"argo status","data":{"running":true,"unit_state":"active","mode":"named","supervisor":"nohup","port":'
    printf '%s' "${FAKE_ORIGIN_PORT:-8080}"
    printf '%s\n' ',"pid":123,"domain":"tun.example.com","domain_age_s":42,"domain_generation":1,"stale":false,"uptime_s":600,"reconnects":2,"next_retry_in":0,"last_error":{"code":"","message":"","ts":""},"last_error_message":"","origin":{"port":'"${FAKE_ORIGIN_PORT:-8080}"',"proto":"http","host":"127.0.0.1","url":"http://127.0.0.1:'"${FAKE_ORIGIN_PORT:-8080}"'"},"sync":{"target":"pcc-subscription","updated_at":"2026-01-01T00:00:00Z","domain":"tun.example.com","failed":false,"error":"","attachments":1},"attachments":[],"attachments_count":1,"journal_count":3,"unit":"argo-tunnel@t1.service","tunnel":"t1","tunnels":[],"links":[]},"meta":{"schema":1,"project":"argo"}}' ;;
  tunnels)
    printf '%s\n' '{"ok":true,"code":"OK","message":"tunnels","data":{"count":1,"default_name":"default","model":"one-tunnel-many-hostnames","tunnels":[{"name":"t1","mode":"named","domain":"tun.example.com","state":"running","running":true,"unit":"argo-tunnel@t1.service","uptime_s":600,"reconnects":2,"stale":false,"pid":123,"origin":{"port":8080,"proto":"http","host":"127.0.0.1","url":"http://127.0.0.1:8080"},"hosts":["tun.example.com"],"routes":1}]},"meta":{"schema":1,"project":"argo"}}' ;;
  links)
    printf '%s\n' '{"ok":true,"code":"OK","message":"links","data":{"count":1,"links":[{"kind":"kernel-node","ref":"xray:node-a","tunnel":"t1","host":"tun.example.com","path":"/ws","origin_port":8080,"origin":{"proto":"http","host":"127.0.0.1","url":"http://127.0.0.1:8080"},"service":null,"static_dir":null,"synced_domain":"tun.example.com","domain":"tun.example.com","updated_at":"2026-01-01T00:00:00Z"}],"path":"/fake/links.json"},"meta":{"schema":1,"project":"argo"}}' ;;
  route)
    printf '%s\n' '{"ok":true,"code":"OK","message":"routes","data":{"tunnel":"t1","mode":"named","count":1,"routes":[{"host":"tun.example.com","path":"/","origin_port":8080,"origin_proto":"http","origin_host":"127.0.0.1","service":"http://127.0.0.1:8080","static":false,"static_dir":null,"updated_at":"2026-01-01T00:00:00Z"}],"config":"/fake/ingress.yml","ingress_managed":"local"},"meta":{"schema":1,"project":"argo"}}' ;;
  health)
    case " $* " in
      *" --all "*) printf '%s\n' '{"ok":true,"code":"OK","message":"argo health (all)","data":{"all":true,"count":1,"tunnels":[{"name":"t1","running":true,"domain":"tun.example.com","domain_changed":false,"restarted":false,"actions":""}]},"meta":{"schema":1,"project":"argo"}}' ;;
      *) printf '%s\n' '{"ok":true,"code":"OK","message":"argo health","data":{"running":true,"domain_changed":false,"restarted":false,"actions":"","backoff_remaining":0,"tunnel":"t1"},"meta":{"schema":1,"project":"argo"}}' ;;
    esac ;;
  journal)
    printf '%s\n' '{"ok":true,"code":"OK","message":"argo journal","data":{"tunnel":"t1","keep":200,"total":1,"count":1,"events":[{"ts":"2026-01-01T00:00:00Z","event":"start","message":"mode=named port=8080"}]},"meta":{"schema":1,"project":"argo"}}' ;;
  logs)
    printf '%s\n' '{"ok":true,"code":"OK","message":"argo logs","data":{"tunnel":"t1","path":"/fake/state/tunnels/t1/cloudflared.log","lines":["INF Registered tunnel connection","INF Connection registered"],"count":2},"meta":{"schema":1,"project":"argo"}}' ;;
  tunnel)
    case "$sub" in
      login)
        # FAKE_LOGIN_STATE=none|waiting|done|failed 时固定返回该状态（测试复用逻辑）；
        # 不设时按调用次数：第 1 次 waiting，第 2 次 done（模拟"刷新后授权完成"）。
        fixed="${FAKE_LOGIN_STATE:-}"
        case " $* " in
          *" --status "*)
            if [ -n "$fixed" ]; then
              state="$fixed"
            else
              n=$(login_done_counter); n=$((n + 1)); printf '%s' "$n" >"$FAKE_KCTL_DIR/login_count"
              if [ "$n" -ge 2 ]; then state="done"; else state="waiting"; fi
            fi
            if [ "$state" = "done" ]; then
              printf '%s\n' '{"ok":true,"code":"OK","message":"login status","data":{"state":"done","url":null,"cert":"/fake/cert.pem","account":"acct","zone":"example.com","reason":null,"message":null,"expires_in":0,"validated":true},"meta":{"schema":1,"project":"argo"}}'
            elif [ "$state" = "failed" ]; then
              printf '%s\n' '{"ok":false,"code":"LOGIN_FAILED","message":"Cloudflare 授权失败","data":{"state":"failed","url":null,"cert":"/fake/cert.pem","reason":"CERT_INVALID","expires_in":0,"validated":false},"meta":{"schema":1,"project":"argo"}}'
            elif [ "$state" = "none" ]; then
              printf '%s\n' '{"ok":false,"code":"NO_LOGIN","message":"还没有 login 记录","data":{"state":"none","url":null,"cert":"/fake/cert.pem","reason":null,"expires_in":0,"validated":false},"meta":{"schema":1,"project":"argo"}}'
            else
              printf '%s\n' '{"ok":true,"code":"OK","message":"login status","data":{"state":"waiting","url":"https://dash.cloudflare.com/argotunnel?fake","cert":"/fake/cert.pem","account":null,"zone":null,"reason":null,"message":null,"expires_in":300,"validated":false},"meta":{"schema":1,"project":"argo"}}'
            fi ;;
          *) printf '%s\n' '{"ok":true,"code":"OK","message":"login started","data":{"state":"waiting","url":"https://dash.cloudflare.com/argotunnel?fake","cert":"/fake/cert.pem","expires_in":300,"timeout_s":300,"pid":1,"validated":false},"meta":{"schema":1,"project":"argo"}}' ;;
        esac ;;
      create) printf '%s\n' '{"ok":true,"code":"OK","message":"created","data":{"created":true,"reused":false,"name":"t2","tunnel_id":"uuid-1","hostname":"t2.example.com","cert":"/fake/cert.pem","creds":"/fake/uuid-1.json","account":"acct","zone":"example.com","origin":{"port":8080,"proto":"http","host":"127.0.0.1"},"config":"/fake/argo.conf","ingress":"/fake/ingress.yml","route":true},"meta":{"schema":1,"project":"argo"}}' ;;
      start|stop|restart|sync|rollback|domain) printf '%s\n' '{"ok":true,"code":"OK","message":"done","data":{"running":true,"domain":"tun.example.com","url":"https://tun.example.com","available":true,"changed":true,"target":"pcc-subscription","synced":true},"meta":{"schema":1,"project":"argo"}}' ;;
      attach) printf '%s\n' '{"ok":true,"code":"OK","message":"attached","data":{"attached":true,"kind":"kernel-node","node":"node-a","project":"xray","ref":"xray:node-a","tunnel":"t1","host":"tun.example.com","server":"tun.example.com","sni":"tun.example.com","port":443},"meta":{"schema":1,"project":"argo"}}' ;;
      *) printf '%s\n' '{"ok":false,"code":"INVALID_ARGUMENT","message":"fake: unknown tunnel sub","data":{},"meta":{"schema":1,"project":"argo"}}' ;;
    esac ;;
  *) printf '%s\n' '{"ok":false,"code":"INVALID_ARGUMENT","message":"fake: unknown command","data":{},"meta":{"schema":1,"project":"argo"}}' ;;
esac
FAKE_KCTL
chmod +x "$FAKE"

# 每个假 kctl 用例独立目录（login 计数器）
run_panel() { # run_panel <name> <input> [env...]
  local name="$1" input="$2"; shift 2
  local dir="$TMP/$name" out="$TMP/$name.out" log="$TMP/$name.log"
  mkdir -p "$dir"; : >"$log"
  env ARGO_KCTL="$FAKE" ARGO_INSTALL_SH="$FAKE_INSTALL" \
      FAKE_KCTL_LOG="$log" FAKE_KCTL_DIR="$dir" "$@" \
      bash -c "printf '%b' \"\$1\" | timeout 30 bash \"\$2\"" _ "$input" "$PANEL" \
      >"$out" 2>&1
  printf '%s' "$?"
}

# ---- B1 全流程走一遍（不卡死、退出码 0、各屏有内容）----
INPUT='1\n\n2\n1\n\n0\n3\n0\n4\n1\n\n0\n5\n1\n\n2\n\n0\n6\n1\n\n2\n\n3\n\n4\n\n\n0\n7\n0\n8\n\n0\n'
rc=$(run_panel full "$INPUT")
chkrc "B1 全流程正常退出（timeout 30 未触发）" "$rc" 0
out="$TMP/full.out"; log="$TMP/full.log"
for pat in '环境自检' '隧道列表' '新建隧道' '当前隧道: t1' '挂载总览' '健康巡检' '最近事件' '隧道日志' '能力表'; do
  check "B1 输出含「$pat」" "grep -q '$pat' '$out'"
done
check "B1 列表显示隧道 t1" "grep -q 't1' '$out'"
check "B1 health --all 真被调用" "grep -q 'health --all' '$log'"
check "B1 logs 真被调用" "grep -q 'logs --name t1' '$log'"
check "B1 隧道动作带 --name" "grep -q 'status --name' '$log'"
check "B1 切换后动作仍是 --name（不是只操作 default）" "grep -q -- '--name t1' '$log'"
check "B1 本次没触发安装（未选 7-1）" "! grep -q 'fake install.sh called' '$out'"

# ---- B2 能力为 false：只打印 reason，不调用对应命令 ----
rc=$(run_panel nologin '3\n2\n\n0\n0\n' FAKE_NO_LOGIN=1)
chkrc "B2 不卡死/正常退出" "$rc" 0
out="$TMP/nologin.out"; log="$TMP/nologin.log"
check "B2 打印「不可用」" "grep -q '不可用' '$out'"
check "B2 打印 capabilities 给的 reason" "grep -q 'cloudflared 未安装' '$out'"
check "B2 没有发起 tunnel login（状态头只查 --status，不硬做）" "! grep -qx 'tunnel login --json' '$log'"
check "B2 状态头显示登录状态" "grep -q '登录:' '$out'"
check "B2 没有调用 tunnel create（不硬做）" "! grep -q 'tunnel create' '$log'"

# ---- B3 从来没有登录记录（state=none）才新开网页授权；非阻塞 ----
rc=$(run_panel loginwait '3\n2\nq\n\n0\n0\n' FAKE_LOGIN_STATE=none)
chkrc "B3 登录等待中按 q 立即返回（不 sleep 等待）" "$rc" 0
out="$TMP/loginwait.out"; log="$TMP/loginwait.log"
check "B3 打印授权 URL" "grep -q '请在浏览器打开' '$out'"
check "B3 提示 q 放弃" "grep -q 'q 放弃' '$out'"
check "B3 登录状态是 waiting 而非卡住" "grep -q '等待浏览器确认' '$out'"
check "B3 state=none 时确实发起了 tunnel login" "grep -qx 'tunnel login --json' '$log'"

# ---- B4 卸载走 install.sh（唯一例外），且不执行 --purge ----
rc=$(run_panel uninstall '7\n2\ny\n\n0\n')
chkrc "B4 卸载流程正常退出" "$rc" 0
out="$TMP/uninstall.out"
check "B4 卸载调用 install.sh --uninstall" "grep -q 'fake install.sh called: --uninstall' '$out'"
check "B4 卸载未使用 --purge（只做 install.sh --uninstall）" "! grep -q 'fake install.sh called:.*--purge' '$out'"

# ---- B5 已有 waiting 会话：复用 URL，不新建 worker ----
rc=$(run_panel loginreuse '3\n2\nq\n\n0\n0\n' FAKE_LOGIN_STATE=waiting)
chkrc "B5 复用等待中的会话（不新建）仍能正常退出" "$rc" 0
out="$TMP/loginreuse.out"; log="$TMP/loginreuse.log"
check "B5 明确提示「复用正在等待的授权会话」" "grep -q '复用正在等待的授权会话' '$out'"
check "B5 仍打印授权 URL" "grep -q '请在浏览器打开' '$out'"
check "B5 没有新建 tunnel login（不覆盖授权会话）" "! grep -qx 'tunnel login --json' '$log'"
check "B5 只做了 --status 查询" "grep -qx 'tunnel login --status --json' '$log'"

# ---- B6 已授权（done）：直接进入建隧道，不重开登录 ----
rc=$(run_panel logindone '3\n2\n1\nt9\n8080\n\nn\n\n0\n0\n' FAKE_LOGIN_STATE=done)
chkrc "B6 已授权时直接建隧道（正常退出）" "$rc" 0
out="$TMP/logindone.out"; log="$TMP/logindone.log"
check "B6 显示已授权" "grep -q '已授权' '$out'"
check "B6 没有重开登录" "! grep -qx 'tunnel login --json' '$log'"
check "B6 真的调用了 tunnel create（hostname 复用已知候选）" \
  "grep -q 'tunnel create --name t9 --hostname tun.example.com' '$log'"

# ---- B7 回归：登录可用但 create 不可用（无 cert）时，必须先能进登录流程 ----
rc=$(run_panel nocreate '3\n2\n\n0\n0\n' FAKE_LOGIN_STATE=done FAKE_NO_CREATE=1)
chkrc "B7 create=false 时不卡死" "$rc" 0
out="$TMP/nocreate.out"; log="$TMP/nocreate.log"
check "B7 仍然走完登录（显示了已授权，而不是在登录前就 return）" "grep -q '已授权' '$out'"
check "B7 登录后才报 create 不可用" "grep -q '不可用' '$out'"
check "B7 带出 kctl 给的 reason" "grep -q '尚未网页授权' '$out'"
check "B7 没有调用 tunnel create" "! grep -q 'tunnel create' '$log'"

# ---- B8 quick 默认端口取 status.origin.port（不是写死 8080）----
rc=$(run_panel quickport '3\n1\n\n\n0\n0\n' FAKE_ORIGIN_PORT=18080)
chkrc "B8 quick 用当前回源端口启动（正常退出）" "$rc" 0
out="$TMP/quickport.out"; log="$TMP/quickport.log"
check "B8 屏上标明当前回源端口 18080" "grep -q '当前回源端口：18080' '$out'"
check "B8 默认端口就是 18080（回车即用它启动）" \
  "grep -q 'tunnel start --name default --tunnel quick --port 18080' '$log'"

# ---- B9 诊断页能力表：真实 capabilities 每项后面都跟 ,"since": 等字段，
# caps_rows 不能用行尾锚定，否则合计恒为 0（真机复验发现）----
rc=$(run_panel diag '8\n\n0\n')
chkrc "B9 诊断页正常退出" "$rc" 0
out="$TMP/diag.out"
check "B9 能力表合计 14 项（假 kctl 全量）" "grep -q '合计 14 项能力' '$out'"
check "B9 不可用 1 项（tunnel.attach）" "grep -q '其中 1 项当前不可用' '$out'"

echo
printf '结果: %sPASS %s  %sFAIL %s\n' $'\033[32m' "$PASS" $'\033[31m' "$FAIL"$'\033[0m'
[ "$FAIL" -eq 0 ] || exit 1

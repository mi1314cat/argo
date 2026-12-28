#!/usr/bin/env bash
# tests/smoke.sh —— 无 root、无 systemd、无网络、无云端的自检
#
# 原则：用假 cloudflared（打印一条 trycloudflare URL 后常驻）代替真二进制，
#      状态目录全部指到临时目录，绝不碰 /var/lib/argo 与 /etc/argo。
#
# 覆盖契约验收清单（ARGO-NEW-PROJECT-CONTRACT.md §6）中可离线验证的部分：
#   1. capabilities 如实报 5 个键
#   2. quick start 能给出域名
#   3. 域名变了写 journal，且 tunnel domain 能查到
#   4. tunnel sync 幂等（连调两次结果一致）
#   5. journal 保留上限（这里用 KEEP=20 缩小验证）
#   6. stop 后不留残余进程
#   7. 参数错误 → 退出码 2；未装 cloudflared → 退出码 3
#
# 用法：bash tests/smoke.sh   （可选 jq 增强校验，没有 jq 也能跑）

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-smoke.XXXXXX")"
export ARGO_STATE_DIR="$TMP/state"
export ARGO_ETC_DIR="$TMP/etc"
export ARGO_CFD_BIN="$TMP/bin/cloudflared"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export ARGO_JOURNAL_KEEP=20
export ARGO_PROBE_TIMEOUT=2
export FAKE_DOMAIN="smoke-tunnel-abc123.trycloudflare.com"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
KC()   { bash "$REPO_DIR/kctl.sh" "$@"; }

cleanup() {
  KC tunnel stop --json >/dev/null 2>&1 || true
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  pkill -f "argo-smoke" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$ARGO_STATE_DIR" "$ARGO_ETC_DIR"

# ---- 假 cloudflared：模拟 quick 隧道日志 ----
cat >"$ARGO_CFD_BIN" <<FAKE
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-smoke)"; exit 0; fi
echo "2026-01-01T00:00:00Z INF Requesting new quick Tunnel on trycloudflare.com..."
echo "2026-01-01T00:00:00Z INF |  https://\$FAKE_DOMAIN  |"
trap 'exit 0' TERM TERM
while :; do sleep 1; done
FAKE
chmod +x "$ARGO_CFD_BIN"

jqok() { command -v jq >/dev/null 2>&1 && printf '%s' "$1" | jq -e . >/dev/null 2>&1; }
json_ok() { # json_ok <说明> <json>
  if jqok "$2"; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi
}

echo "== 0 环境隔离 =="
echo "  ARGO_STATE_DIR=$ARGO_STATE_DIR"
check "kctl.sh 可执行" "[ -x '$REPO_DIR/kctl.sh' ]"
# 命名隧道是模板实例：只有 argo-tunnel@.service，没有 argo-tunnel@<name>.service 文件。
mkdir -p "$TMP/units"; : >"$TMP/units/argo-tunnel@.service"
if ( export ARGO_SYSTEMD_DIR="$TMP/units"; . "$REPO_DIR/lib/common.sh"; argo_scope_apply home; argo_unit_exists ); then
  ok "命名隧道：模板 argo-tunnel@.service 存在时 argo_unit_exists=true"
else
  bad "命名隧道：模板存在但 argo_unit_exists=false（named start 会 UNSUPPORTED）"
fi
if ( export ARGO_SYSTEMD_DIR="$TMP/no-units"; . "$REPO_DIR/lib/common.sh"; argo_scope_apply home; argo_unit_exists ); then
  bad "命名隧道：没有模板时 argo_unit_exists 不应为 true"
else
  ok "命名隧道：没有模板时 argo_unit_exists=false"
fi

echo "== 1 version / capabilities（如实判据）=="
j=$(KC version --json); json_ok "version" "$j"
check "version.project=argo" "printf '%s' \"\$j\" | grep -q '\"project\":\"argo\"'"
j=$(KC capabilities --json); json_ok "capabilities" "$j"
for k in tunnel.start tunnel.domain tunnel.sync tunnel.journal logs status; do
  check "capabilities 含 $k" "printf '%s' \"\$j\" | grep -q '\"$k\":'"
done
check "logs 能力如实声明 supported=true + 行数上限" \
  "printf '%s' \"\$j\" | grep -q '\"logs\":{\"supported\":true' && printf '%s' \"\$j\" | grep -q '\"max_lines\":200'"
check "start.supported=true（假二进制可执行 + nohup 守护）" "printf '%s' \"\$j\" | grep -q '\"tunnel.start\":{\"supported\":true'"
j2=$(ARGO_CFD_BIN=/nonexistent KC capabilities --json)
check "无 cloudflared 时 start.supported=false 且给 reason" \
  "printf '%s' \"\$j2\" | grep -q '\"supported\":false' && printf '%s' \"\$j2\" | grep -q 'reason'"

echo "== 2 参数错误 / 不支持 =="
KC tunnel start --tunnel bogus --json >/dev/null 2>&1; rc=$?; chkrc "非法 --tunnel → 退出码 2" "$rc" 2
KC tunnel start --tunnel named --json >/dev/null 2>&1; rc=$?; chkrc "named 缺 token/creds → 退出码 2" "$rc" 2
ARGO_CFD_BIN=/nonexistent KC tunnel start --tunnel quick --json >/dev/null 2>&1; rc=$?
chkrc "无 cloudflared 起隧道 → 退出码 3" "$rc" 3
KC journal --limit abc --json >/dev/null 2>&1; rc=$?; chkrc "--limit 非数字 → 退出码 2" "$rc" 2
KC nosuchcmd --json >/dev/null 2>&1; rc=$?; chkrc "未知命令 → 退出码 2" "$rc" 2
# 失败时也只能输出一行 JSON
n=$(KC tunnel start --tunnel bogus --json 2>/dev/null | wc -l); chkrc "错误输出只有一行" "$n" 1

echo "== 3 status（未启动态）=="
j=$(KC status --json); json_ok "status" "$j"
check "未启动时 running=false" "printf '%s' \"\$j\" | grep -q '\"running\":false'"

echo "== 4 quick start → 域名 → sync =="
j=$(KC tunnel start --tunnel quick --port 18080 --timeout 15 --json)
json_ok "start quick" "$j"
check "start data.domain 是 trycloudflare 域名" "printf '%s' \"\$j\" | grep -q '\"domain\":\"smoke-tunnel-abc123.trycloudflare.com\"'"
j=$(KC tunnel domain --json); json_ok "domain" "$j"
check "domain.available=true" "printf '%s' \"\$j\" | grep -q '\"available\":true'"
j=$(KC status --json)
check "status.running=true" "printf '%s' \"\$j\" | grep -q '\"running\":true'"
for f in uptime_s reconnects last_error domain stale; do
  check "status 含 $f" "printf '%s' \"\$j\" | grep -q '\"$f\"'"
done

# start 本身已经自动 sync 过一次（契约 §4.2），所以这里验证的是"幂等"
check "start 已自动回写订阅快照" "[ -f \"\$ARGO_STATE_DIR/subscription/argo-domain.json\" ]"
s1=$(KC tunnel sync --json); json_ok "sync#1" "$s1"
s2=$(KC tunnel sync --json); json_ok "sync#2" "$s2"
d1=$(printf '%s' "$s1" | grep -o '\"domain\":\"[^\"]*')
d2=$(printf '%s' "$s2" | grep -o '\"domain\":\"[^\"]*')
chk1=$(printf '%s' "$s1" | grep -o '\"changed\":[a-z]*')
chk2=$(printf '%s' "$s2" | grep -o '\"changed\":[a-z]*')
check "连续两次 sync 的 domain 一致（幂等）" "[ \"$d1\" = \"$d2\" ]"
check "连续两次 sync 的 changed 一致（幂等）" "[ \"$chk1\" = \"$chk2\" ]"

echo "== 5 域名变更 → journal + 自动 sync =="
echo "2026-01-01T00:00:05Z INF |  https://smoke-tunnel-CHANGED.trycloudflare.com  |" >>"$ARGO_STATE_DIR/cloudflared.log"
j=$(KC health --json); json_ok "health" "$j"
check "health 报 domain_changed=true" "printf '%s' \"\$j\" | grep -q '\"domain_changed\":true'"
j=$(KC tunnel domain --json)
check "tunnel domain 立刻能查到新域名" "printf '%s' \"\$j\" | grep -q 'smoke-tunnel-CHANGED'"
j=$(KC journal --limit 50 --json); json_ok "journal" "$j"
check "journal 有 domain_changed 事件" "printf '%s' \"\$j\" | grep -q '\"event\":\"domain_changed\"'"
check "journal 有 sync 事件" "printf '%s' \"\$j\" | grep -q '\"event\":\"sync\"'"
check "journal 条目数 ≤ keep(20)" "[ \"\$(printf '%s' \"\$j\" | grep -o '\"event\":' | wc -l)\" -le 20 ]"

echo "== 6 rollback =="
j=$(KC tunnel rollback --json); json_ok "rollback" "$j"
check "rollback 回到上一域名" "printf '%s' \"\$j\" | grep -q 'smoke-tunnel-abc123'"

echo "== 7 stop 后无残余 =="
KC tunnel stop --json >/dev/null 2>&1
sleep 1
check "没有残留 cloudflared 进程" "! pgrep -f 'cloudflared .*$ARGO_STATE_DIR' >/dev/null 2>&1"
j=$(KC status --json)
check "stop 后 running=false" "printf '%s' \"\$j\" | grep -q '\"running\":false'"

echo "== 8 logs（只读 / 限行 / 限在 state 目录内）=="
j=$(KC logs --json); json_ok "logs" "$j"
for f in tunnel path lines count; do
  check "logs 含 $f" "printf '%s' \"\$j\" | grep -q '\"$f\":'"
done
check "logs.path 落在隔离的 state 目录里" "printf '%s' \"\$j\" | grep -qF \"\\\"path\\\":\\\"\$ARGO_STATE_DIR\""
check "logs 能读到隧道日志内容" "printf '%s' \"\$j\" | grep -q 'trycloudflare'"
check "默认返回行数 ≤ 40" "[ \"\$(printf '%s' \"\$j\" | grep -o '\"count\":[0-9]*' | head -n1 | cut -d: -f2)\" -le 40 ]"
j1=$(KC logs --lines 1 --json)
check "--lines 1 只回 1 行" "printf '%s' \"\$j1\" | grep -q '\"count\":1'"
j200=$(KC logs --lines 999 --json)
check "--lines 超上限被截到 200" \
  "[ \"\$(printf '%s' \"\$j200\" | grep -o '\"count\":[0-9]*' | head -n1 | cut -d: -f2)\" -le 200 ]"
KC logs --lines abc --json >/dev/null 2>&1; rc=$?; chkrc "--lines 非数字 → 退出码 2" "$rc" 2
KC logs --name nosuch-tunnel --json >/dev/null 2>&1; rc=$?; chkrc "logs 未知隧道 → 退出码 2" "$rc" 2
jfresh=$(ARGO_STATE_DIR="$TMP/fresh-logs" ARGO_ETC_DIR="$TMP/fresh-logs-etc" KC logs --json); rc=$?
chkrc "从来没有日志 → 仍是成功（0）" "$rc" 0
check "从来没有日志 → lines=[] 且 count=0" \
  "printf '%s' \"\$jfresh\" | grep -q '\"lines\":\\[\\]' && printf '%s' \"\$jfresh\" | grep -q '\"count\":0'"
# 人类模式（不带 --json）：stdout 只给日志正文，提示走 stderr
human_out=$(KC logs --lines 2 2>/dev/null)
check "人类模式输出日志正文（2 行）" "[ \"\$(printf '%s\n' \"\$human_out\" | wc -l)\" -eq 2 ]"
check "人类模式不含 JSON 信封" "! printf '%s' \"\$human_out\" | grep -q '\"ok\":'"
# 安全边界：日志被软链到状态目录之外时，必须拒绝读（不是"跟着软链读 /etc/*"）
mkdir -p "$TMP/escape" "$TMP/escape-etc"
printf "ARGO-ESCAPE-SENTINEL\n" > "$TMP/outside-secret.txt"
ln -sf "$TMP/outside-secret.txt" "$TMP/escape/cloudflared.log"
j=$(ARGO_STATE_DIR="$TMP/escape" ARGO_ETC_DIR="$TMP/escape-etc" KC logs --json); rc=$?
chkrc "日志软链到状态目录外 → 退出码 1" "$rc" 1
check "拒绝读取且给出 LOG_OUTSIDE_STATE_DIR" "printf '%s' \"\$j\" | grep -q 'LOG_OUTSIDE_STATE_DIR'"
check "没有把状态目录外文件内容吐出来" "! printf '%s' \"$j\" | grep -q ARGO-ESCAPE-SENTINEL"
rm -rf "$TMP/escape" "$TMP/escape-etc"

echo "== 9 无快照时 rollback 是"拒绝"而不是"破坏" =="
j=$(ARGO_STATE_DIR="$TMP/fresh" ARGO_ETC_DIR="$TMP/fresh-etc" KC tunnel rollback --json); rc=$?
chkrc "无快照 rollback → 退出码 1" "$rc" 1
check "回滚被拒且给出 NO_SNAPSHOT" "printf '%s' \"\$j\" | grep -q 'NO_SNAPSHOT'"
check "没有生成任何订阅快照" "! [ -f \"\$TMP/fresh/subscription/argo-domain.json\" ]"
check "也没有把 current 写成空" "! [ -f \"\$TMP/fresh/state.env\" ] || ! grep -q '^DOMAIN_CURRENT=' \"\$TMP/fresh/state.env\""

echo
printf '结果: %sPASS %s  %sFAIL %s\n' $'\033[32m' "$PASS" $'\033[31m' "$FAIL"$'\033[0m'
[ "$FAIL" -eq 0 ] || exit 1

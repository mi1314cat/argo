#!/usr/bin/env bash
# tests/health-all.sh —— health --all 多隧道隔离 + stale 语义回归（离线、无 root、无网络）
#
# 背景（RN 2026-12-16 真机）：
#   * 3 条隧道 systemd running、公网 200，但 `kctl health --all` 全部报 running:false，
#     且 domain 全部串成 default 的域名；
#   * `tunnels list` 把 3 条都标 stale:true（根因是按 DOMAIN_AT 年龄 >6h 判 stale）。
#
# 本测试用直接写出的 fake state.env（不启动 cloudflared/systemd，不联网）：
#   1. health --all 每条隧道都必须读自己的 state（domain/running 不串台），
#      输出字段保持兼容（all/count/tunnels + 每行原有字段）；
#   2. DOMAIN_AT 很久以前但 running/sync 正常 → stale:false；
#   3. SYNC_FAILED=1 → 仅该条 stale:true，status/tunnels list 同源；
#   4. 当前域名与已同步域名不一致 → stale:true，补齐后恢复 false；
#   5. 本机回环探测失败只记录、不重启、不清 stale 之外的 sync 事实，也不制造假 stale；
#      探测恢复后 last_error 清掉（沿用既有护栏）；
#   6. 退避窗口内 health --all 不拉起隧道（保留 backoff 护栏）。
#
# 用法：bash tests/health-all.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-health-all.XXXXXX")"
export ARGO_STATE_DIR="$TMP/state"
export ARGO_ETC_DIR="$TMP/etc"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export ARGO_PROBE_TIMEOUT=1
export ARGO_PROBE_FAIL_LIMIT=1
export ARGO_JOURNAL_KEEP=80
export PATH="$TMP/bin:$PATH"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
chkjson() {
  if command -v jq >/dev/null 2>&1; then
    if printf '%s' "$2" | jq -e . >/dev/null 2>&1; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi
  else
    ok "$1（无 jq，跳过严格校验）"
  fi
}
checkjq() { # checkjq <说明> <json> <jq 表达式> <期望>
  if ! command -v jq >/dev/null 2>&1; then ok "$1（无 jq，跳过）"; return 0; fi
  local got
  got=$(printf '%s' "$2" | jq -r "$3" 2>/dev/null)
  if [ "$got" = "$4" ]; then ok "$1"; else bad "$1（期望 $4，实际 $got）"; fi
}
KC() { bash "$REPO_DIR/kctl.sh" "$@"; }

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

mkdir -p "$TMP/bin" "$ARGO_STATE_DIR" "$ARGO_ETC_DIR"

# ---- 假 curl：domain_probe 只关心状态码；用环境变量控制 200/000 ----
cat >"$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s' "${FAKE_HTTP_CODE:-200}"
FAKE
chmod +x "$TMP/bin/curl"

# ---- 写一条 fake 隧道的 state/conf（SUPERVISOR_PID=测试进程自身，视为 running） ----
write_tunnel() { # write_tunnel <name> <mode> <domain>
  local n="$1" mode="$2" dom="$3" st conf
  if [ "$n" = "default" ]; then
    st="$ARGO_STATE_DIR/state.env"; conf="$ARGO_ETC_DIR/argo.conf"
  else
    st="$ARGO_STATE_DIR/tunnels/$n/state.env"; conf="$ARGO_ETC_DIR/tunnels/$n/argo.conf"
  fi
  mkdir -p "$(dirname "$st")" "$(dirname "$conf")"
  cat >"$st" <<STATE
MODE=$mode
DOMAIN_CURRENT=$dom
DOMAIN_AT=2020-01-01T00:00:00Z
SYNC_DOMAIN=$dom
SYNC_FAILED=0
SYNC_ERROR=
INTENT=running
SUPERVISOR=nohup
SUPERVISOR_PID=$$
STARTED_AT=$(( $(date +%s) - 3600 ))
CF_PID=$$
STATE
  cat >"$conf" <<CONF
MODE=$mode
DOMAIN=$dom
PORT=18080
ORIGIN_PORT=18080
ORIGIN_PROTO=http
  ORIGIN_HOST=127.0.0.1
CONF
}
set_kv() { # set_kv <state_path> <key> <value>
  local f="$1" k="$2" v="$3"
  if grep -q "^${k}=" "$f" 2>/dev/null; then
    sed -i "s|^${k}=.*|${k}=${v}|" "$f"
  else
    printf '%s=%s\n' "$k" "$v" >>"$f"
  fi
}

write_tunnel default quick default.trycloudflare.com
write_tunnel tunnel-a named a.example.com
write_tunnel tunnel-b named b.example.com
mkdir -p "$ARGO_STATE_DIR/tunnels/tunnel-c"
cat >"$ARGO_STATE_DIR/tunnels/tunnel-c/state.env" <<STATE
MODE=named
DOMAIN_CURRENT=c.example.com
DOMAIN_AT=2020-01-01T00:00:00Z
SYNC_DOMAIN=c.example.com
SYNC_FAILED=0
INTENT=running
SUPERVISOR=nohup
SUPERVISOR_PID=999999
CF_PID=0
STATE
mkdir -p "$ARGO_ETC_DIR/tunnels/tunnel-c"
cat >"$ARGO_ETC_DIR/tunnels/tunnel-c/argo.conf" <<CONF
MODE=named
DOMAIN=c.example.com
PORT=18080
ORIGIN_PORT=18080
ORIGIN_PROTO=http
ORIGIN_HOST=127.0.0.1
CONF
# tunnel-c 在退避窗口里（尚未到可重试时间）：health --all 不许拉起它
printf 'FAILS=1\nNEXT_TS=%s\n' "$(( $(date +%s) + 600 ))" >"$ARGO_STATE_DIR/tunnels/tunnel-c/backoff.env"
# default quick 的日志里有当前域名（health 从本轮日志取 quick 域名）
printf '2026-01-01T00:00:00Z INF |  https://default.trycloudflare.com  |\n' \
  >"$ARGO_STATE_DIR/cloudflared.log"

echo "== 1 health --all：4 条隧道各自读自己的 running/domain（默认 + 命名不串台） =="
j=$(KC health --all --json); rc=$?
chkrc "health --all 退出码 0" "$rc" 0
chkjson "health --all" "$j"
check "聚合字段兼容：all=true/count=4/tunnels[]" \
  "printf '%s' \"\$j\" | grep -q '\"all\":true,\"count\":4,\"tunnels\":\['"
check "每行仍含 domain_changed/restarted/actions" \
  "printf '%s' \"\$j\" | grep -q '\"domain_changed\":false,\"restarted\":false,\"actions\":'"
check "default running=true 且域名是 default 自己的" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"default\",\"running\":true,\"domain\":\"default.trycloudflare.com\"'"
check "tunnel-a running=true 且域名 a.example.com" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"tunnel-a\",\"running\":true,\"domain\":\"a.example.com\"'"
check "tunnel-b running=true 且域名 b.example.com" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"tunnel-b\",\"running\":true,\"domain\":\"b.example.com\"'"
check "tunnel-c（停着但在退避）running=false，不会被误报成 default 的 running" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"tunnel-c\",\"running\":false,\"domain\":null'"
check "default 域名只在 default 行出现一次（没有串到其它隧道）" \
  "[ \"\$(printf '%s' \"\$j\" | grep -o '\"domain\":\"default.trycloudflare.com\"' | wc -l)\" = 1 ]"
check "a/b 域名各出现一次" \
  "[ \"\$(printf '%s' \"\$j\" | grep -o '\"domain\":\"a.example.com\"' | wc -l)\" = 1 ] && [ \"\$(printf '%s' \"\$j\" | grep -o '\"domain\":\"b.example.com\"' | wc -l)\" = 1 ]"

echo "== 2 tunnels list：域名/状态分条正确，DOMAIN_AT 很旧也不假 stale =="
j=$(KC tunnels list --json); chkjson "tunnels list" "$j"
checkjq "count=4" "$j" '.data.count' "4"
checkjq "default domain" "$j" '.data.tunnels[] | select(.name=="default") | .domain' "default.trycloudflare.com"
checkjq "default stale=false（DOMAIN_AT=2020 也不算 stale）" "$j" '.data.tunnels[] | select(.name=="default") | .stale' "false"
checkjq "tunnel-a domain/running/stale" "$j" '.data.tunnels[] | select(.name=="tunnel-a") | [.domain,.running,.stale] | @tsv' $'a.example.com\ttrue\tfalse'
checkjq "tunnel-b domain/running/stale" "$j" '.data.tunnels[] | select(.name=="tunnel-b") | [.domain,.running,.stale] | @tsv' $'b.example.com\ttrue\tfalse'
checkjq "tunnel-c running=false 且 stale=false（退避不等于 stale）" "$j" '.data.tunnels[] | select(.name=="tunnel-c") | [.running,.stale] | @tsv' $'false\tfalse'

echo "== 3 status --name 与 tunnels list 同源 =="
j=$(KC status --name tunnel-a --json); chkjson "status --name tunnel-a" "$j"
checkjq "status domain" "$j" '.data.domain' "a.example.com"
checkjq "status running" "$j" '.data.running' "true"
checkjq "status stale=false" "$j" '.data.stale' "false"
j=$(KC tunnel domain --name tunnel-a --json); chkjson "domain --name tunnel-a" "$j"
checkjq "tunnel domain stale=false" "$j" '.data.stale' "false"

echo "== 4 仅 tunnel-a sync 失败 → 只有它 stale:true =="
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_FAILED 1
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_ERROR "KERNEL_REFUSED: fake"
j=$(KC tunnels list --json)
checkjq "tunnel-a stale=true" "$j" '.data.tunnels[] | select(.name=="tunnel-a") | .stale' "true"
checkjq "default 仍 stale=false" "$j" '.data.tunnels[] | select(.name=="default") | .stale' "false"
checkjq "tunnel-b 仍 stale=false" "$j" '.data.tunnels[] | select(.name=="tunnel-b") | .stale' "false"
j=$(KC status --name tunnel-a --json)
checkjq "status stale=true 且 sync.failed=true" "$j" '[.data.stale,.data.sync.failed] | @tsv' $'true\ttrue'
# health --all 不得覆盖/清掉 sync 失败事实，运行态仍各自正确
j=$(KC health --all --json)
check "health --all 后 tunnel-a 仍 running=true/domain=a.example.com" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"tunnel-a\",\"running\":true,\"domain\":\"a.example.com\"'"
checkjq "health --all 后 tunnel-a 仍 stale=true（tunnels list 同源）" \
  "$(KC tunnels list --json)" '.data.tunnels[] | select(.name=="tunnel-a") | .stale' "true"
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_FAILED 0
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_ERROR ""

echo "== 5 当前域名与已同步域名不一致 → stale；补齐后恢复 =="
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" DOMAIN_CURRENT "a2.example.com"
j=$(KC tunnels list --json)
checkjq "域名未同步 → stale=true" "$j" '.data.tunnels[] | select(.name=="tunnel-a") | .stale' "true"
j=$(KC status --name tunnel-a --json)
checkjq "status 同一判定 stale=true" "$j" '.data.stale' "true"
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_DOMAIN "a2.example.com"
j=$(KC tunnels list --json)
checkjq "同步补齐 → stale=false" "$j" '.data.tunnels[] | select(.name=="tunnel-a") | .stale' "false"
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" DOMAIN_CURRENT "a.example.com"
set_kv "$ARGO_STATE_DIR/tunnels/tunnel-a/state.env" SYNC_DOMAIN "a.example.com"

echo "== 6 回环探测失败：只记录不重启、不假 stale；探测恢复后清 last_error =="
FAKE_HTTP_CODE=000 KC health --all --json >/dev/null 2>&1
j=$(KC tunnels list --json)
checkjq "探测失败不制造 stale" "$j" '.data.tunnels[] | select(.name=="default") | .stale' "false"
check "default 仍 running/域名不变" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"default\".*\"state\":\"running\"'"
s=$(KC status --name default --json)
checkjq "探测失败写入 last_error.code=PROBE_FAILED" "$s" '.data.last_error.code' "PROBE_FAILED"
j=$(KC journal --name default --limit 30 --json 2>/dev/null)
check "journal 有 probe_no_restart（护栏：不重启）" \
  "printf '%s' \"\$j\" | grep -q probe_no_restart && ! printf '%s' \"\$j\" | grep -q probe_restart"
[ -f "$ARGO_STATE_DIR/backoff.env" ] && bad "探测失败不应触发重启退避 backoff.env" || ok "探测失败未 bump 重启退避"
h=$(KC health --all --json)
check "返回 restarted 均为 false" "! printf '%s' \"\$h\" | grep -q '\"restarted\":true'"
FAKE_HTTP_CODE=200 KC health --all --json >/dev/null 2>&1
s=$(KC status --name default --json)
checkjq "探测恢复后 last_error 清空" "$s" '.data.last_error.code' ""

echo "== 7 退避窗口：health --all 不拉起未运行的 tunnel-c，保持原有 backoff =="
j=$(KC health --all --json)
check "tunnel-c 仍 running=false/restarted=false" \
  "printf '%s' \"\$j\" | grep -q '\"name\":\"tunnel-c\",\"running\":false' && ! printf '%s' \"\$j\" | grep -q '\"restarted\":true'"
check "tunnel-c journal 记 health_wait 而不是 health_restart" \
  "grep -q 'health_wait' \"$ARGO_STATE_DIR/tunnels/tunnel-c/journal.jsonl\" && ! grep -q 'health_restart' \"$ARGO_STATE_DIR/tunnels/tunnel-c/journal.jsonl\""
check "backoff FAILS 保持 1（未重置/bump）" \
  "grep -q '^FAILS=1$' \"$ARGO_STATE_DIR/tunnels/tunnel-c/backoff.env\""

echo
printf '结果: \033[32mPASS %d\033[0m  \033[31mFAIL %d\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

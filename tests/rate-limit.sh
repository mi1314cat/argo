#!/usr/bin/env bash
# tests/rate-limit.sh —— Cloudflare 429 限流必须**被识别并说清楚**（离线、无网、无 root）
#
# 为什么单开一份：2026-12-12 RN 真机发现 quick 隧道拿不到域名，
#   cloudflared 日志里是 `quick tunnel provisioning failed with status 429`，
#   而 argo 只报 `DOMAIN_TIMEOUT`（"45 秒内没出域名"）—— 用户看到的是一个没头没脑的
#   超时 + 面板上的 exit-code 重启循环，完全不知道是**被 Cloudflare 限流**。
#   这两件事对用户的意义完全不同：超时=等等；限流=再重启也没用，要么等窗口、要么改 named。
#
# 本测试用"假 cloudflared"，它只打印 429、永远不给域名，断言：
#   1. start 退出码 6（域名为空，属契约的 TIMEOUT）
#   2. journal 里出现 RATE_LIMITED，而不是笼统的 DOMAIN_TIMEOUT
#   3. status 的 last_error.code 是 RATE_LIMITED（面板据此显示人话）
#   4. 回执 data.hint 明确提示"限流/等窗口/改 named"
#   5. 反向对照：日志里没有 429 时，仍然报 DOMAIN_TIMEOUT（不许把所有失败都说成限流）
#
# 用法：bash tests/rate-limit.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-429.XXXXXX")"
export ARGO_STATE_DIR="$TMP/state"
export ARGO_ETC_DIR="$TMP/etc"
export ARGO_CFD_BIN="$TMP/bin/cloudflared"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export ARGO_PROBE_TIMEOUT=1

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
KC()   { bash "$REPO_DIR/kctl.sh" "$@"; }

cleanup() {
  KC tunnel stop --json >/dev/null 2>&1 || true
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$ARGO_STATE_DIR" "$ARGO_ETC_DIR"

# ---- 假 cloudflared：只报 429，永远不给域名 ----
cat >"$ARGO_CFD_BIN" <<'FAKE'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-429)"; exit 0; fi
echo "2026-01-01T00:00:00Z INF Requesting new quick Tunnel on trycloudflare.com..."
echo "quick tunnel provisioning failed with status 429"
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$ARGO_CFD_BIN"

echo "== 1 被限流：start 要识别出来并说清楚 =="
out=$(KC tunnel start --tunnel quick --port 18080 --timeout 3 --json 2>&1); rc=$?
chkrc "限流时 start 退出码" "$rc" 6
check "回执里 hint 提到限流" "printf '%s' \"\$out\" | grep -q '限流'"
check "回执 hint 给出两条出路（等窗口 / named）" "printf '%s' \"\$out\" | grep -q 'named'"

echo "== 2 journal 里是 RATE_LIMITED，不是笼统超时 =="
j=$(KC journal --limit 20 --json 2>/dev/null)
check "journal 有 RATE_LIMITED" "printf '%s' \"\$j\" | grep -q RATE_LIMITED"
check "journal 文案点名 Cloudflare 与 429" "printf '%s' \"\$j\" | grep -q '429'"

echo "== 3 status.last_error 归因到 RATE_LIMITED（面板据此显示人话）=="
s=$(KC status --json 2>/dev/null)
check "last_error.code=RATE_LIMITED" "printf '%s' \"\$s\" | grep -q '\"code\":\"RATE_LIMITED\"'"
check "last_error.message 不是空话" "printf '%s' \"\$s\" | grep -q '限流'"

echo "== 4 反向对照：日志没有 429 时必须仍报 DOMAIN_TIMEOUT =="
KC tunnel stop --json >/dev/null 2>&1 || true
: >"$ARGO_STATE_DIR/cloudflared.log"
cat >"$ARGO_CFD_BIN" <<'FAKE'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-slow)"; exit 0; fi
echo "2026-01-01T00:00:00Z INF Requesting new quick Tunnel on trycloudflare.com..."
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$ARGO_CFD_BIN"
out2=$(KC tunnel start --tunnel quick --port 18080 --timeout 3 --json 2>&1); rc2=$?
chkrc "非限流时 start 退出码" "$rc2" 6
s2=$(KC status --json 2>/dev/null)
check "非限流时归因 DOMAIN_TIMEOUT（不许把所有失败都说成限流）" \
      "printf '%s' \"\$s2\" | grep -q '\"code\":\"DOMAIN_TIMEOUT\"'"

echo "== 5 探测失败不许重启一条正常隧道（本机到不了自己公网域名的场景）=="
# 假 cloudflared 给域名，但该域名在本机不可解析 → 探测必失败。
# 以前连续 3 次失败会 sup_restart，把正常隧道打断；现在只记录、不重启。
KC tunnel stop --json >/dev/null 2>&1 || true
: >"$ARGO_STATE_DIR/cloudflared.log"
cat >"$ARGO_CFD_BIN" <<'FAKE'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-probe)"; exit 0; fi
echo "2026-01-01T00:00:00Z INF |  https://probe-never-resolves.trycloudflare.com  |"
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$ARGO_CFD_BIN"
export ARGO_PROBE_FAIL_LIMIT=1
KC tunnel start --tunnel quick --port 18080 --timeout 10 --json >/dev/null 2>&1
# 第一次 health 只是把新域名记下来（changed=1 时按设计跳过探测），第二次才真探
KC health --all --json >/dev/null 2>&1
KC health --all --json >/dev/null 2>&1
j5=$(KC journal --limit 30 --json 2>/dev/null)
check "探测失败写进了 journal（可见）" "printf '%s' \"\$j5\" | grep -q PROBE_FAILED"
check "探测失败**没有**触发重启（有 probe_no_restart 或没有 probe_restart）" \
      "printf '%s' \"\$j5\" | grep -q probe_no_restart"
check "actions 里没有 probe_restart" \
      "! KC health --all --json 2>/dev/null | grep -q probe_restart"

printf '\n结果: \033[32mPASS %d\033[0m  \033[31mFAIL %d\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

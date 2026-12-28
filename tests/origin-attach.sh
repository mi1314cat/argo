#!/usr/bin/env bash
# tests/origin-attach.sh —— 入口参数化 + 内核节点回写（离线、无 root、无网络）
#
# 用两个假二进制模拟真实链路：
#   * 假 cloudflared：打印一条 trycloudflare 域名后常驻（同 tests/smoke.sh）；
#   * 假内核 kctl：实现 capabilities / server node set-endpoint，并把 argv 记进 $KLOG。
# 因此本测验证的是"Argo 发出的契约"（argv 与退出码），不是内核实现。
#
# 覆盖：
#   ① --origin-port 进入 service/url（quick 与 named 都验，用 ARGO_DRY_RUN=1 看 argv）
#   ② attach 且内核支持 → 发出正确的 set-endpoint argv + journal node_attach
#   ③ 内核不支持 → UNSUPPORTED(3)，且**没有**调用 set-endpoint
#   ④ 域名变更 → sync 依次回写所有已 attach 节点（顺序可断言）
#   ⑤ 回写失败 → 保留上一个域名（快照/`.prev` 不动）+ journal sync_failed + status.stale=true
#
# 用法：bash tests/origin-attach.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-origin.XXXXXX")"
FAKE_CF="$TMP/bin/cloudflared"
FAKE_KERNEL="$TMP/bin/kernel-xray"

export ARGO_CFD_BIN="$FAKE_CF"
export ARGO_KERNEL_KCTL="$FAKE_KERNEL"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export KLOG="$TMP/kernel.argv.log"
export KSUPPORT=1
export KFAIL=0
export KFAIL_NODE=""
export KPROJECT=xray
export FAKE_DOMAIN="origin-quick.trycloudflare.com"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
chkjson() { # chkjson <说明> <json>  —— 有 jq 就严格验，没有就跳过合法性（字段断言仍走 grep）
  if command -v jq >/dev/null 2>&1; then
    if printf '%s' "$2" | jq -e . >/dev/null 2>&1; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi
  else
    ok "$1（无 jq，跳过严格校验）"
  fi
}

KC() { # KC <state_dir> <kctl args...>
  local st="$1"; shift
  ARGO_STATE_DIR="$st" ARGO_ETC_DIR="${st}-etc" \
  ARGO_JOURNAL_KEEP=80 ARGO_PROBE_TIMEOUT=2 \
  bash "$REPO_DIR/kctl.sh" "$@"
}

CFLOG() { printf '%s/cloudflared.log' "$1"; }
SUB()   { printf '%s/subscription/argo-domain.json' "$1"; }
SUBP()  { printf '%s/subscription/argo-domain.json.prev' "$1"; }
snapshot_domain() { grep -o '"domain":"[^"]*"' "$1" 2>/dev/null | head -n1 | sed 's/.*:"//; s/"$//'; }
journal_has() { grep -qF -- "$1" "$2/journal.jsonl" 2>/dev/null; }

cleanup() {
  local st
  for st in "$TMP"/s1 "$TMP"/s2 "$TMP"/s3 "$TMP"/s4; do
    [ -d "$st" ] && KC "$st" tunnel stop --json >/dev/null 2>&1
  done
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin"

# ---- 假 cloudflared ----
cat >"$FAKE_CF" <<FAKE
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-origin)"; exit 0; fi
echo "2026-01-01T00:00:00Z INF Requesting new quick Tunnel on trycloudflare.com..."
echo "2026-01-01T00:00:00Z INF |  https://\$FAKE_DOMAIN  |"
echo "2026-01-01T00:00:01Z INF Registered tunnel connection connIndex=0 location=fake"
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$FAKE_CF"

# ---- 假内核 kctl（记录 argv；KSUPPORT/KFAIL 控制行为） ----
cat >"$FAKE_KERNEL" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${KLOG:-/dev/null}"
if [ "${1:-}" = "--version" ]; then echo "fake-kernel 0.0.1"; exit 0; fi
case "${1:-}" in
  capabilities)
    if [ "${KSUPPORT:-1}" = "1" ]; then
      printf '{"ok":true,"code":"OK","message":"","data":{"commands":{"server.node.set-endpoint":{"supported":true,"since":1},"server.node.list":{"supported":true,"since":1}}},"meta":{"schema":1,"project":"%s"}}\n' "${KPROJECT:-xray}"
    else
      printf '{"ok":true,"code":"OK","message":"","data":{"commands":{"server.node.list":{"supported":true,"since":1},"server.node.set-endpoint":{"supported":false,"reason":"not implemented in this kernel build"}}},"meta":{"schema":1,"project":"%s"}}\n' "${KPROJECT:-xray}"
    fi
    exit 0
    ;;
  server)
    if [ "${2:-}" = "node" ] && [ "${3:-}" = "set-endpoint" ]; then
      name=""
      shift 3
      while [ $# -gt 0 ]; do
        case "$1" in
          --name) name="${2:-}"; shift 2 ;;
          *) shift ;;
        esac
      done
      if [ "${KFAIL:-0}" = "1" ]; then
        printf '{"ok":false,"code":"KERNEL_REFUSED","message":"kernel refused (fake, KFAIL=1)","data":{}}\n'
        exit 1
      fi
      if [ -n "${KFAIL_NODE:-}" ] && [ "$name" = "${KFAIL_NODE}" ]; then
        printf '{"ok":false,"code":"KERNEL_REFUSED","message":"kernel refused node %s (fake)"}\n' "$name"
        exit 1
      fi
      printf '{"ok":true,"code":"OK","message":"endpoint updated","data":{"node":"%s"}}\n' "$name"
      exit 0
    fi
    printf '{"ok":false,"code":"INVALID_ARGUMENT","message":"bad server subcommand"}\n'; exit 2
    ;;
  *)
    printf '{"ok":false,"code":"INVALID_ARGUMENT","message":"unknown command"}\n'; exit 2
    ;;
esac
FAKE
chmod +x "$FAKE_KERNEL"

: >"$KLOG"

# ============================================================
echo "== 1 capabilities 如实报新能力 =="
j=$(KC "$TMP/s1" capabilities --json); chkjson "capabilities" "$j"
check "capabilities 含 tunnel.origin" "printf '%s' \"\$j\" | grep -q '\"tunnel.origin\":'"
check "capabilities 含 tunnel.attach" "printf '%s' \"\$j\" | grep -q '\"tunnel.attach\":'"
check "tunnel.attach.supported=true（能找到内核 kctl）" \
  "printf '%s' \"\$j\" | grep -q '\"tunnel.attach\":{\"supported\":true'"
check "tunnel.attach 标注排除 hysteria2" "printf '%s' \"\$j\" | grep -q '\"excluded\":\[\"hysteria2\"\]'"

# ============================================================
echo "== 2 ① --origin-port 进入 quick 的 --url =="
j=$(FAKE_DOMAIN=origin-quick.trycloudflare.com KC "$TMP/s1" tunnel start \
      --tunnel quick --origin-port 18080 --origin-proto http --timeout 15 --json)
chkjson "start quick --origin-port" "$j"
check "start data.origin.port=18080" "printf '%s' \"\$j\" | grep -q '\"origin\":{\"port\":18080,\"proto\":\"http\",\"host\":\"127.0.0.1\",\"url\":\"http://127.0.0.1:18080\"}'"
check "start data.synced=true" "printf '%s' \"\$j\" | grep -q '\"synced\":true'"
d=$(ARGO_STATE_DIR="$TMP/s1" ARGO_ETC_DIR="$TMP/s1-etc" ARGO_DRY_RUN=1 bash "$REPO_DIR/lib/run.sh")
check "run.sh 的 --url 指向 http://127.0.0.1:18080" "printf '%s' \"\$d\" | grep -qF -- '--url http://127.0.0.1:18080'"
check "run.sh 仍然用 --protocol http2" "printf '%s' \"\$d\" | grep -qF -- '--protocol http2'"
j=$(KC "$TMP/s1" status --json); chkjson "status" "$j"
check "status 回显 origin（端口/协议）" "printf '%s' \"\$j\" | grep -q '\"origin\":{\"port\":18080,\"proto\":\"http\",\"host\":\"127.0.0.1\"'"
check "status.port 与 origin 端口一致" "printf '%s' \"\$j\" | grep -q '\"port\":18080'"

echo "== 3 ① --origin-port/--origin-proto 校验 =="
FAKE_DOMAIN=origin-quick.trycloudflare.com KC "$TMP/s1" tunnel start \
  --tunnel quick --port 18081 --origin-port 18082 --json >/dev/null 2>&1; rc=$?
chkrc "--port 与 --origin-port 冲突 → 退出码 2" "$rc" 2
KC "$TMP/s1" tunnel start --tunnel quick --origin-port abc --json >/dev/null 2>&1; rc=$?
chkrc "非法 --origin-port → 退出码 2" "$rc" 2
KC "$TMP/s1" tunnel start --tunnel quick --origin-port 18080 --origin-proto ftp --json >/dev/null 2>&1; rc=$?
chkrc "非法 --origin-proto → 退出码 2" "$rc" 2
KC "$TMP/s1" tunnel start --tunnel quick --origin-port 18080 --origin-host 'bad host' --json >/dev/null 2>&1; rc=$?
chkrc "含空白的 --origin-host → 退出码 2" "$rc" 2

echo "== 4 ① named 隧道也支持 --origin-port（本地 ingress 覆盖）=="
j=$(KC "$TMP/s2" tunnel start --tunnel named --token dummy-token-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC \
      --domain tunnel-named.example.com --origin-port 18081 --timeout 5 --json)
chkjson "start named --origin-port" "$j"
check "named start data.domain=tunnel-named.example.com" "printf '%s' \"\$j\" | grep -q '\"domain\":\"tunnel-named.example.com\"'"
d=$(ARGO_STATE_DIR="$TMP/s2" ARGO_ETC_DIR="$TMP/s2-etc" ARGO_DRY_RUN=1 bash "$REPO_DIR/lib/run.sh")
check "named run.sh 带 --url http://127.0.0.1:18081" "printf '%s' \"\$d\" | grep -qF -- '--url http://127.0.0.1:18081'"
check "named run.sh 仍是 run 子命令" "printf '%s' \"\$d\" | grep -qF -- ' run'"
KC "$TMP/s2" tunnel stop --json >/dev/null 2>&1 || true

# ============================================================
echo "== 5 ② attach 且内核支持 → 正确的 set-endpoint argv =="
C1="origin-attach-a.trycloudflare.com"; C2="origin-attach-b.trycloudflare.com"
C3="origin-attach-c.trycloudflare.com"
FAKE_DOMAIN="$C1" KC "$TMP/s3" tunnel start --tunnel quick --origin-port 18090 --timeout 15 --json >/dev/null
chkrc "s3 隧道已启动" "$?" 0
: >"$KLOG"
j=$(KC "$TMP/s3" tunnel attach --node node1 --project xray --json); rc=$?
chkjson "attach node1" "$j"; chkrc "attach 成功退出码 0" "$rc" 0
check "attach 返回 attached=true" "printf '%s' \"\$j\" | grep -q '\"attached\":true'"
check "内核收到完整契约 argv" "grep -qxF 'server node set-endpoint --name node1 --server $C1 --sni $C1 --port 443 --json' \"\$KLOG\""
check "只调用了一次 set-endpoint" "[ \"\$(grep -c 'set-endpoint' \"\$KLOG\")\" = 1 ]"
check "journal 有 node_attach 且字段齐全" \
  "journal_has '\"event\":\"node_attach\"' \"\$TMP/s3\" && journal_has '\"node\":\"node1\"' \"\$TMP/s3\" && journal_has '\"sni\":\"$C1\"' \"\$TMP/s3\" && journal_has '\"port\":443' \"\$TMP/s3\""
j=$(KC "$TMP/s3" status --json)
check "status.attachments_count=1" "printf '%s' \"\$j\" | grep -q '\"attachments_count\":1'"
check "status.attachments 有 node1 与 synced_domain" \
  "printf '%s' \"\$j\" | grep -q '\"node\":\"node1\",\"project\":\"xray\",\"server\":\"$C1\",\"sni\":\"$C1\",\"port\":443,\"synced_domain\":\"$C1\"'"

echo "== 6 ② 第二个节点 + 重复 attach 幂等（不重复登记）=="
KC "$TMP/s3" tunnel attach --node node2 --project sing-box --json >/dev/null; chkrc "attach node2(sing-box)" "$?" 0
KC "$TMP/s3" tunnel attach --node node1 --project xray --json >/dev/null; chkrc "重复 attach node1" "$?" 0
j=$(KC "$TMP/s3" status --json)
check "重复 attach 后 attachments_count 仍为 2" "printf '%s' \"\$j\" | grep -q '\"attachments_count\":2'"

echo "== 7 ③ 内核不支持 → UNSUPPORTED(3) 且没有调用 set-endpoint =="
: >"$KLOG"
KSUPPORT=0
j=$(KC "$TMP/s3" tunnel attach --node node9 --project xray --json); rc=$?
chkrc "内核不支持 attach → 退出码 3" "$rc" 3
check "返回 code=UNSUPPORTED（未假装改动）" "printf '%s' \"\$j\" | grep -q '\"code\":\"UNSUPPORTED\"'"
check "返回 unsupported=true" "printf '%s' \"\$j\" | grep -q '\"unsupported\":true'"
check "没有调用 set-endpoint（只探测了 capabilities）" "! grep -q 'set-endpoint' \"\$KLOG\""
KSUPPORT=1

echo "== 8 hysteria2 / 未知项目 =="
KC "$TMP/s3" tunnel attach --node hy1 --project hysteria2 --json >/dev/null 2>&1; rc=$?
chkrc "hysteria2（UDP/QUIC）不能挂 Argo → 退出码 3" "$rc" 3
KC "$TMP/s3" tunnel attach --node x1 --project nosuch --json >/dev/null 2>&1; rc=$?
chkrc "未知内核 → 退出码 2" "$rc" 2

# ============================================================
echo "== 9 ④ 域名变更 → sync 依次回写所有已 attach 节点 =="
: >"$KLOG"
echo "2026-01-01T00:00:05Z INF |  https://$C2  |" >>"$(CFLOG "$TMP/s3")"
KC "$TMP/s3" health --json >/dev/null
check "health 触发后 node1 先回写 C2" \
  "grep -qxF 'server node set-endpoint --name node1 --server $C2 --sni $C2 --port 443 --json' \"\$KLOG\""
check "node2 也回写 C2" \
  "grep -qxF 'server node set-endpoint --name node2 --server $C2 --sni $C2 --port 443 --json' \"\$KLOG\""
first=$(grep -n 'set-endpoint' "$KLOG" | head -n1 | cut -d: -f2-)
check "回写顺序按 attach 顺序（node1 在前）" "printf '%s' \"\$first\" | grep -q 'node1'"
check "subscription 快照更新到 C2" "[ \"\$(snapshot_domain \"\$(SUB \"\$TMP/s3\")\")\" = \"$C2\" ]"
check ".prev 保留上一域名 C1" "[ \"\$(snapshot_domain \"\$(SUBP \"\$TMP/s3\")\")\" = \"$C1\" ]"
j=$(KC "$TMP/s3" tunnel sync --json)
check "显式再 sync 是幂等（changed:false）" "printf '%s' \"\$j\" | grep -q '\"changed\":false'"
n1=$(grep -c 'set-endpoint' "$KLOG" 2>/dev/null || true)
check "幂等 sync 不再重复调用内核（仍是 2 次）" "[ \"$n1\" = 2 ]"

# ============================================================
echo "== 10 ⑤ 回写失败 → 保留上一个域名 + sync_failed + stale =="
: >"$KLOG"
echo "2026-01-01T00:00:09Z INF |  https://$C3  |" >>"$(CFLOG "$TMP/s3")"
KFAIL_NODE=node2
KC "$TMP/s3" health --json >/dev/null
KFAIL_NODE=""
check "node1 曾试图写 C3" \
  "grep -qxF 'server node set-endpoint --name node1 --server $C3 --sni $C3 --port 443 --json' \"\$KLOG\""
check "node2 写 C3 失败（内核拒绝）" \
  "grep -qxF 'server node set-endpoint --name node2 --server $C3 --sni $C3 --port 443 --json' \"\$KLOG\""
check "失败后 node1 被回退到上一个域名 C2" \
  "grep -qxF 'server node set-endpoint --name node1 --server $C2 --sni $C2 --port 443 --json' \"\$KLOG\""
check "订阅快照仍是上一个域名 C2（不写坏）" "[ \"\$(snapshot_domain \"\$(SUB \"\$TMP/s3\")\")\" = \"$C2\" ]"
check ".prev 仍是更早的可用域名 C1" "[ \"\$(snapshot_domain \"\$(SUBP \"\$TMP/s3\")\")\" = \"$C1\" ]"
check "journal 有 sync_failed 且点名失败节点" \
  "journal_has '\"event\":\"sync_failed\"' \"\$TMP/s3\" && journal_has '\"node\":\"node2\"' \"\$TMP/s3\" && journal_has 'kernel refused node node2' \"\$TMP/s3\""
j=$(KC "$TMP/s3" status --json); chkjson "status（失败后）" "$j"
check "status.stale=true" "printf '%s' \"\$j\" | grep -q '\"stale\":true'"
check "status.sync.failed=true 且带原因" \
  "printf '%s' \"\$j\" | grep -q '\"failed\":true' && printf '%s' \"\$j\" | grep -q 'kernel refused node node2'"
check "status.last_error.code=KERNEL_REFUSED" "printf '%s' \"\$j\" | grep -q '\"code\":\"KERNEL_REFUSED\"'"

echo "== 11 失败可恢复：再 sync 成功后 stale 归零 =="
j=$(KC "$TMP/s3" tunnel sync --json); chkrc "恢复 sync 退出码 0" "$?" 0
check "快照推进到 C3" "[ \"\$(snapshot_domain \"\$(SUB \"\$TMP/s3\")\")\" = \"$C3\" ]"
j=$(KC "$TMP/s3" status --json)
check "status.stale=false" "printf '%s' \"\$j\" | grep -q '\"stale\":false'"
check "status.sync.failed=false" "printf '%s' \"\$j\" | grep -q '\"failed\":false'"

echo "== 12 边界：没有域名时 attach 如实拒绝 =="
j=$(KC "$TMP/s4" tunnel attach --node n1 --project xray --json); rc=$?
chkrc "无域名 attach → 退出码 1" "$rc" 1
check "给 DOMAIN_UNAVAILABLE 而不是假装成功" "printf '%s' \"\$j\" | grep -q 'DOMAIN_UNAVAILABLE'"

echo "== 13 原生 CLI 回退：kctl 未声明时走 sbcli 形态 =="
FAKE_NATIVE="$TMP/bin/native-sbcli"
export NLOG="$TMP/native.argv.log"
cat >"$FAKE_NATIVE" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${NLOG:-/dev/null}"
case "${1:-}" in
  capabilities)
    printf '{"ok":true,"code":0,"error":null,"data":{"commands":{"server.node.set-endpoint":{"supported":true}}}}\n'
    exit 0 ;;
  node)
    if [ "${2:-}" = "set-endpoint" ]; then
      printf '{"ok":true,"code":0,"error":null,"data":{"tag":"native1"}}\n'
      exit 0
    fi
    exit 2 ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$FAKE_NATIVE"
: >"$NLOG"; : >"$KLOG"
KSUPPORT=0
j=$(ARGO_KERNEL_NATIVE_SING_BOX="$FAKE_NATIVE" KC "$TMP/s3" tunnel attach \
      --node native1 --project sing-box --json); rc=$?
KSUPPORT=1
chkrc "kctl 未声明但原生 CLI 支持 → attach 成功" "$rc" 0
check "原生 CLI 收到 node set-endpoint argv" \
  "grep -qxF 'node set-endpoint --name native1 --server $C3 --sni $C3 --port 443' \"\$NLOG\""
check "kctl 没有收到 set-endpoint（只探测）" "! grep -q 'set-endpoint' \"\$KLOG\""

echo
printf '结果: %sPASS %s  %sFAIL %s\n' $'\033[32m' "$PASS" $'\033[31m' "$FAIL"$'\033[0m'
[ "$FAIL" -eq 0 ] || exit 1

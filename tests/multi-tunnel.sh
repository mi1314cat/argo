#!/usr/bin/env bash
# tests/multi-tunnel.sh —— 多隧道 / ingress 路由 / 挂载关系（离线、无 root、无网络、无 systemd）
#
# 用假 cloudflared + 假内核 kctl 模拟真实链路（不装、不连、不起真进程）：
#   * 假 cloudflared：quick 打印一条 trycloudflare 域名后常驻；named 只常驻（域名来自 conf）；
#   * 假内核 kctl：实现 capabilities / server node set-endpoint，把 argv 记进 $KLOG，
#     KFAIL_NODE 可让指定节点回写失败。
#
# 覆盖 handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md 的验收点：
#   ① tunnels list 空态 ② 起两条命名隧道 → list 两条（状态/域名/origin 各自独立）
#   ③ route add 两条 host → ingress 里两条；静态伪装页；坏输入退出码
#   ④ status.links 同时含 kernel-node 与 local-service；links.json 物化
#   ⑤ 域名变更 → 对内核节点调 set-endpoint、对 local-service 只更 links；
#      sync 逐条给 updated/skipped/failed + reason；幂等不重复调内核
#   ⑥ 单隧道隔离：一条隧道的 sync 不影响另一条（reason=other-tunnel）
#
# 用法：bash tests/multi-tunnel.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-multi.XXXXXX")"
FAKE_CF="$TMP/bin/cloudflared"
FAKE_KERNEL="$TMP/bin/kernel"
STATE="$TMP/state"
ETC="$TMP/etc"

export ARGO_CFD_BIN="$FAKE_CF"
export ARGO_KERNEL_KCTL="$FAKE_KERNEL"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export ARGO_JOURNAL_KEEP=80
export ARGO_PROBE_TIMEOUT=2
export KLOG="$TMP/kernel.argv.log"
export KFAIL_NODE=""

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
chkjson() { # chkjson <说明> <json>
  if command -v jq >/dev/null 2>&1; then
    if printf '%s' "$2" | jq -e . >/dev/null 2>&1; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi
  else
    ok "$1（无 jq，跳过严格校验）"
  fi
}

KC() { # KC <kctl args...>
  ARGO_STATE_DIR="$STATE" ARGO_ETC_DIR="$ETC" bash "$REPO_DIR/kctl.sh" "$@"
}
KCN() { # KCN <name> <kctl args...>  —— 显式隧道名
  local n="$1"; shift
  KC "$@" --name "$n"
}
jqget() { # jqget <json> <python 表达式里的 data 变量>（没有 jq 时跳过断言）
  command -v jq >/dev/null 2>&1 || { printf 'SKIP'; return 0; }
  printf '%s' "$1" | jq -r ".data | $2" 2>/dev/null
}

cleanup() {
  local n
  for n in default t-a t-b; do
    KCN "$n" tunnel stop --json >/dev/null 2>&1 || true
  done
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  pkill -f "supervise.sh" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$TMP/static" "$STATE" "$ETC"

# ---- 假 cloudflared ----
cat >"$FAKE_CF" <<FAKE
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-multi)"; exit 0; fi
if [ -n "\${FAKE_DOMAIN:-}" ]; then
  echo "2026-01-01T00:00:00Z INF |  https://\$FAKE_DOMAIN  |"
fi
echo "2026-01-01T00:00:01Z INF Registered tunnel connection connIndex=0 location=fake"
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$FAKE_CF"

# ---- 假内核 kctl ----
cat >"$FAKE_KERNEL" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${KLOG:-/dev/null}"
if [ "${1:-}" = "--version" ]; then echo "fake-kernel 0.0.1"; exit 0; fi
case "${1:-}" in
  capabilities)
    printf '{"ok":true,"code":"OK","message":"","data":{"commands":{"server.node.set-endpoint":{"supported":true,"since":1}}},"meta":{"schema":1,"project":"xray"}}\n'
    exit 0 ;;
  server)
    if [ "${2:-}" = "node" ] && [ "${3:-}" = "set-endpoint" ]; then
      name=""; server=""
      shift 3
      while [ $# -gt 0 ]; do
        case "$1" in
          --name) name="${2:-}"; shift 2 ;;
          --server) server="${2:-}"; shift 2 ;;
          *) shift ;;
        esac
      done
      if [ -n "${KFAIL_NODE:-}" ] && [ "$name" = "${KFAIL_NODE}" ]; then
        printf '{"ok":false,"code":"KERNEL_REFUSED","message":"kernel refused node %s (fake)"}\n' "$name"
        exit 1
      fi
      printf '{"ok":true,"code":"OK","message":"endpoint updated","data":{"node":"%s","server":"%s"}}\n' "$name" "$server"
      exit 0
    fi
    printf '{"ok":false,"code":"INVALID_ARGUMENT","message":"bad server subcommand"}\n'; exit 2 ;;
  *) printf '{"ok":false,"code":"INVALID_ARGUMENT","message":"unknown command"}\n'; exit 2 ;;
esac
FAKE
chmod +x "$FAKE_KERNEL"
: >"$KLOG"

ingress_of() { printf '%s' "$1/ingress.yml"; }
ingress_of_named() { printf '%s/tunnels/%s/ingress.yml' "$ETC" "$1"; }
sup_state() { printf '%s/tunnels/%s/state.env' "$STATE" "$1"; }
links_json() { cat "$STATE/links.json" 2>/dev/null; }

# ============================================================
echo "== 1 空态：tunnels list 是空数组，status 里有 tunnels/links 字段 =="
j=$(KC tunnels list --json); chkjson "tunnels list" "$j"
chkrc "空态退出码 0" "$?" 0
check "tunnels list count=0" "printf '%s' \"\$j\" | grep -q '\"count\":0'"
check "tunnels list tunnels=[]" "printf '%s' \"\$j\" | grep -q '\"tunnels\":\[\]'"
check "tunnels list 声明默认模型" "printf '%s' \"\$j\" | grep -q '\"model\":\"one-tunnel-many-hostnames\"'"
j=$(KC status --json); chkjson "status（空态）" "$j"
check "status 含 tunnels:[]" "printf '%s' \"\$j\" | grep -q '\"tunnels\":\[\]'"
check "status 含 links:[]" "printf '%s' \"\$j\" | grep -q '\"links\":\[\]'"
check "status 未启动 running=false（旧字段不变）" "printf '%s' \"\$j\" | grep -q '\"running\":false'"

# ============================================================
echo "== 2 起两条命名隧道（一个名字 = 一个进程 = 一条隧道） =="
j=$(KC tunnel start --name t-a --tunnel named --token dummy-a-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA --domain a.example.com \
      --origin-port 19001 --timeout 10 --json); rc=$?
chkjson "start t-a" "$j"; chkrc "start t-a 退出码 0" "$rc" 0
check "start t-a 回显 name=t-a" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-a\"'"
check "start t-a 域名来自 --domain" "printf '%s' \"\$j\" | grep -q '\"domain\":\"a.example.com\"'"
j=$(KC tunnel start --name t-b --tunnel named --token dummy-b-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB --domain b.example.com \
      --origin-port 19002 --timeout 10 --json); rc=$?
chkrc "start t-b 退出码 0" "$rc" 0
j=$(KC tunnels list --json); chkjson "tunnels list（两条）" "$j"
check "count=2" "printf '%s' \"\$j\" | grep -q '\"count\":2'"
check "包含 t-a 且 state=running" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-a\",\"mode\":\"named\",\"domain\":\"a.example.com\",\"state\":\"running\"'"
check "包含 t-b 且 state=running" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-b\",\"mode\":\"named\",\"domain\":\"b.example.com\",\"state\":\"running\"'"
check "t-a origin 端口 19001" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-a\".*\"origin\":{\"port\":19001'"
check "t-b origin 端口 19002" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-b\".*\"origin\":{\"port\":19002'"
check "t-a 用模板单元 argo-tunnel@t-a.service" "printf '%s' \"\$j\" | grep -q '\"unit\":\"argo-tunnel@t-a.service\"'"
check "tunnels list 每条都有 uptime/reconnects/stale" \
  "printf '%s' \"\$j\" | grep -q '\"uptime_s\":' && printf '%s' \"\$j\" | grep -q '\"reconnects\":' && printf '%s' \"\$j\" | grep -q '\"stale\":'"
check "两条隧道的 state 目录彼此独立" "[ -f \"\$STATE/tunnels/t-a/state.env\" ] && [ -f \"\$STATE/tunnels/t-b/state.env\" ]"
check "两条隧道的 token 文件彼此独立（0600）" \
  "[ -f \"\$ETC/tunnels/t-a/token.env\" ] && [ -f \"\$ETC/tunnels/t-b/token.env\" ] && [ \"\$(stat -c %a \"\$ETC/tunnels/t-a/token.env\")\" = 600 ]"
j=$(KCN t-a tunnel domain --json); chkjson "domain t-a" "$j"
check "domain t-a = a.example.com" "printf '%s' \"\$j\" | grep -q '\"domain\":\"a.example.com\"'"
j=$(KCN t-b tunnel domain --json)
check "domain t-b = b.example.com（互不串线）" "printf '%s' \"\$j\" | grep -q '\"domain\":\"b.example.com\"'"

echo "== 2b 坏输入：隧道名 / 非默认 quick =="
KC tunnel start --name 'bad name' --tunnel named --token t --domain x.example.com --json >/dev/null 2>&1; rc=$?
chkrc "非法 --name → 退出码 2" "$rc" 2
KC tunnel start --name t-c --tunnel quick --origin-port 19003 --json >/dev/null 2>&1; rc=$?
chkrc "非默认隧道用 quick → 退出码 2" "$rc" 2
KC tunnel stop --name nosuch --json >/dev/null 2>&1; rc=$?
chkrc "stop 不存在的隧道 → 退出码 2" "$rc" 2
KC route list --name nosuch --json >/dev/null 2>&1; rc=$?
chkrc "route list 不存在的隧道 → 退出码 2" "$rc" 2

# ============================================================
echo "== 3 route：一条隧道多条 ingress（hostname → 本地端口） =="
j=$(KC route add --name t-a --host node1.example.com --origin-port 30001 --path / --json); rc=$?
chkjson "route add node1" "$j"; chkrc "route add 退出码 0" "$rc" 0
check "route add 声明 ingress_managed（token 模式=remote）" "printf '%s' \"\$j\" | grep -q '\"ingress_managed\":\"remote\"'"
KC route add --name t-a --host web.example.com --origin-port 30002 --path /app --json >/dev/null; chkrc "route add web(/app)" "$?" 0
j=$(KC route list --name t-a --json); chkjson "route list t-a" "$j"
check "route count=2" "printf '%s' \"\$j\" | grep -q '\"count\":2'"
check "路由带 path 与 service" \
  "printf '%s' \"\$j\" | grep -q '\"host\":\"web.example.com\",\"path\":\"/app\".*\"service\":\"http://127.0.0.1:30002\"'"
check "ingress 配置文件里两条 ingress（hostname）" \
  "[ \"\$(grep -c '^  - hostname:' \"\$(ingress_of_named t-a)\")\" = 2 ]"
check "ingress 第一条指向 http://127.0.0.1:30001" "grep -q 'service: http://127.0.0.1:30001' \"\$(ingress_of_named t-a)\""
check "ingress 末尾有兜底 404" "grep -q '^  - service: http_status:404' \"\$(ingress_of_named t-a)\""
check "t-b 没有被牵连（自己的 ingress 不存在）" "[ ! -f \"\$(ingress_of_named t-b)\" ]"
j=$(KC route list --name t-b --json)
check "t-b routes count=0" "printf '%s' \"\$j\" | grep -q '\"count\":0'"
KC route add --name t-a --host node1.example.com --origin-port 30001 --path / --json >/dev/null
n=$(KC route list --name t-a --json | grep -o '"host":' | wc -l)
check "同一 host+path 重复 add 幂等（仍 2 条）" "[ \"$n\" = 2 ]"

echo "== 3b 静态伪装页（默认关闭，按路由开启） =="
j=$(KC route add --name t-a --host static.example.com --static-dir "$TMP/static" --json); rc=$?
chkrc "route add --static-dir 退出码 0" "$rc" 0
check "静态路由在 ingress 里是 http_status:404（不依赖本地进程）" \
  "awk '/hostname: static.example.com/{f=1} f&&/http_status:404/{print; exit}' \"\$(ingress_of_named t-a)\" | grep -q http_status:404"
j=$(KC route list --name t-a --json)
check "route list 标记 static=true" "printf '%s' \"\$j\" | grep -q '\"static\":true'"
KC route remove --name t-a --host static.example.com --json >/dev/null; chkrc "route remove 退出码 0" "$?" 0
check "静态路由已删（ingress 只剩 2 条 hostname）" "[ \"\$(grep -c '^  - hostname:' \"\$(ingress_of_named t-a)\")\" = 2 ]"

echo "== 3c 路由坏输入：缺 host / 缺端口 / 非法路径 → 退出码 2 =="
KC route add --name t-a --origin-port 30001 --json >/dev/null 2>&1; chkrc "缺 --host → 2" "$?" 2
KC route add --name t-a --host x.example.com --json >/dev/null 2>&1; chkrc "缺端口且无 --static-dir → 2" "$?" 2
KC route add --name t-a --host x.example.com --origin-port abc --json >/dev/null 2>&1; chkrc "非法端口 → 2" "$?" 2
KC route add --name t-a --host x.example.com --origin-port 30001 --path nope --json >/dev/null 2>&1; chkrc "非法 path → 2" "$?" 2
KC route add --name t-a --host x.example.com --static-dir /no/such/dir --json >/dev/null 2>&1; chkrc "静态目录不存在 → 2" "$?" 2
KC route remove --name t-a --json >/dev/null 2>&1; chkrc "route remove 缺 --host → 2" "$?" 2
KC route remove --name t-a --host never.example.com --json >/dev/null 2>&1; chkrc "删不存在的路由 → 1" "$?" 1

# ============================================================
echo "== 4 attach：内核节点 + 内网服务，两类挂载关系 =="
: >"$KLOG"
j=$(KC tunnel attach --name t-a --node node1 --project xray --json); rc=$?
chkjson "attach kernel-node" "$j"; chkrc "attach 内核节点退出码 0" "$rc" 0
check "attach 返回 kind=kernel-node 与 ref" \
  "printf '%s' \"\$j\" | grep -q '\"kind\":\"kernel-node\"' && printf '%s' \"\$j\" | grep -q '\"ref\":\"xray:node1\"'"
check "内核收到 set-endpoint（域名 a.example.com）" \
  "grep -qxF 'server node set-endpoint --name node1 --server a.example.com --sni a.example.com --port 443 --json' \"\$KLOG\""
j=$(KC tunnel attach --name t-a --kind local-service --service http://127.0.0.1:8080 \
      --host svc.example.com --service-name nas --json); rc=$?
chkjson "attach local-service" "$j"; chkrc "attach 内网服务退出码 0" "$rc" 0
check "local-service ref=svc:nas 且附带建路由" \
  "printf '%s' \"\$j\" | grep -q '\"ref\":\"svc:nas\"' && printf '%s' \"\$j\" | grep -q '\"route_added\":true'"
check "内网服务的 hostname 进了 ingress" "grep -q 'hostname: svc.example.com' \"\$(ingress_of_named t-a)\""
j=$(KC links list --json); chkjson "links list" "$j"
check "links count=2" "printf '%s' \"\$j\" | grep -q '\"count\":2'"
check "links 同时有两种 kind" \
  "printf '%s' \"\$j\" | grep -q '\"kind\":\"kernel-node\"' && printf '%s' \"\$j\" | grep -q '\"kind\":\"local-service\"'"
check "links 里带 tunnel 与 synced_domain（谁挂在哪条隧道上）" \
  "printf '%s' \"\$j\" | grep -q '\"ref\":\"xray:node1\",\"tunnel\":\"t-a\"' && printf '%s' \"\$j\" | grep -q '\"synced_domain\":\"a.example.com\"'"
check "links.json 已物化且含两条" "[ -f \"\$STATE/links.json\" ] && [ \"\$(grep -o '\"ref\":' \"\$STATE/links.json\" | wc -l)\" = 2 ]"
j=$(KC status --name t-a --json); chkjson "status（t-a，有 links）" "$j"
check "status.links 含 kernel-node" "printf '%s' \"\$j\" | grep -q '\"links\":\[{\"kind\":\"kernel-node\"'"
check "status.links 含 local-service" "printf '%s' \"\$j\" | grep -q '\"kind\":\"local-service\"'"
check "status.tunnels 有 2 条" "printf '%s' \"\$j\" | grep -q '\"tunnels_count\":2'"
check "旧字段 attachments_count 仍工作（兼容）" "printf '%s' \"\$j\" | grep -q '\"attachments_count\":1'"
check "旧字段 attachments 数组仍给内核节点" "printf '%s' \"\$j\" | grep -q '\"attachments\":\[{\"node\":\"node1\",\"project\":\"xray\"'"

echo "== 4b attach 坏输入 =="
KC tunnel attach --name t-a --kind local-service --host s.example.com --json >/dev/null 2>&1; chkrc "local-service 缺 --service → 2" "$?" 2
KC tunnel attach --name t-a --kind local-service --service http://127.0.0.1:8080 --json >/dev/null 2>&1; chkrc "local-service 缺 --host → 2" "$?" 2
KC tunnel attach --name t-a --kind local-service --service ftp://127.0.0.1:21 --host s.example.com --json >/dev/null 2>&1; chkrc "非法 scheme → 2" "$?" 2
KC tunnel attach --name t-a --node n1 --project nosuch --json >/dev/null 2>&1; chkrc "未知内核 → 2" "$?" 2
KC tunnel attach --name t-a --node n1 --project hysteria2 --json >/dev/null 2>&1; chkrc "hysteria2（UDP）→ 3" "$?" 3

# ============================================================
echo "== 5 域名变更 → 内核 set-endpoint，local-service 只更 links =="
: >"$KLOG"
j=$(KC tunnel start --name t-a --tunnel named --token dummy-a-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA --domain a2.example.com \
      --origin-port 19001 --timeout 10 --json); rc=$?
chkrc "同名隧道换域名重启退出码 0" "$rc" 0
check "内核节点已回写到 a2" \
  "grep -qxF 'server node set-endpoint --name node1 --server a2.example.com --sni a2.example.com --port 443 --json' \"\$KLOG\""
check "local-service 没有触发内核调用（内核只收到 1 次 set-endpoint）" \
  "[ \"\$(grep -c 'set-endpoint' \"\$KLOG\")\" = 1 ]"
j=$(KC links list --json)
check "kernel-node 的 host/synced_domain 跟到 a2" \
  "printf '%s' \"\$j\" | grep -q '\"kind\":\"kernel-node\",\"ref\":\"xray:node1\",\"tunnel\":\"t-a\",\"host\":\"a2.example.com\".*\"synced_domain\":\"a2.example.com\"'"
check "local-service 的 host 保持自己的 hostname、synced_domain 跟到 a2" \
  "printf '%s' \"\$j\" | grep -q '\"ref\":\"svc:nas\",\"tunnel\":\"t-a\",\"host\":\"svc.example.com\".*\"synced_domain\":\"a2.example.com\"'"
check "ingress 里的旧域名被换成新域名" "grep -q 'hostname: a2.example.com' \"\$(ingress_of_named t-a)\""
check "per-tunnel 订阅快照写到隧道自己的目录" \
  "[ -f \"\$STATE/tunnels/t-a/subscription/argo-domain.json\" ] && grep -q '\"domain\":\"a2.example.com\"' \"\$STATE/tunnels/t-a/subscription/argo-domain.json\""
check "全局隧道索引 tunnels.json 有 t-a/t-b 与域名" \
  "[ -f \"\$STATE/subscription/tunnels.json\" ] && grep -q '\"name\":\"t-a\"' \"\$STATE/subscription/tunnels.json\" && grep -q '\"name\":\"t-b\"' \"\$STATE/subscription/tunnels.json\""

echo "== 5b sync 幂等：逐条 skipped，不再重复调内核 =="
j=$(KC tunnel sync --name t-a --json); chkjson "sync t-a" "$j"
check "幂等 sync changed=false" "printf '%s' \"\$j\" | grep -q '\"changed\":false'"
check "sync 逐条给 status=skipped + reason" \
  "printf '%s' \"\$j\" | grep -q '\"status\":\"skipped\",\"reason\":\"already-synced\"'"
check "sync 报告 links_skipped=2" "printf '%s' \"\$j\" | grep -q '\"links_skipped\":2'"
check "幂等 sync 不再调内核（仍 1 次）" "[ \"\$(grep -c 'set-endpoint' \"\$KLOG\")\" = 1 ]"

echo "== 5c 内核回写失败：links 报 failed，快照不推进 =="
: >"$KLOG"
KFAIL_NODE=node1
j=$(KC tunnel start --name t-a --tunnel named --token dummy-a-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA --domain a3.example.com \
      --origin-port 19001 --timeout 10 --json); rc=$?
chkrc "内核拒绝时 start 仍成功（守护在跑）" "$rc" 0
j=$(KC tunnel sync --name t-a --json); rc=$?
chkrc "内核拒绝时 sync 退出码 1" "$rc" 1
check "sync 里 kernel-node 逐条 failed 且带原因" \
  "printf '%s' \"\$j\" | grep -q '\"kind\":\"kernel-node\".*\"status\":\"failed\".*\"reason\":\"kernel refused node node1'"
check "sync 里 local-service 记 sync-aborted（不假装同步）" \
  "printf '%s' \"\$j\" | grep -q '\"kind\":\"local-service\".*\"status\":\"skipped\",\"reason\":\"sync-aborted:kernel-failed\"'"
check "失败后快照仍是上一个可用域名 a2" "grep -q '\"domain\":\"a2.example.com\"' \"\$STATE/tunnels/t-a/subscription/argo-domain.json\""
j=$(KC status --name t-a --json 2>/dev/null || KC status --json)
check "status.sync.failed=true 且 stale=true" \
  "printf '%s' \"\$j\" | grep -q '\"failed\":true' && printf '%s' \"\$j\" | grep -q '\"stale\":true'"
KFAIL_NODE=""

echo "== 5d 恢复：节点写成功后快照推进到 a3 =="
KC tunnel sync --name t-a --json >/dev/null; chkrc "恢复 sync 退出码 0" "$?" 0
check "快照推进到 a3" "grep -q '\"domain\":\"a3.example.com\"' \"\$STATE/tunnels/t-a/subscription/argo-domain.json\""
check "links 的 synced_domain 也到 a3" "grep -q '\"synced_domain\":\"a3.example.com\"' \"\$STATE/links.json\""

# ============================================================
echo "== 6 quick 隧道（default）：不支持 ingress，但挂载关系照常 =="
j=$(FAKE_DOMAIN=quick1.trycloudflare.com KC tunnel start --tunnel quick --origin-port 18080 --timeout 15 --json)
chkjson "start default quick" "$j"; chkrc "quick start 退出码 0" "$?" 0
KC route add --host q.example.com --origin-port 30001 --json >/dev/null 2>&1; rc=$?
chkrc "quick 隧道 route add → 退出码 3" "$rc" 3
KC tunnel attach --kind local-service --service http://127.0.0.1:9000 --host q.example.com --json >/dev/null 2>&1; rc=$?
chkrc "quick 隧道挂内网服务 → 退出码 3" "$rc" 3
: >"$KLOG"
j=$(KC tunnel attach --node node2 --project sing-box --json); rc=$?
chkrc "quick 隧道挂内核节点（旧行为不变）" "$rc" 0
j=$(KC status --json)
check "status.tunnels 现在 3 条（default + t-a + t-b）" "printf '%s' \"\$j\" | grep -q '\"tunnels_count\":3'"
check "status.links 含 default 与 t-a 两类挂载（跨隧道）" \
  "printf '%s' \"\$j\" | grep -q '\"tunnel\":\"default\"' && printf '%s' \"\$j\" | grep -q '\"tunnel\":\"t-a\"'"

echo "== 6b quick 域名变更 → sync 只处理 default 的 links（其它隧道 other-tunnel） =="
echo "2026-01-01T00:00:09Z INF |  https://quick2.trycloudflare.com  |" >>"$STATE/cloudflared.log"
KC health --json >/dev/null
check "health 触发后 node2 回写到 quick2" \
  "grep -qxF 'server node set-endpoint --name node2 --server quick2.trycloudflare.com --sni quick2.trycloudflare.com --port 443 --json' \"\$KLOG\""
j=$(KC tunnel sync --json)
check "default 的 sync 把 t-a 的 links 标成 other-tunnel" \
  "printf '%s' \"\$j\" | grep -q '\"tunnel\":\"t-a\".*\"status\":\"skipped\",\"reason\":\"other-tunnel\"'"
check "default 的 node2 已同步到 quick2" "printf '%s' \"\$j\" | grep -q '\"ref\":\"sing-box:node2\".*\"synced_domain\":\"quick2.trycloudflare.com\"'"

# ============================================================
echo "== 7 停止：一条隧道不影响另一条 =="
KC tunnel stop --name t-a --json >/dev/null; chkrc "stop t-a" "$?" 0
j=$(KC tunnels list --json)
check "t-a 变成 stopped" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-a\".*\"state\":\"stopped\"'"
check "t-b 仍在 running" "printf '%s' \"\$j\" | grep -q '\"name\":\"t-b\".*\"state\":\"running\"'"
check "default 仍在 running" "printf '%s' \"\$j\" | grep -q '\"name\":\"default\".*\"state\":\"running\"'"
KC tunnel stop --name t-b --json >/dev/null; KC tunnel stop --json >/dev/null
sleep 1
check "全部停止后没有残余 cloudflared" "! pgrep -f 'cloudflared .*$TMP' >/dev/null 2>&1"
check "停止不删除挂载关系（links.json 还在）" "[ -f \"\$STATE/links.json\" ] && [ \"\$(grep -o '\"ref\":' \"\$STATE/links.json\" | wc -l)\" -ge 2 ]"
j=$(KC tunnels list --json); chkjson "tunnels list（全停）" "$j"
check "全停后 count 仍为 3（隧道定义还在）" "printf '%s' \"\$j\" | grep -q '\"count\":3'"

echo
printf '结果: %sPASS %s  %sFAIL %s\n' $'\033[32m' "$PASS" $'\033[31m' "$FAIL"$'\033[0m'
[ "$FAIL" -eq 0 ] || exit 1

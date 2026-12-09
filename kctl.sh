#!/usr/bin/env bash
# kctl.sh —— Argo 机器接口（唯一入口；人类面板与 PCC 都只通过它操作）
#
# 契约：handoff/design-2026-12-09/ARGO-NEW-PROJECT-CONTRACT.md
#   kctl.sh version --json
#   kctl.sh capabilities --json
#   kctl.sh status --json
#   kctl.sh tunnel start|stop|restart|domain|sync [--json]
#   kctl.sh journal [--limit N] --json
#   （扩展，不改变上面的语义）tunnel rollback / health
#
# 信封：{"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}
# 退出码：0 成功 / 1 内部错 / 2 参数错 / 3 不支持 / 6 超时
#
# 约定：一次调用只输出一行（--json）或一段人类文本（无 --json）；诊断一律走 stderr。

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SELF_DIR/lib/common.sh"
# shellcheck source=lib/json.sh
. "$SELF_DIR/lib/json.sh"
# shellcheck source=lib/state.sh
. "$SELF_DIR/lib/state.sh"
# shellcheck source=lib/domain.sh
. "$SELF_DIR/lib/domain.sh"
# shellcheck source=lib/tunnel.sh
. "$SELF_DIR/lib/tunnel.sh"
# shellcheck source=lib/kernel.sh
. "$SELF_DIR/lib/kernel.sh"

ARGO_OUT_DATA="{}"
JSON_MODE=0
ARGO_MODE=""
ARGO_PORT=""
ARGO_TOKEN=""
ARGO_CREDS=""
ARGO_DOMAIN_ARG=""
ARGO_PROTO=""
ARGO_PROBE_PATH=""
ARGO_TIMEOUT=""
ARGO_ORIGIN_PORT=""
ARGO_ORIGIN_PROTO=""
ARGO_ORIGIN_HOST=""
ATTACH_NODE=""
ATTACH_PROJECT=""
ATTACH_PORT=""
JOURNAL_LIMIT=""

usage() {
  cat <<'EOF'
kctl.sh —— Argo 隧道机器接口（schema 1）

  kctl.sh version --json
  kctl.sh capabilities --json
  kctl.sh status --json
  kctl.sh tunnel start  [--tunnel quick|named] [--token T | --creds PATH]
                        [--domain D] [--port N] [--proto http2|quic]
                        [--origin-port N] [--origin-proto http|https]
                        [--origin-host 127.0.0.1]
                        [--probe-path /] [--timeout S] --json
  kctl.sh tunnel attach --node NODE --project xray|mihomo|sing-box|hysteria2
                        [--port 443] --json
        # 让内核自己把节点 server/sni 改到当前 Argo 域名；Argo 不直接改内核配置
  kctl.sh tunnel stop    --json
  kctl.sh tunnel restart --json
  kctl.sh tunnel domain  --json
  kctl.sh tunnel sync    --json
  kctl.sh tunnel rollback --json      # 回滚到上一份可用域名/订阅快照
  kctl.sh journal [--limit N] --json
  kctl.sh health --json               # 供 argo-health.timer 调用

退出码：0 成功 | 1 内部错 | 2 参数错 | 3 不支持 | 6 超时
EOF
}

# ============================================================
# 输出
# ============================================================
# 注意：这两个必须是 exit 而不是 return —— 否则调用点会继续往下执行，
# 既输出两行 JSON，还会把非法参数当成合法参数继续跑（实测踩过）。
die_arg()   { emit_err "INVALID_ARGUMENT" "$1" "${2:-{\}}" 2; exit 2; }
die_unsup() { emit_err "UNSUPPORTED" "$1" "${2:-{\}}" 3; exit 3; }

# 人类模式：把 data 里的常用键打出来（PCC 永远走 --json，这里只服务终端手感）
human() {
  local title="$1" data="$2"
  printf '— %s\n' "$title"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$data" | jq -r '
      to_entries[]
      | select(.value != null)
      | if ((.value|type) == "object" or (.value|type) == "array")
        then "  " + .key + ": " + (.value|tostring)
        else "  " + .key + ": " + (.value|tostring) end' 2>/dev/null && return 0
  fi
  printf '  %s\n' "$data"
}

respond() { # respond <code> <message> <exit>
  local code="$1" msg="$2" rc="${3:-0}"
  if [ "$JSON_MODE" = "1" ]; then
    if [ "$rc" = "0" ]; then emit_ok "$code" "$msg" "$ARGO_OUT_DATA"; else emit_err "$code" "$msg" "$ARGO_OUT_DATA" "$rc"; fi
  else
    human "$msg" "$ARGO_OUT_DATA"
  fi
  return "$rc"
}

# ============================================================
# 参数解析（--json 可出现在任意位置）
# ============================================================
_args=()
for a in "$@"; do
  if [ "$a" = "--json" ]; then JSON_MODE=1; else _args+=("$a"); fi
done
set -- "${_args[@]:-}"

parse_start_flags() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --tunnel) ARGO_MODE="${2:-}"; shift 2 ;;
      --mode)   ARGO_MODE="${2:-}"; shift 2 ;;
      --port)   ARGO_PORT="${2:-}"; shift 2 ;;
      --token)  ARGO_TOKEN="${2:-}"; shift 2 ;;
      --creds)  ARGO_CREDS="${2:-}"; shift 2 ;;
      --domain) ARGO_DOMAIN_ARG="${2:-}"; shift 2 ;;
      --proto|--protocol) ARGO_PROTO="${2:-}"; shift 2 ;;
      --origin-port)  ARGO_ORIGIN_PORT="${2:-}"; shift 2 ;;
      --origin-proto) ARGO_ORIGIN_PROTO="${2:-}"; shift 2 ;;
      --origin-host)  ARGO_ORIGIN_HOST="${2:-}"; shift 2 ;;
      --probe-path) ARGO_PROBE_PATH="${2:-}"; shift 2 ;;
      --timeout) ARGO_TIMEOUT="${2:-}"; shift 2 ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}"; return 2 ;;
    esac
  done
  return 0
}

# 环境变量兜底（PCC 侧可用环境传 token，避免进 argv / 进程列表）
[ -z "$ARGO_TOKEN" ] && ARGO_TOKEN="${ARGO_TUNNEL_TOKEN:-}"
[ -z "$ARGO_MODE" ] && ARGO_MODE="${ARGO_TUNNEL_MODE:-}"
[ -z "$ARGO_PORT" ] && ARGO_PORT="${ARGO_TUNNEL_PORT:-}"

# ============================================================
# 命令实现
# ============================================================
cmd_version() {
  local bin ver sup
  bin=$(argo_cf_bin 2>/dev/null || printf '')
  ver=""; [ -n "$bin" ] && ver=$(argo_cf_version 2>/dev/null || printf '')
  sup=$(argo_supervisor)
  ARGO_OUT_DATA=$(cat <<JSON
{"name":"argo","version":$(jstr "$ARGO_VERSION"),"schema":$ARGO_SCHEMA,"project":"argo","interface":"kctl.sh","code_dir":$(jstr "$ARGO_CODE_DIR"),"prefix":$(jstr "$ARGO_PREFIX"),"state_dir":$(jstr "$ARGO_STATE"),"etc_dir":$(jstr "$ARGO_ETC"),"supervisor":$(jstr "$sup"),"unit":$(jstr "$ARGO_UNIT"),"cloudflared":{"installed":$(jbool "$( [ -n "$bin" ] && echo 1 || echo 0 )"),"path":$(jstr_or_null "$bin"),"version":$(jstr_or_null "$ver")}}
JSON
)
  respond "OK" "argo version"
}

cmd_capabilities() {
  local bin sup start_ok named_ok reason domain_sync_ok unit_ok keep cfver
  local attach_ok=0 attach_reason="" kernel_kctl="" kp k
  bin=$(argo_cf_bin 2>/dev/null || printf '')
  sup=$(argo_supervisor)
  cfver=$(argo_cf_version 2>/dev/null || printf '')
  keep="$ARGO_JOURNAL_KEEP"
  unit_ok=0; argo_unit_exists && unit_ok=1

  # 真实判据，不撒谎：
  #   tunnel.start 需要 cloudflared 可执行 + 有可用的守护（systemd unit 已落 或 nohup 守护可用）
  if [ -z "$bin" ]; then
    start_ok=0; reason="cloudflared 未安装（跑 install.sh）"
  elif [ "$sup" = "systemd" ] && [ "$unit_ok" != "1" ]; then
    start_ok=0; reason="systemd 可用但 $ARGO_UNIT 未安装（跑 install.sh --yes）"
  else
    start_ok=1; reason=""
  fi
  [ "$start_ok" = "1" ] && named_ok=1 || named_ok=0
  domain_sync_ok=1

  # attach 的真实判据：能找到一个内核 kctl（能力本身在 attach 时再探）
  for kp in xray mihomo sing-box; do
    if k=$(kernel_kctl_find "$kp" 2>/dev/null); then
      attach_ok=1; kernel_kctl="$k"; break
    fi
  done
  if [ "$attach_ok" != "1" ]; then
    attach_reason="未发现内核 kctl（用 ARGO_KERNEL_KCTL / ARGO_KERNEL_DIR 指定）"
  fi

  ARGO_OUT_DATA=$(cat <<JSON
{"schema":$ARGO_SCHEMA,"project":"argo","version":$(jstr "$ARGO_VERSION"),"supervisor":$(jstr "$sup"),"cloudflared":{"installed":$(jbool "$( [ -n "$bin" ] && echo 1 || echo 0 )"),"path":$(jstr_or_null "$bin"),"version":$(jstr_or_null "$cfver")},"unit_installed":$(jbool "$unit_ok"),"commands":{"tunnel.start":{"supported":$(jbool "$start_ok"),"since":1,"modes":["quick","named"]$( [ -n "$reason" ] && printf ',"reason":%s' "$(jstr "$reason")" ),"named_ready":$(jbool "$named_ok"),"requires":["cloudflared","supervisor"],"origin":{"port":true,"proto":["http","https"],"host":true}},"tunnel.stop":{"supported":$(jbool "$start_ok"),"since":1,"idempotent":true},"tunnel.restart":{"supported":$(jbool "$start_ok"),"since":1},"tunnel.domain":{"supported":$(jbool "$domain_sync_ok"),"since":1,"modes":["quick","named"]},"tunnel.sync":{"supported":$(jbool "$domain_sync_ok"),"since":1,"target":"pcc-subscription","idempotent":true,"chains":["subscription","attachments"]},"tunnel.rollback":{"supported":$(jbool "$domain_sync_ok"),"since":1},"tunnel.journal":{"supported":true,"since":1,"keep":$(jnum "$keep")},"tunnel.origin":{"supported":true,"since":1,"proto":["http","https"],"host_default":"127.0.0.1","modes":["quick","named"]},"tunnel.attach":{"supported":$(jbool "$attach_ok")$( [ -n "$attach_reason" ] && printf ',"reason":%s' "$(jstr "$attach_reason")" ),"since":1,"requires":["kernel:kctl","capability:server.node.set-endpoint"],"projects":["xray","mihomo","sing-box"],"excluded":["hysteria2"],"kernel_kctl":$(jstr_or_null "$kernel_kctl")},"status":{"supported":true,"since":1},"health":{"supported":true,"since":1,"interval_s":60}},"limits":{"quick_domain_changes":true,"probe_timeout_s":$(jnum "${ARGO_PROBE_TIMEOUT:-8}")},"notes":["临时隧道域名每次重建都可能变化，必须靠 sync 回写","命名隧道域名稳定，但需在 Cloudflare 侧配置 ingress","Argo 只承载内核的本地 HTTP/WS 入站；Reality/UDP（hysteria2、tuic）不能走 CDN"]}
JSON
)
  respond "OK" "argo capabilities"
}

cmd_status() {
  tunnel_status
  respond "OK" "argo status"
}

cmd_journal() {
  local limit="${JOURNAL_LIMIT:-20}" body="" n total
  argo_is_uint "$limit" || die_arg "--limit 必须是正整数" "{\"value\":$(jstr "$limit")}"
  [ "$limit" -gt 200 ] && limit=200
  total=$(journal_count)
  if [ "$total" = "0" ]; then
    body=""
  else
    body=$(journal_tail "$limit" | paste -sd, - 2>/dev/null || true)
  fi
  n=$(journal_tail "$limit" | wc -l 2>/dev/null | tr -d ' ')
  argo_is_uint "$n" || n=0
  ARGO_OUT_DATA="{\"keep\":$(jnum "$ARGO_JOURNAL_KEEP"),\"total\":$(jnum "$total"),\"count\":$(jnum "$n"),\"events\":[${body}]}"
  respond "OK" "argo journal"
}

cmd_tunnel() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    start)
      parse_start_flags "$@" || return 2
      [ -n "$ARGO_MODE" ] || ARGO_MODE="quick"
      # --origin-port 与 --port 是同一个"内核本地入站端口"；冲突就直接拒绝
      if [ -n "$ARGO_ORIGIN_PORT" ]; then
        argo_valid_port "$ARGO_ORIGIN_PORT" || \
          die_arg "--origin-port 必须是 1-65535 的整数" "$(printf '{"value":%s}' "$(jstr "$ARGO_ORIGIN_PORT")")"
        if [ -n "$ARGO_PORT" ] && [ "$ARGO_PORT" != "$ARGO_ORIGIN_PORT" ]; then
          die_arg "--port 与 --origin-port 冲突（同一个入口端口，只给一个）" \
            "$(printf '{"port":%s,"origin_port":%s}' "$(jstr "$ARGO_PORT")" "$(jstr "$ARGO_ORIGIN_PORT")")"
        fi
        ARGO_PORT="$ARGO_ORIGIN_PORT"
      fi
      if [ -n "$ARGO_ORIGIN_PROTO" ]; then
        case "$ARGO_ORIGIN_PROTO" in
          http|https) ;;
          *) die_arg "--origin-proto 只支持 http|https" \
               "$(printf '{"value":%s,"allowed":["http","https"]}' "$(jstr "$ARGO_ORIGIN_PROTO")")" ;;
        esac
      fi
      if [ -n "$ARGO_ORIGIN_HOST" ]; then
        case "$ARGO_ORIGIN_HOST" in
          *[[:space:]]*) die_arg "--origin-host 不能含空白" \
            "$(printf '{"value":%s}' "$(jstr "$ARGO_ORIGIN_HOST")")" ;;
        esac
      fi
      [ -n "$ARGO_PORT" ] || ARGO_PORT="$ARGO_DEF_PORT"
      [ -n "$ARGO_TIMEOUT" ] || ARGO_TIMEOUT="${ARGO_START_TIMEOUT:-45}"
      argo_is_uint "$ARGO_TIMEOUT" || die_arg "--timeout 必须是正整数" "{\"value\":$(jstr "$ARGO_TIMEOUT")}"
      
      argo_dirs || die_unsup "无法创建状态目录（权限不足）" "{\"state\":$(jstr "$ARGO_STATE")}"
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_start; local rc=$?
      argo_unlock
      case "$rc" in
        0) respond "OK" "tunnel started" 0 ;;
        2) respond "INVALID_ARGUMENT" "参数错误" 2 ;;
        3) respond "UNSUPPORTED" "未安装 cloudflared 或 systemd 单元未落地" 3 ;;
        6) respond "DOMAIN_TIMEOUT" "隧道已拉起但 ${ARGO_TIMEOUT}s 内未拿到域名" 6 ;;
        *) respond "INTERNAL" "启动失败" 1 ;;
      esac
      ;;
    stop)
      [ $# -eq 0 ] || die_arg "tunnel stop 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_stop; local rc=$?
      argo_unlock
      respond "OK" "tunnel stopped" "$rc"
      ;;
    restart)
      [ $# -eq 0 ] || die_arg "tunnel restart 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      argo_dirs || true
      argo_lock 30 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_restart; local rc=$?
      argo_unlock
      case "$rc" in
        0) respond "OK" "tunnel restarted" 0 ;;
        2) respond "INVALID_ARGUMENT" "尚未 start 过，无法 restart" 2 ;;
        3) respond "UNSUPPORTED" "未安装 cloudflared 或 systemd 单元未落地" 3 ;;
        6) respond "DOMAIN_TIMEOUT" "重启后未拿到域名" 6 ;;
        *) respond "INTERNAL" "重启失败" 1 ;;
      esac
      ;;
    domain)
      [ $# -eq 0 ] || die_arg "tunnel domain 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      tunnel_domain
      respond "OK" "tunnel domain"
      ;;
    sync)
      [ $# -eq 0 ] || die_arg "tunnel sync 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_sync; local rc=$?
      argo_unlock
      if [ "$rc" = "0" ]; then
        respond "OK" "subscription synced" 0
      else
        respond "SYNC_FAILED" "订阅回写失败（已保留上一份可用快照）" 1
      fi
      ;;
    rollback)
      [ $# -eq 0 ] || die_arg "tunnel rollback 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_rollback; local rc=$?
      argo_unlock
      if [ "$rc" = "0" ]; then respond "OK" "rolled back" 0; else respond "NO_SNAPSHOT" "没有可回滚的快照" 1; fi
      ;;
    attach)
      while [ $# -gt 0 ]; do
        case "$1" in
          --node)    ATTACH_NODE="${2:-}"; shift 2 ;;
          --project) ATTACH_PROJECT="${2:-}"; shift 2 ;;
          --port)    ATTACH_PORT="${2:-}"; shift 2 ;;
          *) die_arg "未知参数: $1" "$(printf '{"arg":%s}' "$(jstr "$1")")" ;;
        esac
      done
      [ -n "$ATTACH_NODE" ] || die_arg "tunnel attach 需要 --node <node_key>" '{"field":"node"}'
      [ -n "$ATTACH_PROJECT" ] || die_arg "tunnel attach 需要 --project <kernel>" '{"field":"project"}'
      kernel_project_normalize "$ATTACH_PROJECT" >/dev/null 2>&1 || \
        die_arg "未知内核：${ATTACH_PROJECT}（xray|mihomo|sing-box|hysteria2）" \
          "$(printf '{"project":%s}' "$(jstr "$ATTACH_PROJECT")")"
      kernel_node_valid "$ATTACH_NODE" || \
        die_arg "节点名不合法（只允许字母数字._:@+- ，不含空白）" \
          "$(printf '{"node":%s}' "$(jstr "$ATTACH_NODE")")"
      [ -n "$ATTACH_PORT" ] || ATTACH_PORT="$ARGO_DEF_ATTACH_PORT"
      argo_valid_port "$ATTACH_PORT" || \
        die_arg "--port 必须是 1-65535 的整数" "$(printf '{"value":%s}' "$(jstr "$ATTACH_PORT")")"
      local attach_proj
      attach_proj=$(kernel_project_normalize "$ATTACH_PROJECT")
      if ! kernel_project_supports_cdn "$attach_proj"; then
        die_unsup "${attach_proj} 是 UDP/QUIC 协议，Cloudflare CDN 不转发 UDP，不能挂到 Argo" \
          "$(printf '{"project":%s,"supported":false,"hint":"hysteria2/tuic 只能直连服务器 IP:端口"}' "$(jstr "$attach_proj")")"
      fi
      argo_dirs || die_unsup "无法创建状态目录（权限不足）" "$(printf '{"state":%s}' "$(jstr "$ARGO_STATE")")"
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_attach; local arc=$?
      argo_unlock
      case "$arc" in
        0) respond "OK" "node attached" 0 ;;
        2) respond "INVALID_ARGUMENT" "参数错误" 2 ;;
        3) respond "UNSUPPORTED" "内核不支持 server node set-endpoint（未做任何改动）" 3 ;;
        6) respond "KERNEL_TIMEOUT" "内核 set-endpoint 超时" 6 ;;
        *) respond "ATTACH_FAILED" "内核回写失败（未假装改动）" 1 ;;
      esac
      ;;
    ""|-h|--help|help) usage; return 0 ;;
    *) die_arg "未知 tunnel 子命令: $sub" "{\"subcommand\":$(jstr "$sub")}" ;;
  esac
}

# ============================================================
# 入口
# ============================================================
cmd="${1:-}"; [ $# -gt 0 ] && shift

case "$cmd" in
  version)      [ $# -eq 0 ] || die_arg "version 不接受参数" "{\"arg\":$(jstr "${1:-}")}"; cmd_version ;;
  capabilities) [ $# -eq 0 ] || die_arg "capabilities 不接受参数" "{\"arg\":$(jstr "${1:-}")}"; cmd_capabilities ;;
  status)       [ $# -eq 0 ] || die_arg "status 不接受参数" "{\"arg\":$(jstr "${1:-}")}"; cmd_status ;;
  health)       argo_dirs || true; tunnel_health; respond "OK" "argo health" ;;
  journal)
    while [ $# -gt 0 ]; do
      case "$1" in
        --limit) JOURNAL_LIMIT="${2:-}"; shift 2 ;;
        *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}"; exit 2 ;;
      esac
    done
    cmd_journal ;;
  tunnel) cmd_tunnel "$@" ;;
  ""|-h|--help|help) usage ;;
  *) die_arg "未知命令: $cmd" "{\"command\":$(jstr "$cmd")}" ;;
esac
rc=$?
exit "$rc"

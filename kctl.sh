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
#   （多隧道/挂载关系，见 handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md）
#   kctl.sh tunnels list --json
#   kctl.sh route add|list|remove --name <t> …
#   kctl.sh links list --json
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
# shellcheck source=lib/tunnels.sh
. "$SELF_DIR/lib/tunnels.sh"
# shellcheck source=lib/links.sh
. "$SELF_DIR/lib/links.sh"
# shellcheck source=lib/login.sh
. "$SELF_DIR/lib/login.sh"

# 内核 kctl 定位所需的路径：显式环境变量 > argo.conf 的 KERNEL_DIR > state 里记过的
# （health 定时器与 PCC 派发都不带环境变量，只靠 state 才能找到 /root/catmi/<p>）。
kernel_env_hydrate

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
ATTACH_KIND=""
ATTACH_HOST=""
ATTACH_PATH=""
ATTACH_SERVICE=""
ATTACH_SERVICE_NAME=""
JOURNAL_LIMIT=""
# logs 命令参数（--lines N；默认/上限见 lib/common.sh）
LOG_LINES=""
# 隧道名（一个进程 = 一条隧道；不传就是 default，行为与旧版一致）
ARGO_NAME=""
# route 命令参数
ROUTE_HOST=""
ROUTE_PATH=""
ROUTE_PORT=""
ROUTE_PROTO=""
ROUTE_OHOST=""
ROUTE_STATIC_DIR=""
ROUTE_STATIC_PORT=""
HEALTH_ALL=0
# 网页授权（cert.pem）与本地 named 隧道创建
CFLOGIN_STATUS=0
CFLOGIN_CERT=""
CFLOGIN_TIMEOUT=""
CFLOGIN_FORCE=0
CREATE_HOSTNAME=""
CREATE_CERT=""
CREATE_ORIGIN_PORT=""
CREATE_ORIGIN_PROTO=""
CREATE_ORIGIN_HOST=""
CREATE_OVERWRITE_DNS=0

usage() {
  cat <<'EOF'
kctl.sh —— Argo 隧道机器接口（schema 1）

  kctl.sh version --json
  kctl.sh capabilities --json
  kctl.sh status [--name <t>] --json    # 含 tunnels[] 与 links[]（谁挂在哪条隧道上）
  kctl.sh tunnel start  [--name <t>] [--tunnel quick|named] [--token T | --creds PATH]
                        [--domain D] [--port N] [--proto http2|quic]
                        [--origin-port N] [--origin-proto http|https]
                        [--origin-host 127.0.0.1]
                        [--probe-path /] [--timeout S] --json
        # 不传 --name 就是 default（单隧道旧行为完全不变）；命名隧道必须 named
  kctl.sh tunnel attach --node NODE --project xray|mihomo|sing-box|hysteria2
                        [--name <t>] [--port 443] [--host H] [--path /x] --json
        # 让内核自己把节点 server/sni 改到当前 Argo 域名；Argo 不直接改内核配置
  kctl.sh tunnel attach --kind local-service --service http://127.0.0.1:8080
                        --host svc.example.com [--path /] [--name <t>]
                        [--service-name NAME] --json
        # 把任意内网服务挂到隧道上（同时补一条 ingress 路由）
  kctl.sh tunnel login [--origincert PATH] [--timeout S] [--force] --json
                        # 网页授权（cert.pem）；立即返回 {url,state:"waiting",...}
  kctl.sh tunnel login --status --json     # waiting|done|failed|expired
  kctl.sh tunnel create --name <t> --hostname <h> [--cert PATH]
                        [--origin-port N] [--origin-proto http|https]
                        [--origin-host 127.0.0.1] [--overwrite-dns] --json
                        # 用本地 cert.pem 建 named 隧道 + DNS + 本地 ingress（幂等）
  kctl.sh tunnel stop|restart|domain  [--name <t>] --json
  kctl.sh tunnel sync    [--name <t>] --json    # 逐条给 links[].status/reason
  kctl.sh tunnel rollback [--name <t>] --json
  kctl.sh journal [--limit N] [--name <t>] --json
  kctl.sh logs [--name <t>] [--lines N] [--json]
                        # 只读 cloudflared.log（默认 40 行，上限 200）
  kctl.sh health [--name <t> | --all] --json    # 供 argo-health.timer 调用

  # 多隧道 / 挂载关系 / ingress 路由
  kctl.sh tunnels list --json
  kctl.sh route add    --name <t> --host a.example.com --origin-port 30001 [--path /x]
                       [--origin-proto http|https] [--origin-host 127.0.0.1]
                       [--static-dir DIR [--static-port N]] --json
  kctl.sh route list   --name <t> --json
  kctl.sh route remove --name <t> --host a.example.com --json
  kctl.sh links list   --json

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
      --name)   ARGO_NAME="${2:-}"; shift 2 ;;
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

parse_login_flags() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --status) CFLOGIN_STATUS=1; shift ;;
      --origincert|--cert) CFLOGIN_CERT="${2:-}"; shift 2 ;;
      --timeout) CFLOGIN_TIMEOUT="${2:-}"; shift 2 ;;
      --force) CFLOGIN_FORCE=1; shift ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  return 0
}

parse_create_flags() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) ARGO_NAME="${2:-}"; shift 2 ;;
      --hostname|--host) CREATE_HOSTNAME="${2:-}"; shift 2 ;;
      --cert|--origincert) CREATE_CERT="${2:-}"; shift 2 ;;
      --origin-port|--port) CREATE_ORIGIN_PORT="${2:-}"; shift 2 ;;
      --origin-proto) CREATE_ORIGIN_PROTO="${2:-}"; shift 2 ;;
      --origin-host) CREATE_ORIGIN_HOST="${2:-}"; shift 2 ;;
      --overwrite-dns) CREATE_OVERWRITE_DNS=1; shift ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  return 0
}

# 只吃 --name 的子命令（stop/restart/domain/sync/rollback/journal/health）
parse_name_only() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) ARGO_NAME="${2:-}"; shift 2 ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  return 0
}

# 校验并切换到某条隧道的作用域（不传 = default）
scope_for_name() {
  local n="${1:-default}"
  tunnel_name_valid "$n" || die_arg "--name 不合法（字母数字._-，≤32 字符）" \
    "{\"name\":$(jstr "$n")}"
  argo_scope_apply "$n"
  # 作用域变了 → 状态目录也变了，内核路径再从这条隧道的 state 里补一次
  kernel_env_hydrate
}

require_tunnel_known() {
  tunnel_known "$1" && return 0
  die_arg "隧道不存在：$1（先 kctl.sh tunnel start --name $1 …）" \
    "{\"name\":$(jstr "$1")}"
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
{"name":"argo","version":$(jstr "$ARGO_VERSION"),"schema":$ARGO_SCHEMA,"project":"argo","interface":"kctl.sh","code_dir":$(jstr "$ARGO_CODE_DIR"),"prefix":$(jstr "$ARGO_PREFIX"),"state_dir":$(jstr "$ARGO_STATE_BASE"),"etc_dir":$(jstr "$ARGO_ETC_BASE"),"supervisor":$(jstr "$sup"),"unit":$(jstr "$ARGO_UNIT"),"default_tunnel":"default","cloudflared":{"installed":$(jbool "$( [ -n "$bin" ] && echo 1 || echo 0 )"),"path":$(jstr_or_null "$bin"),"version":$(jstr_or_null "$ver")}}
JSON
)
  respond "OK" "argo version"
}

cmd_capabilities() {
  local bin sup start_ok named_ok reason domain_sync_ok unit_ok keep cfver
  local attach_ok=0 attach_reason="" kernel_kctl="" kp k
  local cf_cert cf_cert_ok=0 cf_account="" cf_zone=""
  local login_ok=0 login_reason="" login_state="none" create_ok=0 create_reason=""
  bin=$(argo_cf_bin 2>/dev/null || printf '')
  sup=$(argo_supervisor)
  cfver=$(argo_cf_version 2>/dev/null || printf '')
  keep="$ARGO_JOURNAL_KEEP"
  unit_ok=0; argo_unit_exists && unit_ok=1
  cf_cert="${ARGO_CF_CERT:-$ARGO_ETC_BASE/cert.pem}"
  if login_cert_meta "$cf_cert"; then
    cf_cert_ok=1
    cf_account="$LOGIN_CERT_ACCOUNT"; cf_zone="$LOGIN_CERT_ZONE"
  fi
  [ -f "$ARGO_LOGIN_FILE" ] && login_state=$(jget "$(cat "$ARGO_LOGIN_FILE" 2>/dev/null)" state)
  [ -n "$login_state" ] || login_state="none"
  if [ -n "$bin" ]; then
    login_ok=1
  else
    login_reason="cloudflared 未安装（跑 install.sh）"
  fi
  if [ -z "$bin" ]; then
    create_ok=0; create_reason="cloudflared 未安装（跑 install.sh）"
  elif [ "$cf_cert_ok" != "1" ]; then
    create_ok=0; create_reason="尚未网页授权：$cf_cert 不存在或无效（先 kctl.sh tunnel login）"
  else
    create_ok=1
  fi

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

  # attach 的真实判据：能找到一个内核 kctl 或原生 CLI（能力本身在 attach 时再探）
  for kp in xray mihomo sing-box; do
    if k=$(kernel_kctl_find "$kp" 2>/dev/null); then
      attach_ok=1; kernel_kctl="$k"
      # 找到就记进 state：health 定时器与 PCC 派发都不带环境变量
      kernel_kctl_remember "$kp" "$k" >/dev/null 2>&1 || true
      break
    fi
    if kernel_native_available "$kp" 2>/dev/null; then
      attach_ok=1; kernel_kctl="${KERNEL_NATIVE_ARGV[*]}"
      break
    fi
  done
  if [ "$attach_ok" != "1" ]; then
    attach_reason="未发现内核 kctl 或原生 CLI（探测过 /opt/<project>、/root/catmi/<project>、ARGO_KERNEL_DIR；可用 ARGO_KERNEL_KCTL/ARGO_KERNEL_NATIVE_* 指定）"
  fi

  ARGO_OUT_DATA=$(cat <<JSON
{"schema":$ARGO_SCHEMA,"project":"argo","version":$(jstr "$ARGO_VERSION"),"supervisor":$(jstr "$sup"),"cloudflared":{"installed":$(jbool "$( [ -n "$bin" ] && echo 1 || echo 0 )"),"path":$(jstr_or_null "$bin"),"version":$(jstr_or_null "$cfver")},"unit_installed":$(jbool "$unit_ok"),"commands":{"tunnel.start":{"supported":$(jbool "$start_ok"),"since":1,"modes":["quick","named"]$( [ -n "$reason" ] && printf ',"reason":%s' "$(jstr "$reason")" ),"named_ready":$(jbool "$named_ok"),"requires":["cloudflared","supervisor"],"origin":{"port":true,"proto":["http","https"],"host":true},"name":true,"default_name":"default","named_only_for_multi":true},"tunnel.stop":{"supported":$(jbool "$start_ok"),"since":1,"idempotent":true,"name":true},"tunnel.restart":{"supported":$(jbool "$start_ok"),"since":1,"name":true},"tunnel.domain":{"supported":$(jbool "$domain_sync_ok"),"since":1,"modes":["quick","named"],"name":true},"tunnel.sync":{"supported":$(jbool "$domain_sync_ok"),"since":1,"target":"pcc-subscription","idempotent":true,"chains":["subscription","attachments","links"],"per_link_results":true,"name":true},"tunnel.rollback":{"supported":$(jbool "$domain_sync_ok"),"since":1,"name":true},"tunnel.journal":{"supported":true,"since":1,"keep":$(jnum "$keep"),"name":true},"logs":{"supported":true,"since":3,"name":true,"read_only":true,"default_lines":$(jnum "$ARGO_LOG_DEFAULT_LINES"),"max_lines":$(jnum "$ARGO_LOG_MAX_LINES"),"file":"cloudflared.log","fields":["tunnel","path","lines","count"]},"tunnel.origin":{"supported":true,"since":1,"proto":["http","https"],"host_default":"127.0.0.1","modes":["quick","named"]},"tunnel.login":{"supported":$(jbool "$login_ok")$( [ -n "$login_reason" ] && printf ',"reason":%s' "$(jstr "$login_reason")" ),"since":3,"default_timeout":$(jnum "${ARGO_LOGIN_DEFAULT_TIMEOUT:-300}"),"cert":$(jstr "$cf_cert"),"state_file":$(jstr "$ARGO_LOGIN_FILE"),"logged_in":$(jbool "$cf_cert_ok"),"state":$(jstr "$login_state"),"nonblocking":true,"requires":["cloudflared"]},"tunnel.create":{"supported":$(jbool "$create_ok")$( [ -n "$create_reason" ] && printf ',"reason":%s' "$(jstr "$create_reason")" ),"since":3,"requires":["cloudflared","cert.pem"],"cert":$(jstr "$cf_cert"),"account":$(jstr_or_null "$cf_account"),"zone":$(jstr_or_null "$cf_zone"),"idempotent":true,"routes_dns":true,"writes_local_config":true,"name":true,"hostname":true},"tunnel.attach":{"supported":$(jbool "$attach_ok")$( [ -n "$attach_reason" ] && printf ',"reason":%s' "$(jstr "$attach_reason")" ),"since":1,"requires":["kernel:kctl","capability:server.node.set-endpoint"],"projects":["xray","mihomo","sing-box"],"excluded":["hysteria2"],"kinds":["kernel-node","local-service"],"kernel_kctl":$(jstr_or_null "$kernel_kctl")},"tunnel.tunnels":{"supported":true,"since":2,"json":true,"fields":["name","mode","domain","state","origin","uptime_s","reconnects","stale","hosts"]},"tunnel.route":{"supported":true,"since":2,"models":["one-tunnel-many-hostnames","multi-process"],"default_model":"one-tunnel-many-hostnames","hostname_unique_per_tunnel":true,"paths":true,"name":true},"tunnel.route.static":{"supported":true,"since":2,"default":false,"modes":["http_status:404","http://127.0.0.1:<port>"],"requires":["--static-dir"]},"tunnel.links":{"supported":true,"since":2,"kinds":["kernel-node","local-service"],"path":$(jstr "$ARGO_LINKS_FILE"),"file":$(jstr "$ARGO_LINKS_FILE"),"name":true},"status":{"supported":true,"since":1,"name":true,"fields":["tunnels","links"]},"health":{"supported":true,"since":1,"interval_s":60,"all":true,"name":true}},"limits":{"quick_domain_changes":true,"probe_timeout_s":$(jnum "${ARGO_PROBE_TIMEOUT:-8}"),"multi_tunnel":true,"tunnel_name_max":32,"links_per_tunnel":64},"notes":["临时隧道域名每次重建都可能变化，必须靠 sync 回写","命名隧道域名稳定；命名隧道必须 --tunnel named","一条隧道可有多条 ingress（hostname→本地端口）；纯 token 的隧道 ingress 在 Cloudflare 侧（remote）","Argo 只承载内核的本地 HTTP/WS 入站；Reality/UDP（hysteria2、tuic）不能走 CDN","静态伪装页默认关闭：route add --static-dir 才启用"]}
JSON
)
  respond "OK" "argo capabilities"
}

cmd_status() {
  local name=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) name="${2:-}"; shift 2 ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  # 不传 --name = default（旧行为不变）；命名隧道可单独看状态
  scope_for_name "${name:-default}"
  if [ "$name" != "" ] && [ "$ARGO_TUNNEL_NAME" != "default" ]; then
    require_tunnel_known "$ARGO_TUNNEL_NAME"
  fi
  tunnel_status
  ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME")")
  respond "OK" "argo status"
}

cmd_journal() {
  local limit="${JOURNAL_LIMIT:-20}" body="" n total
  scope_for_name "${ARGO_NAME:-default}"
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
  ARGO_OUT_DATA="{\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"keep\":$(jnum "$ARGO_JOURNAL_KEEP"),\"total\":$(jnum "$total"),\"count\":$(jnum "$n"),\"events\":[${body}]}"
  respond "OK" "argo journal"
}

# ------------------------------------------------------------
# logs：只读隧道日志（面板/排障用；PCC 也可以用它做"最近日志"卡片）
#   --json 永远是单行：{tunnel,path,lines:[…],count}
#   文件不存在 / 尚未产生日志 → lines=[]、count=0，仍然 OK（不是错误）
# ------------------------------------------------------------
cmd_logs() {
  local want="${LOG_LINES:-$ARGO_LOG_DEFAULT_LINES}" path="" body="" n=0 line
  scope_for_name "${ARGO_NAME:-default}"
  # 非 default 的隧道必须是"认识的"，否则拼错名字会静默返回空日志
  if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
  argo_is_uint "$want" || die_arg "--lines 必须是正整数" "{\"value\":$(jstr "$want")}"
  [ "$want" -gt "$ARGO_LOG_MAX_LINES" ] && want="$ARGO_LOG_MAX_LINES"

  # 第二道闸：真实路径必须仍在状态目录内（防符号链接把日志指到 /etc/shadow 之类）
  if path=$(logs_path_safe "$ARGO_CF_LOG"); then :; else
    ARGO_OUT_DATA=$(printf '{"tunnel":%s,"path":%s,"lines":[],"count":0,"reason":"LOG_OUTSIDE_STATE_DIR"}' \
      "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$ARGO_CF_LOG")")
    respond "LOG_OUTSIDE_STATE_DIR" "日志路径不在状态目录内，拒绝读取" 1
    return 1
  fi

  if [ -r "$path" ]; then
    while IFS= read -r line; do
      body="${body:+$body,}$(jstr "$line")"
      n=$((n + 1))
    done < <(logs_tail "$path" "$want")
  fi
  argo_is_uint "$n" || n=0

  if [ "$JSON_MODE" = "1" ]; then
    ARGO_OUT_DATA=$(printf '{"tunnel":%s,"path":%s,"lines":[%s],"count":%s}' \
      "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$path")" "$body" "$(jnum "$n")")
    respond "OK" "argo logs"
    return 0
  fi

  # 人类模式：直接给日志正文（诊断提示走 stderr，stdout 保持可管道）
  if [ "$n" = "0" ]; then
    printf 'argo: %s 暂时没有日志（可能从未启动）\n' "$path" >&2
    return 0
  fi
  printf '— %s（末尾 %s 行）\n' "$path" "$n" >&2
  logs_tail "$path" "$want"
  return 0
}
# ------------------------------------------------------------
# tunnels list
# ------------------------------------------------------------
cmd_tunnels() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    list)
      [ $# -eq 0 ] || die_arg "tunnels list 不接受参数" "{\"arg\":$(jstr "${1:-}")}"
      local arr c
      arr=$(tunnels_json_array); c=$(tunnel_count_all)
      ARGO_OUT_DATA=$(printf '{"count":%s,"default_name":"default","model":"one-tunnel-many-hostnames","tunnels":%s}' \
        "$(jnum "$c")" "$arr")
      respond "OK" "tunnels"
      ;;
    ""|-h|--help|help) usage; return 0 ;;
    *) die_arg "未知 tunnels 子命令: $sub" "{\"subcommand\":$(jstr "$sub")}" ;;
  esac
}

# ------------------------------------------------------------
# route add|list|remove（ingress：hostname → 本地端口）
# ------------------------------------------------------------
parse_route_flags() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)   ARGO_NAME="${2:-}"; shift 2 ;;
      --host)   ROUTE_HOST="${2:-}"; shift 2 ;;
      --path)   ROUTE_PATH="${2:-}"; shift 2 ;;
      --origin-port)  ROUTE_PORT="${2:-}"; shift 2 ;;
      --origin-proto) ROUTE_PROTO="${2:-}"; shift 2 ;;
      --origin-host)  ROUTE_OHOST="${2:-}"; shift 2 ;;
      --static-dir)   ROUTE_STATIC_DIR="${2:-}"; shift 2 ;;
      --static-port)  ROUTE_STATIC_PORT="${2:-}"; shift 2 ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  return 0
}

cmd_route() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    add)
      parse_route_flags "$@"
      scope_for_name "${ARGO_NAME:-default}"
      require_tunnel_known "$ARGO_TUNNEL_NAME"
      [ -n "$ROUTE_HOST" ] || die_arg "route add 需要 --host <hostname>" '{"field":"host"}'
      [ -n "$ROUTE_PATH" ] || ROUTE_PATH="/"
      [ -n "$ROUTE_PROTO" ] || ROUTE_PROTO="$ARGO_DEF_ORIGIN_PROTO"
      [ -n "$ROUTE_OHOST" ] || ROUTE_OHOST="$ARGO_DEF_ORIGIN_HOST"
      argo_dirs || die_unsup "无法创建状态目录（权限不足）" "{\"state\":$(jstr "$ARGO_STATE")}"
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      local rc=0
      ROUTE_ERR=""
      route_add_core "$ROUTE_HOST" "$ROUTE_PATH" "$ROUTE_PORT" "$ROUTE_PROTO" "$ROUTE_OHOST" \
        "$ROUTE_STATIC_DIR" "$ROUTE_STATIC_PORT" "$ARGO_TUNNEL_NAME"; rc=$?
      if [ "$rc" = "0" ]; then
        journal_add "route_add" "OK" "ingress route added" "" "$ROUTE_HOST" \
          "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"host\":$(jstr "$ROUTE_HOST"),\"path\":$(jstr "$ROUTE_PATH"),\"origin_port\":$(jnum "$ROUTE_PORT"),\"static_dir\":$(jstr_or_null "$ROUTE_STATIC_DIR")"
      fi
      argo_unlock
      case "$rc" in
        0)
          ARGO_OUT_DATA=$(printf '{"added":true,"tunnel":%s,"host":%s,"path":%s,"origin_port":%s,"static_dir":%s,"config":%s,"ingress_managed":%s}' \
            "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$ROUTE_HOST")" "$(jstr "$ROUTE_PATH")" \
            "$(jnum "$ROUTE_PORT")" "$(jstr_or_null "$ROUTE_STATIC_DIR")" \
            "$(jstr "$ARGO_INGRESS_FILE")" "$(jstr "$(ingress_managed)")")
          respond "OK" "route added" 0 ;;
        2) die_arg "$(route_error_hint "$ROUTE_ERR")" "{\"reason\":$(jstr "$ROUTE_ERR"),\"host\":$(jstr_or_null "$ROUTE_HOST")}" ;;
        3) die_unsup "$(route_error_hint "$ROUTE_ERR")" "{\"reason\":$(jstr "$ROUTE_ERR"),\"host\":$(jstr_or_null "$ROUTE_HOST")}" ;;
        *) respond "INTERNAL" "写路由失败" 1 ;;
      esac
      ;;
    list)
      parse_route_flags "$@"
      scope_for_name "${ARGO_NAME:-default}"
      require_tunnel_known "$ARGO_TUNNEL_NAME"
      local arr c tmode
      arr=$(routes_json_array); c=$(route_count)
      tmode=$(conf_get MODE "")
      ARGO_OUT_DATA=$(printf '{"tunnel":%s,"mode":%s,"count":%s,"routes":%s,"config":%s,"ingress_managed":%s}' \
        "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr_or_null "$tmode")" "$(jnum "$c")" "$arr" \
        "$(jstr "$ARGO_INGRESS_FILE")" "$(jstr "$(ingress_managed)")")
      respond "OK" "routes"
      ;;
    remove)
      parse_route_flags "$@"
      scope_for_name "${ARGO_NAME:-default}"
      require_tunnel_known "$ARGO_TUNNEL_NAME"
      [ -n "$ROUTE_HOST" ] || die_arg "route remove 需要 --host <hostname>" '{"field":"host"}'
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      local rc=0
      route_del_by_host "$ROUTE_HOST" || rc=$?
      argo_render_ingress "$ARGO_TUNNEL_NAME" >/dev/null 2>&1 || true
      if [ "$rc" = "0" ]; then
        journal_add "route_remove" "OK" "ingress route removed" "" "$ROUTE_HOST" \
          "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"host\":$(jstr "$ROUTE_HOST")"
      fi
      argo_unlock
      if [ "$rc" != "0" ]; then
        ARGO_OUT_DATA=$(printf '{"removed":false,"reason":"ROUTE_NOT_FOUND","tunnel":%s,"host":%s}' \
          "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$ROUTE_HOST")")
        respond "ROUTE_NOT_FOUND" "没有这条路由" 1
      else
        ARGO_OUT_DATA=$(printf '{"removed":true,"tunnel":%s,"host":%s,"config":%s}' \
          "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$ROUTE_HOST")" "$(jstr "$ARGO_INGRESS_FILE")")
        respond "OK" "route removed" 0
      fi
      ;;
    ""|-h|--help|help) usage; return 0 ;;
    *) die_arg "未知 route 子命令: $sub" "{\"subcommand\":$(jstr "$sub")}" ;;
  esac
}

# ------------------------------------------------------------
# links list（挂载关系：节点/服务 ↔ 隧道 ↔ 域名）
# ------------------------------------------------------------
cmd_links() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    list)
      parse_name_only "$@"
      local arr c
      arr=$(links_json_array); c=$(links_count)
      ARGO_OUT_DATA=$(printf '{"count":%s,"links":%s,"path":%s}' \
        "$(jnum "$c")" "$arr" "$(jstr "$ARGO_LINKS_FILE")")
      respond "OK" "links"
      ;;
    ""|-h|--help|help) usage; return 0 ;;
    *) die_arg "未知 links 子命令: $sub" "{\"subcommand\":$(jstr "$sub")}" ;;
  esac
}

cmd_tunnel() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    login)
      parse_login_flags "$@"
      local lto="${CFLOGIN_TIMEOUT:-${ARGO_LOGIN_DEFAULT_TIMEOUT:-300}}"
      argo_is_uint "$lto" || die_arg "--timeout 必须是正整数" "{\"value\":$(jstr "$lto")}"
      [ "$lto" -ge 1 ] || die_arg "--timeout 必须 ≥ 1" "{\"value\":$(jnum "$lto")}"
      login_cmd "$CFLOGIN_STATUS" "${CFLOGIN_CERT:-}" "$lto" "$CFLOGIN_FORCE"
      local lrc=$?
      ARGO_OUT_DATA=$(login_data_json)
      respond "$LOGIN_CODE" "$LOGIN_MSG" "$lrc"
      return "$lrc"
      ;;
    create)
      parse_create_flags "$@"
      [ -n "$ARGO_NAME" ] || die_arg "tunnel create 需要 --name <t>" '{"field":"name"}'
      scope_for_name "$ARGO_NAME"
      [ -n "$CREATE_HOSTNAME" ] || die_arg "tunnel create 需要 --hostname <h>" '{"field":"hostname"}'
      { domain_valid "$CREATE_HOSTNAME" || printf '%s' "$CREATE_HOSTNAME" | grep -qE '^[A-Za-z0-9][A-Za-z0-9-]*$'; } || die_arg "--hostname 必须是合法域名或子域名前缀（例如 app.example.com 或 app，自动补 zone 域名）" \
        "{\"field\":\"hostname\",\"value\":$(jstr "$CREATE_HOSTNAME")}"
      if [ -n "$CREATE_ORIGIN_PORT" ]; then
        argo_valid_port "$CREATE_ORIGIN_PORT" || die_arg "--origin-port 必须是 1-65535 的整数" \
          "{\"field\":\"origin_port\",\"value\":$(jstr "$CREATE_ORIGIN_PORT")}"
      fi
      if [ -n "$CREATE_ORIGIN_PROTO" ]; then
        case "$CREATE_ORIGIN_PROTO" in
          http|https) ;;
          *) die_arg "--origin-proto 只支持 http|https" \
               "{\"value\":$(jstr "$CREATE_ORIGIN_PROTO"),\"allowed\":[\"http\",\"https\"]}" ;;
        esac
      fi
      if [ -n "$CREATE_ORIGIN_HOST" ]; then
        case "$CREATE_ORIGIN_HOST" in
          *[[:space:]]*) die_arg "--origin-host 不能含空白" \
            "{\"value\":$(jstr "$CREATE_ORIGIN_HOST")}" ;;
        esac
      fi
      argo_dirs || die_unsup "无法创建状态目录（权限不足）" "{\"state\":$(jstr "$ARGO_STATE")}"
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_create_local "$ARGO_TUNNEL_NAME" "$CREATE_HOSTNAME" "$CREATE_CERT" \
        "$CREATE_ORIGIN_PORT" "$CREATE_ORIGIN_PROTO" "$CREATE_ORIGIN_HOST" "$CREATE_OVERWRITE_DNS"
      local crc=$?
      argo_unlock
      local crsn crmsg
      crsn=$(jget "$ARGO_OUT_DATA" reason)
      crmsg=$(jget "$ARGO_OUT_DATA" message)
      case "$crc" in
        0) respond "OK" "named tunnel ready" 0 ;;
        2) respond "${crsn:-INVALID_ARGUMENT}" "${crmsg:-参数错误}" 2 ;;
        3) respond "UNSUPPORTED" "${crmsg:-cloudflared 未安装}" 3 ;;
        6) respond "TIMEOUT" "${crmsg:-cloudflared 超时}" 6 ;;
        *) respond "${crsn:-CREATE_FAILED}" "${crmsg:-tunnel create 失败}" 1 ;;
      esac
      return "$crc"
      ;;
    start)
      parse_start_flags "$@" || return 2
      scope_for_name "${ARGO_NAME:-default}"
      [ -n "$ARGO_MODE" ] || ARGO_MODE="quick"
      # 非默认隧道必须是 named：quick 只有一个随机域名，没有可挂的 hostname
      if [ "$ARGO_TUNNEL_NAME" != "default" ] && [ "$ARGO_MODE" != "named" ]; then
        die_arg "非默认隧道必须用 --tunnel named（quick 域名随机，无法挂 hostname）" \
          "{\"name\":$(jstr "$ARGO_TUNNEL_NAME"),\"mode\":$(jstr "$ARGO_MODE")}"
      fi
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
      parse_name_only "$@"
      scope_for_name "${ARGO_NAME:-default}"
      if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_stop; local rc=$?
      argo_unlock
      respond "OK" "tunnel stopped" "$rc"
      ;;
    restart)
      parse_name_only "$@"
      scope_for_name "${ARGO_NAME:-default}"
      if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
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
      parse_name_only "$@"
      scope_for_name "${ARGO_NAME:-default}"
      if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
      tunnel_domain
      ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME")")
      respond "OK" "tunnel domain"
      ;;
    sync)
      parse_name_only "$@"
      scope_for_name "${ARGO_NAME:-default}"
      if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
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
      parse_name_only "$@"
      scope_for_name "${ARGO_NAME:-default}"
      if [ "$ARGO_TUNNEL_NAME" != "default" ]; then require_tunnel_known "$ARGO_TUNNEL_NAME"; fi
      argo_dirs || true
      argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
      tunnel_rollback; local rc=$?
      argo_unlock
      if [ "$rc" = "0" ]; then respond "OK" "rolled back" 0; else respond "NO_SNAPSHOT" "没有可回滚的快照" 1; fi
      ;;
    attach)
      parse_attach_flags "$@"
      scope_for_name "${ARGO_NAME:-default}"
      # kind：显式给了 --kind 用它；只给 --service 视为 local-service；默认内核节点
      if [ -z "$ATTACH_KIND" ]; then
        if [ -n "$ATTACH_SERVICE" ]; then ATTACH_KIND="local-service"; else ATTACH_KIND="kernel-node"; fi
      fi
      case "$ATTACH_KIND" in
        kernel-node)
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
        local-service)
          [ -n "$ATTACH_SERVICE" ] || die_arg "local-service 需要 --service http://127.0.0.1:8080" '{"field":"service"}'
          [ -n "$ATTACH_HOST" ] || die_arg "local-service 需要 --host <hostname>（该服务的公网域名）" '{"field":"host"}'
          [ -n "$ATTACH_PATH" ] || ATTACH_PATH="/"
          LS_SERVICE="$ATTACH_SERVICE"; LS_HOST="$ATTACH_HOST"; LS_PATH="$ATTACH_PATH"; LS_SERVICE_NAME="$ATTACH_SERVICE_NAME"
          argo_dirs || die_unsup "无法创建状态目录（权限不足）" "{\"state\":$(jstr "$ARGO_STATE")}"
          argo_lock 20 || die_unsup "另一个操作正在进行（锁占用）" '{"lock":true}'
          link_attach_local_service; local lrc=$?
          argo_unlock
          case "$lrc" in
            0) respond "OK" "local service attached" 0 ;;
            2) respond "INVALID_ARGUMENT" "参数错误" 2 ;;
            3) respond "UNSUPPORTED" "该隧道不支持 ingress（quick）" 3 ;;
            *) respond "ATTACH_FAILED" "挂载失败" 1 ;;
          esac
          ;;
        *)
          die_arg "未知 --kind：$ATTACH_KIND（kernel-node|local-service）" \
            "{\"kind\":$(jstr "$ATTACH_KIND"),\"allowed\":[\"kernel-node\",\"local-service\"]}"
          ;;
      esac
      ;;
    ""|-h|--help|help) usage; return 0 ;;
    *) die_arg "未知 tunnel 子命令: $sub" "{\"subcommand\":$(jstr "$sub")}" ;;
  esac
}

# attach 参数（兼容旧的 --node/--project/--port，新增 --kind/--name/--host/--path/--service）
parse_attach_flags() {
  local saw_name=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --node)    ATTACH_NODE="${2:-}"; shift 2 ;;
      --project) ATTACH_PROJECT="${2:-}"; shift 2 ;;
      --port)    ATTACH_PORT="${2:-}"; shift 2 ;;
      --kind)    ATTACH_KIND="${2:-}"; shift 2 ;;
      --host)    ATTACH_HOST="${2:-}"; shift 2 ;;
      --path)    ATTACH_PATH="${2:-}"; shift 2 ;;
      --service) ATTACH_SERVICE="${2:-}"; shift 2 ;;
      --service-name) ATTACH_SERVICE_NAME="${2:-}"; shift 2 ;;
      --name)    ARGO_NAME="${2:-}"; saw_name=1; shift 2 ;;
      --tunnel)  ARGO_NAME="${2:-}"; saw_name=1; shift 2 ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "$(printf '{"arg":%s}' "$(jstr "$1")")" ;;
    esac
  done
  : "$saw_name"   # 仅用于兼容 --tunnel 别名时的可读性，无副作用
  return 0
}

# ------------------------------------------------------------
# health：默认只查 default；--name 查一条；--all 逐条聚合
# ------------------------------------------------------------
cmd_health() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) ARGO_NAME="${2:-}"; shift 2 ;;
      --all)  HEALTH_ALL=1; shift ;;
      --json) JSON_MODE=1; shift ;;
      *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}" ;;
    esac
  done
  argo_dirs || true
  if [ "$HEALTH_ALL" != "1" ]; then
    scope_for_name "${ARGO_NAME:-default}"
    tunnel_health
    ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME")")
    respond "OK" "argo health"
    return 0
  fi
  # --all：逐条跑（子进程隔离作用域），只聚合必要字段
  local n out="" c=0 j r dom ch re acts
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    # 必须显式 --name：子进程的 health 默认走 default，仅靠 ARGO_TUNNEL_NAME 环境
    # 会在 cmd_health 的 scope_for_name 里被覆盖成 default，导致每条隧道都读
    # default 的状态/域名（RN 2026-12-16：3 条 running 全报 false、域名串台）。
    j=$(ARGO_ETC_DIR="$ARGO_ETC_BASE" ARGO_STATE_DIR="$ARGO_STATE_BASE" \
        bash "$SELF_DIR/kctl.sh" health --name "$n" --json 2>/dev/null)
    # jget 返回 JSON 字面量 true/false；聚合字段要用 jbool 输出布尔值，
    # 必须先用 jget_bool 归一成 1/0（旧代码直接把 "false"/"true" 传给 jbool，
    # 只有 "1" 才算 true，于是 running 永远被写成 false）。
    r=$(jget_bool "$j" running); dom=$(jget "$j" domain); ch=$(jget_bool "$j" domain_changed)
    re=$(jget_bool "$j" restarted); acts=$(jget "$j" actions)
    out="${out:+$out,}{\"name\":$(jstr "$n"),\"running\":$(jbool "$r"),\"domain\":$(jstr_or_null "$dom"),\"domain_changed\":$(jbool "$ch"),\"restarted\":$(jbool "$re"),\"actions\":$(jstr "$acts")}"
    c=$((c + 1))
  done <<EOF
$(tunnel_names_all)
EOF
  ARGO_OUT_DATA=$(printf '{"all":true,"count":%s,"tunnels":[%s]}' "$(jnum "$c")" "$out")
  respond "OK" "argo health (all)"
}

# ============================================================
# 入口
# ============================================================
cmd="${1:-}"; [ $# -gt 0 ] && shift

case "$cmd" in
  version)      [ $# -eq 0 ] || die_arg "version 不接受参数" "{\"arg\":$(jstr "${1:-}")}"; cmd_version ;;
  capabilities) [ $# -eq 0 ] || die_arg "capabilities 不接受参数" "{\"arg\":$(jstr "${1:-}")}"; cmd_capabilities ;;
  status)       cmd_status "$@" ;;
  health)       cmd_health "$@" ;;
  journal)
    while [ $# -gt 0 ]; do
      case "$1" in
        --limit) JOURNAL_LIMIT="${2:-}"; shift 2 ;;
        --name)  ARGO_NAME="${2:-}"; shift 2 ;;
        --json)  JSON_MODE=1; shift ;;
        *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}"; exit 2 ;;
      esac
    done
    cmd_journal ;;
  logs)
    while [ $# -gt 0 ]; do
      case "$1" in
        --lines) LOG_LINES="${2:-}"; shift 2 ;;
        --name)  ARGO_NAME="${2:-}"; shift 2 ;;
        --json)  JSON_MODE=1; shift ;;
        *) die_arg "未知参数: $1" "{\"arg\":$(jstr "$1")}"; exit 2 ;;
      esac
    done
    cmd_logs ;;
  tunnel)  cmd_tunnel "$@" ;;
  tunnels) cmd_tunnels "$@" ;;
  route)   cmd_route "$@" ;;
  links)   cmd_links "$@" ;;
  ""|-h|--help|help) usage ;;
  *) die_arg "未知命令: $cmd" "{\"command\":$(jstr "$cmd")}" ;;
esac
rc=$?
exit "$rc"

#!/usr/bin/env bash
# lib/tunnels.sh —— 多隧道注册表 + ingress 路由（hostname → 本地端口）
#
# 设计（详见 handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md）：
#   模型①（默认）：**一条隧道 = 一个 cloudflared 进程，配置里多条 ingress**
#                  hostname → 127.0.0.1:<服务端口>；省资源，一个 Cloudflare 账号一个 token。
#   模型②（兼容）：**多条隧道 = 多进程**（argo-tunnel@<name>.service / 独立 state 目录），
#                  用于不同 Cloudflare 账号/token 或需要独立重启的场合；
#                  命令面同一套，只是 --name 不同。
#
# 因此"隧道"在本实现里就是一个名字：default 用旧扁平路径，其它名字用
#   $ARGO_STATE_BASE/tunnels/<name>/ + $ARGO_ETC_BASE/tunnels/<name>/
# 一个名字 = 一个状态目录 = 一个 cloudflared 进程 = 一条 Cloudflare 隧道。
#
# 本文件只读事实 / 写路由与注册表；起停进程在 lib/tunnel.sh。

# ============================================================
# 名字与路径（跨作用域只读用；当前作用域直接读 $ARGO_* 全局）
# ============================================================
tunnel_name_valid() {
  local n="${1:-}"
  [ -n "$n" ] || return 1
  [ "${#n}" -le 32 ] || return 1
  case "$n" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  return 0
}

tunnel_unit_of() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s' "${ARGO_UNIT_NAME:-argo-tunnel.service}"
  else
    printf 'argo-tunnel@%s.service' "$1"
  fi
}

tunnel_statefile() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s/state.env' "$ARGO_STATE_BASE"
  else
    printf '%s/%s/state.env' "$ARGO_TUNNELS_DIR" "$1"
  fi
}

tunnel_conffile() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s/argo.conf' "$ARGO_ETC_BASE"
  else
    printf '%s/%s/argo.conf' "$ARGO_ETC_BASE/tunnels" "$1"
  fi
}

tunnel_routesfile() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s/routes.list' "$ARGO_STATE_BASE"
  else
    printf '%s/%s/routes.list' "$ARGO_TUNNELS_DIR" "$1"
  fi
}

tunnel_ingressfile() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s/ingress.yml' "$ARGO_ETC_BASE"
  else
    printf '%s/%s/ingress.yml' "$ARGO_ETC_BASE/tunnels" "$1"
  fi
}

tunnel_logfile() {
  if [ "${1:-default}" = "default" ]; then
    printf '%s/cloudflared.log' "$ARGO_STATE_BASE"
  else
    printf '%s/%s/cloudflared.log' "$ARGO_TUNNELS_DIR" "$1"
  fi
}

# 已知隧道：default 需要"曾经 start 过"（state.env 或 conf 里 MODE 非空），
# 命名隧道只要目录存在（start / route add 都会创建）。
tunnel_known() {
  local n="${1:-default}"
  if [ "$n" = "default" ]; then
    [ -f "$ARGO_STATE_BASE/state.env" ] && return 0
    [ -n "$(argo_kv_get "$ARGO_ETC_BASE/argo.conf" MODE "")" ] && return 0
    return 1
  fi
  [ -d "$ARGO_TUNNELS_DIR/$n" ]
}

# 列出全部隧道名（default 优先，其余按字典序）
tunnel_names_all() {
  local d n
  if tunnel_known default; then printf 'default\n'; fi
  [ -d "$ARGO_TUNNELS_DIR" ] || return 0
  for d in "$ARGO_TUNNELS_DIR"/*/; do
    [ -d "$d" ] || continue
    n="${d%/}"; n="${n##*/}"
    tunnel_name_valid "$n" || continue
    printf '%s\n' "$n"
  done
  return 0
}

# ============================================================
# 只读事实（任意作用域，按名字）
# ============================================================
tunnel_state_get() { argo_kv_get "$(tunnel_statefile "$1")" "$2" "${3:-}"; }
tunnel_conf_get()  { argo_kv_get "$(tunnel_conffile "$1")" "$2" "${3:-}"; }

tunnel_mode_of() {
  local n="${1:-default}" m
  m=$(tunnel_state_get "$n" MODE "")
  [ -n "$m" ] || m=$(tunnel_conf_get "$n" MODE "")
  printf '%s' "$m"
}

tunnel_domain_of() {
  local n="${1:-default}" d
  d=$(tunnel_state_get "$n" DOMAIN_CURRENT "")
  if ! domain_valid "$d"; then
    d=$(tunnel_conf_get "$n" DOMAIN "")
    domain_valid "$d" || d=""
  fi
  # quick 隧道：记录可能为空（刚起/刚断），从该隧道的日志里补抓一次
  if [ -z "$d" ] && [ "$(tunnel_mode_of "$n")" = "quick" ]; then
    d=$(domain_extract_quick "$(tunnel_logfile "$n")" 2>/dev/null || true)
    domain_valid "$d" || d=""
  fi
  printf '%s' "$d"
}

tunnel_running_of() {
  local n="${1:-default}" u sup pid pf
  u=$(tunnel_unit_of "$n")
  sup=$(tunnel_state_get "$n" SUPERVISOR "")
  [ -n "$sup" ] || sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
    if [ "$(systemctl is-active "$u" 2>/dev/null)" = "active" ]; then printf '1'; else printf '0'; fi
    return 0
  fi
  pid=$(tunnel_state_get "$n" SUPERVISOR_PID "")
  if argo_is_uint "$pid" && [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null; then
    printf '1'; return 0
  fi
  pf="$(tunnel_statefile "$n")"; pf="${pf%/state.env}/supervisor.pid"
  if [ -f "$pf" ]; then
    pid=$(tr -dc '0-9' <"$pf" 2>/dev/null)
    if argo_is_uint "$pid" && [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null; then
      printf '1'; return 0
    fi
  fi
  printf '0'
}

tunnel_pid_of() {
  local n="${1:-default}" u sup pid pf
  u=$(tunnel_unit_of "$n")
  sup=$(tunnel_state_get "$n" SUPERVISOR "")
  [ -n "$sup" ] || sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
    pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null)
    argo_is_uint "$pid" && printf '%s' "$pid" || printf '0'
    return 0
  fi
  pid=$(tunnel_state_get "$n" CF_PID "0")
  # state.env 存在"守护与 kctl 同时写"的丢更新：CF_PID 丢了就退回守护进程号
  if ! argo_is_uint "$pid" || [ "$pid" = "0" ]; then
    pid=$(tunnel_state_get "$n" SUPERVISOR_PID "0")
  fi
  argo_is_uint "$pid" && printf '%s' "$pid" || printf '0'
}

tunnel_reconnects_of() {
  local n="${1:-default}" u sup r
  u=$(tunnel_unit_of "$n")
  sup=$(tunnel_state_get "$n" SUPERVISOR "")
  [ -n "$sup" ] || sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
    r=$(systemctl show -p NRestarts --value "$u" 2>/dev/null)
    argo_is_uint "$r" && printf '%s' "$r" || printf '0'
    return 0
  fi
  r=$(tunnel_state_get "$n" RECONNECTS "0")
  argo_is_uint "$r" && printf '%s' "$r" || printf '0'
}

tunnel_uptime_of() {
  local n="${1:-default}" started now running
  started=$(tunnel_state_get "$n" STARTED_AT "0")
  argo_is_uint "$started" || started=0
  running=$(tunnel_running_of "$n")
  if [ "$started" -le 0 ] || [ "$running" != "1" ]; then printf '0'; return 0; fi
  now=$(argo_now)
  [ "$now" -ge "$started" ] && printf '%s' "$((now - started))" || printf '0'
}

# stale 语义（status / tunnel domain / tunnels list 共用，全部读同一份 state.env）：
#   1) 上次 sync / 节点回写失败（SYNC_FAILED=1）
#   2) 当前域名与上次同步的域名不一致（DOMAIN_CURRENT != SYNC_DOMAIN，SYNC_DOMAIN 非空）
# DOMAIN_AT 只用于展示 domain_age_s；**年龄本身不代表失效**。旧实现按
# DOMAIN_AT 超过 6h 直接判 stale，会把长期稳定运行、公网 200 的 quick/named
# 隧道全标黄（RN 实测 3 条 running 却全部 stale:true），属于假 stale。
# health 的本机回环探测失败也不在这里判 stale（VPS 出站策略可能挡住回环，
# 外网仍 200；详情看 status.last_error / journal）。
tunnel_stale_of() {
  local n="${1:-default}" cur synced stale=0
  [ "$(tunnel_state_get "$n" SYNC_FAILED "0")" = "1" ] && stale=1
  cur=$(tunnel_state_get "$n" DOMAIN_CURRENT "")
  synced=$(tunnel_state_get "$n" SYNC_DOMAIN "")
  if domain_valid "$cur" && [ -n "$synced" ] && [ "$cur" != "$synced" ]; then
    stale=1
  fi
  printf '%s' "$stale"
}

tunnel_origin_url_of() {
  local n="${1:-default}" port proto host
  port=$(tunnel_conf_get "$n" ORIGIN_PORT "$(tunnel_conf_get "$n" PORT "$ARGO_DEF_PORT")")
  argo_valid_port "$port" || port="$ARGO_DEF_PORT"
  proto=$(tunnel_conf_get "$n" ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")
  host=$(tunnel_conf_get "$n" ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")
  case "$host" in
    *:*) printf '%s://[%s]:%s' "$proto" "$host" "$port" ;;
    *)   printf '%s://%s:%s' "$proto" "$host" "$port" ;;
  esac
}

tunnel_route_count_of() {
  local n="${1:-default}" f line c=0
  f=$(tunnel_routesfile "$n")
  [ -f "$f" ] || { printf '0'; return 0; }
  while IFS= read -r line; do [ -n "$line" ] && c=$((c + 1)); done <"$f"
  printf '%s' "$c"
}

# hosts：该隧道 ingress 里的 hostname（去重，保持写入顺序）
tunnel_hosts_json_of() {
  local n="${1:-default}" f h p out="" seen=" "
  f=$(tunnel_routesfile "$n")
  [ -f "$f" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r h p _ || [ -n "${h:-}" ]; do
    [ -n "${h:-}" ] || continue
    case "$seen" in *" $h "*) continue ;; esac
    seen="$seen$h "
    out="${out:+$out,}$(jstr "$h")"
  done <"$f"
  printf '[%s]' "$out"
}

# 一条隧道的状态记录（tunnels list / status.tunnels 共用）
tunnel_record_json() {
  local n="${1:-default}" mode domain running state unit up rec stale pid
  local oport oproto ohost
  mode=$(tunnel_mode_of "$n")
  domain=$(tunnel_domain_of "$n")
  running=$(tunnel_running_of "$n")
  state="stopped"
  [ "$running" = "1" ] && state="running"
  [ -z "$mode" ] && state="stopped"
  unit=$(tunnel_unit_of "$n")
  up=$(tunnel_uptime_of "$n")
  rec=$(tunnel_reconnects_of "$n")
  stale=$(tunnel_stale_of "$n")
  pid=$(tunnel_pid_of "$n")
  oport=$(tunnel_conf_get "$n" ORIGIN_PORT "$(tunnel_conf_get "$n" PORT "$ARGO_DEF_PORT")")
  argo_valid_port "$oport" || oport="$ARGO_DEF_PORT"
  oproto=$(tunnel_conf_get "$n" ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")
  ohost=$(tunnel_conf_get "$n" ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")
  printf '{"name":%s,"mode":%s,"domain":%s,"state":%s,"running":%s,"unit":%s,"uptime_s":%s,"reconnects":%s,"stale":%s,"pid":%s,"origin":{"port":%s,"proto":%s,"host":%s,"url":%s},"hosts":%s,"routes":%s}' \
    "$(jstr "$n")" "$(jstr_or_null "$mode")" "$(jstr_or_null "$domain")" \
    "$(jstr "$state")" "$(jbool "$running")" "$(jstr "$unit")" \
    "$(jnum "$up")" "$(jnum "$rec")" "$(jbool "$stale")" "$(jnum "$pid")" \
    "$(jnum "$oport")" "$(jstr "$oproto")" "$(jstr "$ohost")" "$(jstr "$(tunnel_origin_url_of "$n")")" \
    "$(tunnel_hosts_json_of "$n")" "$(jnum "$(tunnel_route_count_of "$n")")"
}

tunnels_json_array() {
  local n out=""
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    out="${out:+$out,}$(tunnel_record_json "$n")"
  done <<EOF
$(tunnel_names_all)
EOF
  printf '[%s]' "$out"
}

tunnel_count_all() {
  local n c=0
  while IFS= read -r n; do
    [ -n "$n" ] && c=$((c + 1))
  done <<EOF
$(tunnel_names_all)
EOF
  printf '%s' "$c"
}

# ============================================================
# ingress 路由（当前作用域）
# 行格式：host path origin_port origin_proto origin_host static_dir static_port updated_at
#
# 坑：IFS=$'\t' 在 bash 里是**空白**，连续的 TAB 会被合并、首尾 TAB 被忽略，
# 于是"空字段"会把后面的列整体左移（实测把 updated_at 读进了 static_dir）。
# 所以这里所有字段都写占位值：空目录/空端口写 "-"/"0"，读的时候再还原。
# ============================================================
route_rows() {
  [ -f "$ARGO_ROUTES_FILE" ] || return 0
  grep -v '^[[:space:]]*$' "$ARGO_ROUTES_FILE" 2>/dev/null || true
}

route_count() {
  local n=0 line
  [ -f "$ARGO_ROUTES_FILE" ] || { printf '0'; return 0; }
  while IFS= read -r line; do [ -n "$line" ] && n=$((n + 1)); done <"$ARGO_ROUTES_FILE"
  printf '%s' "$n"
}

route_path_valid() {
  case "${1:-}" in
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

# route_put host path oport oproto ohost static_dir static_port（同 host+path 覆盖）
route_put() {
  local a_host="$1" a_path="$2" a_port="${3:-0}" a_proto="${4:-http}" a_ohost="${5:-127.0.0.1}"
  local a_sdir="${6:-}" a_sport="${7:-}"
  local rf="$ARGO_ROUTES_FILE" tmp h p o pr oh sd sp ts now found=0
  [ -n "$a_port" ]  || a_port=0
  [ -n "$a_sdir" ]  || a_sdir="-"
  [ -n "$a_sport" ] || a_sport=0
  now=$(argo_utc)
  mkdir -p "${rf%/*}" 2>/dev/null || return 1
  tmp="$rf.tmp.$$"
  : >"$tmp" || return 1
  if [ -f "$rf" ]; then
    while IFS=$'\t' read -r h p o pr oh sd sp ts || [ -n "${h:-}" ]; do
      [ -n "${h:-}" ] || continue
      if [ "$h" = "$a_host" ] && [ "$p" = "$a_path" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$a_host" "$a_path" "$a_port" "$a_proto" "$a_ohost" "$a_sdir" "$a_sport" "$now" >>"$tmp"
        found=1
      else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$h" "$p" "$o" "$pr" "$oh" "$sd" "$sp" "$ts" >>"$tmp"
      fi
    done <"$rf"
  fi
  if [ "$found" != "1" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$a_host" "$a_path" "$a_port" "$a_proto" "$a_ohost" "$a_sdir" "$a_sport" "$now" >>"$tmp"
  fi
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$rf" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

# route_del_by_host host → 0 删了 / 1 没这条
route_del_by_host() {
  local rf="$ARGO_ROUTES_FILE" tmp h p o pr oh sd sp ts found=0
  [ -f "$rf" ] || return 1
  tmp="$rf.tmp.$$"
  : >"$tmp" || return 1
  while IFS=$'\t' read -r h p o pr oh sd sp ts || [ -n "${h:-}" ]; do
    [ -n "${h:-}" ] || continue
    if [ "$h" = "$1" ]; then found=1; continue; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$h" "$p" "$o" "$pr" "$oh" "$sd" "$sp" "$ts" >>"$tmp"
  done <"$rf"
  if [ "$found" = "1" ]; then
    chmod 0640 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$rf" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

routes_json_array() {
  local out="" h p o pr oh sd sp ts svc sport
  [ -f "$ARGO_ROUTES_FILE" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r h p o pr oh sd sp ts || [ -n "${h:-}" ]; do
    [ -n "${h:-}" ] || continue
    [ "$sd" = "-" ] && sd=""
    [ "$sp" = "-" ] && sp=""
    case "$o" in ''|0) o=0 ;; esac
    if [ -n "$sd" ]; then
      sport="$sp"
      if [ -n "$sport" ] && [ "$sport" != "0" ]; then svc="http://127.0.0.1:$sport"
      else svc="http_status:404"; fi
    else
      case "$oh" in *:*) svc="${pr}://[$oh]:${o}" ;; *) svc="${pr}://${oh}:${o}" ;; esac
    fi
    out="${out:+$out,}{\"host\":$(jstr "$h"),\"path\":$(jstr "$p"),\"origin_port\":$(jnum "$o"),\"origin_proto\":$(jstr "$pr"),\"origin_host\":$(jstr "$oh"),\"service\":$(jstr "$svc"),\"static\":$(jbool "$( [ -n "$sd" ] && echo 1 || echo 0 )"),\"static_dir\":$(jstr_or_null "$sd"),\"updated_at\":$(jstr_or_null "$ts")}"
  done <"$ARGO_ROUTES_FILE"
  printf '[%s]' "$out"
}

# ingress 是否被本地配置生效：有 credentials 文件 = 本地管理（local），
# 只有 token = 远端 dashboard 管理（remote，本地 config 会被忽略）。
ingress_managed() {
  local creds
  creds=$(conf_get CREDS "")
  if [ -n "$creds" ] && [ -f "$creds" ]; then printf 'local'; else printf 'remote'; fi
}

# argo_render_ingress：由 routes.list 生成 cloudflared 的 ingress 配置（改路由后必调）
argo_render_ingress() {
  local name="${1:-$ARGO_TUNNEL_NAME}" cfg tmp host path oport oproto ohost sdir sport _ts creds tid
  cfg="$ARGO_INGRESS_FILE"
  if [ ! -s "$ARGO_ROUTES_FILE" ]; then
    rm -f "$cfg" 2>/dev/null || true
    return 0
  fi
  mkdir -p "${cfg%/*}" 2>/dev/null || return 1
  creds=$(conf_get CREDS "")
  tid=$(conf_get TUNNEL_ID "")
  if [ -z "$tid" ] && [ -n "$creds" ]; then tid=$(basename "$creds" .json); fi
  tmp="$cfg.tmp.$$"
  {
    printf '# generated by argo kctl.sh — do not edit（tunnel=%s）\n' "$name"
    [ -n "$tid" ] && printf 'tunnel: %s\n' "$tid"
    if [ -n "$creds" ] && [ -f "$creds" ]; then printf 'credentials-file: %s\n' "$creds"; fi
    printf 'ingress:\n'
    while IFS=$'\t' read -r host path oport oproto ohost sdir sport _ts || [ -n "${host:-}" ]; do
      # 路由按 path 长度降序渲染（见下方排序管道）：具体路径先匹配，landing / 兜底
      [ -n "${host:-}" ] || continue
      [ "$sdir" = "-" ] && sdir=""
      [ "$sport" = "-" ] && sport=""
      printf '  - hostname: %s\n' "$host"
      case "$path" in ""|"/") ;; *) printf '    path: %s\n' "$path" ;; esac
      if [ -n "$sdir" ]; then
        if [ -n "$sport" ] && [ "$sport" != "0" ]; then
          printf '    service: http://127.0.0.1:%s\n' "$sport"
        else
          # 最小静态伪装：cloudflared 直接回 404，不依赖任何本地进程
          printf '    service: http_status:404\n'
        fi
      else
        case "$ohost" in
          *:*) printf '    service: %s://[%s]:%s\n' "${oproto:-http}" "$ohost" "$oport" ;;
          *)   printf '    service: %s://%s:%s\n' "${oproto:-http}" "${ohost:-127.0.0.1}" "$oport" ;;
        esac
      fi
      if [ "${oproto:-http}" = "https" ]; then
        printf '    originRequest:\n      noTLSVerify: true\n'
      fi
    done < <(awk -F'\t' '{print length($2) "\t" $0}' "$ARGO_ROUTES_FILE" | sort -t"$(printf '\t')" -k1,1 -rn | cut -f2-)  # 长 path 先匹配，landing / 兜底
    printf '  - service: http_status:404\n'
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$cfg" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

# route_rename_host old new：域名变更时把 ingress 里的旧 hostname 换成新域名
#   0 改过 / 1 没有旧 host（无操作）
route_rename_host() {
  local old="$1" new="$2" rf="$ARGO_ROUTES_FILE" tmp h p o pr oh sd sp ts now found=0 dup=0
  [ -f "$rf" ] || return 1
  [ -n "$old" ] && [ -n "$new" ] || return 1
  [ "$old" = "$new" ] && return 1
  awk -F'\t' -v o="$old" '$1==o{f=1} END{exit !f}' "$rf" 2>/dev/null || return 1
  if awk -F'\t' -v n="$new" '$1==n{f=1} END{exit !f}' "$rf" 2>/dev/null; then dup=1; fi
  now=$(argo_utc)
  tmp="$rf.tmp.$$"
  : >"$tmp" || return 1
  while IFS=$'\t' read -r h p o pr oh sd sp ts || [ -n "${h:-}" ]; do
    [ -n "${h:-}" ] || continue
    if [ "$h" = "$old" ]; then
      found=1
      [ "$dup" = "1" ] && continue      # 新 host 已有，直接丢掉旧行
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$new" "$p" "$o" "$pr" "$oh" "$sd" "$sp" "$now" >>"$tmp"
    else
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$h" "$p" "$o" "$pr" "$oh" "$sd" "$sp" "$ts" >>"$tmp"
    fi
  done <"$rf"
  if [ "$found" != "1" ]; then rm -f "$tmp"; return 1; fi
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$rf" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  argo_render_ingress "${ARGO_TUNNEL_NAME}" >/dev/null 2>&1 || true
  return 0
}

# route_add_core：kctl route add 与 tunnel attach --kind local-service 共用
#   0 成功 / 1 写盘失败 / 2 参数错 / 3 该隧道不支持 ingress（quick）
#   失败原因放 ROUTE_ERR
route_add_core() {
  local host="$1" path="$2" oport="$3" oproto="$4" ohost="$5" sdir="$6" sport="$7" name="${8:-$ARGO_TUNNEL_NAME}"
  local mode
  ROUTE_ERR=""
  mode=$(conf_get MODE "")
  if [ -z "$mode" ]; then ROUTE_ERR="TUNNEL_NOT_STARTED"; return 2; fi
  if [ "$mode" = "quick" ]; then
    ROUTE_ERR="QUICK_TUNNEL_HAS_NO_INGRESS"
    return 3
  fi
  domain_valid "$host" || { ROUTE_ERR="INVALID_HOST"; return 2; }
  route_path_valid "$path" || { ROUTE_ERR="INVALID_PATH"; return 2; }
  case "$oproto" in http|https) ;; *) ROUTE_ERR="INVALID_ORIGIN_PROTO"; return 2 ;; esac
  case "$ohost" in *[[:space:]]*) ROUTE_ERR="INVALID_ORIGIN_HOST"; return 2 ;; esac
  if [ -n "$sdir" ]; then
    [ -d "$sdir" ] || { ROUTE_ERR="STATIC_DIR_NOT_FOUND"; return 2; }
    if [ -n "$sport" ]; then
      argo_valid_port "$sport" || { ROUTE_ERR="INVALID_STATIC_PORT"; return 2; }
    fi
    oport="0"
  else
    argo_valid_port "$oport" || { ROUTE_ERR="INVALID_ORIGIN_PORT"; return 2; }
  fi
  route_put "$host" "$path" "$oport" "$oproto" "$ohost" "$sdir" "$sport" || return 1
  argo_render_ingress "$name" || return 1
  return 0
}

route_error_hint() {
  case "${1:-}" in
    TUNNEL_NOT_STARTED)   printf '%s' '隧道还没 start 过（先 kctl.sh tunnel start --name <t> …）' ;;
    QUICK_TUNNEL_HAS_NO_INGRESS) printf '%s' 'quick 隧道只有一个随机域名，不支持多条 ingress（请用 --tunnel named）' ;;
    INVALID_HOST)         printf '%s' '--host 必须是合法域名（例如 node.example.com）' ;;
    INVALID_PATH)         printf '%s' '--path 必须以 / 开头' ;;
    INVALID_ORIGIN_PORT)  printf '%s' '--origin-port 必须是 1-65535 的整数（或用 --static-dir）' ;;
    INVALID_ORIGIN_PROTO) printf '%s' '--origin-proto 只支持 http|https' ;;
    INVALID_ORIGIN_HOST)  printf '%s' '--origin-host 不能含空白' ;;
    STATIC_DIR_NOT_FOUND) printf '%s' '--static-dir 指向的目录不存在' ;;
    INVALID_STATIC_PORT)  printf '%s' '--static-port 必须是 1-65535 的整数' ;;
    *)                    printf '%s' '参数错误' ;;
  esac
}

# ============================================================
# 全局隧道索引（给 PCC 一次拿到"所有隧道 + 域名"）
# 每次 sync 成功后重写；原子替换，失败不影响 sync 本身。
# ============================================================
argo_tunnels_index_write() {
  local dir="${ARGO_TUNNELS_INDEX%/*}" tmp n first=1
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp="$ARGO_TUNNELS_INDEX.tmp.$$"
  {
    printf '{"schema":1,"project":"argo","updated_at":%s,"tunnels":[' "$(jstr "$(argo_utc)")"
    while IFS= read -r n; do
      [ -n "$n" ] || continue
      [ "$first" = "1" ] || printf ','
      first=0
      printf '{"name":%s,"mode":%s,"domain":%s,"url":%s,"unit":%s,"synced_at":%s}' \
        "$(jstr "$n")" "$(jstr_or_null "$(tunnel_mode_of "$n")")" \
        "$(jstr_or_null "$(tunnel_domain_of "$n")")" \
        "$(jstr_or_null "$(domain_valid "$(tunnel_domain_of "$n")" && printf 'https://%s' "$(tunnel_domain_of "$n")" || printf '')")" \
        "$(jstr "$(tunnel_unit_of "$n")")" \
        "$(jstr_or_null "$(tunnel_state_get "$n" SYNC_AT "")")"
    done <<EOF2
$(tunnel_names_all)
EOF2
    printf ']}'
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$ARGO_TUNNELS_INDEX" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

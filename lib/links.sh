#!/usr/bin/env bash
# lib/links.sh —— 挂载关系：谁挂在哪条隧道上（节点/服务 ↔ 隧道 ↔ 域名）
#
# 背景：旧版只有 attachments.list（只记内核节点），且隧道是单条。多隧道 + 内网服务后，
# 需要一张**跨隧道**的挂载关系表，PCC 才能直接渲染"谁挂在哪条隧道上、域名是什么"。
#
# 设计：
#   * 内部真源：$ARGO_STATE_BASE/links.list（TSV，原子替换；纯 bash 可解析，不依赖 jq）；
#   * 对外视图：$ARGO_STATE_BASE/links.json（每次变更后物化，schema 1，PCC 只读这个）；
#   * 兼容：attachments.list 保持原样继续写（旧 PCC 的 status.attachments 不受影响），
#           links 里的 kernel-node 行会从 attachments.list 迁移补齐（幂等）。
#
# links.list 一行 12 个 TAB 字段：
#   kind  ref  tunnel  host  path  origin_port  origin_proto  origin_host
#   service_url  static_dir  synced_domain  updated_at
#   kind = kernel-node | local-service
#   ref  = "<project>:<node>"（内核节点）或 "svc:<name>"（本地服务）
#
# 坑（实测）：IFS=$'\t' 在 bash 里是空白，连续 TAB 会被合并，空字段会让后面整列左移。
# 因此可选字段用占位值 "-" 落盘，读的时候还原成空。
#
# 对外 JSON（links.json / status.links 每一项）：
#   {"kind","ref","tunnel","host","path","origin_port","origin":{"proto","host","url"},
#    "service","static_dir","synced_domain","domain","updated_at"}

LINK_KIND_KERNEL="kernel-node"
LINK_KIND_SERVICE="local-service"

# ============================================================
# 写入 / 读取
# ============================================================
links_ensure_dir() { mkdir -p "${ARGO_LINKS_LIST%/*}" 2>/dev/null || true; }

# links_put kind ref tunnel host path oport oproto ohost svc sdir synced
links_put() {
  local kind="$1" ref="$2" tn="$3" host="$4" path="$5" oport="$6" oproto="$7" ohost="$8" svc="$9" sdir="${10}" synced="${11}"
  local f="$ARGO_LINKS_LIST" tmp k r t h p o pr oh s sd sy ts now found=0
  now=$(argo_utc)
  # 占位化（保证每列非空，读回来不会错列）
  [ -n "$oport" ] || oport=0
  [ -n "$oproto" ] || oproto="http"
  [ -n "$ohost" ] || ohost="127.0.0.1"
  [ -n "$svc" ] || svc="-"
  [ -n "$sdir" ] || sdir="-"
  [ -n "$synced" ] || synced="-"
  links_ensure_dir
  tmp="$f.tmp.$$"
  : >"$tmp" || return 1
  if [ -f "$f" ]; then
    while IFS=$'\t' read -r k r t h p o pr oh s sd sy ts || [ -n "${k:-}" ]; do
      [ -n "${k:-}" ] || continue
      if [ "$k" = "$kind" ] && [ "$r" = "$ref" ] && [ "$t" = "$tn" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$kind" "$ref" "$tn" "$host" "$path" "$oport" "$oproto" "$ohost" "$svc" "$sdir" "$synced" "$now" >>"$tmp"
        found=1
      else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$k" "$r" "$t" "$h" "$p" "$o" "$pr" "$oh" "$s" "$sd" "$sy" "$ts" >>"$tmp"
      fi
    done <"$f"
  fi
  if [ "$found" != "1" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$kind" "$ref" "$tn" "$host" "$path" "$oport" "$oproto" "$ohost" "$svc" "$sdir" "$synced" "$now" >>"$tmp"
  fi
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$f" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

# links_get ref tunnel → 打印整行 / 1 没有
links_get() {
  local want_ref="$1" want_tunnel="$2" k r t h p o pr oh s sd sy ts
  [ -f "$ARGO_LINKS_LIST" ] || return 1
  while IFS=$'\t' read -r k r t h p o pr oh s sd sy ts || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    if [ "$r" = "$want_ref" ] && [ "$t" = "$want_tunnel" ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$k" "$r" "$t" "$h" "$p" "$o" "$pr" "$oh" "$s" "$sd" "$sy" "$ts"
      return 0
    fi
  done <"$ARGO_LINKS_LIST"
  return 1
}

links_del() {
  local want_ref="$1" want_tunnel="$2" f="$ARGO_LINKS_LIST" tmp k r t h p o pr oh s sd sy ts found=0
  [ -f "$f" ] || return 1
  tmp="$f.tmp.$$"
  : >"$tmp" || return 1
  while IFS=$'\t' read -r k r t h p o pr oh s sd sy ts || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    if [ "$r" = "$want_ref" ] && [ "$t" = "$want_tunnel" ]; then found=1; continue; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$k" "$r" "$t" "$h" "$p" "$o" "$pr" "$oh" "$s" "$sd" "$sy" "$ts" >>"$tmp"
  done <"$f"
  if [ "$found" = "1" ]; then
    chmod 0640 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$f" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

links_count() {
  local n=0 line
  [ -f "$ARGO_LINKS_LIST" ] || { printf '0'; return 0; }
  while IFS= read -r line; do [ -n "$line" ] && n=$((n + 1)); done <"$ARGO_LINKS_LIST"
  printf '%s' "$n"
}

links_count_of_tunnel() {
  local want="$1" n=0 k r t _rest
  [ -f "$ARGO_LINKS_LIST" ] || { printf '0'; return 0; }
  while IFS=$'\t' read -r k r t _rest || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    [ "$t" = "$want" ] && n=$((n + 1))
  done <"$ARGO_LINKS_LIST"
  printf '%s' "$n"
}

# ============================================================
# 迁移：attachments.list（旧）→ links.list（新）
# 幂等：已存在的 (kind,ref,tunnel) 不覆盖；只补缺失的行。
# ============================================================
links_from_attachments() {
  local tn="${1:-$ARGO_TUNNEL_NAME}" f n p s _sn pt sy changed=0
  f="$(tunnel_statefile "$tn")"; f="${f%/state.env}/attachments.list"
  [ -f "$f" ] || return 0
  while IFS=$'\t' read -r n p s _sn pt sy || [ -n "${n:-}" ]; do
    [ -n "${n:-}" ] || continue
    links_get "${p}:${n}" "$tn" >/dev/null 2>&1 && continue
    links_put kernel-node "${p}:${n}" "$tn" "${s:-}" "/" "${pt:-$ARGO_DEF_ATTACH_PORT}" \
      "http" "127.0.0.1" "" "" "${sy:-}" || true
    changed=1
  done <"$f"
  [ "$changed" = "1" ] && links_materialize >/dev/null 2>&1
  return 0
}

# ============================================================
# JSON 渲染（status.links / links list 共用）
# ============================================================
links_json_array() {
  local out="" k r t h p o pr oh s sd sy ts svc urldom
  [ -f "$ARGO_LINKS_LIST" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r k r t h p o pr oh s sd sy ts || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    [ "$s" = "-" ] && s=""
    [ "$sd" = "-" ] && sd=""
    [ "$sy" = "-" ] && sy=""
    if [ -n "$s" ]; then
      svc=$(jstr "$s")
    elif [ -n "$sd" ]; then
      svc=$(jstr "http_status:404")
    else
      case "$oh" in
        *:*) svc=$(jstr "${pr}://[${oh}]:${o}") ;;
        *)   svc=$(jstr "${pr}://${oh}:${o}") ;;
      esac
    fi
    urldom=$(tunnel_domain_of "$t")
    out="${out:+$out,}{\"kind\":$(jstr "$k"),\"ref\":$(jstr "$r"),\"tunnel\":$(jstr "$t"),\"host\":$(jstr "$h"),\"path\":$(jstr "$p"),\"origin_port\":$(jnum "$o"),\"origin\":{\"proto\":$(jstr "$pr"),\"host\":$(jstr "$oh"),\"url\":$svc},\"service\":$(jstr_or_null "$s"),\"static_dir\":$(jstr_or_null "$sd"),\"synced_domain\":$(jstr_or_null "$sy"),\"domain\":$(jstr_or_null "$urldom"),\"updated_at\":$(jstr_or_null "$ts")}"
  done <"$ARGO_LINKS_LIST"
  printf '[%s]' "$out"
}

# 物化 links.json（对外视图；PCC 只读这个文件也可以）
links_materialize() {
  local tmp="${ARGO_LINKS_FILE}.tmp.$$" dir
  dir="${ARGO_LINKS_FILE%/*}"
  mkdir -p "$dir" 2>/dev/null || return 1
  {
    printf '{"schema":1,"project":"argo","updated_at":%s,"count":%s,"links":%s}\n' \
      "$(jstr "$(argo_utc)")" "$(jnum "$(links_count)")" "$(links_json_array)"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$ARGO_LINKS_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

# ============================================================
# 本地服务：解析 http://host:port（also https）
#   出参：SVC_SCHEME SVC_HOST SVC_PORT SVC_URL
# ============================================================
service_parse() {
  local u="${1:-}" rest hostport host port
  SVC_SCHEME=""; SVC_HOST=""; SVC_PORT=""; SVC_URL=""
  case "$u" in
    http://*)  SVC_SCHEME="http";  rest="${u#http://}" ;;
    https://*) SVC_SCHEME="https"; rest="${u#https://}" ;;
    *) return 1 ;;
  esac
  case "$rest" in *[[:space:]]*|"") return 1 ;; esac
  hostport="${rest%%/*}"
  case "$hostport" in
    \[*\]:*) host="${hostport%]:*}"; host="${host#[}"; port="${hostport##*:}" ;;
    \[*\])   host="${hostport#[}"; host="${host%]}"; port="" ;;
    *:*)     host="${hostport%:*}"; port="${hostport##*:}" ;;
    *)       host="$hostport"; port="" ;;
  esac
  [ -n "$host" ] || return 1
  case "$host" in *[[:space:]]*) return 1 ;; esac
  if [ -z "$port" ]; then
    [ "$SVC_SCHEME" = "https" ] && port=443 || port=80
  fi
  argo_valid_port "$port" || return 1
  SVC_HOST="$host"; SVC_PORT="$port"; SVC_URL="$u"
  return 0
}

# ============================================================
# attach --kind local-service：把内网服务挂到隧道（同时补 ingress 路由）
#   入参全局：LS_SERVICE LS_HOST LS_PATH LS_SERVICE_NAME
#   0 成功 / 1 写盘失败 / 2 参数错 / 3 该隧道不支持 ingress
# ============================================================
link_attach_local_service() {
  local svc="${LS_SERVICE:-}" host="${LS_HOST:-}" path="${LS_PATH:-/}" sname="${LS_SERVICE_NAME:-}"
  local ref rc domain
  if ! service_parse "$svc"; then
    ARGO_OUT_DATA=$(printf '{"attached":false,"kind":"local-service","reason":"INVALID_SERVICE","service":%s,"hint":"--service 需要 http(s)://host:port"}' \
      "$(jstr_or_null "$svc")")
    return 2
  fi
  domain_valid "$host" || {
    ARGO_OUT_DATA=$(printf '{"attached":false,"kind":"local-service","reason":"INVALID_HOST","host":%s,"hint":"内网服务也要一个 hostname（例如 svc.example.com）"}' \
      "$(jstr_or_null "$host")")
    return 2
  }
  [ -n "$path" ] || path="/"
  [ -n "$sname" ] || sname="${SVC_HOST}_${SVC_PORT}"
  # ref 里不能有 TAB/空白（TSV 存储），不安全字符统一换成 -
  sname=$(printf '%s' "$sname" | tr -c 'A-Za-z0-9._:-' '-')
  ref="svc:${sname}"

  ROUTE_ERR=""
  route_add_core "$host" "$path" "$SVC_PORT" "$SVC_SCHEME" "$SVC_HOST" "" "" "$ARGO_TUNNEL_NAME"
  rc=$?
  if [ "$rc" != "0" ]; then
    ARGO_OUT_DATA=$(printf '{"attached":false,"kind":"local-service","ref":%s,"reason":%s,"message":%s,"host":%s,"origin":%s}' \
      "$(jstr "$ref")" "$(jstr "${ROUTE_ERR:-ROUTE_FAILED}")" "$(jstr "$(route_error_hint "$ROUTE_ERR")")" \
      "$(jstr "$host")" "$(jstr "$svc")")
    return "$rc"
  fi

  domain=$(domain_current_get)
  links_put local-service "$ref" "$ARGO_TUNNEL_NAME" "$host" "$path" "$SVC_PORT" "$SVC_SCHEME" "$SVC_HOST" \
    "$SVC_URL" "" "${domain:-}" || {
      ARGO_OUT_DATA=$(printf '{"attached":false,"kind":"local-service","ref":%s,"reason":"STATE_WRITE_FAILED"}' "$(jstr "$ref")")
      return 1
    }
  links_materialize || true
  journal_add "link_attach" "OK" "local service linked to tunnel" "" "$host" \
    "\"kind\":\"local-service\",\"ref\":$(jstr "$ref"),\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"service\":$(jstr "$SVC_URL")"
  ARGO_OUT_DATA=$(printf '{"attached":true,"kind":"local-service","ref":%s,"tunnel":%s,"host":%s,"path":%s,"origin":{"proto":%s,"host":%s,"port":%s,"url":%s},"synced_domain":%s,"route_added":true,"ingress":%s}' \
    "$(jstr "$ref")" "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$host")" "$(jstr "$path")" \
    "$(jstr "$SVC_SCHEME")" "$(jstr "$SVC_HOST")" "$(jnum "$SVC_PORT")" "$(jstr "$SVC_URL")" \
    "$(jstr_or_null "$domain")" "$(jstr "$ARGO_INGRESS_FILE")")
  return 0
}

# ============================================================
# 内核节点 attach 成功后补挂载关系（kernel.sh 调用；失败不影响 attach 结果）
# ============================================================
links_after_kernel_attach() {
  local project="$1" node="$2" tn="$3" domain="$4" port="$5"
  local ref="${project}:${node}" oport oproto ohost
  links_put kernel-node "$ref" "$tn" "$domain" "${ATTACH_PATH:-/}" "${port:-$ARGO_DEF_ATTACH_PORT}" \
    "http" "127.0.0.1" "" "" "$domain" || return 1
  links_materialize || true
  # named 隧道：顺手把该域名补进 ingress（模型①：一条隧道多个 hostname）
  if [ "${ARGO_TUNNEL_NAME:-default}" = "$tn" ] && [ "$(conf_get MODE "")" = "named" ]; then
    oport=$(conf_get ORIGIN_PORT "$(conf_get PORT "$ARGO_DEF_PORT")")
    oproto=$(conf_get ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")
    ohost=$(conf_get ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")
    # 节点 path（如 WS /argo-ws）与 landing 根路径 / 同 hostname 共存靠 path 分流；
    # 无 path 时仍是 /（整域名指节点 origin，旧行为）
    if route_add_core "$domain" "${ATTACH_PATH:-/}" "$oport" "$oproto" "$ohost" "" "" "$tn" >/dev/null 2>&1; then
      links_materialize || true
    fi
  fi
  return 0
}

# ============================================================
# sync：域名变化 → 逐条更新挂载关系，并给出逐条结果
#   links_sync_apply <domain> <kernel_ok:0|1> <failure_reason>
# 出参：
#   LINKS_SYNC_JSON   逐条结果数组（PCC 直接渲染 updated/skipped/reason）
#   LINKS_UPDATED / LINKS_SKIPPED / LINKS_FAILED 计数
# 语义：
#   * kernel-node：节点地址的权威在内核（kernel.sh 已调 set-endpoint），
#     这里只把 host/synced_domain 对齐到当前域名；kernel_ok=0 时记 failed，绝不假装。
#   * local-service：只有 Argo 自己知道，**只更新 links 与 argo-domain.json**。
#   * 其它隧道的 link：skipped（reason=other-tunnel）。
# ============================================================
links_sync_apply() {
  local domain="$1" kernel_ok="${2:-1}" fail_reason="${3:-}"
  local f="$ARGO_LINKS_LIST" tmp k r t h p o pr oh s sd sy ts now out="" status reason nhost nsyn sy_disp
  LINKS_SYNC_JSON="[]"; LINKS_UPDATED=0; LINKS_SKIPPED=0; LINKS_FAILED=0
  [ -f "$f" ] || return 0
  now=$(argo_utc)
  tmp="$f.tmp.$$"
  : >"$tmp" || return 1
  while IFS=$'\t' read -r k r t h p o pr oh s sd sy ts || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    sy_disp="$sy"; [ "$sy" = "-" ] && sy_disp=""
    status="skipped"; reason=""; nhost="$h"; nsyn="$sy"
    if [ "$t" != "$ARGO_TUNNEL_NAME" ]; then
      reason="other-tunnel"
    elif [ "$k" = "$LINK_KIND_KERNEL" ]; then
      if [ "$kernel_ok" = "1" ]; then
        nhost="$domain"; nsyn="$domain"
        if [ "$sy_disp" = "$domain" ] && [ "$h" = "$domain" ]; then
          status="skipped"; reason="already-synced"
        else
          status="updated"
          # named 隧道：ingress 里的旧域名跟着换（否则 Cloudflare 侧还指旧 host）
          [ "$h" != "$domain" ] && [ -n "$h" ] && route_rename_host "$h" "$domain" >/dev/null 2>&1 || true
        fi
      else
        status="failed"; reason="${fail_reason:-kernel-sync-failed}"
      fi
    else
      if [ "$kernel_ok" != "1" ]; then
        status="skipped"; reason="sync-aborted:kernel-failed"
      else
        nsyn="$domain"
        if [ "$sy_disp" = "$domain" ]; then
          status="skipped"; reason="already-synced"
        else
          status="updated"
        fi
      fi
    fi
    case "$status" in
      updated) LINKS_UPDATED=$((LINKS_UPDATED + 1)) ;;
      skipped) LINKS_SKIPPED=$((LINKS_SKIPPED + 1)) ;;
      failed)  LINKS_FAILED=$((LINKS_FAILED + 1)) ;;
    esac
    if [ "$status" = "updated" ]; then
      [ -n "$nsyn" ] || nsyn="-"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$k" "$r" "$t" "$nhost" "$p" "$o" "$pr" "$oh" "$s" "$sd" "$nsyn" "$now" >>"$tmp"
    else
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$k" "$r" "$t" "$h" "$p" "$o" "$pr" "$oh" "$s" "$sd" "$sy" "$ts" >>"$tmp"
    fi
    out="${out:+$out,}{\"kind\":$(jstr "$k"),\"ref\":$(jstr "$r"),\"tunnel\":$(jstr "$t"),\"host\":$(jstr "$nhost"),\"status\":$(jstr "$status"),\"reason\":$(jstr_or_null "$reason"),\"synced_domain\":$(jstr_or_null "$sy_disp")}"
  done <"$f"
  chmod 0640 "$tmp" 2>/dev/null || true
  if mv -f "$tmp" "$f"; then
    links_materialize || true
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
  LINKS_SYNC_JSON="[${out}]"
  return 0
}

# 挂载关系里某条隧道的条目（诊断/展示用）
links_refs_of_tunnel() {
  local want="$1" k r t _rest out=""
  [ -f "$ARGO_LINKS_LIST" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r k r t _rest || [ -n "${k:-}" ]; do
    [ -n "${k:-}" ] || continue
    [ "$t" = "$want" ] || continue
    out="${out:+$out,}{\"kind\":$(jstr "$k"),\"ref\":$(jstr "$r")}"
  done <"$ARGO_LINKS_LIST"
  printf '[%s]' "$out"
}

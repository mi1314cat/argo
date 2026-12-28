#!/usr/bin/env bash
# lib/kernel.sh —— 内核回写适配器（Argo 是入口层，节点配置的权威在内核）
#
# 定位（见 docs/PROJECT.md）：
#   Argo 只负责"把内核的本地 HTTP/WS 入站挂到 Cloudflare 域名上"。
#   节点里的 server/sni/host 属于内核的配置，Argo **绝不直接改**；
#   域名一旦变化，Argo 只调用内核的机器接口，由内核自己改自己的配置：
#
#     <kernel>/kctl.sh server node set-endpoint \
#        --name <node> --server <argo-domain> --sni <argo-domain> --port 443 --json
#
#   内核侧实现（四仓原生 CLI 已落地）：
#     * xray:     xcore --json server node set-endpoint --name N --server D --sni D --port 443
#     * sing-box: sbcli.py --json node set-endpoint --name N --server D --sni D --port 443
#     * mihomo:   mihomo_cli.py --json node set-endpoint --name N --server D --sni D --port 443
#     * hysteria2: UDP/QUIC 不能进隧道，kctl 明确 UNSUPPORTED(3)
#     * 旧布局仍可走 <kernel>/kctl.sh server node set-endpoint（capabilities 声明为准）；
#       kctl 不存在/未声明时回退原生 CLI，两条路都没有 → UNSUPPORTED(3)，**不假装改动**；
#     * 内核是权威：Argo 只在 $ARGO_ATTACH_FILE 里记"我让它改过什么"，不存节点真源。
#
# 退出码沿用全项目约定：0 成功 / 1 内部错 / 2 参数错 / 3 不支持 / 6 超时

# 契约命令名（capabilities 键 + 子命令）
ARGO_KERNEL_SET_ENDPOINT_CAP="server.node.set-endpoint"

# ============================================================
# 入参校验 / 归一化
# ============================================================
kernel_project_normalize() {
  case "${1:-}" in
    xray)                     printf 'xray' ;;
    mihomo|clash.meta|clash)  printf 'mihomo' ;;
    sing-box|singbox|sing)    printf 'sing-box' ;;
    hysteria2|hy2|sing-hy2)   printf 'hysteria2' ;;
    *) return 1 ;;
  esac
}

# Argo 只对 HTTP 系传输有意义；UDP/QUIC 协议物理上不能走 CDN。
kernel_project_supports_cdn() {
  case "${1:-}" in
    hysteria2) return 1 ;;
    *) return 0 ;;
  esac
}

kernel_node_valid() {
  local n="${1:-}"
  [ -n "$n" ] || return 1
  # 不允许空白/制表符（附件表是 TAB 分隔），只允许节点名常见字符
  case "$n" in
    *[[:space:]]*) return 1 ;;
  esac
  case "$n" in
    *[!A-Za-z0-9._:@+-]*) return 1 ;;
  esac
  return 0
}

kernel_env_suffix() { printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_'; }

# ============================================================
# 内核 kctl 定位
# 顺序：ARGO_KERNEL_KCTL（显式，测试/多实例）→ ARGO_KERNEL_KCTL_<PROJECT>
#      → state 里记过的路径（health 定时器没有环境变量时的真源）
#      → $ARGO_KERNEL_DIR/<project>/kctl.sh → /opt/<project>/kctl.sh
#      → /root/catmi/<project>/kctl.sh（RN 真机的实际布局）
#      → 仓库同级
#
# R1 真机缺陷（2026-12-10）：原来的探测链假设 `/opt/<project>/kctl.sh`，
# RN 的 xray 装在 /root/catmi/xray → attach UNSUPPORTED，health 定时器又**不带**
# ARGO_KERNEL_DIR，于是 journal 里真的出现
#   KERNEL_KCTL_NOT_FOUND | node attach failed; kept previous domain
# 域名变更就再也回写不到内核。所以：
#   ① 默认探测链补 /root/catmi/<project>；
#   ② 找到就 `kernel_kctl_remember` 记进 state，之后 health/sync 不依赖环境变量；
#   ③ 启动时 `kernel_env_hydrate` 把 state/argo.conf 里的内核路径灌回环境变量。
# ============================================================
kernel_kctl_state_key() { printf 'KERNEL_KCTL_%s' "$(kernel_env_suffix "$1")"; }

# state 里记过的内核 kctl 路径（没记过 = 空）
kernel_kctl_remembered() {
  state_get "$(kernel_kctl_state_key "$1")" ""
}

# 把发现结果记进 state（health 定时器与 PCC 派发都不带环境变量，只能靠它）
kernel_kctl_remember() {
  local project="$1" path="$2"
  [ -n "$project" ] && [ -n "$path" ] || return 1
  state_set "$(kernel_kctl_state_key "$project")" "$path" || return 1
  state_set KERNEL_KCTL_PROJECT "$project" || true
  return 0
}

# 启动时把内核路径灌回环境：argo.conf 的 KERNEL_DIR + state 里记过的逐项目路径。
# 显式环境变量永远优先（PCC 派发/测试用）。
kernel_env_hydrate() {
  local p var val
  # ARGO_KERNEL_DIR 是"显式目录"：一旦给了就不再用 state 里记过的逐项目路径，
  # 否则 ARGO_KERNEL_KCTL_<P> 会被 state 冒充成"显式环境变量"，
  # 在 find 里压过 ARGO_KERNEL_DIR（RN 真机实测：测试指向 fake 目录，
  # 却被安装时记下的 /root/catmi/xray 抢走）。
  if [ -z "${ARGO_KERNEL_DIR:-}" ]; then
    val=$(conf_get KERNEL_DIR "")
    [ -n "$val" ] && export ARGO_KERNEL_DIR="$val"
  fi
  if [ -n "${ARGO_KERNEL_DIR:-}" ]; then
    return 0
  fi
  for p in xray mihomo sing-box hysteria2; do
    var="ARGO_KERNEL_KCTL_$(kernel_env_suffix "$p")"
    [ -n "${!var:-}" ] && continue
    val=$(kernel_kctl_remembered "$p")
    if [ -n "$val" ] && [ -x "$val" ]; then export "$var=$val"; fi
  done
  return 0
}

kernel_kctl_candidates() {
  local project="$1" p
  [ -n "${ARGO_KERNEL_DIR:-}" ] && printf '%s\n' "${ARGO_KERNEL_DIR}/${project}/kctl.sh"
  p=$(kernel_kctl_remembered "$project"); [ -n "$p" ] && printf '%s\n' "$p"
  printf '%s\n' "/opt/${project}/kctl.sh"
  printf '%s\n' "/root/catmi/${project}/kctl.sh"
  printf '%s\n' "${ARGO_CODE_DIR}/../${project}/kctl.sh"
}

kernel_kctl_find() {
  local project="$1" var path
  if [ -n "${ARGO_KERNEL_KCTL:-}" ]; then
    if [ -x "${ARGO_KERNEL_KCTL}" ]; then printf '%s' "${ARGO_KERNEL_KCTL}"; return 0; fi
    return 1
  fi
  var="ARGO_KERNEL_KCTL_$(kernel_env_suffix "$project")"
  path="${!var:-}"
  if [ -n "$path" ] && [ -x "$path" ]; then printf '%s' "$path"; return 0; fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ -x "$path" ]; then printf '%s' "$path"; return 0; fi
  done <<EOF
$(kernel_kctl_candidates "$project")
EOF
  return 1
}

kernel_run() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "${ARGO_KERNEL_TIMEOUT:-20}" "$@"
  else
    "$@"
  fi
}

# ============================================================
# 能力探测：0=支持 / 1=明确不支持 / 2=无法判断（capabilities 不可用）
# ============================================================
kernel_probe_set_endpoint() {
  local kctl="$1" out="" rc=0 seg=""
  KERNEL_PROBE_REASON=""
  out=$(kernel_run "$kctl" capabilities --json 2>/dev/null); rc=$?
  if [ "$rc" != "0" ]; then
    KERNEL_PROBE_REASON="内核 capabilities 调用失败（rc=$rc）"
    return 2
  fi
  seg=$(printf '%s' "$out" | grep -o '"server\.node\.set-endpoint"[^}]*}' | head -n1)
  if [ -z "$seg" ]; then
    KERNEL_PROBE_REASON="内核 capabilities 未声明 ${ARGO_KERNEL_SET_ENDPOINT_CAP}（内核版本未实现）"
    return 1
  fi
  if printf '%s' "$seg" | grep -q '"supported"[[:space:]]*:[[:space:]]*true'; then
    return 0
  fi
  KERNEL_PROBE_REASON=$(printf '%s' "$seg" | sed -n 's/.*"reason"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  [ -n "$KERNEL_PROBE_REASON" ] || KERNEL_PROBE_REASON="内核声明 ${ARGO_KERNEL_SET_ENDPOINT_CAP} 不支持"
  return 1
}

# ============================================================
# 契约调用（唯一实际"动手"的地方；内核自己改自己的配置）
# ============================================================
kernel_set_endpoint() {
  local kctl="$1" node="$2" server="$3" sni="$4" port="$5"
  KERNEL_CALL_OUT=""
  KERNEL_CALL_CODE=""
  KERNEL_CALL_MESSAGE=""
  KERNEL_CALL_OUT=$(kernel_run "$kctl" server node set-endpoint \
    --name "$node" --server "$server" --sni "$sni" --port "$port" --json 2>/dev/null)
  KERNEL_CALL_RC=$?
  KERNEL_CALL_CODE=$(jget "$KERNEL_CALL_OUT" code)
  KERNEL_CALL_MESSAGE=$(jget "$KERNEL_CALL_OUT" message)
  return "$KERNEL_CALL_RC"
}

# ============================================================
# 原生 CLI 回退：新面板仓没有 kctl.sh，set-endpoint 在各自 CLI 里。
# ARGO_KERNEL_NATIVE_<PROJECT> 可显式指定原生 CLI 可执行文件（测试/多实例）。
# ============================================================
KERNEL_NATIVE_ARGV=()
kernel_native_argv() {
  local project="$1" var override script=""
  var="ARGO_KERNEL_NATIVE_$(kernel_env_suffix "$project")"
  override="${!var:-}"
  if [ -n "$override" ]; then
    [ -x "$override" ] || return 1
    KERNEL_NATIVE_ARGV=("$override")
    return 0
  fi
  case "$project" in
    xray)
      command -v xcore >/dev/null 2>&1 || return 1
      KERNEL_NATIVE_ARGV=(xcore --json) ;;
    sing-box)
      script="/root/catmi/sing-box/conf/sbcli.py"
      [ -f "$script" ] || return 1
      KERNEL_NATIVE_ARGV=(python3 "$script" --json) ;;
    mihomo)
      script="/root/catmi/mihomo/src/mihomo_cli.py"
      [ -f "$script" ] || return 1
      KERNEL_NATIVE_ARGV=(python3 "$script" --json) ;;
    *) return 1 ;;  # hysteria2 原生即 kctl.sh，且明确不支持隧道
  esac
  return 0
}

kernel_native_available() { kernel_native_argv "$1"; }

# kernel_native_apply <project> <node> <server> <sni> <port>
#   0 已回写 / 1 内核报错 / 3 内核明确不支持 / 4 原生 CLI 不存在 / 6 超时
kernel_native_apply() {
  local project="$1" node="$2" server="$3" sni="$4" port="$5"
  local out="" rc=0 seg="" msg=""
  kernel_native_argv "$project" || return 4
  out=$(kernel_run "${KERNEL_NATIVE_ARGV[@]}" capabilities 2>/dev/null); rc=$?
  if [ "$rc" = "124" ]; then
    ATTACH_ERR_CODE="KERNEL_TIMEOUT"
    ATTACH_ERR_MESSAGE="内核原生 CLI capabilities 超时（${ARGO_KERNEL_TIMEOUT:-20}s）"
    return 6
  fi
  seg=$(printf '%s' "$out" | grep -o '"server\.node\.set-endpoint"[^}]*}' | head -n1)
  if [ -z "$seg" ] || ! printf '%s' "$seg" | grep -q '"supported"[[:space:]]*:[[:space:]]*true'; then
    ATTACH_ERR_CODE="UNSUPPORTED"
    ATTACH_ERR_MESSAGE="${project} 原生 CLI 未声明 ${ARGO_KERNEL_SET_ENDPOINT_CAP}（内核版本未实现）"
    return 3
  fi
  case "$project" in
    xray)
      out=$(kernel_run "${KERNEL_NATIVE_ARGV[@]}" server node set-endpoint \
        --name "$node" --server "$server" --sni "$sni" --port "$port" 2>/dev/null) ;;
    *)
      out=$(kernel_run "${KERNEL_NATIVE_ARGV[@]}" node set-endpoint \
        --name "$node" --server "$server" --sni "$sni" --port "$port" 2>/dev/null) ;;
  esac
  rc=$?
  KERNEL_CALL_OUT="$out"
  if [ "$rc" = "124" ]; then
    ATTACH_ERR_CODE="KERNEL_TIMEOUT"
    ATTACH_ERR_MESSAGE="内核 set-endpoint 超时（${ARGO_KERNEL_TIMEOUT:-20}s）"
    return 6
  fi
  if [ "$rc" = "0" ] && printf '%s' "$out" | grep -q '"ok"[[:space:]]*:[[:space:]]*true'; then
    return 0
  fi
  msg=$(jget "$out" message)
  [ -n "$msg" ] || msg=$(jget "$out" error)
  case "$msg" in '{'*) msg="" ;; esac  # xcore error 是对象，jget 展不开时别把 JSON 当文案
  if [ "$rc" = "4" ] || printf '%s' "$out" | grep -q '"code"[[:space:]]*:[[:space:]]*"NODE_NOT_FOUND"'; then
    ATTACH_ERR_CODE="NODE_NOT_FOUND"
    ATTACH_ERR_MESSAGE="${msg:-${project} 节点不存在: $node}"
    return 1
  fi
  if printf '%s' "$out" | grep -q '"unsupported"[[:space:]]*:[[:space:]]*true' \
     || printf '%s' "$out" | grep -q '"code"[[:space:]]*:[[:space:]]*"UNSUPPORTED"'; then
    ATTACH_ERR_CODE="UNSUPPORTED"
    ATTACH_ERR_MESSAGE="${msg:-${project} 节点不支持进 Argo 隧道}"
    return 3
  fi
  ATTACH_ERR_CODE="KERNEL_ERROR"
  ATTACH_ERR_MESSAGE="${msg:-${project} 原生 CLI set-endpoint 失败（rc=$rc）}"
  return 1
}

# node_attach_apply <project> <node> <server> <sni> <port>
#   0 已由内核完成回写 / 1 内核报错 / 3 内核没有这个能力 / 6 超时
#   失败时设置 ATTACH_ERR_CODE / ATTACH_ERR_MESSAGE（供 journal + 信封使用）
node_attach_apply() {
  local project="$1" node="$2" server="$3" sni="$4" port="$5"
  local kctl="" probe_rc=0 rc=0 code="" msg=""
  ATTACH_ERR_CODE=""
  ATTACH_ERR_MESSAGE=""
  if ! kctl=$(kernel_kctl_find "$project"); then
    # 新面板仓没有 kctl.sh：回退原生 CLI（xcore/sbcli/mihomo_cli）
    kernel_native_apply "$project" "$node" "$server" "$sni" "$port"; rc=$?
    if [ "$rc" != "4" ]; then return "$rc"; fi
    ATTACH_ERR_CODE="KERNEL_KCTL_NOT_FOUND"
    ATTACH_ERR_MESSAGE="未发现 ${project} 的 kctl.sh 或原生 CLI（探测过 /opt/${project}、/root/catmi/${project}、ARGO_KERNEL_DIR；也可用 ARGO_KERNEL_KCTL/ARGO_KERNEL_NATIVE_* 显式指定）"
    return 3
  fi
  # 找到就记进 state：health 定时器/PCC 派发都不带环境变量，下次只能靠它定位
  kernel_kctl_remember "$project" "$kctl" >/dev/null 2>&1 || true
  kernel_probe_set_endpoint "$kctl"; probe_rc=$?
  if [ "$probe_rc" = "1" ]; then
    # kctl 未声明（旧版/新面板混装）：原生 CLI 声明了就走原生
    kernel_native_apply "$project" "$node" "$server" "$sni" "$port"; rc=$?
    if [ "$rc" != "4" ]; then return "$rc"; fi
    ATTACH_ERR_CODE="UNSUPPORTED"
    ATTACH_ERR_MESSAGE="${KERNEL_PROBE_REASON:-内核未声明 ${ARGO_KERNEL_SET_ENDPOINT_CAP}}"
    return 3
  fi
  kernel_set_endpoint "$kctl" "$node" "$server" "$sni" "$port"
  rc=$?
  code="$KERNEL_CALL_CODE"
  msg="$KERNEL_CALL_MESSAGE"
  if [ "$rc" = "0" ]; then
    case "$(jget "$KERNEL_CALL_OUT" ok)" in
      false)
        ATTACH_ERR_CODE="${code:-KERNEL_REJECTED}"
        ATTACH_ERR_MESSAGE="${msg:-内核返回 ok=false}"
        return 1
        ;;
      *) return 0 ;;
    esac
  fi
  if [ "$rc" = "124" ]; then
    ATTACH_ERR_CODE="KERNEL_TIMEOUT"
    ATTACH_ERR_MESSAGE="内核 set-endpoint 超时（${ARGO_KERNEL_TIMEOUT:-20}s）"
    return 6
  fi
  case "$code" in
    UNSUPPORTED|UNKNOWN_COMMAND|UNKNOWN_SUBCOMMAND|NOT_IMPLEMENTED|UNIMPLEMENTED)
      kernel_native_apply "$project" "$node" "$server" "$sni" "$port"; rc=$?
      if [ "$rc" != "4" ]; then return "$rc"; fi
      ATTACH_ERR_CODE="UNSUPPORTED"
      ATTACH_ERR_MESSAGE="${msg:-内核不支持 ${ARGO_KERNEL_SET_ENDPOINT_CAP}}"
      return 3
      ;;
  esac
  if [ "$rc" = "3" ]; then
    kernel_native_apply "$project" "$node" "$server" "$sni" "$port"; rc=$?
    if [ "$rc" != "4" ]; then return "$rc"; fi
    ATTACH_ERR_CODE="UNSUPPORTED"
    ATTACH_ERR_MESSAGE="${msg:-内核不支持 ${ARGO_KERNEL_SET_ENDPOINT_CAP}}"
    return 3
  fi
  if [ -z "$code" ] && [ "$probe_rc" = "2" ]; then
    # capabilities 不可用 → 按契约硬调；调用也没有结构化错误 → 视为内核未提供该命令
    ATTACH_ERR_CODE="UNSUPPORTED"
    ATTACH_ERR_MESSAGE="内核未提供 ${ARGO_KERNEL_SET_ENDPOINT_CAP}（${msg:-rc=$rc}）"
    return 3
  fi
  ATTACH_ERR_CODE="${code:-KERNEL_ERROR}"
  ATTACH_ERR_MESSAGE="${msg:-内核 set-endpoint 失败（rc=$rc）}"
  return 1
}

# ============================================================
# 附件表：Argo 记住了"哪些节点挂在这条隧道上"
# 每行 6 个 TAB 字段：node project server sni port synced_domain
# synced_domain = 上次成功回写的域名（用于 sync 幂等与"新节点必回写"）
# ============================================================
attach_count() {
  local n=0 line
  [ -f "$ARGO_ATTACH_FILE" ] || { printf '0'; return 0; }
  while IFS= read -r line; do
    [ -n "$line" ] && n=$((n + 1))
  done <"$ARGO_ATTACH_FILE"
  printf '%s' "$n"
}

# attach_get <node> <project> → 打印整行；没有则 1
attach_get() {
  local want_node="$1" want_project="$2" n p s sn pt sy
  [ -f "$ARGO_ATTACH_FILE" ] || return 1
  while IFS=$'\t' read -r n p s sn pt sy || [ -n "${n:-}" ]; do
    [ -n "${n:-}" ] || continue
    if [ "$n" = "$want_node" ] && [ "$p" = "$want_project" ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s' "$n" "$p" "$s" "$sn" "$pt" "$sy"
      return 0
    fi
  done <"$ARGO_ATTACH_FILE"
  return 1
}

# attach_put：插入或替换一条（原子写，保留其它行）
attach_put() {
  local node="$1" project="$2" server="$3" sni="$4" port="$5" synced="$6"
  local f="$ARGO_ATTACH_FILE" tmp n p s sn pt sy found=0
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  tmp="$f.tmp.$$"
  : >"$tmp" || return 1
  if [ -f "$f" ]; then
    while IFS=$'\t' read -r n p s sn pt sy || [ -n "${n:-}" ]; do
      [ -n "${n:-}" ] || continue
      if [ "$n" = "$node" ] && [ "$p" = "$project" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$project" "$server" "$sni" "$port" "$synced" >>"$tmp"
        found=1
      else
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$p" "$s" "$sn" "$pt" "$sy" >>"$tmp"
      fi
    done <"$f"
  fi
  if [ "$found" != "1" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$project" "$server" "$sni" "$port" "$synced" >>"$tmp"
  fi
  chmod 0640 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$f" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

# attach_mark_synced <node> <project> <domain>
attach_mark_synced() {
  local line n p s sn pt sy
  line=$(attach_get "$1" "$2") || return 1
  IFS=$'\t' read -r n p s sn pt sy <<<"$line"
  attach_put "$n" "$p" "$s" "$sn" "$pt" "$3"
}

# status 用：把附件表渲染成 JSON 数组（纯 bash，不依赖 jq）
attach_json_array() {
  local f="$ARGO_ATTACH_FILE" out="" n p s sn pt sy
  [ -f "$f" ] || { printf '[]'; return 0; }
  while IFS=$'\t' read -r n p s sn pt sy || [ -n "${n:-}" ]; do
    [ -n "${n:-}" ] || continue
    out="${out:+$out,}{\"node\":$(jstr "$n"),\"project\":$(jstr "$p"),\"server\":$(jstr_or_null "$s"),\"sni\":$(jstr_or_null "$sn"),\"port\":$(jnum "$pt"),\"synced_domain\":$(jstr_or_null "$sy")}"
  done <"$f"
  printf '[%s]' "$out"
}

# ============================================================
# attach：把某个内核节点挂到当前 Argo 域名上
#   kctl.sh tunnel attach --node <n> --project <kernel> [--port 443] --json
# ============================================================
tunnel_attach() {
  local node="${ATTACH_NODE:-}" project_raw="${ATTACH_PROJECT:-}" project=""
  local server="" port="${ATTACH_PORT:-$ARGO_DEF_ATTACH_PORT}" rc=0
  project=$(kernel_project_normalize "$project_raw") || {
    ARGO_OUT_DATA=$(printf '{"attached":false,"reason":"UNKNOWN_PROJECT","project":%s}' \
      "$(jstr "$project_raw")")
    return 2
  }
  server=$(domain_current_get)
  if ! domain_valid "$server"; then
    last_error_set "DOMAIN_UNAVAILABLE" "attach 需要先拿到当前 Argo 域名"
    journal_add "node_attach_failed" "DOMAIN_UNAVAILABLE" "no current domain to attach" \
      "" "" "\"node\":$(jstr "$node"),\"project\":$(jstr "$project")"
    ARGO_OUT_DATA=$(printf '{"attached":false,"reason":"DOMAIN_UNAVAILABLE","node":%s,"project":%s}' \
      "$(jstr "$node")" "$(jstr "$project")")
    return 1
  fi

  node_attach_apply "$project" "$node" "$server" "$server" "$port"
  rc=$?
  if [ "$rc" = "0" ]; then
    # 内核已经改成功了：附件表写失败只能降级提示，不能反过来说"没挂上"
    local reg_warn=""
    attach_put "$node" "$project" "$server" "$server" "$port" "$server" || reg_warn="STATE_WRITE_FAILED"
    # 挂载关系（跨隧道视图）：节点 ↔ 隧道 ↔ 域名；named 隧道顺带补 ingress
    links_after_kernel_attach "$project" "$node" "$ARGO_TUNNEL_NAME" "$server" "$port" || true
    journal_add "node_attach" "OK" "node endpoint pointed to argo domain" "" "$server" \
      "\"node\":$(jstr "$node"),\"project\":$(jstr "$project"),\"server\":$(jstr "$server"),\"sni\":$(jstr "$server"),\"port\":$(jnum "$port")$( [ -n "$reg_warn" ] && printf ',\"warning\":%s' "$(jstr "$reg_warn")" )"
    last_error_clear
    ARGO_OUT_DATA=$(printf '{"attached":true,"kind":"kernel-node","node":%s,"project":%s,"ref":%s,"tunnel":%s,"host":%s,"server":%s,"sni":%s,"port":%s,"synced":true,"journal":"node_attach"%s}' \
      "$(jstr "$node")" "$(jstr "$project")" "$(jstr "$project:$node")" "$(jstr "$ARGO_TUNNEL_NAME")" "$(jstr "$server")" \
      "$(jstr "$server")" "$(jstr "$server")" "$(jnum "$port")" \
      "$( [ -n "$reg_warn" ] && printf ',"warning":%s' "$(jstr "$reg_warn")" )")
    return 0
  fi

  # 失败：不写附件表（不假装挂上），只留证据
  journal_add "node_attach_failed" "${ATTACH_ERR_CODE:-ATTACH_FAILED}" "${ATTACH_ERR_MESSAGE:-unknown}" \
    "" "$server" "\"node\":$(jstr "$node"),\"project\":$(jstr "$project"),\"server\":$(jstr "$server"),\"port\":$(jnum "$port")"
  last_error_set "${ATTACH_ERR_CODE:-ATTACH_FAILED}" "${ATTACH_ERR_MESSAGE:-unknown}"
  ARGO_OUT_DATA=$(printf '{"attached":false,"node":%s,"project":%s,"server":%s,"sni":%s,"port":%s,"reason":%s,"message":%s,"unsupported":%s}' \
    "$(jstr "$node")" "$(jstr "$project")" "$(jstr "$server")" "$(jstr "$server")" "$(jnum "$port")" \
    "$(jstr "${ATTACH_ERR_CODE:-ATTACH_FAILED}")" "$(jstr "${ATTACH_ERR_MESSAGE:-unknown}")" \
    "$(jbool "$( [ "$rc" = "3" ] && echo 1 || echo 0 )")")
  return "$rc"
}

# ============================================================
# sync 链路：域名变化 → 依次回写所有已 attach 的节点
#   attach_sync_pending <domain>
#     0 全部成功 / 非 0 首个失败（全局记录失败节点与原因）
#   失败时尽力把已改的节点退回上一个域名，避免"一半新域名一半旧域名"
# ============================================================
attach_sync_pending() {
  local domain="$1" line n p s sn pt sy="" rc=0 prev="" ap="" apt="" an=""
  local applied_pairs="" applied_list=""
  SYNC_ATTACH_ATTEMPTED=0
  SYNC_ATTACH_APPLIED_COUNT=0
  SYNC_ATTACH_APPLIED=""
  SYNC_ATTACH_FAILED_NODE=""
  SYNC_ATTACH_FAILED_PROJECT=""
  SYNC_ATTACH_REASON=""
  SYNC_ATTACH_CODE=""
  SYNC_ATTACH_REVERTED="0"
  [ -f "$ARGO_ATTACH_FILE" ] || return 0

  prev=$(domain_prev_get "")
  if ! domain_valid "$prev" && [ -f "$ARGO_SUB_PREV" ]; then
    prev=$(jget "$(cat "$ARGO_SUB_PREV" 2>/dev/null)" domain)
  fi

  while IFS=$'\t' read -r n p s sn pt sy || [ -n "${n:-}" ]; do
    [ -n "${n:-}" ] || continue
    [ "$sy" = "$domain" ] && continue
    SYNC_ATTACH_ATTEMPTED=$((SYNC_ATTACH_ATTEMPTED + 1))
    node_attach_apply "$p" "$n" "$domain" "$domain" "${pt:-$ARGO_DEF_ATTACH_PORT}"
    rc=$?
    if [ "$rc" != "0" ] && { [ "$rc" = "4" ] || [ "${ATTACH_ERR_CODE:-}" = "NODE_NOT_FOUND" ]; }; then
      # 节点已删：清悬空 attachment+link，不堵整链（rc 经原生 CLI 映射为 1，
      # 必须认 NODE_NOT_FOUND 错误码，只认 rc=4 永远清不掉）
      awk -F'\t' -v n="$n" -v p="$p" '!($1==n && $2==p)' "$ARGO_ATTACH_FILE" > "$ARGO_ATTACH_FILE.tmp" 2>/dev/null && mv "$ARGO_ATTACH_FILE.tmp" "$ARGO_ATTACH_FILE"  # grep \t 非 tab，清不掉会被 links 迁移再生
      links_del "${p}:${n}" "$ARGO_TUNNEL_NAME" >/dev/null 2>&1 || true
      links_materialize >/dev/null 2>&1 || true
      journal_add "node_attach_pruned" "NODE_NOT_FOUND" "pruned dangling attachment" \
        "" "$domain" "\"node\":$(jstr "$n"),\"project\":$(jstr "$p")"
      continue
    fi
    if [ "$rc" != "0" ]; then
      SYNC_ATTACH_FAILED_NODE="$n"
      SYNC_ATTACH_FAILED_PROJECT="$p"
      SYNC_ATTACH_REASON="${ATTACH_ERR_MESSAGE:-unknown}"
      SYNC_ATTACH_CODE="${ATTACH_ERR_CODE:-ATTACH_FAILED}"
      SYNC_ATTACH_APPLIED="$applied_list"
      # 尽力回退：让已经改成新域名的节点回到上一个域名
      if domain_valid "$prev" && [ -n "$applied_pairs" ]; then
        for line in $applied_pairs; do
          IFS='|' read -r an ap apt <<<"$line"
          if node_attach_apply "$ap" "$an" "$prev" "$prev" "${apt:-$ARGO_DEF_ATTACH_PORT}"; then
            # 记录也要退回旧域名，否则下次 sync 会误以为该节点已经是新域名而跳过它
            attach_mark_synced "$an" "$ap" "$prev" || true
            journal_add "node_attach_reverted" "OK" "reverted to previous domain after sync failure" \
              "" "$prev" "\"node\":$(jstr "$an"),\"project\":$(jstr "$ap"),\"server\":$(jstr "$prev")"
            SYNC_ATTACH_REVERTED="1"
          fi
        done
      fi
      return "$rc"
    fi
    attach_mark_synced "$n" "$p" "$domain" || true
    SYNC_ATTACH_APPLIED_COUNT=$((SYNC_ATTACH_APPLIED_COUNT + 1))
    applied_pairs="${applied_pairs:+$applied_pairs }${n}|${p}|${pt:-$ARGO_DEF_ATTACH_PORT}"
    applied_list="${applied_list:+$applied_list,}${n}@${p}"
  done <"$ARGO_ATTACH_FILE"

  SYNC_ATTACH_APPLIED="$applied_list"
  return 0
}

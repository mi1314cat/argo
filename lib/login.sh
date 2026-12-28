#!/usr/bin/env bash
# lib/login.sh —— Cloudflare 网页授权（cert.pem）与基于本地授权的 named 隧道创建
#
# 两种 Cloudflare 授权方式的区别（详见 README / docs/PCC-INTEGRATION.md）：
#   * API token：用户在 Cloudflare 面板手动建隧道、复制 token；token 只落 0600，
#     远端 ingress 由 Cloudflare 管理（remote）。
#   * 网页登录（本文件）：`cloudflared tunnel login` 打印一个一次性授权链接，
#     用户在浏览器登录后回调写出账号级证书 cert.pem（0600）；
#     之后 `cloudflared tunnel create/route dns` 都用这份证书，走本地管理（local），
#     ingress 由 Argo 的 ingress.yml + credentials JSON 管理。
#
# 授权链接必须由人点浏览器完成，所以 KCLI 用后台 worker 等回调：
#   kctl.sh tunnel login --json      立即返回 {url,state:"waiting",...}
#   kctl.sh tunnel login --status --json   查 waiting|done|failed|expired
# 状态文件 $ARGO_STATE_BASE/login.json（0600），绝不写 cert 内容或 ca 私钥。

if ! declare -F jstr >/dev/null 2>&1; then
  _login_libdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=lib/common.sh
  . "$_login_libdir/common.sh"
  # shellcheck source=lib/json.sh
  . "$_login_libdir/json.sh"
fi

ARGO_LOGIN_FILE="${ARGO_LOGIN_FILE:-$ARGO_STATE_BASE/login.json}"
ARGO_LOGIN_LOCK="${ARGO_LOGIN_LOCK:-$ARGO_STATE_BASE/login.lock}"
ARGO_LOGIN_LOG="${ARGO_LOGIN_LOG:-$ARGO_STATE_BASE/login.log}"
ARGO_LOGIN_WORKER_LOG="${ARGO_LOGIN_WORKER_LOG:-$ARGO_STATE_BASE/login.worker.log}"
ARGO_LOGIN_CERT_DEFAULT="${ARGO_LOGIN_CERT_DEFAULT:-$ARGO_ETC_BASE/cert.pem}"
# cloudflared 当前版本的 `tunnel login` 不认 --origincert/TUNNEL_ORIGIN_CERT 作为落点，
# 而是写到 ~/.cloudflared/cert.pem。登录时把 HOME 指到这个临时目录（0700），
# 成功后再把证书原子搬到目标 cert 路径（0600）；这样既支持新版也兼容旧版。
ARGO_LOGIN_HOME="${ARGO_LOGIN_HOME:-$ARGO_STATE_BASE/login.home}"
ARGO_LOGIN_TMP_CERT="$ARGO_LOGIN_HOME/.cloudflared/cert.pem"
ARGO_LOGIN_DEFAULT_TIMEOUT="${ARGO_LOGIN_TIMEOUT:-300}"
ARGO_LOGIN_VALIDATE_TIMEOUT="${ARGO_LOGIN_VALIDATE_TIMEOUT:-30}"
ARGO_LOGIN_URL_WAIT="${ARGO_LOGIN_URL_WAIT:-15}"
ARGO_CF_CMD_TIMEOUT="${ARGO_CF_CMD_TIMEOUT:-60}"
LOGIN_LOCK_FD=8

# ---- 状态字段（由 login_state_load / worker 维护）----
LOGIN_STATE="none"
LOGIN_URL=""
LOGIN_CERT=""
LOGIN_ACCOUNT=""
LOGIN_ZONE=""
LOGIN_REASON=""
LOGIN_MESSAGE=""
LOGIN_STARTED_AT=""
LOGIN_STARTED_EPOCH=0
LOGIN_EXPIRES_AT=""
LOGIN_EXPIRES_EPOCH=0
LOGIN_TIMEOUT_S=0
LOGIN_PID=0
LOGIN_VALIDATED=0
LOGIN_UPDATED_AT=""

# ---- 命令结果（kctl.sh 打印信封用）----
LOGIN_CODE="OK"
LOGIN_MSG=""
LOGIN_RC=0

login_ensure_dirs() {
  local d
  for d in "$ARGO_STATE_BASE" "$ARGO_ETC_BASE"; do
    [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || return 1
  done
  chmod 0750 "$ARGO_STATE_BASE" "$ARGO_ETC_BASE" 2>/dev/null || true
  return 0
}

login_state_reset() {
  LOGIN_STATE="none"
  LOGIN_URL=""
  LOGIN_CERT=""
  LOGIN_ACCOUNT=""
  LOGIN_ZONE=""
  LOGIN_REASON=""
  LOGIN_MESSAGE=""
  LOGIN_STARTED_AT=""
  LOGIN_STARTED_EPOCH=0
  LOGIN_EXPIRES_AT=""
  LOGIN_EXPIRES_EPOCH=0
  LOGIN_TIMEOUT_S=0
  LOGIN_PID=0
  LOGIN_VALIDATED=0
  LOGIN_UPDATED_AT=""
}

# 读 login.json；不存在返回 1（状态保持 none）
# 有 jq 时一次调用取全部字段（轮询窗口内不能每条 key fork 一次 jq）；
# 没有 jq 时退回 jget（纯 awk/bash，功能不变）。
login_state_load() {
  local j
  login_state_reset
  [ -f "$ARGO_LOGIN_FILE" ] || return 1
  j=$(cat "$ARGO_LOGIN_FILE" 2>/dev/null) || return 1
  [ -n "$j" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    # 注意：TAB 在 bash 的 IFS 里属于“空白”，连续空字段会被折叠（项目里踩过）。
    # 这里用非空白的 \x1f 作分隔，空值才不会被后面的字段顶上来。
    IFS=$'\x1f' read -r LOGIN_STATE LOGIN_URL LOGIN_CERT LOGIN_ACCOUNT LOGIN_ZONE \
      LOGIN_REASON LOGIN_MESSAGE LOGIN_STARTED_AT LOGIN_STARTED_EPOCH \
      LOGIN_EXPIRES_AT LOGIN_EXPIRES_EPOCH LOGIN_TIMEOUT_S LOGIN_PID \
      LOGIN_VALIDATED LOGIN_UPDATED_AT <<<"$(printf '%s' "$j" | jq -r '
        [.state // "", .url // "", .cert // "", .account // "", .zone // "",
         .reason // "", .message // "", .started_at // "", (.started_epoch // 0),
         .expires_at // "", (.expires_epoch // 0), (.timeout_s // 0),
         (.pid // 0), (if .validated == true then 1 else 0 end),
         .updated_at // ""] | map(tostring) | join("\u001f")' 2>/dev/null)"
    [ -n "$LOGIN_STATE" ] || LOGIN_STATE="none"
    case "$LOGIN_STARTED_EPOCH" in ''|*[!0-9]*) LOGIN_STARTED_EPOCH=0 ;; esac
    case "$LOGIN_EXPIRES_EPOCH" in ''|*[!0-9]*) LOGIN_EXPIRES_EPOCH=0 ;; esac
    case "$LOGIN_TIMEOUT_S" in ''|*[!0-9]*) LOGIN_TIMEOUT_S=0 ;; esac
    case "$LOGIN_PID" in ''|*[!0-9]*) LOGIN_PID=0 ;; esac
    case "$LOGIN_VALIDATED" in 1) ;; *) LOGIN_VALIDATED=0 ;; esac
    return 0
  fi
  LOGIN_STATE=$(jget "$j" state)
  [ -n "$LOGIN_STATE" ] || LOGIN_STATE="none"
  LOGIN_URL=$(jget "$j" url)
  LOGIN_CERT=$(jget "$j" cert)
  LOGIN_ACCOUNT=$(jget "$j" account)
  LOGIN_ZONE=$(jget "$j" zone)
  LOGIN_REASON=$(jget "$j" reason)
  LOGIN_MESSAGE=$(jget "$j" message)
  LOGIN_STARTED_AT=$(jget "$j" started_at)
  LOGIN_STARTED_EPOCH=$(jget_num "$j" started_epoch)
  LOGIN_EXPIRES_AT=$(jget "$j" expires_at)
  LOGIN_EXPIRES_EPOCH=$(jget_num "$j" expires_epoch)
  LOGIN_TIMEOUT_S=$(jget_num "$j" timeout_s)
  LOGIN_PID=$(jget_num "$j" pid)
  LOGIN_VALIDATED=$(jget_bool "$j" validated)
  LOGIN_UPDATED_AT=$(jget "$j" updated_at)
  return 0
}

# 轮询只关心 state/url：一次调用取两个字段，避免整份状态解析拖慢“立刻返回”。
login_state_peek() {
  local j
  LOGIN_STATE="none"; LOGIN_URL=""
  [ -f "$ARGO_LOGIN_FILE" ] || return 1
  j=$(cat "$ARGO_LOGIN_FILE" 2>/dev/null) || return 1
  [ -n "$j" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    IFS=$'\x1f' read -r LOGIN_STATE LOGIN_URL <<<"$(printf '%s' "$j" | jq -r '[.state // "", .url // ""] | map(tostring) | join("\u001f")' 2>/dev/null)"
  else
    LOGIN_STATE=$(jget "$j" state)
    LOGIN_URL=$(jget "$j" url)
  fi
  [ -n "$LOGIN_STATE" ] || LOGIN_STATE="none"
  return 0
}

# 原子写状态文件（0600）。只写元数据，绝不写 cert 内容 / apiToken / tunnel token。
login_state_write() {
  local dir tmp now expires_in=0
  dir=${ARGO_LOGIN_FILE%/*}
  [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || return 1
  tmp="$ARGO_LOGIN_FILE.tmp.$$"
  now=$(argo_utc)
  if [ "$LOGIN_STATE" = "waiting" ] && argo_is_uint "$LOGIN_EXPIRES_EPOCH"; then
    local left=$((LOGIN_EXPIRES_EPOCH - $(argo_now)))
    [ "$left" -gt 0 ] && expires_in=$left
  fi
  printf '{"schema":1,"project":"argo","state":%s,"url":%s,"cert":%s,"account":%s,"zone":%s,"reason":%s,"message":%s,"started_at":%s,"started_epoch":%s,"updated_at":%s,"expires_at":%s,"expires_epoch":%s,"expires_in":%s,"timeout_s":%s,"pid":%s,"validated":%s}\n' \
    "$(jstr "$LOGIN_STATE")" "$(jstr_or_null "$LOGIN_URL")" \
    "$(jstr_or_null "$LOGIN_CERT")" "$(jstr_or_null "$LOGIN_ACCOUNT")" \
    "$(jstr_or_null "$LOGIN_ZONE")" "$(jstr_or_null "$LOGIN_REASON")" \
    "$(jstr_or_null "$LOGIN_MESSAGE")" "$(jstr_or_null "$LOGIN_STARTED_AT")" \
    "$(jnum "$LOGIN_STARTED_EPOCH")" "$(jstr "$now")" \
    "$(jstr_or_null "$LOGIN_EXPIRES_AT")" "$(jnum "$LOGIN_EXPIRES_EPOCH")" \
    "$(jnum "$expires_in")" "$(jnum "$LOGIN_TIMEOUT_S")" "$(jnum "$LOGIN_PID")" \
    "$(jbool "$LOGIN_VALIDATED")" >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$ARGO_LOGIN_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  chmod 0600 "$ARGO_LOGIN_FILE" 2>/dev/null || true
  LOGIN_UPDATED_AT="$now"
  return 0
}

# 从 cert.pem 的 ARGO TUNNEL TOKEN 里读出 accountID/zoneID。
# 只取这两个非敏感 ID，apiToken 只判断存在、不落变量、不打印。
login_cert_meta() {
  local cert="${1:-}" tok data
  LOGIN_CERT_ACCOUNT=""
  LOGIN_CERT_ZONE=""
  [ -n "$cert" ] && [ -s "$cert" ] || return 1
  tok=$(awk '/BEGIN ARGO TUNNEL TOKEN/{f=1;next} /END ARGO TUNNEL TOKEN/{f=0} f{print}' "$cert" 2>/dev/null | tr -d '\r\n')
  [ -n "$tok" ] || return 1
  data=$(printf '%s' "$tok" | base64 -d 2>/dev/null) || return 1
  data=$(printf '%s' "$data" | tr -d '\r\n')
  [ -n "$data" ] || return 1
  case "$data" in
    *'"apiToken"'*) ;;
    *) return 1 ;;
  esac
  LOGIN_CERT_ACCOUNT=$(printf '%s' "$data" | sed -n 's/.*"accountID"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  LOGIN_CERT_ZONE=$(printf '%s' "$data" | sed -n 's/.*"zoneID"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  [ -n "$LOGIN_CERT_ZONE" ] || return 1
  return 0
}

# 解析授权 zone 的域名（如 casmi.dpdns.org）：cert 里只有 zoneID，
# 用 cert 内 apiToken 查 Cloudflare API（token 只在函数内用、不打印/不落盘），
# 结果缓存到状态目录。供面板显示与子域名自动拼接（只填前缀即可）。
LOGIN_ZONE_NAME=""
login_zone_name() {
  local cert="${1:-$ARGO_LOGIN_CERT_DEFAULT}" cache tok data zid api resp name
  LOGIN_ZONE_NAME=""
  cache="$ARGO_STATE_BASE/zone_name"
  login_cert_meta "$cert" 2>/dev/null || return 1
  zid="$LOGIN_CERT_ZONE"
  if [ -s "$cache" ]; then
    local c_id c_name
    c_id=$(sed -n '1p' "$cache"); c_name=$(sed -n '2p' "$cache")
    if [ "$c_id" = "$zid" ] && [ -n "$c_name" ]; then LOGIN_ZONE_NAME="$c_name"; return 0; fi
  fi
  tok=$(awk '/BEGIN ARGO TUNNEL TOKEN/{f=1;next} /END ARGO TUNNEL TOKEN/{f=0} f{print}' "$cert" 2>/dev/null | tr -d '\r\n')
  data=$(printf '%s' "$tok" | base64 -d 2>/dev/null | tr -d '\r\n')
  api=$(printf '%s' "$data" | sed -n 's/.*"apiToken"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  [ -n "$api" ] || return 1
  resp=$(curl -fsS --connect-timeout 3 -m 6 -H "Authorization: Bearer $api" "https://api.cloudflare.com/client/v4/zones/$zid" 2>/dev/null) \
    || resp=$(curl -fsS --noproxy '*' --connect-timeout 3 -m 6 -H "Authorization: Bearer $api" "https://api.cloudflare.com/client/v4/zones/$zid" 2>/dev/null) \
    || return 1
  name=$(printf '%s' "$resp" | tr ',' '\n' | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  [ -n "$name" ] || return 1
  LOGIN_ZONE_NAME="$name"
  mkdir -p "$ARGO_STATE_BASE" 2>/dev/null && printf '%s\n%s\n' "$zid" "$name" > "$cache" 2>/dev/null && chmod 600 "$cache" 2>/dev/null
  return 0
}

# 证书是否是本次授权写出的（避免把上一轮旧 cert 当成本轮成功）
login_cert_fresh() {
  local cert="${1:-}" since="${2:-0}" mt=0
  [ -f "$cert" ] || return 1
  mt=$(stat -c %Y "$cert" 2>/dev/null || printf '0')
  argo_is_uint "$mt" || mt=0
  [ "$mt" -gt 0 ] || return 1
  if argo_is_uint "$since" && [ "$since" -gt 0 ]; then
    [ "$mt" -ge "$since" ] || return 1
  fi
  return 0
}

# 相对路径会随调用 cwd 变化；状态文件和状态查询需要稳定路径，这里统一转绝对。
login_abs_path() {
  local p="${1:-}"
  case "$p" in
    /*) printf '%s' "$p" ;;
    *)  printf '%s/%s' "$(pwd)" "$p" ;;
  esac
}

# 把 cloudflared 在临时 HOME 写出的 cert.pem 搬到目标位置（原子替换，0600）。
# 目标位置已有本次新证书（旧版 cloudflared 认 --origincert）时保留目标。
login_promote_cert() {
  local since="${1:-0}" target="${2:-}" tmp="${3:-}" tgt_tmp
  [ -n "$target" ] || return 1
  if [ -f "$target" ] && login_cert_meta "$target" && login_cert_fresh "$target" "$since"; then
    return 0
  fi
  if [ -n "$tmp" ] && [ -f "$tmp" ] && login_cert_meta "$tmp" && login_cert_fresh "$tmp" "$since"; then
    [ -d "${target%/*}" ] || mkdir -p "${target%/*}" 2>/dev/null || return 1
    tgt_tmp="$target.tmp.$$"
    cp -f "$tmp" "$tgt_tmp" 2>/dev/null || { rm -f "$tgt_tmp" 2>/dev/null; return 1; }
    chmod 0600 "$tgt_tmp" 2>/dev/null || true
    mv -f "$tgt_tmp" "$target" 2>/dev/null || { rm -f "$tgt_tmp" 2>/dev/null; return 1; }
    chmod 0600 "$target" 2>/dev/null || true
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  return 1
}

login_pid_is_worker() {
  local pid="${1:-}" cmd
  argo_is_uint "$pid" || return 1
  [ "$pid" -gt 0 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
  case "$cmd" in
    *login.sh*worker*) return 0 ;;
    *) return 1 ;;
  esac
}

# 统一给 cloudflared 管理命令加超时（防止网络卡死把 kctl 挂住）
login_cf_run() {
  local cert="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    TUNNEL_ORIGIN_CERT="$cert" timeout "$ARGO_CF_CMD_TIMEOUT" "$@"
  else
    TUNNEL_ORIGIN_CERT="$cert" "$@"
  fi
}

# 验证授权：cloudflared tunnel list 能用（不输出内容）
login_validate_list() {
  local bin="$1" cert="$2"
  printf '%s' "$cert" | grep -q '^/' || return 1
  login_cf_run "$cert" "$bin" tunnel --origincert "$cert" list >/dev/null 2>&1
}

login_find_tunnel_id() {
  local bin="$1" cert="$2" name="$3" out
  out=$(login_cf_run "$cert" "$bin" tunnel --origincert "$cert" list --name "$name" 2>/dev/null) || return 1
  printf '%s\n' "$out" | awk -v n="$name" 'NF>=2 && $2==n && $1 ~ /^[0-9A-Fa-f-]+$/ {print $1; exit}'
  return 0
}

login_url_extract() {
  local log="${1:-}"
  [ -f "$log" ] || return 0
  grep -o 'https://dash\.cloudflare\.com/argotunnel[^[:space:]]*' "$log" 2>/dev/null | head -n1
}

# 成功：cert 存在可解析 + tunnel list 通过 → done；否则 failed
login_mark_done() {
  local bin="$1" cert="$2"
  LOGIN_CERT="$cert"
  if ! login_cert_meta "$cert"; then
    LOGIN_STATE="failed"; LOGIN_REASON="CERT_INVALID"
    LOGIN_MESSAGE="cert.pem 不存在或不是有效的 Cloudflare 账号证书"
    LOGIN_VALIDATED=0; LOGIN_ACCOUNT=""; LOGIN_ZONE=""
    login_state_write
    return 1
  fi
  if ! login_validate_list "$bin" "$cert"; then
    LOGIN_STATE="failed"; LOGIN_REASON="CERT_VALIDATE_FAILED"
    LOGIN_MESSAGE="cert.pem 已写出，但 cloudflared tunnel list 验证失败（网络/证书无效）"
    LOGIN_VALIDATED=0; LOGIN_ACCOUNT=""; LOGIN_ZONE=""
    login_state_write
    return 1
  fi
  chmod 0600 "$cert" 2>/dev/null || true
  LOGIN_STATE="done"
  LOGIN_ACCOUNT="$LOGIN_CERT_ACCOUNT"
  LOGIN_ZONE="$LOGIN_CERT_ZONE"
  LOGIN_REASON=""
  LOGIN_MESSAGE="Cloudflare 网页授权完成"
  LOGIN_VALIDATED=1
  login_state_write
  return 0
}

login_mark_failed() {
  LOGIN_STATE="failed"
  LOGIN_REASON="${1:-LOGIN_FAILED}"
  LOGIN_MESSAGE="${2:-授权失败}"
  LOGIN_VALIDATED=0
  LOGIN_ACCOUNT=""
  LOGIN_ZONE=""
  login_state_write
}

login_mark_expired() {
  LOGIN_STATE="expired"
  LOGIN_REASON="${1:-LOGIN_TIMEOUT}"
  LOGIN_MESSAGE="${2:-授权超时，没有完成浏览器登录}"
  LOGIN_VALIDATED=0
  LOGIN_ACCOUNT=""
  LOGIN_ZONE=""
  login_state_write
}

# ------------------------------------------------------------
# 后台 worker（由 kctl 启动，独立进程；自身是 login.json 的唯一写者）
# ------------------------------------------------------------
login_worker() {
  local cert="${1:-}" timeout="${2:-$ARGO_LOGIN_DEFAULT_TIMEOUT}"
  local bin log cfpid="" rc=0 url start_epoch end_epoch now wrote_url=0 i=0
  local login_home="$ARGO_LOGIN_HOME" login_tmp="$ARGO_LOGIN_TMP_CERT"
  cfpid=""
  WORKER_LOGIN_HOME=""
  _login_worker_cleanup() {
    [ -n "${cfpid:-}" ] && kill -TERM "$cfpid" 2>/dev/null || true
    [ -n "${WORKER_LOGIN_HOME:-}" ] && rm -rf -- "$WORKER_LOGIN_HOME" 2>/dev/null || true
    exit 143
  }
  trap _login_worker_cleanup TERM INT

  login_state_reset
  LOGIN_STATE="waiting"
  LOGIN_CERT="$cert"
  start_epoch=$(argo_now)
  end_epoch=$((start_epoch + timeout))
  LOGIN_STARTED_EPOCH=$start_epoch
  LOGIN_EXPIRES_EPOCH=$end_epoch
  LOGIN_STARTED_AT=$(argo_utc)
  LOGIN_EXPIRES_AT=$(date -u -d "@$end_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || argo_utc)
  LOGIN_TIMEOUT_S="$timeout"
  LOGIN_PID=$$

  argo_dirs >/dev/null 2>&1 || true
  [ -d "${cert%/*}" ] || mkdir -p "${cert%/*}" 2>/dev/null || true
  rm -rf -- "$login_home" 2>/dev/null || true
  mkdir -p "$login_home" 2>/dev/null || true
  chmod 0700 "$login_home" 2>/dev/null || true
  WORKER_LOGIN_HOME="$login_home"
  log="$ARGO_LOGIN_LOG"
  : >"$log" 2>/dev/null || true
  chmod 0600 "$log" 2>/dev/null || true
  login_state_write

  bin=$(argo_cf_bin 2>/dev/null || printf '')
  if [ -z "$bin" ]; then
    login_mark_failed "UNSUPPORTED" "cloudflared 未安装（跑 install.sh --yes）"
    rm -rf -- "$login_home" 2>/dev/null || true
    WORKER_LOGIN_HOME=""
    return 3
  fi

  # 授权链接只会出现在 cloudflared 输出里；逐行轮询日志，拿到即写状态。
  # HOME= 临时目录：cloudflared 2026.12 的 login 把证书写在 ~/.cloudflared/cert.pem，
  # 不看 --origincert；隔离 HOME 后成功再搬到 --origincert 指定的位置。
  HOME="$login_home" TUNNEL_ORIGIN_CERT="$cert" "$bin" tunnel --origincert "$cert" login >>"$log" 2>&1 &
  cfpid=$!

  while kill -0 "$cfpid" 2>/dev/null; do
    if [ "$wrote_url" = "0" ] && [ -s "$log" ]; then
      url=$(login_url_extract "$log")
      if [ -n "$url" ]; then
        LOGIN_URL="$url"
        login_state_write
        wrote_url=1
      fi
    fi
    now=$(argo_now)
    if [ "$now" -ge "$end_epoch" ]; then
      kill -TERM "$cfpid" 2>/dev/null || true
      i=0
      while kill -0 "$cfpid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
      kill -KILL "$cfpid" 2>/dev/null || true
      wait "$cfpid" 2>/dev/null || true
      cfpid=""
      # 极端情况：回调刚好完成并写出新 cert → 按真实成功处理
      if login_promote_cert "$start_epoch" "$cert" "$login_tmp" && login_cert_meta "$cert"; then
        login_mark_done "$bin" "$cert"
        rm -rf -- "$login_home" 2>/dev/null || true
        WORKER_LOGIN_HOME=""
        [ "$LOGIN_STATE" = "done" ] && return 0
        return 1
      fi
      login_mark_expired "LOGIN_TIMEOUT" "授权超时（${timeout}s）：未完成浏览器登录，未写入 cert.pem"
      rm -rf -- "$login_home" 2>/dev/null || true
      WORKER_LOGIN_HOME=""
      return 6
    fi
    sleep 0.2
  done

  wait "$cfpid" 2>/dev/null; rc=$?
  cfpid=""
  if [ "$wrote_url" = "0" ]; then
    url=$(login_url_extract "$log")
    [ -n "$url" ] && LOGIN_URL="$url"
  fi
  if [ "$rc" != "0" ]; then
    login_mark_failed "CLOUDFLARED_FAILED" "cloudflared tunnel login 退出码 $rc"
    rm -rf -- "$login_home" 2>/dev/null || true
    WORKER_LOGIN_HOME=""
    return 1
  fi
  # 证书可能在临时 HOME（新版）或目标路径（旧版）；统一搬到目标并验证
  if ! login_promote_cert "$start_epoch" "$cert" "$login_tmp"; then
    login_mark_failed "CERT_NOT_CREATED" "cloudflared 退出成功但没有写出可用的 cert.pem"
    rm -rf -- "$login_home" 2>/dev/null || true
    WORKER_LOGIN_HOME=""
    return 1
  fi
  login_mark_done "$bin" "$cert"
  rc=$?
  rm -rf -- "$login_home" 2>/dev/null || true
  WORKER_LOGIN_HOME=""
  return "$rc"
}

# ------------------------------------------------------------
# 授权状态机
# ------------------------------------------------------------
login_lock() {
  mkdir -p "${ARGO_LOGIN_LOCK%/*}" 2>/dev/null || return 1
  eval "exec $LOGIN_LOCK_FD>\"\$ARGO_LOGIN_LOCK\"" 2>/dev/null || return 1
  flock -w 5 "$LOGIN_LOCK_FD" 2>/dev/null || return 1
  return 0
}

login_unlock() {
  flock -u "$LOGIN_LOCK_FD" 2>/dev/null || true
  eval "exec $LOGIN_LOCK_FD>&-" 2>/dev/null || true
}

login_result_from_state() {
  LOGIN_MSG="${LOGIN_MESSAGE:-}"
  case "$LOGIN_STATE" in
    waiting) LOGIN_CODE="OK"; LOGIN_RC=0; [ -n "$LOGIN_MSG" ] || LOGIN_MSG="等待浏览器授权" ;;
    done)    LOGIN_CODE="OK"; LOGIN_RC=0; [ -n "$LOGIN_MSG" ] || LOGIN_MSG="Cloudflare 已授权" ;;
    failed)
      LOGIN_CODE="LOGIN_FAILED"; LOGIN_RC=1
      case "$LOGIN_REASON" in
        UNSUPPORTED) LOGIN_CODE="UNSUPPORTED"; LOGIN_RC=3 ;;
        INVALID_ARGUMENT) LOGIN_CODE="INVALID_ARGUMENT"; LOGIN_RC=2 ;;
      esac
      [ -n "$LOGIN_MSG" ] || LOGIN_MSG="Cloudflare 授权失败"
      ;;
    expired) LOGIN_CODE="LOGIN_TIMEOUT"; LOGIN_RC=6; [ -n "$LOGIN_MSG" ] || LOGIN_MSG="Cloudflare 授权超时" ;;
    none)    LOGIN_CODE="NO_LOGIN"; LOGIN_RC=4; LOGIN_MSG="还没有 login 记录" ;;
    *)       LOGIN_CODE="LOGIN_FAILED"; LOGIN_RC=1 ;;
  esac
}

# 对 waiting 状态做对账：超时、worker 消失、worker 已写出新 cert 但没来得及改状态
# 返回 0=仍 waiting 或已转为 done/failed/expired；1=无法确定（保持 waiting）
login_reconcile_waiting() {
  local now bin
  now=$(argo_now)
  if [ "$LOGIN_EXPIRES_EPOCH" -gt 0 ] && [ "$now" -ge "$LOGIN_EXPIRES_EPOCH" ]; then
    if login_pid_is_worker "$LOGIN_PID"; then
      kill -TERM "$LOGIN_PID" 2>/dev/null || true
    fi
    bin=$(argo_cf_bin 2>/dev/null || printf '')
    if [ -n "$bin" ] && [ -n "$LOGIN_CERT" ] && \
       login_promote_cert "$LOGIN_STARTED_EPOCH" "$LOGIN_CERT" "$ARGO_LOGIN_TMP_CERT"; then
      login_mark_done "$bin" "$LOGIN_CERT"
      rm -rf -- "$ARGO_LOGIN_HOME" 2>/dev/null || true
      return 0
    fi
    login_mark_expired "LOGIN_TIMEOUT" "授权超时：未完成浏览器登录，未写入 cert.pem"
    rm -rf -- "$ARGO_LOGIN_HOME" 2>/dev/null || true
    return 0
  fi
  if login_pid_is_worker "$LOGIN_PID"; then
    return 0
  fi
  # worker 在超时前退出但没写终态：看看是否已经写出新证书
  bin=$(argo_cf_bin 2>/dev/null || printf '')
  if [ -n "$bin" ] && [ -n "$LOGIN_CERT" ] && \
     login_promote_cert "$LOGIN_STARTED_EPOCH" "$LOGIN_CERT" "$ARGO_LOGIN_TMP_CERT"; then
    login_mark_done "$bin" "$LOGIN_CERT"
    rm -rf -- "$ARGO_LOGIN_HOME" 2>/dev/null || true
    return 0
  fi
  login_mark_failed "WORKER_GONE" "后台授权进程已退出，但没有完成授权"
  rm -rf -- "$ARGO_LOGIN_HOME" 2>/dev/null || true
  return 0
}

login_wait_url() {
  local deadline now
  deadline=$(( $(argo_now) + ARGO_LOGIN_URL_WAIT ))
  while :; do
    login_state_peek || true
    case "$LOGIN_STATE" in
      waiting)
        [ -n "$LOGIN_URL" ] && return 0
        ;;
      done|failed|expired) return 0 ;;
    esac
    now=$(argo_now)
    [ "$now" -ge "$deadline" ] && return 1
    sleep 0.1
  done
}

login_spawn_worker() {
  local cert="$1" timeout="$2"
  : >>"$ARGO_LOGIN_WORKER_LOG" 2>/dev/null || true
  chmod 0600 "$ARGO_LOGIN_WORKER_LOG" 2>/dev/null || true
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup bash "$ARGO_CODE_DIR/lib/login.sh" worker --cert "$cert" --timeout "$timeout" \
      >>"$ARGO_LOGIN_WORKER_LOG" 2>&1 8>&- 9>&- &
  else
    nohup bash "$ARGO_CODE_DIR/lib/login.sh" worker --cert "$cert" --timeout "$timeout" \
      >>"$ARGO_LOGIN_WORKER_LOG" 2>&1 8>&- 9>&- &
  fi
  return 0
}

login_cmd_status() {
  if ! login_state_load; then
    login_state_reset
    login_result_from_state
    return 0
  fi
  if [ "$LOGIN_STATE" = "waiting" ]; then
    login_reconcile_waiting
  fi
  login_result_from_state
  return 0
}

login_cmd_start() {
  local cert="${1:-}" timeout="${2:-$ARGO_LOGIN_DEFAULT_TIMEOUT}" force="${3:-0}"
  local bin
  if [ -z "$cert" ]; then cert="$ARGO_LOGIN_CERT_DEFAULT"; fi
  # systemd/PCC 子进程可能没有 HOME（set -u 下 $(HOME) 会直接 unbound）；
  # 没有 HOME 时不要展开 ~，交给 login_abs_path 按当前目录解析。
  if [ -n "${HOME:-}" ]; then cert="${cert/#\~/$HOME}"; fi
  cert=$(login_abs_path "$cert")

  login_ensure_dirs || { login_mark_failed "STATE_DIR_UNAVAILABLE" "无法创建状态目录"; login_result_from_state; return "$LOGIN_RC"; }
  login_lock || {
    login_state_load || true
    login_result_from_state
    LOGIN_CODE="LOCK_BUSY"; LOGIN_RC=3; LOGIN_MSG="另一个 login 操作正在进行"
    return 3
  }

  # 1) 已有 waiting：默认复用旧 worker；--force 则结束旧 worker 后重开
  if login_state_load; then
    if [ "$LOGIN_STATE" = "waiting" ]; then
      if [ "$force" != "1" ]; then
        if login_pid_is_worker "$LOGIN_PID"; then
          login_wait_url || true
        else
          login_reconcile_waiting
        fi
        login_state_load || true
        login_unlock
        login_result_from_state
        return "$LOGIN_RC"
      fi
      # --force：先停掉正在等待的旧 worker（旧 cert 保留，新登录成功后覆盖）
      if login_pid_is_worker "$LOGIN_PID"; then
        kill -TERM "$LOGIN_PID" 2>/dev/null || true
        local _i=0
        while kill -0 "$LOGIN_PID" 2>/dev/null && [ "$_i" -lt 20 ]; do sleep 0.1; _i=$((_i + 1)); done
      fi
      rm -f "$ARGO_LOGIN_FILE" 2>/dev/null || true
      login_state_reset
    fi
  fi

  bin=$(argo_cf_bin 2>/dev/null || printf '')
  if [ -z "$bin" ]; then
    login_mark_failed "UNSUPPORTED" "cloudflared 未安装（跑 install.sh --yes）"
    login_unlock
    login_result_from_state
    return "$LOGIN_RC"
  fi

  # 2) 已授权（cert 存在可解析）且没强制重登：
  #    - 状态已是 done 且 validated：直接复用（不再联网 list，避免网络抖动把授权打成 failed）
  #    - 否则用 cert 验证一次 tunnel list 后标 done
  if [ "$force" != "1" ] && [ -f "$cert" ] && login_cert_meta "$cert"; then
    if [ "$LOGIN_STATE" = "done" ] && [ "$LOGIN_VALIDATED" = "1" ] && [ "$LOGIN_CERT" = "$cert" ]; then
      LOGIN_ACCOUNT="$LOGIN_CERT_ACCOUNT"; LOGIN_ZONE="$LOGIN_CERT_ZONE"
      login_unlock
      login_result_from_state
      return "$LOGIN_RC"
    fi
    if login_mark_done "$bin" "$cert"; then
      login_unlock
      login_result_from_state
      return "$LOGIN_RC"
    fi
    login_unlock
    login_result_from_state
    return "$LOGIN_RC"
  fi

  # 3) 启动新的后台授权
  login_state_reset
  rm -f "$ARGO_LOGIN_FILE" 2>/dev/null || true
  rm -rf -- "$ARGO_LOGIN_HOME" 2>/dev/null || true
  [ -d "${cert%/*}" ] || mkdir -p "${cert%/*}" 2>/dev/null || true
  login_state_load || true  # 确保后续读到的 none
  login_spawn_worker "$cert" "$timeout"
  if ! login_wait_url; then
    login_state_load || true
    if [ "$LOGIN_STATE" = "waiting" ] || [ "$LOGIN_STATE" = "none" ]; then
      if login_pid_is_worker "${LOGIN_PID:-0}"; then
        kill -TERM "$LOGIN_PID" 2>/dev/null || true
      fi
      # 保留已有字段最小化，写 failed + 原因
      LOGIN_STATE="failed"; LOGIN_REASON="URL_TIMEOUT"
      LOGIN_MESSAGE="cloudflared ${ARGO_LOGIN_URL_WAIT}s 内没有打印授权链接"
      LOGIN_VALIDATED=0; LOGIN_ACCOUNT=""; LOGIN_ZONE=""
      if [ -z "$LOGIN_CERT" ]; then LOGIN_CERT="$cert"; fi
      login_state_write
    fi
  fi
  login_state_load || true
  login_unlock
  login_result_from_state
  return "$LOGIN_RC"
}

# kctl 命令入口：login_cmd <status 0|1> <cert> <timeout> <force>
login_cmd() {
  local status="${1:-0}" cert="${2:-}" timeout="${3:-$ARGO_LOGIN_DEFAULT_TIMEOUT}" force="${4:-0}"
  ARGO_OUT_DATA="{}"
  LOGIN_CODE="OK"; LOGIN_MSG=""; LOGIN_RC=0
  if [ "$status" = "1" ]; then
    login_cmd_status
  else
    login_cmd_start "$cert" "$timeout" "$force"
  fi
  return "$LOGIN_RC"
}

login_data_json() {
  local cert="${LOGIN_CERT:-$ARGO_LOGIN_CERT_DEFAULT}" left=0
  if [ "$LOGIN_STATE" = "waiting" ] && argo_is_uint "$LOGIN_EXPIRES_EPOCH"; then
    left=$((LOGIN_EXPIRES_EPOCH - $(argo_now)))
    [ "$left" -gt 0 ] || left=0
  fi
  [ "$LOGIN_STATE" = "done" ] && { login_zone_name "$cert" 2>/dev/null || true; }
  printf '{"state":%s,"url":%s,"cert":%s,"account":%s,"zone":%s,"zone_name":%s,"reason":%s,"message":%s,"started_at":%s,"expires_at":%s,"expires_in":%s,"timeout_s":%s,"pid":%s,"validated":%s}' \
    "$(jstr "${LOGIN_STATE:-none}")" "$(jstr_or_null "$LOGIN_URL")" \
    "$(jstr_or_null "$cert")" "$(jstr_or_null "$LOGIN_ACCOUNT")" \
    "$(jstr_or_null "$LOGIN_ZONE")" "$(jstr_or_null "$LOGIN_ZONE_NAME")" "$(jstr_or_null "$LOGIN_REASON")" \
    "$(jstr_or_null "$LOGIN_MESSAGE")" "$(jstr_or_null "$LOGIN_STARTED_AT")" \
    "$(jstr_or_null "$LOGIN_EXPIRES_AT")" "$(jnum "$left")" \
    "$(jnum "$LOGIN_TIMEOUT_S")" "$(jnum "$LOGIN_PID")" "$(jbool "$LOGIN_VALIDATED")"
}

# ------------------------------------------------------------
# tunnel create：用本地 cert.pem 创建 named 隧道 + DNS 路由 + 本地配置
# ------------------------------------------------------------
# 入参：name host cert origin_port origin_proto origin_host overwrite_dns
# 调用前 kctl 已经 scope_for_name / argo_dirs / argo_lock。
tunnel_create_local() {
  local name="$1" host="$2" cert="${3:-}" op="${4:-}" oproto="${5:-}" ohost="${6:-}" overwrite="${7:-0}"
  local bin tid="" creds="" reused=0 created=0 token_fallback=0 tmp out rc dns_rc acct zone
  ARGO_OUT_DATA="{}"

  bin=$(argo_cf_bin 2>/dev/null || printf '')
  if [ -z "$bin" ]; then
    ARGO_OUT_DATA="{\"created\":false,\"reused\":false,\"reason\":\"UNSUPPORTED\"}"
    return 3
  fi
  cert="${cert:-$ARGO_LOGIN_CERT_DEFAULT}"
  if [ -n "${HOME:-}" ]; then cert="${cert/#\~/$HOME}"; fi
  cert=$(login_abs_path "$cert")
  if [ ! -s "$cert" ]; then
    ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"NOT_LOGGED_IN","cert":%s,"message":"还没有 cert.pem，先跑 kctl.sh tunnel login"}' "$(jstr "$cert")")
    return 2
  fi
  if ! login_cert_meta "$cert"; then
    ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"CERT_INVALID","cert":%s,"message":"cert.pem 不是有效的 Cloudflare 账号证书"}' "$(jstr "$cert")")
    return 2
  fi
  acct="$LOGIN_CERT_ACCOUNT"; zone="$LOGIN_CERT_ZONE"
  # 子域名自动拼接：只填前缀（如 app）时自动补授权 zone 域名 → app.<zone>
  case "$host" in
    *.*) ;;
    *) if login_zone_name "$cert"; then host="$host.$LOGIN_ZONE_NAME"; fi ;;
  esac

  op="${op:-$(conf_get ORIGIN_PORT "$(conf_get PORT "$ARGO_DEF_PORT")")}"
  argo_valid_port "$op" || {
    ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"INVALID_ARGUMENT","field":"origin_port","value":%s}' "$(jstr "$op")")
    return 2
  }
  oproto="${oproto:-$(conf_get ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")}"
  case "$oproto" in http|https) ;; *)
    ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"INVALID_ARGUMENT","field":"origin_proto","value":%s}' "$(jstr "$oproto")")
    return 2 ;;
  esac
  ohost="${ohost:-$(conf_get ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")}"
  case "$ohost" in *[[:space:]]*)
    ARGO_OUT_DATA='{"created":false,"reused":false,"reason":"INVALID_ARGUMENT","field":"origin_host"}'
    return 2 ;;
  esac

  # 1) 同名隧道已存在就复用；否则 create 并落 credentials（UUID.json，0600）
  if ! tid=$(login_find_tunnel_id "$bin" "$cert" "$name"); then
    ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"TUNNEL_LIST_FAILED","cert":%s,"message":"cloudflared tunnel list 失败（证书无效/网络不可达）"}' "$(jstr "$cert")")
    return 1
  fi
  if [ -n "$tid" ]; then
    reused=1
    local c store_creds
    store_creds=$(conf_get CREDS "")
    for c in "$store_creds" "$ARGO_ETC/$tid.json"; do
      if [ -n "$c" ] && [ -f "$c" ]; then creds="$c"; break; fi
    done
    if [ -z "$creds" ]; then
      # 隧道在 Cloudflare 侧已存在、本地却没有 credentials：只能取 token
      # （token 只进 0600 的 token.env，不进 argv/回执/日志）
      if out=$(login_cf_run "$cert" "$bin" tunnel --origincert "$cert" token "$name" 2>/dev/null) && [ -n "$out" ]; then
        if token_save "$out" 2>/dev/null; then
          token_fallback=1
          creds=""
        else
          ARGO_OUT_DATA=$(printf '{"created":false,"reused":true,"tunnel_id":%s,"reason":"TOKEN_SAVE_FAILED"}' "$(jstr "$tid")")
          return 1
        fi
      else
        ARGO_OUT_DATA=$(printf '{"created":false,"reused":true,"tunnel_id":%s,"reason":"NO_CREDENTIALS","message":"同名隧道已存在，但本地没有 credentials；取 token 也失败"}' "$(jstr "$tid")")
        return 1
      fi
    fi
  else
    mkdir -p "$ARGO_ETC" 2>/dev/null || {
      ARGO_OUT_DATA='{"created":false,"reused":false,"reason":"STATE_DIR_UNAVAILABLE"}'
      return 1
    }
    tmp="$ARGO_ETC/.create.$$.json"
    rm -f "$tmp" 2>/dev/null || true
    out=$(login_cf_run "$cert" "$bin" tunnel --origincert "$cert" create --credentials-file "$tmp" "$name" 2>&1); rc=$?
    if [ "$rc" != "0" ]; then
      rm -f "$tmp" 2>/dev/null || true
      ARGO_OUT_DATA=$(printf '{"created":false,"reused":false,"reason":"CREATE_FAILED","cert":%s,"message":"cloudflared tunnel create 失败（退出码 %s）"}' "$(jstr "$cert")" "$(jstr "$rc")")
      return 1
    fi
    tid=$(sed -n 's/.*"TunnelID"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tmp" 2>/dev/null | head -n1)
    if [ -z "$tid" ]; then
      tid=$(login_find_tunnel_id "$bin" "$cert" "$name" 2>/dev/null || true)
    fi
    if [ -z "$tid" ]; then
      rm -f "$tmp" 2>/dev/null || true
      ARGO_OUT_DATA='{"created":false,"reused":false,"reason":"TUNNEL_ID_MISSING"}'
      return 1
    fi
    creds="$ARGO_ETC/$tid.json"
    mv -f "$tmp" "$creds" 2>/dev/null || {
      rm -f "$tmp" 2>/dev/null || true
      ARGO_OUT_DATA='{"created":false,"reused":false,"reason":"CREDENTIALS_WRITE_FAILED"}'
      return 1
    }
    chmod 0600 "$creds" 2>/dev/null || true
    created=1
  fi

  # 2) DNS CNAME：同名已指向本隧道时 cloudflared 会成功返回 "already configured"（幂等）
  dns_rc=0
  if [ "$overwrite" = "1" ]; then
    login_cf_run "$cert" "$bin" tunnel --origincert "$cert" route dns --overwrite-dns "$name" "$host" >/dev/null 2>&1 || dns_rc=$?
  else
    login_cf_run "$cert" "$bin" tunnel --origincert "$cert" route dns "$name" "$host" >/dev/null 2>&1 || dns_rc=$?
  fi
  if [ "$dns_rc" != "0" ]; then
    ARGO_OUT_DATA=$(printf '{"created":%s,"reused":%s,"tunnel_id":%s,"hostname":%s,"reason":"DNS_ROUTE_FAILED","message":"cloudflared tunnel route dns 失败（退出码 %s；域名可能已被其它记录占用，可用 --overwrite-dns）"}' \
      "$(jbool "$created")" "$(jbool "$reused")" "$(jstr "$tid")" "$(jstr "$host")" "$(jstr "$dns_rc")")
    return 1
  fi

  # 3) 本地配置：mode=named + credentials + domain + origin + ingress
  conf_set MODE named
  conf_set TUNNEL_ID "$tid"
  conf_set CREDS "$creds"
  conf_set DOMAIN "$host"
  conf_set PORT "$op"
  conf_set ORIGIN_PORT "$op"
  conf_set ORIGIN_PROTO "$oproto"
  conf_set ORIGIN_HOST "$ohost"
  conf_set ORIGIN_EXPLICIT 1
  if [ "$token_fallback" = "1" ]; then
    conf_set TOKEN_STORED 1
  else
    token_clear
    conf_set TOKEN_STORED 0
  fi

  local rce=0
  ROUTE_ERR=""
  route_add_core "$host" "/" "$op" "$oproto" "$ohost" "" "" "$name" || rce=$?
  if [ "$rce" != "0" ]; then
    ARGO_OUT_DATA=$(printf '{"created":%s,"reused":%s,"tunnel_id":%s,"hostname":%s,"reason":"ROUTE_FAILED","route_reason":%s}' \
      "$(jbool "$created")" "$(jbool "$reused")" "$(jstr "$tid")" "$(jstr "$host")" "$(jstr "${ROUTE_ERR:-UNKNOWN}")")
    [ "$rce" = "2" ] && return 2
    return 1
  fi
  argo_tunnels_index_write >/dev/null 2>&1 || true

  ARGO_OUT_DATA=$(printf '{"created":%s,"reused":%s,"name":%s,"tunnel_id":%s,"hostname":%s,"cert":%s,"creds":%s,"token_fallback":%s,"account":%s,"zone":%s,"origin":{"port":%s,"proto":%s,"host":%s},"config":%s,"ingress":%s,"route":true}' \
    "$(jbool "$created")" "$(jbool "$reused")" "$(jstr "$name")" "$(jstr "$tid")" \
    "$(jstr "$host")" "$(jstr "$cert")" "$(jstr_or_null "$creds")" "$(jbool "$token_fallback")" \
    "$(jstr_or_null "$acct")" "$(jstr_or_null "$zone")" \
    "$(jnum "$op")" "$(jstr "$oproto")" "$(jstr "$ohost")" \
    "$(jstr "$ARGO_CONF")" "$(jstr "$ARGO_INGRESS_FILE")")
  return 0
}

# ------------------------------------------------------------
# worker 直接执行入口（sourced 时不会跑）
# ------------------------------------------------------------
login__main() {
  local mode="${1:-}"; shift || true
  case "$mode" in
    worker)
      local cert="" timeout="$ARGO_LOGIN_DEFAULT_TIMEOUT"
      while [ $# -gt 0 ]; do
        case "$1" in
          --cert) cert="${2:-}"; shift 2 ;;
          --timeout) timeout="${2:-}"; shift 2 ;;
          *) shift ;;
        esac
      done
      login_worker "$cert" "$timeout"
      exit $?
      ;;
    *) exit 2 ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  login__main "$@"
fi

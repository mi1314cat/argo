#!/usr/bin/env bash
# lib/common.sh —— Argo 公共基础设施：路径 / 配置 / 状态 / 锁 / 日志
#
# 设计约束（对应 PCC 契约 ARGO-NEW-PROJECT-CONTRACT.md）：
#   1. 本库只做"机器事实"的读写，不 printf 任何 JSON 信封（信封在 lib/json.sh）；
#   2. 不持有 token 明文到日志；token 只落 $ARGO_TOKEN_ENV(0600) 或 systemd EnvironmentFile；
#   3. 所有路径可被环境变量覆盖，便于测试与 PCC 侧隔离部署。

ARGO_PROJECT="argo"
ARGO_SCHEMA=1
ARGO_VERSION="0.3.0"

# ---- 退出码（契约 §2） ----
ARGO_E_OK=0
ARGO_E_INTERNAL=1
ARGO_E_ARG=2
ARGO_E_UNSUPPORTED=3
ARGO_E_TIMEOUT=6

# ---- 代码根：kctl.sh 所在目录 ----
ARGO_CODE_DIR="${ARGO_CODE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# ---- 安装根 / 配置 / 状态 ----
# 统一布局（/root/catmi 方案）：默认根 CATMI_ROOT=/root/catmi，
# 本项目全部落在 $CATMI_ROOT/argo/{代码,etc,state}；systemd 单元仍在
# /etc/systemd/system。旧路径 /opt/argo、/etc/argo、/var/lib/argo 由
# install.sh 迁移后留软链兼容（cert/token/login 原样搬移，不丢登录态）。
# 覆盖优先级：ARGO_PREFIX/ARGO_ETC_DIR/ARGO_STATE_DIR > CATMI_ROOT > 默认。
CATMI_ROOT="${CATMI_ROOT:-/root/catmi}"
ARGO_PREFIX="${ARGO_PREFIX:-$CATMI_ROOT/argo}"
# BASE = 全局根（links、隧道注册表都挂在这里）
ARGO_ETC_BASE="${ARGO_ETC_DIR:-$ARGO_PREFIX/etc}"
ARGO_STATE_BASE="${ARGO_STATE_DIR:-$ARGO_PREFIX/state}"
# 旧布局路径（迁移源 + 软链兼容点；测试可覆盖到临时树）
ARGO_LEGACY_PREFIX="${ARGO_LEGACY_PREFIX:-/opt/argo}"
ARGO_LEGACY_ETC="${ARGO_LEGACY_ETC:-/etc/argo}"
ARGO_LEGACY_STATE="${ARGO_LEGACY_STATE:-/var/lib/argo}"

# ---- 多隧道作用域（见 handoff/design-2026-12-09/ARGO-MULTI-TUNNEL.md） ----
# 默认隧道（name=default）沿用旧的扁平路径，旧调用方/旧状态目录 100% 兼容；
# 命名隧道各自独立：$ARGO_STATE_BASE/tunnels/<name>/、$ARGO_ETC_BASE/tunnels/<name>/，
# 因此一个名字 = 一个 state 目录 = 一个 cloudflared 进程（模型②），
# 而单条隧道内部仍用多条 ingress 承载多个 hostname（模型①，默认）。
ARGO_TUNNEL_NAME="${ARGO_TUNNEL_NAME:-default}"
ARGO_TUNNELS_DIR="$ARGO_STATE_BASE/tunnels"
ARGO_TUNNELS_INDEX="$ARGO_STATE_BASE/subscription/tunnels.json"
# 挂载关系（跨隧道）：links.list 是内部真源，links.json 是原子物化的对外视图
ARGO_LINKS_LIST="$ARGO_STATE_BASE/links.list"
ARGO_LINKS_FILE="$ARGO_STATE_BASE/links.json"

ARGO_ETC="$ARGO_ETC_BASE"
ARGO_STATE="$ARGO_STATE_BASE"

ARGO_CONF="${ARGO_CONF_FILE:-$ARGO_ETC/argo.conf}"
ARGO_TOKEN_ENV="${ARGO_TOKEN_ENV_FILE:-$ARGO_ETC/token.env}"

# ---- systemd 单元名（可用环境变量改名，便于多实例/测试） ----
# ARGO_SYSTEMD_DIR = 单元目录（默认 /etc/systemd/system；install.sh 与测试可覆盖，
# 这样"装到临时树里"的单元也能被 kctl 认出来，而不是永远认为"没装单元"）
ARGO_SYSTEMD_DIR="${ARGO_SYSTEMD_DIR:-/etc/systemd/system}"
ARGO_UNIT="${ARGO_UNIT_NAME:-argo-tunnel.service}"
ARGO_HEALTH_SVC="${ARGO_HEALTH_SVC_NAME:-argo-health.service}"
ARGO_HEALTH_TIMER="${ARGO_HEALTH_TIMER_NAME:-argo-health.timer}"

# ---- 派生文件 ----
ARGO_STATE_FILE="$ARGO_STATE/state.env"
ARGO_BACKOFF_FILE="$ARGO_STATE/backoff.env"
ARGO_JOURNAL="$ARGO_STATE/journal.jsonl"
ARGO_CF_LOG="$ARGO_STATE/cloudflared.log"
ARGO_SUP_LOG="$ARGO_STATE/supervisor.log"
ARGO_PID_FILE="$ARGO_STATE/supervisor.pid"
ARGO_LOCK_FILE="$ARGO_STATE/lock"
ARGO_SUB_DIR="$ARGO_STATE/subscription"
ARGO_SUB_FILE="$ARGO_SUB_DIR/argo-domain.json"
ARGO_SUB_PREV="$ARGO_SUB_DIR/argo-domain.json.prev"

# ---- 入口层：内核入站（origin）与节点回写 ----
ARGO_ATTACH_FILE="$ARGO_STATE/attachments.list"
# 附件表：node<TAB>project<TAB>server<TAB>sni<TAB>port<TAB>synced_domain（每行一个已挂载节点）

# ---- ingress 路由（模型①：一条隧道多条 hostname → 本地端口） ----
ARGO_ROUTES_FILE="$ARGO_STATE/routes.list"
# 路由表：host<TAB>path<TAB>origin_port<TAB>origin_proto<TAB>origin_host<TAB>static_dir<TAB>static_port<TAB>updated_at
ARGO_INGRESS_FILE="$ARGO_ETC/ingress.yml"   # 由 routes.list 生成，argo-run 用 --config 读它

ARGO_JOURNAL_KEEP="${ARGO_JOURNAL_KEEP:-200}"
# 日志回看（kctl.sh logs）：默认 40 行、上限 200 行。
# 上限的意义：面板/脚本一次别把 5MB 日志全拖进终端，PCC 也不会一次吃满内存。
ARGO_LOG_DEFAULT_LINES="${ARGO_LOG_DEFAULT_LINES:-40}"
ARGO_LOG_MAX_LINES="${ARGO_LOG_MAX_LINES:-200}"

# ---- 运行时默认值（可被 argo.conf 覆盖） ----
ARGO_DEF_PORT="8080"
ARGO_DEF_PROTOCOL="http2"
ARGO_DEF_PROBE_PATH="/"
ARGO_DEF_SYNC_TARGET="pcc-subscription"
# origin = 内核入站（cloudflared 要连的本地 HTTP/WS 服务）
ARGO_DEF_ORIGIN_PROTO="http"
ARGO_DEF_ORIGIN_HOST="127.0.0.1"
ARGO_DEF_ATTACH_PORT="443"
# 内核 set-endpoint 契约调用的超时（秒）
ARGO_KERNEL_TIMEOUT="${ARGO_KERNEL_TIMEOUT:-20}"

export ARGO_PROJECT ARGO_SCHEMA ARGO_VERSION CATMI_ROOT ARGO_PREFIX ARGO_ETC ARGO_STATE \
       ARGO_LEGACY_PREFIX ARGO_LEGACY_ETC ARGO_LEGACY_STATE \
       ARGO_ETC_BASE ARGO_STATE_BASE ARGO_TUNNEL_NAME ARGO_TUNNELS_DIR ARGO_TUNNELS_INDEX \
       ARGO_LINKS_LIST ARGO_LINKS_FILE ARGO_ROUTES_FILE ARGO_INGRESS_FILE \
       ARGO_CONF ARGO_TOKEN_ENV ARGO_UNIT ARGO_HEALTH_SVC ARGO_HEALTH_TIMER ARGO_SYSTEMD_DIR \
       ARGO_STATE_FILE ARGO_BACKOFF_FILE ARGO_JOURNAL ARGO_CF_LOG ARGO_SUP_LOG \
       ARGO_PID_FILE ARGO_LOCK_FILE ARGO_SUB_DIR ARGO_SUB_FILE ARGO_SUB_PREV \
       ARGO_ATTACH_FILE ARGO_JOURNAL_KEEP ARGO_KERNEL_TIMEOUT \
       ARGO_LOG_DEFAULT_LINES ARGO_LOG_MAX_LINES

# ============================================================
# 作用域：把"当前隧道"的所有路径一次性算好（kctl / run.sh / supervise.sh 共用）
#   argo_scope_apply <name>   —— name=default 时等于旧路径
# 注意：必须在读取 conf/state 之前调用；supervise.sh 与 run.sh 会从环境变量
#       ARGO_TUNNEL_NAME 继承作用域，因此子进程不需要再传一堆路径。
# ============================================================
argo_scope_apply() {
  local name="${1:-default}"
  [ -n "$name" ] || name="default"
  ARGO_TUNNEL_NAME="$name"
  if [ "$name" = "default" ]; then
    ARGO_STATE="$ARGO_STATE_BASE"
    ARGO_ETC="$ARGO_ETC_BASE"
    ARGO_UNIT="${ARGO_UNIT_NAME:-argo-tunnel.service}"
    ARGO_HEALTH_SVC="${ARGO_HEALTH_SVC_NAME:-argo-health.service}"
    ARGO_HEALTH_TIMER="${ARGO_HEALTH_TIMER_NAME:-argo-health.timer}"
  else
    ARGO_STATE="$ARGO_STATE_BASE/tunnels/$name"
    ARGO_ETC="$ARGO_ETC_BASE/tunnels/$name"
    ARGO_UNIT="argo-tunnel@${name}.service"
    ARGO_HEALTH_SVC="argo-health@${name}.service"
    ARGO_HEALTH_TIMER="argo-health@${name}.timer"
  fi
  ARGO_CONF="$ARGO_ETC/argo.conf"
  ARGO_TOKEN_ENV="$ARGO_ETC/token.env"
  ARGO_STATE_FILE="$ARGO_STATE/state.env"
  ARGO_BACKOFF_FILE="$ARGO_STATE/backoff.env"
  ARGO_JOURNAL="$ARGO_STATE/journal.jsonl"
  ARGO_CF_LOG="$ARGO_STATE/cloudflared.log"
  ARGO_SUP_LOG="$ARGO_STATE/supervisor.log"
  ARGO_PID_FILE="$ARGO_STATE/supervisor.pid"
  ARGO_LOCK_FILE="$ARGO_STATE/lock"
  ARGO_SUB_DIR="$ARGO_STATE/subscription"
  ARGO_SUB_FILE="$ARGO_SUB_DIR/argo-domain.json"
  ARGO_SUB_PREV="$ARGO_SUB_DIR/argo-domain.json.prev"
  ARGO_ATTACH_FILE="$ARGO_STATE/attachments.list"
  ARGO_ROUTES_FILE="$ARGO_STATE/routes.list"
  ARGO_INGRESS_FILE="$ARGO_ETC/ingress.yml"
  export ARGO_TUNNEL_NAME ARGO_STATE ARGO_ETC ARGO_UNIT ARGO_HEALTH_SVC ARGO_HEALTH_TIMER \
         ARGO_CONF ARGO_TOKEN_ENV ARGO_STATE_FILE ARGO_BACKOFF_FILE ARGO_JOURNAL ARGO_CF_LOG \
         ARGO_SUP_LOG ARGO_PID_FILE ARGO_LOCK_FILE ARGO_SUB_DIR ARGO_SUB_FILE ARGO_SUB_PREV \
         ARGO_ATTACH_FILE ARGO_ROUTES_FILE ARGO_INGRESS_FILE
}

argo_scope_apply "${ARGO_TUNNEL_NAME}"

# ============================================================
# 目录
# ============================================================
argo_dirs() {
  local d
  for d in "$ARGO_STATE" "$ARGO_STATE/subscription" "$ARGO_STATE/run" "$ARGO_ETC"; do
    [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || return 1
  done
  # 配置含凭据路径，状态含日志：都不给 group/other 读
  chmod 0750 "$ARGO_STATE" "$ARGO_ETC" 2>/dev/null || true
  chmod 0750 "$ARGO_STATE/subscription" "$ARGO_STATE/run" 2>/dev/null || true
  return 0
}

# ============================================================
# 日志（仅本地排障；契约要求的结构化事件走 journal）
# ============================================================
argo_log() {
  local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '%s [%s] %s\n' "$ts" "${ARGO_LOG_TAG:-kctl}" "$*" >>"$ARGO_STATE/kctl.log" 2>/dev/null || true
}

argo_warn() { printf 'argo: %s\n' "$*" >&2; }

# ============================================================
# 键值配置读写（不 source 用户可编辑文件，避免 eval 注入）
# ============================================================
# argo_kv_get <file> <key> [default]
argo_kv_get() {
  local file="$1" key="$2" def="${3:-}" line val="" stripped
  [ -f "$file" ] || { printf '%s' "$def"; return 0; }
  # 纯 bash 逐行读（不 fork grep/tail）：这些键每次命令要读十几次
  while IFS= read -r line || [ -n "$line" ]; do
    stripped=${line#"${line%%[![:space:]]*}"}
    case "$stripped" in
      "$key="*) val=${stripped#*=} ;;
    esac
  done <"$file"
  [ -n "$val" ] || { printf '%s' "$def"; return 0; }
  val=${val%$'\r'}
  case "$val" in
    \"*\") val=${val#\"}; val=${val%\"} ;;
    \'*\') val=${val#\'}; val=${val%\'} ;;
  esac
  printf '%s' "${val:-$def}"
}

# 哪些写入真的需要串行化？
#   * 只有 state 目录里的文件有第二个写者（lib/supervise.sh 守护进程）；
#   * 守护进程没在跑时不会有并发，直接跳过 flock（flock 在受限环境里很贵，
#     而 start/sync 每次要写几十个键）。
#   ARGO_KV_LOCK=always|off 可强制开关（测试/排障用）。
argo_kv_needs_lock() {
  local file="${1:-}" pid
  case "${ARGO_KV_LOCK:-auto}" in
    off) return 1 ;;
    always) return 0 ;;
  esac
  case "$file" in "$ARGO_STATE"/*) ;; *) return 1 ;; esac
  [ -f "$ARGO_PID_FILE" ] || return 1
  pid=$(tr -dc '0-9' <"$ARGO_PID_FILE" 2>/dev/null)
  argo_is_uint "$pid" && [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null
}

# argo_kv_set <file> <key> <value> [mode]  —— 原子写，保留其它键
# 并发：守护进程（supervise.sh）与 kctl 会同时写同一个 state.env。
# 读-改-写不加锁会**丢更新**（实测 DOMAIN_CURRENT/CF_PID 被覆盖掉，域名看起来是空的）。
# 这里用文件锁串行化（flock 走 fd，不 fork 子进程）。
argo_kv_set() {
  local file="$1" key="$2" val="$3" mode="${4:-0600}"
  local tmp dir line _lfd=0
  dir=${file%/*}
  [ -d "$dir" ] || mkdir -p "$dir" || return 1
  # 注意：不要写成 `exec {fd}>… 2>/dev/null` —— exec 的纯重定向会**永久**
  # 改掉本进程的 stderr（实测把后续所有诊断都吞掉了）。这里用组重定向包一层。
  if argo_kv_needs_lock "$file"; then
    { exec {_lfd}>"$file.lock"; } 2>/dev/null || _lfd=0
    if [ "$_lfd" -gt 0 ]; then flock "$_lfd" 2>/dev/null || true; fi
  fi
  tmp="$file.tmp.$$"
  : >"$tmp" || { [ "$_lfd" -gt 0 ] && eval "exec $_lfd>&-" 2>/dev/null; return 1; }
  if [ -f "$file" ]; then
    # 纯 bash 过滤旧键（保序、去重、不 fork）
    while IFS= read -r line || [ -n "$line" ]; do
      case "${line#"${line%%[![:space:]]*}"}" in
        "$key="*) continue ;;
      esac
      printf '%s\n' "$line"
    done <"$file" >"$tmp" 2>/dev/null || true
  fi
  # 值里禁止换行，避免多行注入
  val=${val//$'\n'/}
  val=${val//$'\r'/}
  printf '%s=%s\n' "$key" "$val" >>"$tmp"
  chmod "$mode" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file" || { rm -f "$tmp"; [ "$_lfd" -gt 0 ] && eval "exec $_lfd>&-" 2>/dev/null; return 1; }
  chmod "$mode" "$file" 2>/dev/null || true
  [ "$_lfd" -gt 0 ] && eval "exec $_lfd>&-" 2>/dev/null
  return 0
}

# ---- 面向调用方的便捷封装 ----
conf_get() { argo_kv_get "$ARGO_CONF" "$1" "${2:-}"; }
conf_set() { argo_kv_set "$ARGO_CONF" "$1" "$2" 0640; }
state_get() { argo_kv_get "$ARGO_STATE_FILE" "$1" "${2:-}"; }
state_set() { argo_kv_set "$ARGO_STATE_FILE" "$1" "$2" 0640; }

# token 只写 0600 的 env 文件（systemd EnvironmentFile / supervisor 读入），
# 永不进 argv、永不进 journal、永不进日志。
token_save() { argo_kv_set "$ARGO_TOKEN_ENV" "TUNNEL_TOKEN" "$1" 0600; }
token_load() { argo_kv_get "$ARGO_TOKEN_ENV" "TUNNEL_TOKEN" ""; }
token_clear() { rm -f "$ARGO_TOKEN_ENV" 2>/dev/null || true; }

# ============================================================
# cloudflared 二进制探测
# ============================================================
argo_cf_bin() {
  local b
  # 显式 ARGO_CFD_BIN 是**权威覆盖**：指到不存在/不可执行的路径时直接报缺失，
  # 不再偷偷回落到系统里的 cloudflared。否则「把二进制藏起来」的离线测试在
  # 装了 cloudflared 的机器上会意外真起隧道（2026-12-15 RN 实锤），
  # 而运维想强制禁用 cloudflared 时也会被回落绕过。
  if [ -n "${ARGO_CFD_BIN:-}" ]; then
    if [ -x "$ARGO_CFD_BIN" ]; then printf '%s' "$ARGO_CFD_BIN"; return 0; fi
    return 1
  fi
  for b in "$ARGO_PREFIX/bin/cloudflared" "$ARGO_STATE/cloudflared" \
           /usr/local/bin/cloudflared /usr/bin/cloudflared; do
    [ -n "$b" ] || continue
    if [ -x "$b" ]; then printf '%s' "$b"; return 0; fi
  done
  return 1
}

argo_cf_version() {
  local bin; bin=$(argo_cf_bin) || return 1
  "$bin" --version 2>/dev/null | head -n1
}

# ============================================================
# supervisor（systemd 优先；无 systemd 时用等价守护循环）
# 契约 §4.1：Restart=always / RestartSec=5，或等价守护
# ============================================================
argo_systemd_ok() {
  [ "${ARGO_FORCE_NO_SYSTEMD:-0}" = "1" ] && return 1
  command -v systemctl >/dev/null 2>&1 || return 1
  # systemctl 存在不代表 systemd 在跑（容器/测试机）——真实判据是 bus 可达
  systemctl show-environment >/dev/null 2>&1 && return 0
  [ -d /run/systemd/system ] && systemctl is-system-running >/dev/null 2>&1 && return 0
  return 1
}

argo_supervisor() {
  local want="${ARGO_SUPERVISOR:-auto}"
  case "$want" in
    systemd) printf 'systemd'; return 0 ;;
    nohup)   printf 'nohup';   return 0 ;;
  esac
  if argo_systemd_ok; then printf 'systemd'; else printf 'nohup'; fi
}

argo_unit_exists() {
  [ -f "$ARGO_SYSTEMD_DIR/$ARGO_UNIT" ] && return 0
  [ -f "$ARGO_ETC/$ARGO_UNIT" ] && return 0
  # 命名隧道用模板实例 argo-tunnel@<name>.service：落盘的是模板文件
  # argo-tunnel@.service，systemd 不会为每个实例生成静态单元文件。
  # 只查实例路径会让 named 永远被判定「单元未落地」（RN 2026-12-15 用户点建
  # tunnel-01 时复现，create 成功 start 返回 UNSUPPORTED）。
  case "$ARGO_UNIT" in
    *@*.service)
      local _tpl="${ARGO_UNIT%%@*}@.service"
      [ -f "$ARGO_SYSTEMD_DIR/$_tpl" ] || [ -f "$ARGO_ETC/$_tpl" ]
      return $? ;;
  esac
  return 1
}

# ============================================================
# 互斥锁（start/stop/restart/sync 串行化；防 PCC + TUI 同时操作）
# ============================================================
ARGO_LOCK_FD=9
argo_lock() {
  local timeout="${1:-20}" i=0 owner
  mkdir -p "$(dirname "$ARGO_LOCK_FILE")" 2>/dev/null || true
  eval "exec $ARGO_LOCK_FD>\"\$ARGO_LOCK_FILE\""
  while ! flock -n "$ARGO_LOCK_FD"; do
    i=$((i + 1))
    if [ "$i" -ge "$timeout" ]; then
      # 自愈：锁的持有者已经不在了（kctl 被 kill、旧版守护继承了 fd），
      # 就清掉锁文件重试一次——否则隧道会永久"卡在 LOCK_BUSY"。
      owner=$(argo_kv_get "$ARGO_STATE/lock.owner" PID "")
      if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
        argo_log "lock: stale owner $owner, clearing"
        rm -f "$ARGO_LOCK_FILE" "$ARGO_STATE/lock.owner" 2>/dev/null || true
        eval "exec $ARGO_LOCK_FD>&-"
        eval "exec $ARGO_LOCK_FD>\"\$ARGO_LOCK_FILE\""
        if flock -n "$ARGO_LOCK_FD"; then
          argo_kv_set "$ARGO_STATE/lock.owner" PID "$$" 0600
          return 0
        fi
      fi
      eval "exec $ARGO_LOCK_FD>&-"
      return 1
    fi
    sleep 1
  done
  argo_kv_set "$ARGO_STATE/lock.owner" PID "$$" 0600
  return 0
}

argo_unlock() { eval "exec $ARGO_LOCK_FD>&-" 2>/dev/null || true; }

# ============================================================
# 杂项
# ============================================================
argo_now() { date +%s; }
argo_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

argo_is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

argo_valid_port() { argo_is_uint "${1:-}" || return 1; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# 读取 key=value 形式的 conf 全部键（供 capabilities/status 汇报）
argo_conf_dump() {
  [ -f "$ARGO_CONF" ] || return 0
  grep -E '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$ARGO_CONF" 2>/dev/null || true
}

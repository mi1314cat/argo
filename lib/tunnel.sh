#!/usr/bin/env bash
# lib/tunnel.sh —— 隧道生命周期：start / stop / restart / domain / sync / rollback / status / health
#
# 一条铁律：**这里是唯一改机器状态的地方**。TUI（panel/menu.sh）只调 kctl.sh，
# kctl.sh 只调这里，因此"终端里能做的事"和"PCC 能做的事"永远是同一份逻辑。

# ------------------------------------------------------------
# 运行态判定
# ------------------------------------------------------------
# tunnel_running → 1 表示"守护在跑"（不代表 cloudflared 已经连上）
tunnel_running() {
  local sup pid
  sup=$(argo_supervisor)
  case "$sup" in
    systemd)
      [ "$(systemctl is-active "$ARGO_UNIT" 2>/dev/null)" = "active" ] && { printf '1'; return 0; }
      ;;
    nohup)
      pid=$(state_get SUPERVISOR_PID "")
      if argo_is_uint "$pid" && [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null; then
        printf '1'; return 0
      fi
      if [ -f "$ARGO_PID_FILE" ]; then
        pid=$(tr -dc '0-9' <"$ARGO_PID_FILE" 2>/dev/null)
        if argo_is_uint "$pid" && [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null; then
          printf '1'; return 0
        fi
      fi
      ;;
  esac
  printf '0'
}

tunnel_unit_state() {
  local sup; sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ]; then
    systemctl is-active "$ARGO_UNIT" 2>/dev/null || printf 'inactive'
  else
    if [ "$(tunnel_running)" = "1" ]; then printf 'active'; else printf 'inactive'; fi
  fi
}

tunnel_reconnects() {
  local sup n
  sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ]; then
    n=$(systemctl show -p NRestarts --value "$ARGO_UNIT" 2>/dev/null)
    if ! argo_is_uint "$n"; then
      n=$(systemctl show "$ARGO_UNIT" 2>/dev/null | awk -F= '$1=="NRestarts"{print $2}' | tr -d ' ')
    fi
    argo_is_uint "$n" && printf '%s' "$n" || printf '0'
  else
    n=$(state_get RECONNECTS "0"); argo_is_uint "$n" || n=0; printf '%s' "$n"
  fi
}

tunnel_pid() {
  local sup pid
  sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ]; then
    pid=$(systemctl show -p MainPID --value "$ARGO_UNIT" 2>/dev/null)
    argo_is_uint "$pid" && printf '%s' "$pid" || printf '0'
  else
    pid=$(state_get CF_PID "0"); argo_is_uint "$pid" || pid=0; printf '%s' "$pid"
  fi
}

# 当前作用域内的 cloudflared 进程。
# 历史坑：以前无条件 `pkill -f "cloudflared .*$ARGO_STATE"`，
# 多隧道下 default 作用域会连 tunnels/<name> 的进程一起杀掉（路径前缀重叠）。
argo_scope_cloudflared_pids() {
  local p cmd
  for p in $(pgrep -f "cloudflared .*$ARGO_STATE" 2>/dev/null); do
    [ -n "$p" ] || continue
    if [ "$ARGO_TUNNEL_NAME" = "default" ]; then
      cmd=$(tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null || true)
      case "$cmd" in
        *"$ARGO_TUNNELS_DIR/"*) continue ;;
      esac
    fi
    printf '%s\n' "$p"
  done
}

# ------------------------------------------------------------
# supervisor 控制
# ------------------------------------------------------------
sup_start() {
  local sup
  sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ]; then
    argo_unit_exists || return 3     # 没有 unit = 还没 install.sh
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable "$ARGO_UNIT" >/dev/null 2>&1 || true
    systemctl restart "$ARGO_UNIT" || return 1
    if [ -f "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_TIMER" ] || [ -f "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_SVC" ]; then
      systemctl enable --now "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
    fi
    return 0
  fi
  # nohup 等价守护
  # 9>&- ：**必须**把 kctl 的锁 fd 关掉再 spawn。否则守护进程会继承 flock，
  # 后续任何 sync/health 都抢不到锁（实测会卡满 20s 然后报 LOCK_BUSY）。
  rm -f "$ARGO_STATE/STOP" 2>/dev/null || true
  setsid nohup bash "$ARGO_CODE_DIR/lib/supervise.sh" >>"$ARGO_SUP_LOG" 2>&1 9>&- &
  local i=0
  while [ "$i" -lt 30 ]; do
    sleep 0.2
    [ "$(tunnel_running)" = "1" ] && return 0
    i=$((i + 1))
  done
  return 1
}

sup_stop() {
  local sup pid i=0
  sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ]; then
    systemctl stop "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
    systemctl disable "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
    systemctl stop "$ARGO_UNIT" >/dev/null 2>&1 || true
    systemctl disable "$ARGO_UNIT" >/dev/null 2>&1 || true
    return 0
  fi
  touch "$ARGO_STATE/STOP" 2>/dev/null || true
  pid=$(state_get SUPERVISOR_PID "")
  [ -z "$pid" ] && [ -f "$ARGO_PID_FILE" ] && pid=$(tr -dc '0-9' <"$ARGO_PID_FILE")
  if argo_is_uint "${pid:-}"; then
    kill -TERM "$pid" 2>/dev/null || true
    while [ "$i" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do sleep 1; i=$((i + 1)); done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  # 兜底：任何还挂着本 state 目录的 cloudflared
  local _p
  for _p in $(argo_scope_cloudflared_pids); do
    kill -TERM "$_p" 2>/dev/null || true
  done
  rm -f "$ARGO_PID_FILE" "$ARGO_STATE/STOP" 2>/dev/null || true
  state_set SUPERVISOR_PID ""
  state_set CF_PID ""
  return 0
}

sup_restart() { sup_stop; sleep 1; sup_start; }

# ------------------------------------------------------------
# start
# 入参全局（由 kctl.sh 设置）：ARGO_MODE ARGO_PORT ARGO_TOKEN ARGO_CREDS
#                             ARGO_DOMAIN_ARG ARGO_TIMEOUT ARGO_PROTO ARGO_PROBE_PATH
# 出参：ARGO_OUT_DATA
# ------------------------------------------------------------
tunnel_start() {
  local mode="${ARGO_MODE:-}" port="${ARGO_PORT:-$ARGO_DEF_PORT}" timeout="${ARGO_TIMEOUT:-45}"
  local bin sup domain="" changed=0 rc=0 started_utc
  local oport="${ARGO_ORIGIN_PORT:-}" oproto="${ARGO_ORIGIN_PROTO:-}" ohost="${ARGO_ORIGIN_HOST:-}"
  local origin_port="" origin_proto="" origin_host="" origin_url="" sync_ok=0
  local stored_creds="" stored_token=""

  bin=$(argo_cf_bin) || {
    last_error_set "UNSUPPORTED" "cloudflared not installed"
    journal_add "start_failed" "UNSUPPORTED" "cloudflared not installed"
    ARGO_OUT_DATA="{\"mode\":$(jstr "$mode"),\"running\":false,\"reason\":\"cloudflared not installed\"}"
    return 3
  }
  argo_valid_port "$port" || {
    ARGO_OUT_DATA="{\"field\":\"port\",\"value\":$(jstr "$port")}"
    return 2
  }

  case "$mode" in
    quick) ;;
    named)
      # 没在命令行给凭据时，复用本隧道已落盘的凭据（由 tunnel create 或之前 start 写入）；
      # 这样 cert.pem 授权建好的 named 隧道可以直接 start，不必把 creds/token 再传一遍。
      if [ -z "${ARGO_CREDS:-}" ]; then
        stored_creds=$(conf_get CREDS "")
        [ -n "$stored_creds" ] && ARGO_CREDS="$stored_creds"
      fi
      if [ -z "${ARGO_TOKEN:-}" ]; then
        stored_token=$(token_load)
        [ -n "$stored_token" ] && ARGO_TOKEN="$stored_token"
      fi
      # token 格式先验：明显残缺/截断的 token 在停旧进程之前就拒绝，
      # 绝不让坏配置杀掉正在跑的旧隧道（CF tunnel token 为长 base64 串）。
      if [ -n "${ARGO_TOKEN:-}" ]; then
        case "$ARGO_TOKEN" in
          *[!A-Za-z0-9+/=_-]*)
            ARGO_OUT_DATA="{\"field\":\"token\",\"hint\":\"token 含非法字符，疑似截断/粘贴不完整，已拒绝且未动旧隧道\"}"
            return 2 ;;
        esac
        if [ "${#ARGO_TOKEN}" -lt 50 ]; then
          ARGO_OUT_DATA="{\"field\":\"token\",\"hint\":\"token 过短（${#ARGO_TOKEN} 字符），疑似截断，已拒绝且未动旧隧道\"}"
          return 2
        fi
      fi
      if [ -z "${ARGO_TOKEN:-}" ] && { [ -z "${ARGO_CREDS:-}" ] || [ ! -f "${ARGO_CREDS:-/nonexistent}" ]; }; then
        ARGO_OUT_DATA="{\"field\":\"token|creds\",\"hint\":\"named 隧道需要 --token/--creds，或先 kctl.sh tunnel create --name <t> --hostname <h>\"}"
        return 2
      fi
      ;;
    *) ARGO_OUT_DATA="{\"field\":\"tunnel\",\"value\":$(jstr "$mode"),\"allowed\":[\"quick\",\"named\"]}"; return 2 ;;
  esac

  # ---- 入口（origin）：内核的本地 HTTP/WS 入站 ----
  # --origin-port 与 --port 是同义词（都是"被穿透的本地端口"）；
  # 冲突时在 kctl 参数层就拒绝，不把歧义带到这里。
  if [ -n "$oport$oproto$ohost" ]; then
    argo_valid_port "${oport:-$port}" || {
      ARGO_OUT_DATA=$(printf '{"field":"origin_port","value":%s}' "$(jstr "${oport:-}")")
      return 2
    }
    case "${oproto:-$ARGO_DEF_ORIGIN_PROTO}" in
      http|https) ;;
      *)
        ARGO_OUT_DATA=$(printf '{"field":"origin_proto","value":%s,"allowed":["http","https"]}' \
          "$(jstr "${oproto:-}")")
        return 2
        ;;
    esac
    case "${ohost:-$ARGO_DEF_ORIGIN_HOST}" in
      *[[:space:]]*)
        ARGO_OUT_DATA=$(printf '{"field":"origin_host","value":%s}' "$(jstr "${ohost:-}")")
        return 2
        ;;
    esac
    conf_set ORIGIN_PORT "${oport:-$port}"
    conf_set ORIGIN_PROTO "${oproto:-$ARGO_DEF_ORIGIN_PROTO}"
    conf_set ORIGIN_HOST "${ohost:-$ARGO_DEF_ORIGIN_HOST}"
    conf_set ORIGIN_EXPLICIT 1
  else
    # 没显式给 origin：保持已存值；首次启动补默认（= 旧行为 http://127.0.0.1:<port>）
    [ -n "$(conf_get ORIGIN_PORT "")" ] || conf_set ORIGIN_PORT "$port"
    [ -n "$(conf_get ORIGIN_PROTO "")" ] || conf_set ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO"
    [ -n "$(conf_get ORIGIN_HOST "")" ] || conf_set ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST"
    [ -n "$(conf_get ORIGIN_EXPLICIT "")" ] || conf_set ORIGIN_EXPLICIT 0
    # --port 就是内核入站端口：origin 端口永远跟随它（避免 PORT 与 ORIGIN_PORT 漂移）
    conf_set ORIGIN_PORT "$port"
  fi
  origin_port=$(conf_get ORIGIN_PORT "$port")
  origin_proto=$(conf_get ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")
  origin_host=$(conf_get ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")
  case "$origin_host" in
    *:*) origin_url="${origin_proto}://[${origin_host}]:${origin_port}" ;;
    *)   origin_url="${origin_proto}://${origin_host}:${origin_port}" ;;
  esac

  sup=$(argo_supervisor)
  if [ "$sup" = "systemd" ] && ! argo_unit_exists; then
    ARGO_OUT_DATA="{\"supervisor\":\"systemd\",\"unit\":$(jstr "$ARGO_UNIT"),\"hint\":\"先跑 install.sh --yes 落 systemd 单元\"}"
    return 3
  fi

  # ---- 快照旧配置：新配置起不来时回滚恢复旧隧道，不杀旧进程了事 ----
  local _was_running=0 _snap=""
  tunnel_running | grep -q 1 && _was_running=1
  _snap=$(mktemp -d "${ARGO_STATE:-/tmp}/.start-rollback.XXXXXX" 2>/dev/null || mktemp -d)
  if [ -n "$_snap" ]; then
    for _f in "$ARGO_CONF" "$ARGO_TOKEN_ENV" "$ARGO_STATE_FILE"; do
      if [ -f "$_f" ]; then cp -a "$_f" "$_snap/$(basename "$_f")" 2>/dev/null || true
      else : >"$_snap/$(basename "$_f").absent"; fi
    done
  fi
  # 回滚闭包（用全局变量传参，sh 无闭包）：恢复快照并按原状态拉起
  _argo_start_rollback() {
    sup_stop >/dev/null 2>&1 || true
    if [ -n "$_snap" ] && [ -d "$_snap" ]; then
      for _f in "$ARGO_CONF" "$ARGO_TOKEN_ENV" "$ARGO_STATE_FILE"; do
        if [ -f "$_snap/$(basename "$_f").absent" ]; then rm -f "$_f" 2>/dev/null || true
        elif [ -f "$_snap/$(basename "$_f")" ]; then cp -a "$_snap/$(basename "$_f")" "$_f" 2>/dev/null || true; fi
      done
      rm -rf "$_snap"
    fi
    if [ "$_was_running" = "1" ]; then sup_start >/dev/null 2>&1 || true; fi
  }

  # ---- 落配置（先停旧进程，避免两个 cloudflared 抢同一个 quick 隧道）----
  [ "$_was_running" = "1" ] && sup_stop

  conf_set MODE "$mode"
  conf_set PORT "$port"
  conf_set PROTOCOL "${ARGO_PROTO:-$ARGO_DEF_PROTOCOL}"
  conf_set PROBE_PATH "${ARGO_PROBE_PATH:-$ARGO_DEF_PROBE_PATH}"
  conf_set CREDS "${ARGO_CREDS:-}"
  if [ -n "${ARGO_DOMAIN_ARG:-}" ]; then conf_set DOMAIN "$ARGO_DOMAIN_ARG"; fi
  if [ -n "${ARGO_TOKEN:-}" ]; then
    token_save "$ARGO_TOKEN"
    conf_set TOKEN_STORED "1"
  elif [ "$mode" = "quick" ]; then
    token_clear
    conf_set TOKEN_STORED "0"
  fi

  # 日志按大小轮转（单文件 5MB，留 1 份）
  argo_rotate_log "$ARGO_CF_LOG" 5242880

  # ★ 本轮日志起点（R1 缺陷 #4）：quick 域名必须从**本轮新增**的日志里抓。
  #   不记 offset 就会把上一轮域名当成本轮域名返回（旧域名当时公网 530）。
  local _logoff=0 _oldsize=0 _old_domain=""
  _old_domain=$(domain_current_get)
  if [ -f "$ARGO_CF_LOG" ]; then
    _oldsize=$(wc -c <"$ARGO_CF_LOG" 2>/dev/null | tr -d ' ')
    argo_is_uint "$_oldsize" || _oldsize=0
    _logoff="$_oldsize"
  fi

  started_utc=$(argo_utc)
  state_set MODE "$mode"
  state_set PORT "$port"
  state_set SUPERVISOR "$sup"
  state_set INTENT "running"
  state_set STARTED_AT "$(argo_now)"
  state_set STARTED_AT_UTC "$started_utc"
  state_set RESTARTS_BY_US "0"
  backoff_reset
  last_error_clear
  journal_add "start" "" "mode=$mode port=$port supervisor=$sup" "" "" \
    "\"mode\":$(jstr "$mode"),\"port\":$port,\"supervisor\":$(jstr "$sup")"

  sup_start || {
    rc=$?
    last_error_set "SUPERVISOR_FAILED" "supervisor failed to start"
    journal_add "start_failed" "SUPERVISOR_FAILED" "supervisor failed to start (supervisor=$sup)"
    ARGO_OUT_DATA="{\"mode\":$(jstr "$mode"),\"running\":false,\"supervisor\":$(jstr "$sup")}"
    [ "$rc" = "3" ] && return 3
    return 1
  }

  if [ "$mode" = "quick" ]; then
    local wait_same=0
    if domain=$(domain_wait_new "$timeout" "$_logoff" "$_old_domain"); then
      wait_same="${ARGO_DOMAIN_WAIT_SAME:-0}"
      # changed=1 表示"域名与上一轮不同"（domain_record 返回 1）。
      # 本轮抓到的域名与旧域名相同时（wait_same=1，罕见），changed 保持 0。
      domain_record "$domain" "quick" || changed=1
      [ "$wait_same" = "1" ] && changed=0
      # domain_age_s 必须从**新域名首次出现**的时间算（domain_record 已写 DOMAIN_AT）；
      # 这里只在新域名上再对齐一次，域名没变时不重置年龄（否则 age 永远是 0）。
      [ "$changed" = "1" ] && state_set DOMAIN_AT "$(argo_utc)"
      [ -n "$_snap" ] && rm -rf "$_snap"
      journal_add "domain_obtained" "OK" "quick tunnel ready" "" "$domain"
      # 首次拿到或变更 → 立刻回写一次订阅 + 已挂载节点/服务（契约 §4.2）
      ARGO_SYNC_QUIET=1 tunnel_sync >/dev/null 2>&1 && sync_ok=1
      argo_tunnels_index_write >/dev/null 2>&1 || true
      if ! domain_probe "$domain" "$(conf_get PROBE_PATH "$ARGO_DEF_PROBE_PATH")"; then
        journal_add "domain_probe" "PROBE_FAILED" "probe http=${ARGO_PROBE_CODE:-000}" "" "$domain"
      fi
      ARGO_OUT_DATA=$(printf '{"mode":"quick","running":true,"supervisor":%s,"domain":%s,"port":%s,"origin":{"port":%s,"proto":%s,"host":%s,"url":%s},"domain_changed":%s,"synced":%s' \
        "$(jstr "$sup")" "$(jstr "$domain")" "$(jnum "$port")" \
        "$(jnum "$origin_port")" "$(jstr "$origin_proto")" "$(jstr "$origin_host")" "$(jstr "$origin_url")" \
        "$(jbool "$changed")" "$(jbool "$sync_ok")")
      ARGO_OUT_DATA="${ARGO_OUT_DATA},\"name\":$(jstr "$ARGO_TUNNEL_NAME"),\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME")}"
      return 0
    fi
    # 区分"就是慢"和"被 Cloudflare 限流"：后者的日志里是
    # `quick tunnel provisioning failed with status 429`。这两件事对用户的意义完全不同
    # —— 前者等等就好，后者**再重启也没用**，只能等限流窗口过去或改用 named 隧道。
    # 2026-12-12 RN 实测：systemd 固定 RestartSec=5 时，429 会被自己刷成持续失败，
    # 而面板只看到一个 exit-code 循环，完全看不出原因。
    local _cflog="" _429=0
    for _cand in "${ARGO_STATE_BASE:-${CATMI_ROOT:-/root/catmi}/argo/state}/cloudflared.log" \
                 "${ARGO_STATE_BASE:-${CATMI_ROOT:-/root/catmi}/argo/state}/tunnels/${ARGO_TUNNEL_NAME:-default}/cloudflared.log"; do
        [ -f "$_cand" ] || continue
        _cflog="$_cand"; break
    done
    if [ -n "$_cflog" ] && tail -n 80 "$_cflog" 2>/dev/null | grep -qi "provisioning failed with status 429"; then
        _429=1
    fi
    if [ "$_429" -eq 1 ]; then
        journal_add "start_failed" "RATE_LIMITED" \
            "Cloudflare 拒绝新建 quick 隧道（HTTP 429 限流）：重启无用，需等待限流窗口或改用 named 隧道"
        last_error_set "RATE_LIMITED" \
            "Cloudflare 对 quick 隧道限流（429），本次没能拿到域名；这不是本机故障 —— 等一段时间再试，或改用 named 隧道（需要 CF token）"
    else
        journal_add "start_failed" "DOMAIN_TIMEOUT" "quick tunnel gave no domain in ${timeout}s"
        last_error_set "DOMAIN_TIMEOUT" "quick tunnel gave no domain in ${timeout}s"
    fi
    # 旧隧道在跑时新 quick 失败 → 回滚恢复旧隧道，不留 crash-loop 占位
    if [ "$_was_running" = "1" ]; then
      _argo_start_rollback
      ARGO_OUT_DATA=$(printf '{"mode":"quick","running":true,"rolled_back":true,"domain":"","reason":"quick 未拿到域名，已回滚恢复旧隧道"}')
      return 6
    fi
    [ -n "$_snap" ] && rm -rf "$_snap"
    local _no_domain_hint="守护在跑，域名未出；health 定时器会继续重试"
    [ "$_429" -eq 1 ] && _no_domain_hint="被 Cloudflare 限流（429），等窗口过去或改用 named 隧道"
    ARGO_OUT_DATA=$(printf '{"mode":"quick","running":true,"supervisor":%s,"domain":"","port":%s,"origin":{"port":%s,"proto":%s,"host":%s,"url":%s},"hint":%s}' \
      "$(jstr "$sup")" "$(jnum "$port")" \
      "$(jnum "$origin_port")" "$(jstr "$origin_proto")" "$(jstr "$origin_host")" "$(jstr "$origin_url")" \
      "$(jstr "$_no_domain_hint")")
    return 6
  fi

  # named 真连校验：等 cloudflared 注册成功才报成功；坏 token/坏凭据
  # 会快速 fatal 或 crash-loop，此时回滚旧配置并恢复旧隧道，绝不假成功。
  local _reg=0 _fatal=0 _wi=0 _wmax=30
  [ "$timeout" -lt "$_wmax" ] 2>/dev/null && _wmax="$timeout"
  [ "$_wmax" -lt 10 ] && _wmax=10
  while [ "$_wi" -lt "$_wmax" ]; do
    if [ -f "$ARGO_CF_LOG" ]; then
      if tail -c "+$((_logoff + 1))" "$ARGO_CF_LOG" 2>/dev/null | grep -q "Registered tunnel connection"; then _reg=1; break; fi
      if tail -c "+$((_logoff + 1))" "$ARGO_CF_LOG" 2>/dev/null | grep -qiE "invalid tunnel secret|failed to unmarshal|unauthorized|invalid credentials|tunnel token.*invalid|error unmarshaling"; then _fatal=1; break; fi
    fi
    sleep 1; _wi=$((_wi + 1))
  done
  if [ "$_reg" != "1" ]; then
    journal_add "start_failed" "NAMED_NOT_REGISTERED" "named tunnel 未注册成功（fatal=$_fatal），回滚旧配置"
    last_error_set "NAMED_NOT_REGISTERED" "named 隧道未注册成功（token/凭据可能无效），已回滚到启动前配置"
    _argo_start_rollback
    ARGO_OUT_DATA=$(printf '{"mode":"named","running":%s,"rolled_back":true,"reason":"named tunnel 未注册成功，已回滚旧配置","fatal":%s}'       "$(jbool "$_was_running")" "$(jbool "$_fatal")")
    return 1
  fi
  [ -n "$_snap" ] && rm -rf "$_snap"
  # named：域名稳定，取配置值（可为空——dashboard 里配的 ingress 我们看不到）
  domain=$(conf_get DOMAIN "")
  if domain_valid "$domain"; then
    domain_record "$domain" "named" || changed=1
    journal_add "domain_obtained" "OK" "named tunnel domain from config" "" "$domain"
    ARGO_SYNC_QUIET=1 tunnel_sync >/dev/null 2>&1 && sync_ok=1
  else
    journal_add "domain_missing" "OK" "named tunnel 域名未配置（argo.conf DOMAIN 或 --domain）"
  fi
  argo_tunnels_index_write >/dev/null 2>&1 || true
  ARGO_OUT_DATA=$(printf '{"mode":"named","running":true,"supervisor":%s,"domain":%s,"port":%s,"origin":{"port":%s,"proto":%s,"host":%s,"url":%s},"domain_changed":%s,"synced":%s' \
    "$(jstr "$sup")" "$(jstr "$domain")" "$(jnum "$port")" \
    "$(jnum "$origin_port")" "$(jstr "$origin_proto")" "$(jstr "$origin_host")" "$(jstr "$origin_url")" \
    "$(jbool "$changed")" "$(jbool "$sync_ok")")
  ARGO_OUT_DATA="${ARGO_OUT_DATA},\"name\":$(jstr "$ARGO_TUNNEL_NAME"),\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME")}"
  return 0
}

# ------------------------------------------------------------
# stop / restart
# ------------------------------------------------------------
tunnel_stop() {
  local pid
  pid=$(tunnel_pid)
  sup_stop
  state_set INTENT "stopped"
  state_set STOPPED_AT "$(argo_utc)"
  journal_add "stop" "OK" "tunnel stopped"
  ARGO_OUT_DATA="{\"running\":false,\"unit_state\":\"$(tunnel_unit_state)\",\"previous_pid\":$(jnum "${pid:-0}"),\"name\":$(jstr "$ARGO_TUNNEL_NAME")}"
  return 0
}

tunnel_restart() {
  local mode port rc
  mode=$(conf_get MODE "")
  port=$(conf_get PORT "$ARGO_DEF_PORT")
  [ -n "$mode" ] || { ARGO_OUT_DATA="{\"field\":\"mode\",\"hint\":\"从未 start 过，先 tunnel start\"}"; return 2; }

  ARGO_MODE="$mode"
  ARGO_PORT="$port"
  ARGO_TIMEOUT="${ARGO_TIMEOUT:-45}"
  # 复用已存凭据：token 从 0600 文件回读，creds 从 conf
  ARGO_TOKEN="$(token_load)"
  ARGO_CREDS="$(conf_get CREDS "")"
  ARGO_DOMAIN_ARG=""
  journal_add "restart" "OK" "restart requested" "" ""
  tunnel_start
  rc=$?
  ARGO_OUT_DATA="${ARGO_OUT_DATA%\}},\"restarted\":true}"
  return "$rc"
}

# ------------------------------------------------------------
# status
# ------------------------------------------------------------
tunnel_status() {
  local running unit_state mode domain age stale uptime started_at reconnects
  local ec em et sup bin port sync_at journal_n next_retry now gen
  local origin_port origin_proto origin_host origin_url
  local attach_n sync_failed sync_error
  local tunnels_json links_json tunnels_n links_n tn

  running=$(tunnel_running)
  unit_state=$(tunnel_unit_state)
  mode=$(state_get MODE "$(conf_get MODE "")")
  domain=$(domain_current_get)
  age=$(domain_age_seconds)
  stale=$(tunnel_stale_of "$ARGO_TUNNEL_NAME")
  now=$(argo_now)
  started_at=$(state_get STARTED_AT "0"); argo_is_uint "$started_at" || started_at=0
  if [ "$started_at" -gt 0 ] && [ "$running" = "1" ]; then uptime=$((now - started_at)); else uptime=0; fi
  [ "$uptime" -lt 0 ] && uptime=0
  reconnects=$(tunnel_reconnects)
  sup=$(argo_supervisor)
  bin=$(argo_cf_bin 2>/dev/null || printf '')
  port=$(conf_get PORT "$ARGO_DEF_PORT")
  ec=$(state_get LAST_ERROR_CODE ""); em=$(state_get LAST_ERROR_MESSAGE ""); et=$(state_get LAST_ERROR_TS "")
  sync_at=$(state_get SYNC_AT "")
  journal_n=$(journal_count)
  next_retry=$(backoff_remaining)
  gen=$(state_get DOMAIN_GENERATION "0"); argo_is_uint "$gen" || gen=0

  # 入口（origin）：内核本地入站的端口/协议/host
  origin_port=$(conf_get ORIGIN_PORT "$port")
  origin_proto=$(conf_get ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")
  origin_host=$(conf_get ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")
  case "$origin_host" in
    *:*) origin_url="${origin_proto}://[${origin_host}]:${origin_port}" ;;
    *)   origin_url="${origin_proto}://${origin_host}:${origin_port}" ;;
  esac

  # stale 由 tunnel_stale_of 统一判定（sync 失败 / 域名未同步），与 tunnels list 同源
  attach_n=$(attach_count)
  sync_failed=$(state_get SYNC_FAILED "0")
  sync_error=$(state_get SYNC_ERROR "")

  ARGO_OUT_DATA=$(printf '{"running":%s,"unit_state":%s,"mode":%s,"supervisor":%s,"port":%s,"pid":%s,"domain":%s,"domain_age_s":%s,"domain_generation":%s,"stale":%s,"uptime_s":%s,"started_at":%s,"reconnects":%s,"next_retry_in":%s,"last_error":{"code":%s,"message":%s,"ts":%s},"last_error_message":%s,"origin":{"port":%s,"proto":%s,"host":%s,"url":%s},"sync":{"target":%s,"updated_at":%s,"domain":%s,"failed":%s,"error":%s,"attachments":%s},"attachments":%s,"attachments_count":%s,"journal_count":%s,"cloudflared":%s,"unit":%s}' \
    "$(jbool "$running")" "$(jstr "$unit_state")" "$(jstr "$mode")" "$(jstr "$sup")" \
    "$(jnum "$port")" "$(jnum "$(tunnel_pid)")" "$(jstr_or_null "$domain")" \
    "$(jnum "$age")" "$(jnum "$gen")" "$(jbool "$stale")" "$(jnum "$uptime")" \
    "$(jstr_or_null "$(state_get STARTED_AT_UTC "")")" "$(jnum "$reconnects")" "$(jnum "$next_retry")" \
    "$(jstr "$ec")" "$(jstr "$em")" "$(jstr "$et")" "$(jstr "$em")" \
    "$(jnum "$origin_port")" "$(jstr "$origin_proto")" "$(jstr "$origin_host")" "$(jstr "$origin_url")" \
    "$(jstr "$(conf_get SYNC_TARGET "$ARGO_DEF_SYNC_TARGET")")" "$(jstr "$sync_at")" \
    "$(jstr_or_null "$(state_get SYNC_DOMAIN "")")" "$(jbool "$sync_failed")" "$(jstr "$sync_error")" \
    "$(jnum "$attach_n")" "$(attach_json_array)" "$(jnum "$attach_n")" "$(jnum "$journal_n")" \
    "$(jstr_or_null "$bin")" "$(jstr "$ARGO_UNIT")")

  # ---- 多隧道聚合 + 挂载关系（PCC 直接渲染"谁挂在哪条隧道上"）----
  # links 是跨隧道的事实：先把旧 attachments.list 迁移补齐（幂等，只补缺的行）
  for tn in $(tunnel_names_all); do
    links_from_attachments "$tn" >/dev/null 2>&1 || true
  done
  tunnels_json=$(tunnels_json_array); tunnels_n=$(tunnel_count_all)
  links_json=$(links_json_array); links_n=$(links_count)
  ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" \
    "\"tunnels\":$tunnels_json,\"tunnels_count\":$(jnum "$tunnels_n"),\"links\":$links_json,\"links_count\":$(jnum "$links_n"),\"links_source\":\"links.json\"")
  return 0
}

# ------------------------------------------------------------
# logs：只读隧道日志（cloudflared.log）
#   kctl.sh logs [--name <t>] [--lines N] [--json]
#
# 三条规矩（与 docs/MAINTAINER.md 一致）：
#   1. **只读**：本函数不写任何文件、不落状态、不改 journal；
#   2. **限定在状态目录内**：解析符号链接后必须仍在 $ARGO_STATE_BASE 之下，
#      否则拒绝（--name 已由 tunnel_name_valid 挡住 ../，这里是第二道闸）；
#   3. **文件不存在不是错误**：返回空行集（面板据此说"还没有日志"）。
# ------------------------------------------------------------
# logs_path_safe <候选路径> → stdout 真实路径；不在状态目录内则返回 1
logs_path_safe() {
  local p="${1:-}" base real
  [ -n "$p" ] || return 1
  base="${ARGO_STATE_BASE:-${CATMI_ROOT:-/root/catmi}/argo/state}"
  # 旧路径软链兼容：base 本身可能是 /var/lib/argo → catmi/state，
  # 与 readlink -f 解析后的 real 比较前先把 base 也解析成真实路径。
  base=$(readlink -f -- "$base" 2>/dev/null || printf '%s' "$base")
  while [ "${base%/}" != "$base" ]; do base="${base%/}"; done
  # readlink -f 会解析符号链接；文件不存在时它仍会解析"存在的父目录部分"
  real=$(readlink -f -- "$p" 2>/dev/null || printf '%s' "$p")
  [ -n "$real" ] || return 1
  case "$real" in
    "$base"/*) printf '%s' "$real"; return 0 ;;
  esac
  return 1
}

# logs_tail <file> <n> → 末尾 n 行（文件不存在/不可读时输出空、返回 0）
logs_tail() {
  local f="${1:-}" n="${2:-}"
  argo_is_uint "$n" || n="$ARGO_LOG_DEFAULT_LINES"
  [ -r "$f" ] || return 0
  tail -n "$n" -- "$f" 2>/dev/null || true
}

# ------------------------------------------------------------
# domain
# ------------------------------------------------------------
tunnel_domain() {
  local domain mode running unit_state age stale
  mode=$(state_get MODE "$(conf_get MODE "")")
  running=$(tunnel_running)
  unit_state=$(tunnel_unit_state)
  domain=$(domain_current_get)

  # quick：记录可能为空（刚起/刚断），现场再从日志抓一次
  if [ -z "$domain" ] && [ "$mode" = "quick" ] && [ -f "$ARGO_CF_LOG" ]; then
    domain=$(domain_extract_quick "$ARGO_CF_LOG" 2>/dev/null || true)
    if domain_valid "$domain"; then domain_record "$domain" "quick" >/dev/null 2>&1 || true; fi
  fi
  if [ -z "$domain" ] && [ "$mode" = "named" ]; then
    domain=$(conf_get DOMAIN "")
  fi

  age=$(domain_age_seconds); stale=$(tunnel_stale_of "$ARGO_TUNNEL_NAME")

  if [ -z "$domain" ]; then
    local why="tunnel 未运行"
    [ "$running" = "1" ] && why="tunnel 正在跑但还没拿到域名"
    ARGO_OUT_DATA=$(printf '{"available":false,"mode":%s,"running":%s,"reason":%s}' \
      "$(jstr "$mode")" "$(jbool "$running")" "$(jstr "$why")")
    return 0
  fi
  ARGO_OUT_DATA=$(printf '{"available":true,"domain":%s,"url":%s,"mode":%s,"running":%s,"unit_state":%s,"domain_age_s":%s,"stale":%s,"obtained_at":%s}' \
    "$(jstr "$domain")" "$(jstr "https://$domain")" "$(jstr "$mode")" "$(jbool "$running")" \
    "$(jstr "$unit_state")" "$(jnum "$age")" "$(jbool "$stale")" \
    "$(jstr_or_null "$(state_get DOMAIN_AT "")")")
  return 0
}

# ------------------------------------------------------------
# sync：把当前域名原子回写订阅（幂等；失败回滚，绝不写坏）
# ------------------------------------------------------------
tunnel_sync() {
  local domain mode changed=0 gen tmp hook target snap_core old_domain
  local attach_n=0 attach_attempted=0 attach_rc=0 kept_snap=""
  domain=$(domain_current_get)
  mode=$(state_get MODE "$(conf_get MODE "")")
  target=$(conf_get SYNC_TARGET "$ARGO_DEF_SYNC_TARGET")

  if ! domain_valid "$domain"; then
    last_error_set "DOMAIN_UNAVAILABLE" "no valid domain to sync"
    journal_add "sync_skipped" "DOMAIN_UNAVAILABLE" "no valid current domain"
    ARGO_OUT_DATA="{\"synced\":false,\"reason\":\"DOMAIN_UNAVAILABLE\",\"target\":$(jstr "$target")}"
    return 1
  fi

  mkdir -p "$ARGO_SUB_DIR" || { ARGO_OUT_DATA='{"synced":false,"reason":"STATE_DIR_UNAVAILABLE"}'; return 1; }

  # ---- 0) 已 attach 的节点：先把域名回写内核（内核是权威；失败绝不推进快照）----
  # 顺序：节点 → 快照 → hook。任一节点失败 → 当前快照保持上一份（.prev 不动），
  # 并尽力把已经改成新域名的节点退回上一个域名，避免"一半新域名、一半旧域名"。
  attach_n=$(attach_count)
  if [ "$attach_n" -gt 0 ]; then
    attach_sync_pending "$domain"
    attach_rc=$?
    attach_attempted="$SYNC_ATTACH_ATTEMPTED"
    if [ "$attach_rc" != "0" ]; then
      # 快照没有推进：报告"当前保留的是哪个域名"，而不是刚拿到的那个
      if [ -f "$ARGO_SUB_FILE" ]; then
        kept_snap=$(jget "$(cat "$ARGO_SUB_FILE" 2>/dev/null)" domain)
      fi
      [ -n "$kept_snap" ] || kept_snap=$(domain_prev_get "")
      state_set SYNC_FAILED "1"
      state_set SYNC_ERROR "${SYNC_ATTACH_CODE:-ATTACH_FAILED}: ${SYNC_ATTACH_REASON:-node attach failed}"
      last_error_set "${SYNC_ATTACH_CODE:-ATTACH_FAILED}" "${SYNC_ATTACH_REASON:-node attach failed}"
      journal_add "sync_failed" "${SYNC_ATTACH_CODE:-ATTACH_FAILED}" \
        "node attach failed; kept previous domain" "" "$domain" \
        "\"node\":$(jstr "$SYNC_ATTACH_FAILED_NODE"),\"project\":$(jstr "$SYNC_ATTACH_FAILED_PROJECT"),\"server\":$(jstr "$domain"),\"kept_domain\":$(jstr_or_null "$kept_snap"),\"reason\":$(jstr "${SYNC_ATTACH_REASON:-unknown}"),\"reverted\":$(jbool "$SYNC_ATTACH_REVERTED")"
      links_sync_apply "$domain" 0 "${SYNC_ATTACH_REASON:-node attach failed}" || true
      ARGO_OUT_DATA=$(printf '{"synced":false,"changed":false,"reason":%s,"node":%s,"project":%s,"domain":%s,"kept_domain":%s,"target":%s,"reverted":%s,"attachments":{"total":%s,"attempted":%s,"applied":%s}}' \
        "$(jstr "${SYNC_ATTACH_CODE:-ATTACH_FAILED}")" "$(jstr "$SYNC_ATTACH_FAILED_NODE")" \
        "$(jstr "$SYNC_ATTACH_FAILED_PROJECT")" "$(jstr "$domain")" \
        "$(jstr_or_null "$kept_snap")" "$(jstr "$target")" \
        "$(jbool "$SYNC_ATTACH_REVERTED")" "$(jnum "$attach_n")" \
        "$(jnum "$attach_attempted")" "$(jnum "$SYNC_ATTACH_APPLIED_COUNT")")
      ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" \
        "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"links\":${LINKS_SYNC_JSON:-[]},\"links_updated\":$(jnum "${LINKS_UPDATED:-0}"),\"links_skipped\":$(jnum "${LINKS_SKIPPED:-0}"),\"links_failed\":$(jnum "${LINKS_FAILED:-0}")")
      return 1
    fi
    state_set SYNC_FAILED "0"
    state_set SYNC_ERROR ""
    if [ "$attach_attempted" -gt 0 ]; then
      journal_add "node_sync" "OK" "node endpoints synced to current domain" "" "$domain" \
        "\"applied\":$(jnum "$attach_attempted"),\"nodes\":$(jstr "$SYNC_ATTACH_APPLIED")"
    fi
  fi

  # ---- 挂载关系：逐条更新（kernel-node 已由内核回写；local-service 只动 links）----
  # 结果逐条给 updated/skipped/reason，PCC 不用自己推断"谁有没有跟上域名"。
  links_sync_apply "$domain" 1 "" || true

  # 幂等判据：语义字段一致就算没变（不看时间戳，避免"永远 changed"）
  old_domain=""
  if [ -f "$ARGO_SUB_FILE" ]; then
    old_domain=$(jget "$(cat "$ARGO_SUB_FILE" 2>/dev/null)" "domain")
  fi
  if [ "$old_domain" = "$domain" ]; then
    # 事务补写：如果上次 sync 成功但 state 没落（崩溃恢复），这里对齐
    state_set SYNC_DOMAIN "$domain"
    state_set SYNC_AT "$(state_get SYNC_AT "$(argo_utc)")"
    ARGO_OUT_DATA=$(printf '{"synced":true,"changed":false,"domain":%s,"mode":%s,"target":%s,"path":%s,"attachments_applied":%s,"updated_at":%s}' \
      "$(jstr "$domain")" "$(jstr "$mode")" "$(jstr "$target")" "$(jstr "$ARGO_SUB_FILE")" \
      "$(jnum "$attach_attempted")" "$(jstr_or_null "$(state_get SYNC_AT "")")")
    ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"links\":${LINKS_SYNC_JSON:-[]},\"links_updated\":$(jnum "${LINKS_UPDATED:-0}"),\"links_skipped\":$(jnum "${LINKS_SKIPPED:-0}"),\"links_failed\":$(jnum "${LINKS_FAILED:-0}")")
    argo_tunnels_index_write >/dev/null 2>&1 || true
    return 0
  fi

  gen=$(state_get DOMAIN_GENERATION "0"); argo_is_uint "$gen" || gen=0
  snap_core=$(cat <<JSON
{"schema":1,"project":"argo","target":$(jstr "$target"),"domain":$(jstr "$domain"),"url":$(jstr "https://$domain"),"mode":$(jstr "$mode"),"port":$(jnum "$(conf_get PORT "$ARGO_DEF_PORT")"),"generation":$(jnum "$gen"),"previous_domain":$(jstr_or_null "$old_domain"),"updated_at":$(jstr "$(argo_utc)")}
JSON
)

  # 1) 备份上一份可用快照（两份都留：.prev 与 时间戳副本）
  if [ -f "$ARGO_SUB_FILE" ]; then
    cp -f "$ARGO_SUB_FILE" "$ARGO_SUB_PREV" 2>/dev/null || true
    cp -f "$ARGO_SUB_FILE" "$ARGO_SUB_DIR/argo-domain.$(date -u +%Y%m%dT%H%M%SZ).json.bak" 2>/dev/null || true
    argo_prune_backups 5
  fi

  # 2) 原子写新快照
  tmp="$ARGO_SUB_FILE.tmp.$$"
  if ! printf '%s\n' "$snap_core" >"$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    state_set SYNC_FAILED "1"; state_set SYNC_ERROR "WRITE_FAILED"
    ARGO_OUT_DATA="{\"synced\":false,\"reason\":\"WRITE_FAILED\"}"
    return 1
  fi
  chmod 0640 "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$ARGO_SUB_FILE"; then
    rm -f "$tmp" 2>/dev/null || true
    state_set SYNC_FAILED "1"; state_set SYNC_ERROR "WRITE_FAILED"
    ARGO_OUT_DATA="{\"synced\":false,\"reason\":\"WRITE_FAILED\"}"
    return 1
  fi
  changed=1

  # 3) 外部钩子（PCC 的 share export / 内核 kctl 回写）；失败即回滚
  hook=$(conf_get SYNC_HOOK "${ARGO_SYNC_HOOK:-}")
  if [ -n "$hook" ]; then
    local hcmd="${hook//\{domain\}/$domain}"
    if ! ARGO_DOMAIN="$domain" ARGO_MODE="$mode" bash -c "$hcmd" >/dev/null 2>&1; then
      if [ -f "$ARGO_SUB_PREV" ]; then
        cp -f "$ARGO_SUB_PREV" "$ARGO_SUB_FILE" 2>/dev/null || true
      else
        rm -f "$ARGO_SUB_FILE" 2>/dev/null || true
      fi
      last_error_set "SYNC_HOOK_FAILED" "sync hook failed; rolled back to previous snapshot"
      state_set SYNC_FAILED "1"
      state_set SYNC_ERROR "SYNC_HOOK_FAILED: hook failed"
      journal_add "sync_failed" "SYNC_HOOK_FAILED" "hook failed, rolled back" "" "$domain"
      ARGO_OUT_DATA="{\"synced\":false,\"changed\":false,\"reason\":\"SYNC_HOOK_FAILED\",\"rolled_back\":true,\"domain\":$(jstr "$domain"),\"target\":$(jstr "$target")}"
      return 1
    fi
  fi

  state_set SYNC_DOMAIN "$domain"
  state_set SYNC_AT "$(argo_utc)"
  state_set SYNC_FAILED "0"
  state_set SYNC_ERROR ""
  journal_add "sync" "OK" "subscription snapshot updated" "$old_domain" "$domain" \
    "\"target\":$(jstr "$target"),\"changed\":true"
  last_error_clear

  ARGO_OUT_DATA=$(printf '{"synced":true,"changed":true,"domain":%s,"mode":%s,"target":%s,"path":%s,"previous_domain":%s,"attachments_applied":%s,"updated_at":%s}' \
    "$(jstr "$domain")" "$(jstr "$mode")" "$(jstr "$target")" "$(jstr "$ARGO_SUB_FILE")" \
    "$(jstr_or_null "$old_domain")" "$(jnum "$attach_attempted")" "$(jstr "$(state_get SYNC_AT "")")")
  ARGO_OUT_DATA=$(argo_json_append "$ARGO_OUT_DATA" "\"tunnel\":$(jstr "$ARGO_TUNNEL_NAME"),\"links\":${LINKS_SYNC_JSON:-[]},\"links_updated\":$(jnum "${LINKS_UPDATED:-0}"),\"links_skipped\":$(jnum "${LINKS_SKIPPED:-0}"),\"links_failed\":$(jnum "${LINKS_FAILED:-0}")")
  argo_tunnels_index_write >/dev/null 2>&1 || true
  return 0
}

argo_prune_backups() {
  local keep="${1:-5}"
  ls -1t "$ARGO_SUB_DIR"/argo-domain.*.json.bak 2>/dev/null | tail -n "+$((keep + 1))" | while read -r f; do
    rm -f "$f" 2>/dev/null || true
  done
}

# ------------------------------------------------------------
# rollback：回到上一份可用域名 + 订阅快照
# ------------------------------------------------------------
tunnel_rollback() {
  local prev cur snap_prev=""
  cur=$(domain_current_get)
  prev=$(domain_prev_get)

  # 回滚的前提是"确实有一份可用的上一域名"。
  # 历史坑：DOMAIN_PREV 为空时也照样"回滚"，把 DOMAIN_CURRENT 清成空字符串——
  # 那是破坏性的（PCC 会显示域名消失）。这里先判据，再动手。
  if [ -f "$ARGO_SUB_PREV" ]; then
    snap_prev=$(jget "$(cat "$ARGO_SUB_PREV" 2>/dev/null)" "domain")
  fi
  if ! domain_valid "$prev"; then prev="$snap_prev"; fi
  if ! domain_valid "$prev"; then
    journal_add "rollback_skipped" "NO_SNAPSHOT" "no previous valid domain to roll back to"
    ARGO_OUT_DATA=$(printf '{"rolled_back":false,"reason":"NO_SNAPSHOT","current":%s}' \
      "$(jstr_or_null "$cur")")
    return 1
  fi

  if [ -f "$ARGO_SUB_PREV" ]; then
    cp -f "$ARGO_SUB_PREV" "$ARGO_SUB_FILE.tmp.$$" 2>/dev/null &&
      mv -f "$ARGO_SUB_FILE.tmp.$$" "$ARGO_SUB_FILE" 2>/dev/null || {
        rm -f "$ARGO_SUB_FILE.tmp.$$" 2>/dev/null || true
        ARGO_OUT_DATA='{"rolled_back":false,"reason":"WRITE_FAILED"}'
        return 1
      }
  fi

  state_set DOMAIN_CURRENT "$prev"
  state_set DOMAIN_AT "$(argo_utc)"
  state_set SYNC_DOMAIN "$prev"
  state_set SYNC_AT "$(argo_utc)"
  journal_add "rollback" "OK" "rolled back to previous domain snapshot" "$cur" "$prev"
  ARGO_OUT_DATA=$(printf '{"rolled_back":true,"domain":%s,"previous":%s,"path":%s,"note":"订阅已回滚；客户端下次拉订阅即可回到可用域名"}' \
    "$(jstr "$prev")" "$(jstr_or_null "$cur")" "$(jstr "$ARGO_SUB_FILE")")
  return 0
}

# ------------------------------------------------------------
# health：由 argo-health.timer 每 60s 调（也可手动）
#   ① 守护在不在 → 不在就按退避拉起
#   ② quick 域名变了 → journal domain_changed + sync
#   ③ 域名探活失败 N 次 → 记 last_error、按退避重启
# ------------------------------------------------------------
tunnel_health() {
  local mode running domain recorded actions="" restarted=0 changed=0
  local probe_fail_limit="${ARGO_PROBE_FAIL_LIMIT:-3}" fails remaining

  mode=$(state_get MODE "$(conf_get MODE "")")
  [ -n "$mode" ] || { ARGO_OUT_DATA='{"skipped":true,"reason":"never started"}'; return 0; }
  [ "$(state_get INTENT "stopped")" = "running" ] || { ARGO_OUT_DATA='{"skipped":true,"reason":"intent=stopped"}'; return 0; }

  running=$(tunnel_running)
  if [ "$running" != "1" ]; then
    remaining=$(backoff_remaining)
    if [ "$remaining" -gt 0 ]; then
      journal_add "health_wait" "OK" "in backoff, ${remaining}s left"
      ARGO_OUT_DATA="{\"running\":false,\"restarted\":false,\"backoff_remaining\":$(jnum "$remaining")}"
      return 0
    fi
    local delay; delay=$(backoff_bump)
    journal_add "health_restart" "UNIT_INACTIVE" "unit inactive → restart (backoff step ${delay}s)"
    if sup_start; then restarted=1; actions="restarted"; fi
  fi

  if [ "$mode" = "quick" ]; then
    domain=$(domain_extract_quick "$ARGO_CF_LOG" 2>/dev/null || true)
    recorded=$(domain_current_get)
    if domain_valid "$domain"; then
      if [ "$domain" != "$recorded" ]; then
        domain_record "$domain" "quick" || changed=1
        backoff_reset
        last_error_clear
        # 域名变更 → 立即 sync（契约 §4.2 硬要求）
        ARGO_SYNC_QUIET=1 tunnel_sync >/dev/null 2>&1 || true
        actions="${actions:+$actions,}domain_changed+sync"
      fi
      if [ "$changed" != "1" ] && ! domain_probe "$domain" "$(conf_get PROBE_PATH "$ARGO_DEF_PROBE_PATH")"; then
        fails=$(state_get PROBE_FAILS "0"); argo_is_uint "$fails" || fails=0; fails=$((fails + 1))
        state_set PROBE_FAILS "$fails"
        journal_add "probe_failed" "PROBE_FAILED" "http=${ARGO_PROBE_CODE:-000} (${fails}/${probe_fail_limit})" "" "$domain"
        if [ "$fails" -ge "$probe_fail_limit" ]; then
          # 关键：**探测失败不等于隧道坏了**。
          # 探测是从**本机**去访问自己的公网域名；很多 VPS 的出站策略会挡住这条回路
          # （2026-12-12 RN 实测：本机 curl 自己域名 000，而从外网访问同一个域名是 200）。
          # 以前这里连续 3 次失败就 sup_restart → 把一条**正常工作**的隧道反复打断，
          # 顺带把 Cloudflare 的 quick 隧道配额刷成 429，形成"越修越坏"的循环。
          # 现在：只记录（journal + last_error，面板能看到），默认**不重启**；
          # 确需"探测失败就重启"的部署显式设 ARGO_PROBE_RESTART=1。
          last_error_set "PROBE_FAILED" "domain $domain unreachable (http=${ARGO_PROBE_CODE:-000})"
          state_set PROBE_FAILS "0"
          if [ "${ARGO_PROBE_RESTART:-0}" = "1" ]; then
            if sup_restart; then restarted=1; actions="${actions:+$actions,}probe_restart"; fi
          else
            journal_add "probe_no_restart" "OK" \
              "probe failed ${probe_fail_limit} times but restart disabled (ARGO_PROBE_RESTART=0): 本机可能到不了自己的公网域名，重启只会打断正常隧道"
          fi
        fi
      else
        state_set PROBE_FAILS "0"
        # 探测恢复后清掉旧的 PROBE_FAILED/502；但本轮 sync 刚失败时不能清，
        # 否则 status.last_error 会把内核拒绝原因吞掉。
        [ "$(state_get SYNC_FAILED "0")" = "1" ] || last_error_clear
      fi
    else
      journal_add "domain_missing" "DOMAIN_TIMEOUT" "no domain in log while unit active"
      last_error_set "DOMAIN_MISSING" "quick tunnel has no domain in log"
    fi
  fi

  domain=$(domain_current_get)
  ARGO_OUT_DATA="{\"running\":$(jbool "$(tunnel_running)"),\"mode\":$(jstr "$mode"),\"domain\":$(jstr_or_null "$domain"),\"domain_changed\":$(jbool "$changed"),\"restarted\":$(jbool "$restarted"),\"actions\":$(jstr "$actions"),\"reconnects\":$(jnum "$(tunnel_reconnects)")}"
  return 0
}

# ------------------------------------------------------------
# 杂项
# ------------------------------------------------------------
argo_rotate_log() {
  local file="$1" max="$2" size
  [ -f "$file" ] || return 0
  size=$(wc -c <"$file" 2>/dev/null | tr -d ' ')
  argo_is_uint "$size" || return 0
  [ "$size" -gt "$max" ] || return 0
  mv -f "$file" "$file.1" 2>/dev/null || true
  : >"$file"
  return 0
}

# 卸载后不得留残余进程（契约验收第 7 条）
argo_kill_leftovers() {
  local n=0 p
  for p in $(argo_scope_cloudflared_pids); do
    kill -TERM "$p" 2>/dev/null && n=$((n + 1))
  done
  sleep 1
  for p in $(argo_scope_cloudflared_pids); do
    kill -KILL "$p" 2>/dev/null || true
  done
  printf '%s' "$n"
}

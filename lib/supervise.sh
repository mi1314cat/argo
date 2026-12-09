#!/usr/bin/env bash
# lib/supervise.sh —— 无 systemd 环境下的等价守护循环（Alpine/容器/测试机）
#
# 契约 §4.1 允许 "systemd unit（Restart=always、RestartSec=5）或等价的守护循环"。
# 语义对齐 systemd 版本：
#   * 进程退出即拉起；
#   * 快速失败（<60s 又挂）走指数退避 5→10→20→…→300（systemd 是固定 5s，
#     这里更保守，避免把 429 刷成封号）；
#   * 每次拉起都 +1 reconnects，写 journal（systemd 版本读 NRestarts）；
#   * 收到 TERM 干净退出，不留孤儿；PID 文件 + flock 防双开。

set -uo pipefail

_libdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$_libdir/common.sh"
# shellcheck source=lib/json.sh
. "$_libdir/json.sh"
# shellcheck source=lib/state.sh
. "$_libdir/state.sh"

STOP_FLAG="$ARGO_STATE/STOP"
mkdir -p "$ARGO_STATE" 2>/dev/null || true

# 单实例
exec 8>"$ARGO_STATE/supervisor.lock"
if ! flock -n 8; then
  echo "supervise: already running" >&2
  exit 0
fi

echo $$ >"$ARGO_PID_FILE" 2>/dev/null || true
merged=0
trap 'merged=1' TERM INT
trap 'rm -f "$ARGO_PID_FILE"; [ -f "$STOP_FLAG" ] || true' EXIT

rm -f "$STOP_FLAG" 2>/dev/null || true
state_set SUPERVISOR "nohup"
state_set SUPERVISOR_PID "$$"
state_set INTENT "running"

fail=0
child=0
trap 'merged=1; [ "$child" -gt 0 ] && kill -TERM "$child" 2>/dev/null' TERM INT

while [ "$merged" -eq 0 ]; do
  if [ -f "$STOP_FLAG" ]; then
    rm -f "$STOP_FLAG" 2>/dev/null || true
    break
  fi

  started=$(argo_now)
  bash "$_libdir/run.sh" >>"$ARGO_CF_LOG" 2>&1 &
  child=$!
  state_set CF_PID "$child"
  argo_log "supervise: started cloudflared pid=$child"

  wait "$child"
  rc=$?
  child=0
  [ "$merged" -eq 1 ] && break

  lived=$(( $(argo_now) - started ))
  [ "$lived" -lt 0 ] && lived=0

  rec=$(state_get RECONNECTS "0"); argo_is_uint "$rec" || rec=0
  state_set RECONNECTS "$((rec + 1))"

  if [ ! -f "$STOP_FLAG" ] && [ "${INTENT:-running}" != "stopped" ]; then
    if [ "$lived" -lt 60 ]; then
      fail=$((fail + 1))
    else
      fail=0
    fi
    delay=5
    i=1
    while [ "$i" -lt "$fail" ] && [ "$delay" -lt "${ARGO_RESTART_MAX_DELAY:-300}" ]; do
      delay=$((delay * 2)); i=$((i + 1))
    done
    [ "$delay" -le "${ARGO_RESTART_MAX_DELAY:-300}" ] || delay="${ARGO_RESTART_MAX_DELAY:-300}"

    last_error_set "TUNNEL_EXIT" "cloudflared exited (rc=$rc, lived=${lived}s); restart in ${delay}s"
    journal_add "tunnel_exit" "TUNNEL_EXIT" "cloudflared exited rc=$rc lived=${lived}s next_retry=${delay}s" \
      "" "" "\"rc\":$rc,\"lived\":$lived,\"delay\":$delay"
    argo_log "supervise: exit rc=$rc lived=${lived}s → sleep ${delay}s"

    slept=0
    while [ "$slept" -lt "$delay" ] && [ "$merged" -eq 0 ]; do
      [ -f "$STOP_FLAG" ] && break
      sleep 1; slept=$((slept + 1))
    done
  fi
done

rm -f "$STOP_FLAG" "$ARGO_PID_FILE" 2>/dev/null || true
state_set SUPERVISOR_PID ""
state_set CF_PID ""
argo_log "supervise: stopped"
exit 0

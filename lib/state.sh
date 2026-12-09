#!/usr/bin/env bash
# lib/state.sh —— 事件 journal / 退避状态 / 域名历史
#
# 契约 §4：
#   * 域名变更：{ts,event:"domain_changed",from,to} → 触发一次 tunnel sync
#   * 断线重连要退避（指数），失败原因入 journal
#   * journal 保留最近 200 条

# ============================================================
# journal：单行 JSONL，事件即事实
# ============================================================
# journal_add <event> [code] [message] [from] [to] [extra_json]
journal_add() {
  local event="$1" code="${2:-}" msg="${3:-}" from="${4:-}" to="${5:-}" extra="${6:-}"
  local ts line
  ts=$(argo_utc)
  line="{\"ts\":\"$ts\",\"event\":\"$(jesc "$event")\""
  [ -n "$code" ]  && line="$line,\"code\":\"$(jesc "$code")\""
  [ -n "$msg" ]   && line="$line,\"message\":\"$(jesc "$msg")\""
  [ -n "$from" ]  && line="$line,\"from\":\"$(jesc "$from")\""
  [ -n "$to" ]    && line="$line,\"to\":\"$(jesc "$to")\""
  if [ -n "$extra" ]; then
    # extra 必须是调用方拼好的对象体（不含外层括号）
    line="$line,$extra"
  fi
  line="$line}"

  mkdir -p "$ARGO_STATE" 2>/dev/null || true
  printf '%s\n' "$line" >>"$ARGO_JOURNAL" 2>/dev/null || return 1
  journal_rotate
  return 0
}

# 只保留最近 N 条（默认 200），原子替换
journal_rotate() {
  local keep="${ARGO_JOURNAL_KEEP:-200}" n tmp
  [ -f "$ARGO_JOURNAL" ] || return 0
  n=$(wc -l <"$ARGO_JOURNAL" 2>/dev/null | tr -d ' ')
  argo_is_uint "$n" || return 0
  [ "$n" -gt "$keep" ] || return 0
  tmp="$ARGO_JOURNAL.tmp.$$"
  if tail -n "$keep" "$ARGO_JOURNAL" >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ARGO_JOURNAL"
  else
    rm -f "$tmp"
  fi
  return 0
}

# journal_tail <n> → 每行一个 JSON，按时间正序
journal_tail() {
  local n="${1:-20}"
  argo_is_uint "$n" || n=20
  [ -f "$ARGO_JOURNAL" ] || return 0
  tail -n "$n" "$ARGO_JOURNAL" 2>/dev/null
}

journal_count() {
  local n
  [ -f "$ARGO_JOURNAL" ] || { printf '0'; return 0; }
  n=$(wc -l <"$ARGO_JOURNAL" 2>/dev/null | tr -d ' ')
  argo_is_uint "$n" && printf '%s' "$n" || printf '0'
}

# 最近一次某类事件（返回整行）
journal_last_event() {
  local ev="$1"
  [ -f "$ARGO_JOURNAL" ] || return 0
  grep -E "\"event\":\"$(jesc "$ev")\"" "$ARGO_JOURNAL" 2>/dev/null | tail -n1
}

# ============================================================
# last_error：只保留最近一条，供 status 直接给
# ============================================================
last_error_set() {
  local code="$1" msg="$2"
  state_set LAST_ERROR_CODE "$code"
  state_set LAST_ERROR_MESSAGE "$msg"
  state_set LAST_ERROR_TS "$(argo_utc)"
}

last_error_clear() {
  state_set LAST_ERROR_CODE ""
  state_set LAST_ERROR_MESSAGE ""
  state_set LAST_ERROR_TS ""
}

# ============================================================
# 指数退避（断线/拿不到域名时）
# 60 → 120 → 240 → 480 → 600(封顶)；成功即归零
# ============================================================
backoff_get() { argo_kv_get "$ARGO_BACKOFF_FILE" "$1" "${2:-}"; }
backoff_set() { argo_kv_set "$ARGO_BACKOFF_FILE" "$1" "$2" 0600; }

backoff_reset() {
  rm -f "$ARGO_BACKOFF_FILE" 2>/dev/null || true
}

# backoff_bump → 返回本次应等待秒数
backoff_bump() {
  local fails delay max base
  fails=$(backoff_get FAILS "0"); argo_is_uint "$fails" || fails=0
  fails=$((fails + 1))
  base=60; max="${ARGO_BACKOFF_MAX:-600}"
  delay=$base
  local i=1
  while [ "$i" -lt "$fails" ] && [ "$delay" -lt "$max" ]; do
    delay=$((delay * 2)); i=$((i + 1))
  done
  [ "$delay" -le "$max" ] || delay=$max
  backoff_set FAILS "$fails"
  backoff_set DELAY "$delay"
  backoff_set NEXT_TS "$(( $(argo_now) + delay ))"
  backoff_set UPDATED "$(argo_utc)"
  printf '%s' "$delay"
}

# 距离下次可重试还有多少秒（0 = 现在就可以）
backoff_remaining() {
  local next now
  next=$(backoff_get NEXT_TS "0"); argo_is_uint "$next" || next=0
  now=$(argo_now)
  if [ "$next" -le "$now" ]; then printf '0'; else printf '%s' "$((next - now))"; fi
}

# ============================================================
# 域名记录：current / last_good / 变更计数
# ============================================================
domain_current_get() { state_get DOMAIN_CURRENT ""; }
domain_prev_get()    { state_get DOMAIN_PREV ""; }

# domain_record <new_domain> [mode]
# 返回 0=未变 / 1=变更（并写 journal + 更新 last_good）
domain_record() {
  local new="$1" mode="${2:-}" old
  old=$(domain_current_get)
  if [ "$new" = "$old" ]; then
    state_set DOMAIN_SEEN_AT "$(argo_utc)"
    return 0
  fi
  state_set DOMAIN_PREV "$old"
  state_set DOMAIN_CURRENT "$new"
  state_set DOMAIN_AT "$(argo_utc)"
  state_set DOMAIN_SEEN_AT "$(argo_utc)"
  state_set DOMAIN_LAST_GOOD "$new"
  local gen
  gen=$(state_get DOMAIN_GENERATION "0"); argo_is_uint "$gen" || gen=0
  state_set DOMAIN_GENERATION "$((gen + 1))"
  journal_add "domain_changed" "" "domain changed" "$old" "$new" \
    "\"mode\":$(jstr "$mode")"
  return 1
}

# 域名可用性判定：拿到时间超过阈值算 stale（quick 隧道建议 6h）
domain_age_seconds() {
  local at now t
  at=$(state_get DOMAIN_AT "")
  [ -n "$at" ] || { printf '%s' "0"; return 0; }
  t=$(date -u -d "$at" +%s 2>/dev/null) || { printf '0'; return 0; }
  now=$(argo_now)
  [ "$now" -ge "$t" ] && printf '%s' "$((now - t))" || printf '0'
}

domain_is_stale() {
  local age limit="${ARGO_DOMAIN_STALE_S:-21600}"
  age=$(domain_age_seconds)
  [ "$age" -gt "$limit" ]
}

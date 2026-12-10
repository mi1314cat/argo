#!/usr/bin/env bash
# lib/json.sh —— 单行 JSON 信封（schema 1）+ 极简取值
#
# 契约 §2：
#   {"ok":true,"code":"OK","message":"…","data":{…},"meta":{"schema":1,"project":"argo"}}
# 强制要求：
#   * 一次调用只输出一行 JSON 到 stdout，其它一切诊断走 stderr / kctl.log；
#   * 不依赖 jq（目标机可能没有），纯 bash 转义。

# ---------------- 值 ----------------
jesc() {
  local s="${1-}"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  # 其余 C0 控制字符直接剔除，保证输出永远合法（纯 bash，不 fork tr：
  # 本机 fork 约 1ms，但每条 JSON 都会走这里，省下的进程数很可观）
  local ctrl=$'\001-\010\013\014\016-\037'
  s=${s//[$ctrl]/}
  printf '%s' "$s"
}

jstr() { printf '"%s"' "$(jesc "${1-}")"; }

# jbool <0|1> → true/false
jbool() { if [ "${1:-0}" = "1" ]; then printf 'true'; else printf 'false'; fi; }

# jnum <值> → 数字；非法给 0
jnum() { if argo_is_uint "${1:-}" || [[ ${1:-} =~ ^-?[0-9]+$ ]]; then printf '%s' "$1"; else printf '0'; fi; }

# jstr_or_null <值> → null 或字符串
jstr_or_null() { if [ -z "${1-}" ]; then printf 'null'; else jstr "$1"; fi; }

# argo_json_append <data_json> <key:value 片段>
# 在已构造好的 data 对象尾部追加字段（保持单行；data 必须是已闭合的 {...}）
argo_json_append() {
  local data="${1:-{\}}" frag="${2:-}"
  [ -n "$frag" ] || { printf '%s' "$data"; return 0; }
  case "$data" in
    *\}) printf '%s,%s}' "${data%\}}" "$frag" ;;
    *) printf '{%s,%s}' "${data#\{}" "$frag" ;;
  esac
}

# ---------------- 信封 ----------------
# 全局暂存：由调用方 emit_* 前设置
ARGO_EMIT_T0="${ARGO_EMIT_T0:-$(date +%s)}"

# _envelope <ok:1|0> <code> <message> <data_json>
_envelope() {
  local ok="$1" code="$2" msg="$3" data="${4:-{\}}"
  [ -n "$data" ] || data='{}'
  printf '{"ok":%s,"code":"%s","message":"%s","data":%s,"meta":{"schema":%s,"project":"%s"}}\n' \
    "$(jbool "$ok")" "$(jesc "$code")" "$(jesc "$msg")" "$data" "$ARGO_SCHEMA" "$ARGO_PROJECT"
}

# emit_ok <code> <message> [data_json]
emit_ok() { _envelope 1 "${1:-OK}" "${2:-}" "${3:-}"; }

# emit_err <code> <message> [data_json] <exit>
emit_err() {
  local code="${1:-INTERNAL}" msg="${2:-}" data="${3:-}" rc="${4:-1}"
  _envelope 0 "$code" "$msg" "$data"
  return "$rc"
}

# ---------------- 只读取值（TUI 用；取**首个**同名扁平键） ----------------
# 历史坑：用 sed 的贪婪匹配，`"domain"` 会命中嵌套 sync.domain 的最后一次出现，
# 于是面板显示的域名和 status 里的域名可能不是同一个。这里改成"首个出现 + 显式类型分支"。
jget() {
  local json="${1-}" key="${2-}"
  [ -n "$json" ] && [ -n "$key" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    # 调用方传进来的是整个信封：优先取 data.<key>，再退回顶层 <key>；
    # 注意 false 不能用 // 兜底（false // x 会变成 x），所以显式判 null。
    printf '%s' "$json" | jq -r --arg k "$key" '
      (if type == "object" then (.data // {})[$k] else null end) as $d
      | (if $d == null then (if type == "object" then .[$k] else null end) else $d end) as $v
      | if $v == null then empty else ($v | tostring) end' 2>/dev/null && return 0
  fi
  printf '%s' "$json" | tr -d '\n' | awk -v k="\"$key\"" '
    {
      i = index($0, k)
      if (i == 0) exit
      rest = substr($0, i + length(k))
      sub(/^[[:space:]]*:[[:space:]]*/, "", rest)
      if (substr(rest, 1, 1) == "\"") {
        rest = substr(rest, 2); sub(/".*$/, "", rest); print rest; exit
      } else {
        sub(/[,}].*$/, "", rest); gsub(/[[:space:]]/, "", rest); print rest; exit
      }
    }'
}

# jget_bool <json> <key> → 1/0
jget_bool() {
  case "$(jget "${1-}" "${2-}")" in true|1) printf '1' ;; *) printf '0' ;; esac
}

# jget_num <json> <key> → 数字（无则 0）
jget_num() {
  local v; v=$(jget "${1-}" "${2-}")
  argo_is_uint "$v" && printf '%s' "$v" || printf '0'
}

# ---------------- 人类可读（仅 TUI 使用，不参与契约） ----------------
# jpretty : 有 jq 用 jq，没有就原样回显
jpretty() {
  local json="${1-}"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq . 2>/dev/null && return 0
  fi
  printf '%s\n' "$json"
}

# 把 JSON 里的转义还原成可读文本（message 展示用）
junesc() {
  local s="${1-}"
  s=${s//\\n/ }
  s=${s//\\r/}
  s=${s//\\t/ }
  s=${s//\\\"/\"}
  s=${s//\\\\/\\}
  printf '%s' "$s"
}

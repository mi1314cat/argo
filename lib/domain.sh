#!/usr/bin/env bash
# lib/domain.sh —— 域名提取与校验
#
# 历史教训（见 docs/PROJECT.md 对照表）：
#   argosbx 用 `grep trycloudflare | awk 'NR==2'` 取第 2 条命中——日志多打一行框线就取错。
#   本实现改为：正则扫描 + 取**最后一条**命中（cloudflared 重连后会重新打印 URL，
#   最后一条才是当前有效域名），并对结果做格式校验。

ARGO_TUNNEL_DOMAIN_RE='https://[A-Za-z0-9][A-Za-z0-9-]*\.trycloudflare\.com'

# domain_extract_quick <logfile>
# 成功: stdout 域名（不带 scheme）；失败: 返回 1
domain_extract_quick() {
  local log="${1:-$ARGO_CF_LOG}" tail_n="${2:-400}" url
  [ -f "$log" ] || return 1
  url=$(tail -n "$tail_n" "$log" 2>/dev/null | grep -oE "$ARGO_TUNNEL_DOMAIN_RE" | tail -n1)
  [ -n "$url" ] || return 1
  printf '%s' "${url#https://}"
}

# domain_extract_quick_all <logfile> → 去重后的全部域名（诊断用）
domain_extract_quick_all() {
  local log="${1:-$ARGO_CF_LOG}"
  [ -f "$log" ] || return 0
  grep -oE "$ARGO_TUNNEL_DOMAIN_RE" "$log" 2>/dev/null | sed 's#^https://##' | awk '!seen[$0]++'
}

# domain_valid <domain> —— 只做格式校验，不做 DNS
domain_valid() {
  local d="${1:-}"
  [ -n "$d" ] || return 1
  case "$d" in
    *[[:space:]]*) return 1 ;;
  esac
  printf '%s' "$d" | grep -qE '^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z]{2,}$'
}

# domain_is_quick <domain>
domain_is_quick() {
  case "${1:-}" in
    *.trycloudflare.com) return 0 ;;
    *) return 1 ;;
  esac
}

# domain_probe <domain> [path] —— 真探活（2xx/3xx 视为活；000/超时判死）
# 说明：探测打的是隧道域名本身，不触碰本地节点；失败不等于"账号/配置错"。
domain_probe() {
  local d="${1:-}" path="${2:-/}" code timeout="${ARGO_PROBE_TIMEOUT:-8}"
  [ -n "$d" ] || return 1
  command -v curl >/dev/null 2>&1 || return 0   # 没 curl 就不阻塞 start，交给 health 定时器
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$timeout" "https://$d$path" 2>/dev/null) || code="000"
  ARGO_PROBE_CODE="$code"
  case "$code" in
    2*|3*|4*) return 0 ;;   # 4xx 说明隧道已通、只是源站应用回了 4xx
    *) return 1 ;;
  esac
}

# 等到出现域名（quick 模式 start 用）
# domain_wait <timeout_s> → 打印域名 / 超时返回 6
domain_wait() {
  local timeout="${1:-45}" waited=0 d
  while [ "$waited" -lt "$timeout" ]; do
    if d=$(domain_extract_quick "$ARGO_CF_LOG" 2>/dev/null); then
      if domain_valid "$d"; then printf '%s' "$d"; return 0; fi
    fi
    sleep 2; waited=$((waited + 2))
  done
  return "$ARGO_E_TIMEOUT"
}

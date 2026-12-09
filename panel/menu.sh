#!/usr/bin/env bash
# panel/menu.sh —— 终端面板（人类入口）
#
# 铁律：本文件**只**调 kctl.sh（从不直接读写状态文件、从不直接起停进程）。
#   → 终端里点到的每一步，PCC 用同样的 kctl 子命令都能调；
#   → 面板与 PCC 不会出现"两套逻辑、两个真相"。
#
# 非交互等价物（脚本/CI/PCC 用这些，不要调菜单）：
#   kctl.sh status --json
#   kctl.sh tunnel start --tunnel quick --port 8080 --json
#   kctl.sh tunnel start --tunnel named --token "$TOKEN" --domain tun.example.com --json
#   kctl.sh tunnel domain|sync|rollback|stop --json
#   kctl.sh journal --limit 20 --json

set -uo pipefail

PANEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$PANEL_DIR/.." && pwd)"
KCTL="${ARGO_KCTL:-$ROOT_DIR/kctl.sh}"
INSTALL_SH="${ARGO_INSTALL_SH:-$ROOT_DIR/install.sh}"
[ -x "$KCTL" ] || KCTL="/opt/argo/kctl.sh"
[ -f "$INSTALL_SH" ] || INSTALL_SH="/opt/argo/install.sh"

# 先 common（提供 argo_is_uint 等基础函数与路径），再 json（jget/jnum/jpretty）
# shellcheck source=lib/common.sh
. "$ROOT_DIR/lib/common.sh" 2>/dev/null || . /opt/argo/lib/common.sh
# shellcheck source=lib/json.sh
. "$ROOT_DIR/lib/json.sh" 2>/dev/null || . /opt/argo/lib/json.sh

C_RESET=$'\033[0m'; C_B=$'\033[1m'; C_G=$'\033[32m'; C_R=$'\033[31m'
C_Y=$'\033[33m'; C_C=$'\033[36m'; C_M=$'\033[35m'

LINE="────────────────────────────────────────────────────────"

# 只允许通过 kctl 获取事实
kc() { "$KCTL" "$@" --json 2>/dev/null; }

pause() { printf '\n%s按回车继续…%s' "$C_Y" "$C_RESET"; read -r _ || true; }

ok_mark() { if [ "${1:-0}" = "1" ]; then printf '%s● 在跑%s' "$C_G" "$C_RESET"; else printf '%s○ 未运行%s' "$C_R" "$C_RESET"; fi; }

# ============================================================
# 头部：一眼看到"是否在跑 / 域名 / 多久没更新"
# ============================================================
header() {
  local j mode running domain url stale age unit_state rec
  j=$(kc status)
  mode=$(jget "$j" mode); running=$(jget_bool "$j" running)
  domain=$(jget "$j" domain); stale=$(jget_bool "$j" stale)
  age=$(jget_num "$j" domain_age_s); unit_state=$(jget "$j" unit_state)
  rec=$(jget_num "$j" reconnects)

  printf '\n%s╔══════════════════════════════════════════════════════╗%s\n' "$C_M" "$C_RESET"
  printf '%s║%s %sArgo 隧道面板%s  %s\n' "$C_M" "$C_RESET" "$C_B" "$C_RESET" "" 
  printf '%s╚══════════════════════════════════════════════════════╝%s\n' "$C_M" "$C_RESET"
  printf '  %s  %s  模式: %-6s  守护: %s  重连: %s\n' \
    "$(ok_mark "$running")" "" "${mode:--}" "${unit_state:--}" "$rec"
  if [ -n "$domain" ]; then
    if [ "$stale" = "1" ]; then
      printf '  域名: %s%s%s  %s(已 %ss 未刷新，可能已失效)%s\n' "$C_C" "$domain" "$C_RESET" "$C_Y" "$age" "$C_RESET"
    else
      printf '  域名: %s%s%s  （%ss 前刷新）\n' "$C_C" "$domain" "$C_RESET" "$age"
    fi
  else
    printf '  域名: %s（尚未拿到）%s\n' "$C_Y" "$C_RESET"
  fi
  printf '%s\n' "$LINE"
}

# ============================================================
# 动作
# ============================================================
act_install() {
  printf '\n%s[安装/更新]%s cloudflared + systemd 单元（Restart=always, RestartSec=5）\n' "$C_B" "$C_RESET"
  printf '这会把 cloudflared 装到 /opt/argo，并写入 argo-tunnel.service。继续？[y/N] '
  read -r a || true
  case "${a:-}" in y|Y|yes|YES) ;; *) return 0 ;; esac
  [ -f "$INSTALL_SH" ] || { printf '%s找不到 install.sh：%s%s\n' "$C_R" "$INSTALL_SH" "$C_RESET"; return 1; }
  bash "$INSTALL_SH" --yes
  pause
}

pick_port() {
  local cur="${1:-8080}" p
  printf '本地端口（被穿透的服务端口，默认 %s）: ' "$cur"
  read -r p || true
  printf '%s' "${p:-$cur}"
}

act_start() {
  local mode
  printf '\n选择隧道方式：\n'
  printf '  1) 临时隧道 quick   —— 免登录、即开即用；%s域名每次重建都会变%s\n' "$C_Y" "$C_RESET"
  printf '  2) 命名隧道 named   —— 域名固定（token 方式，Cloudflare 面板复制）%s推荐长期用%s\n' "$C_G" "$C_RESET"
  printf '  3) 命名隧道 named   —— 域名固定（credentials JSON 文件方式）\n'
  printf '  0) 返回\n'
  printf '选择: '
  read -r mode || true
  case "${mode:-}" in
    1)
      local port j
      port=$(pick_port "$(kc status | sed -n 's/.*"port":\([0-9]*\).*/\1/p' | head -n1)")
      j=$(kc tunnel start --tunnel quick --port "$port" --timeout 60)
      show_result "$j" "临时隧道"
      ;;
    2)
      local token domain j
      printf 'Token（Cloudflare Zero Trust → Tunnels → 复制 token，输入不回显）：'
      read -r -s token || true; printf '\n'
      [ -n "$token" ] || { printf '%sToken 不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
      printf '你在 Cloudflare 上绑定的域名（如 tun.example.com）: '
      read -r domain || true
      j=$(kc tunnel start --tunnel named --token "$token" --domain "$domain" --timeout 45)
      show_result "$j" "命名隧道(token)"
      ;;
    3)
      local creds domain j
      printf 'credentials JSON 路径（如 /etc/argo/<uuid>.json）: '
      read -r creds || true
      [ -f "$creds" ] || { printf '%s文件不存在：%s%s\n' "$C_R" "$creds" "$C_RESET"; pause; return 1; }
      printf '隧道域名（如 tun.example.com）: '
      read -r domain || true
      j=$(kc tunnel start --tunnel named --creds "$creds" --domain "$domain" --timeout 45)
      show_result "$j" "命名隧道(creds)"
      ;;
    *) return 0 ;;
  esac
  pause
}

show_result() {
  local j="${1:-}" who="${2:-}"
  if [ "$(jget_bool "$j" ok)" = "1" ] || printf '%s' "$j" | grep -q '"ok":true'; then
    printf '%s[OK]%s %s 已启动\n' "$C_G" "$C_RESET" "$who"
    printf '  域名: %s%s%s\n' "$C_C" "$(jget "$j" domain)" "$C_RESET"
  else
    printf '%s[失败]%s %s: %s\n' "$C_R" "$C_RESET" "$(jget "$j" code)" "$(jget "$j" message)"
    local hint; hint=$(jget "$j" hint)
    [ -n "$hint" ] && printf '  提示: %s\n' "$hint"
  fi
}

act_domain() {
  local j d url
  j=$(kc tunnel domain); d=$(jget "$j" domain); url=$(jget "$j" url)
  if [ -n "$d" ]; then
    printf '\n当前域名: %s%s%s\n' "$C_C" "$d" "$C_RESET"
    printf '完整地址: %s%s%s\n' "$C_G" "${url:-https://$d}" "$C_RESET"
    printf '订阅快照: kctl.sh tunnel sync（域名变了会自动做一次）\n'
  else
    printf '\n%s尚未拿到域名%s（原因: %s）\n' "$C_Y" "$C_RESET" "$(jget "$j" reason)"
  fi
  pause
}

act_status() {
  printf '\n'; kc status | jpretty 2>/dev/null || kc status
  pause
}

act_logs() {
  local st log
  st=$(kc version | sed -n 's/.*"state_dir":"\([^"]*\)".*/\1/p' | head -n1)
  log="${st:-/var/lib/argo}/cloudflared.log"
  printf '\n隧道日志 %s（末尾 40 行）：\n%s\n' "$log" "$LINE"
  if [ -f "$log" ]; then tail -n 40 "$log"; else printf '%s（还没有日志：可能从未启动）%s\n' "$C_Y" "$C_RESET"; fi
  printf '\n最近事件（journal，末尾 15 条）：\n%s\n' "$LINE"
  kc journal --limit 15 | sed 's/},{/}\n{/g' | tail -n 15
  pause
}

act_sync() {
  local j
  j=$(kc tunnel sync)
  printf '\n%s\n' "$(jget "$j" message)"
  printf '  域名: %s  变更: %s  目标: %s\n' "$(jget "$j" domain)" "$(jget_bool "$j" changed)" "$(jget "$j" target)"
  pause
}

act_stop() {
  local j
  printf '\n确认停止隧道并关闭守护？[y/N] '
  read -r a || true
  case "${a:-}" in y|Y|yes|YES) ;; *) return 0 ;; esac
  j=$(kc tunnel stop)
  printf '%s[OK]%s %s\n' "$C_G" "$C_RESET" "$(jget "$j" message)"
  pause
}

act_restart() {
  local j
  j=$(kc tunnel restart)
  printf '\n%s\n  域名: %s\n' "$(jget "$j" message)" "$(jget "$j" domain)"
  pause
}

act_rollback() {
  local j
  printf '\n回滚 = 恢复上一份可用域名 + 订阅快照（不重启进程）。继续？[y/N] '
  read -r a || true
  case "${a:-}" in y|Y|yes|YES) ;; *) return 0 ;; esac
  j=$(kc tunnel rollback)
  if printf '%s' "$j" | grep -q '"ok":true'; then
    printf '%s[OK]%s 已回滚到 %s\n' "$C_G" "$C_RESET" "$(jget "$j" domain)"
  else
    printf '%s[失败]%s %s（还没有可回滚的快照）\n' "$C_R" "$C_RESET" "$(jget "$j" message)"
  fi
  pause
}

# ============================================================
# 主循环
# ============================================================
main() {
  command -v "$KCTL" >/dev/null 2>&1 || [ -x "$KCTL" ] || {
    printf '%s找不到 kctl.sh（%s）。先跑 install.sh%s\n' "$C_R" "$KCTL" "$C_RESET"; exit 1; }

  while true; do
    header
    printf '  1) 安装/更新 cloudflared 与守护单元\n'
    printf '  2) 选择隧道方式并启动（临时 / 命名）\n'
    printf '  3) 查看当前域名\n'
    printf '  4) 状态（running/域名/uptime/last_error/reconnects）\n'
    printf '  5) 日志与最近事件\n'
    printf '  6) 同步订阅（把域名回写节点/订阅）\n'
    printf '  7) 重启隧道\n'
    printf '  8) 停止隧道\n'
    printf '  9) 回滚到上一份可用域名/订阅快照\n'
    printf '  0) 退出\n'
    printf '选择: '
    read -r ch || true
    case "${ch:-}" in
      1) act_install ;;
      2) act_start ;;
      3) act_domain ;;
      4) act_status ;;
      5) act_logs ;;
      6) act_sync ;;
      7) act_restart ;;
      8) act_stop ;;
      9) act_rollback ;;
      0|q|Q) printf '再见。\n'; exit 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

main "$@"

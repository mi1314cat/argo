#!/usr/bin/env bash
# panel/menu.sh —— Argo 终端面板（人类入口）
#
# 铁律（评审逐条对）：
#   1. 本文件**只**调 kctl.sh（`--json` 信封），从不直接读写状态/配置文件，也不起停进程。
#      → 终端里点到的每一步，PCC 用同样的 kctl 子命令都能调；
#      → 面板与 PCC 不会出现"两套逻辑、两个真相"。
#   2. 面板不判断业务真值：running / 域名 / stale / 退避 / 挂载数 全部来自 JSON。
#   3. 能力为 false 的项**不放按钮**：只打印 capabilities 给的 reason，绝不硬做、绝不假装成功。
#   4. **唯一例外**：安装/更新/卸载调用仓库自带的 install.sh（见 act_install）。
#      安装发生在 kctl 可用之前，是"把项目铺到机器上"的动作；这是本文件唯一一处非 kctl 调用。
#
# 非交互等价物（脚本/CI/PCC 用这些，不要调菜单）：
#   kctl.sh version|capabilities --json
#   kctl.sh status [--name <t>] --json
#   kctl.sh tunnels list --json
#   kctl.sh tunnel start|stop|restart|domain|sync|rollback [--name <t>] --json
#   kctl.sh tunnel login [--status] --json  /  tunnel create --name <t> --hostname <h> --json
#   kctl.sh tunnel attach --kind kernel-node|local-service … --json
#   kctl.sh route add|list|remove --name <t> … --json
#   kctl.sh links list --json
#   kctl.sh health [--name <t>|--all] --json
#   kctl.sh journal [--limit N] [--name <t>] --json
#   kctl.sh logs [--name <t>] [--lines N] --json

set -uo pipefail

PANEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$PANEL_DIR/.." && pwd)"
KCTL="${ARGO_KCTL:-$ROOT_DIR/kctl.sh}"
INSTALL_SH="${ARGO_INSTALL_SH:-$ROOT_DIR/install.sh}"
[ -x "$KCTL" ] || KCTL="${CATMI_ROOT:-/root/catmi}/argo/kctl.sh"
[ -x "$KCTL" ] || KCTL="/opt/argo/kctl.sh"
[ -f "$INSTALL_SH" ] || INSTALL_SH="${CATMI_ROOT:-/root/catmi}/argo/install.sh"
[ -f "$INSTALL_SH" ] || INSTALL_SH="/opt/argo/install.sh"

# 先 common（路径/基础函数），再 json（jget/jnum/jpretty）
# shellcheck source=lib/common.sh
. "$ROOT_DIR/lib/common.sh" 2>/dev/null || . "${CATMI_ROOT:-/root/catmi}/argo/lib/common.sh" 2>/dev/null || . /opt/argo/lib/common.sh
# shellcheck source=lib/json.sh
. "$ROOT_DIR/lib/json.sh" 2>/dev/null || . "${CATMI_ROOT:-/root/catmi}/argo/lib/json.sh" 2>/dev/null || . /opt/argo/lib/json.sh

C_RESET=$'\033[0m'; C_B=$'\033[1m'; C_G=$'\033[32m'; C_R=$'\033[31m'
C_Y=$'\033[33m'; C_C=$'\033[36m'; C_M=$'\033[35m'
LINE="────────────────────────────────────────────────────────"

# 当前操作的隧道（默认隧道叫 default；切换后所有动作都带 --name）
CUR="default"

# ============================================================
# 与 kctl 的唯一通道
# ============================================================
kc() { "$KCTL" "$@" --json 2>/dev/null; }

# ============================================================
# 取值：面板自己的 jget（**纯 bash，不用 jq、不 fork**）
#   为什么覆盖 lib/json.sh 的实现：那边的 jget 优先走 jq，而 jq 每次启动在慢机器/
#   虚拟化上要 100ms 量级；一屏要读十几个字段，会把"每屏刷新"拖成 1s+。
#   这里用 bash 参数展开做"首个 `"key":` 之后取值"，一次取值是微秒级；
#   冒号包含在搜索串里，所以 `"unit"` 不会误中 `"unit_state"`。
#   嵌套对象（origin/sync/last_error）先用 sub_obj 切出来再取。
# ============================================================
jget() {
  local json="${1-}" key="${2-}" rest val
  [ -n "$json" ] && [ -n "$key" ] || return 0
  rest="$json"
  case "$rest" in
    *"\"$key\":"*) rest="${rest#*\"$key\":}" ;;
    *) return 0 ;;
  esac
  case "$rest" in
    \"*)
      rest="${rest#\"}"
      val=""
      while [ -n "$rest" ]; do
        case "$rest" in
          \\*)
            # 保留转义序列，最后统一还原（jesc 只会产出 \\ \" \n \r \t）
            val="$val${rest:0:2}"; rest="${rest:2}" ;;
          \"*)
            rest="${rest#\"}"; break ;;
          *)
            val="$val${rest:0:1}"; rest="${rest:1}" ;;
        esac
      done
      val="${val//\\\"/\"}"
      val="${val//\\\\/\\}"
      val="${val//\\n/ }"
      val="${val//\\r/ }"
      val="${val//\\t/ }"
      printf '%s' "$val"
      return 0 ;;
    *)
      # 注意：不能用 ${rest%%[,}]*} —— `}` 会被当成参数展开的结束符，pattern 被截断。
      if [[ $rest =~ ^([^,}]*) ]]; then val="${BASH_REMATCH[1]}"; else val="$rest"; fi
      case "$val" in
        null) return 0 ;;
        *) printf '%s' "${val//[[:space:]]/}"; return 0 ;;
      esac ;;
  esac
}

jget_bool() {
  case "$(jget "${1-}" "${2-}")" in true|1) printf '1' ;; *) printf '0' ;; esac
}

jget_num() {
  local v; v=$(jget "${1-}" "${2-}")
  argo_is_uint "$v" && printf '%s' "$v" || printf '0'
}

jok() { [ "$(jget_bool "${1-}" ok)" = "1" ]; }

# 取某个"扁平子对象"，例如 status 里的 last_error{code,message,ts}
sub_obj() {
  local json="${1-}" key="${2-}" rest out i ch depth instr esc
  [ -n "$json" ] && [ -n "$key" ] || return 0
  case "$json" in
    *"\"$key\":{"*) rest="${json#*\"$key\":\{}" ;;
    *) return 0 ;;
  esac
  # 从 `{` 之后开始做一次"括号深度 + 字符串状态"扫描，取到配对的 `}`
  out="{"; depth=1; instr=0; esc=0; i=0
  while [ "$i" -lt "${#rest}" ]; do
    ch="${rest:$i:1}"; i=$((i + 1)); out="$out$ch"
    if [ "$instr" = "1" ]; then
      if [ "$esc" = "1" ]; then esc=0
      elif [ "$ch" = '\' ]; then esc=1
      elif [ "$ch" = '"' ]; then instr=0
      fi
      continue
    fi
    case "$ch" in
      '"') instr=1 ;;
      '{') depth=$((depth + 1)) ;;
      '}')
        depth=$((depth - 1))
        [ "$depth" = "0" ] && { printf '%s' "$out"; return 0; }
        ;;
    esac
  done
  printf '%s' "$out"
}

# 把信封里 "key":[...] 的对象数组拆成"每行一个对象"（不依赖 jq）
json_array_objects() {
  awk -v key="$2" '
    { s = s $0 }
    END {
      pat = "\"" key "\":["
      i = index(s, pat)
      if (i == 0) exit 0
      j = i + length(pat) - 1          # 这一位是 [
      depth = 0; instr = 0; esc = 0; start = 0
      for (; j <= length(s); j++) {
        c = substr(s, j, 1)
        if (instr) {
          if (esc) esc = 0
          else if (c == "\\") esc = 1
          else if (c == "\"") instr = 0
          continue
        }
        if (c == "\"") { instr = 1; continue }
        if (c == "[" || c == "{") {
          depth++
          if (c == "{" && depth == 2) start = j
          continue
        }
        if (c == "]" || c == "}") {
          if (c == "}" && depth == 2) print substr(s, start, j - start + 1)
          depth--
          if (depth == 0) exit 0
          continue
        }
      }
    }' <<<"${1-}"
}

# 把 "key":["a","b"] 的字符串数组逐行打印（还原 \\ \" \n \r \t；kctl 的 jesc 只会产出这几种）
json_array_strings() {
  awk -v key="$2" '
    { s = s $0 }
    END {
      pat = "\"" key "\":["
      i = index(s, pat)
      if (i == 0) exit 0
      j = i + length(pat) - 1
      n = length(s); instr = 0; esc = 0; buf = ""
      for (j++; j <= n; j++) {
        c = substr(s, j, 1)
        if (instr) {
          if (esc) {
            if (c == "n") buf = buf "\n"
            else if (c == "r") buf = buf "\r"
            else if (c == "t") buf = buf "\t"
            else buf = buf c
            esc = 0
          } else if (c == "\\") esc = 1
          else if (c == "\"") { print buf; instr = 0; buf = "" }
          else buf = buf c
          continue
        }
        if (c == "\"") { instr = 1; continue }
        if (c == "]") exit 0
      }
    }' <<<"${1-}"
}

# 能力表：命令名 + true/false（每行一条）
# 注意替换后行尾还跟着 ,"since":... 等字段，不能用 $ 锚定，
# 否则真实 capabilities 一条都匹配不到（诊断页合计恒为 0）。
caps_rows() {
  printf '%s' "${1-}" \
    | sed -E 's/"([a-z][a-z0-9.]*)":\{"supported":(true|false)/\n\1 \2/g' \
    | grep -oE '^[a-z][a-z0-9.]* (true|false)' || true
}

cap_supported() {
  local caps="${1-}" key="${2-}"
  case "$key" in ''|*[!a-zA-Z0-9._-]*) printf '0'; return 0 ;; esac
  if printf '%s' "$caps" | grep -q "\"$key\":{\"supported\":true"; then
    printf '1'
  else
    printf '0'
  fi
}

cap_reason() {
  local caps="${1-}" key="${2-}"
  case "$key" in ''|*[!a-zA-Z0-9._-]*) return 0 ;; esac
  printf '%s' "$caps" \
    | grep -o "\"$key\":{\"supported\":false[^}]*}" \
    | head -n 1 \
    | grep -o '"reason":"[^"]*"' \
    | head -n 1 \
    | sed 's/^"reason":"//; s/"$//'
}

# 需要某能力；false 时打印 reason 并返回 1（绝不硬做）
need_cap() {
  local caps="${1-}" key="${2-}" label="${3:-$2}" why
  [ "$(cap_supported "$caps" "$key")" = "1" ] && return 0
  why=$(cap_reason "$caps" "$key")
  printf '%s[不可用]%s %s：%s\n' "$C_Y" "$C_RESET" "$label" "${why:-capabilities 未声明 supported=true}"
  return 1
}

# ============================================================
# 小工具
# ============================================================
pause() { printf '\n%s按回车继续…%s' "$C_Y" "$C_RESET"; read -r _ || true; }

yes_no() { # yes_no <提示> → 0=yes 1=no（EOF 视为 no）
  local ans
  printf '%s [y/N] ' "$1"
  read -r ans || true
  case "${ans:-}" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

ask() { # ask <提示> [默认值] → stdout；EOF 时回默认值
  local prompt="$1" def="${2:-}" ans
  if [ -n "$def" ]; then
    printf '%s（默认 %s）: ' "$prompt" "$def" >&2
  else
    printf '%s: ' "$prompt" >&2
  fi
  read -r ans || true
  printf '%s' "${ans:-$def}"
}

fmt_age() {
  local s="${1:-0}"
  argo_is_uint "$s" || s=0
  if [ "$s" -lt 60 ]; then
    printf '%ss' "$s"
  elif [ "$s" -lt 3600 ]; then
    printf '%sm%ss' "$((s / 60))" "$((s % 60))"
  else
    printf '%sh%sm' "$((s / 3600))" "$(((s % 3600) / 60))"
  fi
}

ok_mark() { if [ "${1:-0}" = "1" ]; then printf '%s● 在跑%s' "$C_G" "$C_RESET"; else printf '%s○ 未运行%s' "$C_R" "$C_RESET"; fi; }

login_state_word() {
  case "${1:-}" in
    done) printf '已授权' ;;
    waiting) printf '等待浏览器确认' ;;
    expired) printf '已过期' ;;
    failed) printf '失败' ;;
    none|"") printf '未开始' ;;
    *) printf '%s' "$1" ;;
  esac
}

# ============================================================
# 输出：成功打印常用字段，失败打印 code/message/reason/hint
# ============================================================
show_result() {
  local j="${1-}" who="${2:-}" k v origin
  if jok "$j"; then
    printf '%s[OK]%s %s\n' "$C_G" "$C_RESET" "$who"
    for k in name hostname domain url tunnel_id creds cert config attached kind ref node project route; do
      v=$(jget "$j" "$k")
      [ -n "$v" ] || continue
      case "$v" in
        true|false) printf '  %s: %s\n' "$k" "$( [ "$v" = "true" ] && printf '是' || printf '否')" ;;
        *) printf '  %s: %s\n' "$k" "$v" ;;
      esac
    done
    origin=$(sub_obj "$j" origin)
    [ -n "$origin" ] && printf '  入口: %s:%s\n' "$(jget "$origin" proto)" "$(jget "$origin" port)"
  else
    printf '%s[失败]%s %s: %s\n' "$C_R" "$C_RESET" "$(jget "$j" code)" "$(jget "$j" message)"
    v=$(jget "$j" reason); [ -n "$v" ] && printf '  原因: %s\n' "$v"
    v=$(jget "$j" hint); [ -n "$v" ] && printf '  提示: %s\n' "$v"
  fi
}

# ============================================================
# header：每屏回答"在跑吗/什么模式/哪条隧道/域名多新/谁在守护/重连几次/上次错什么/挂了几项"
# ============================================================
header() {
  local j running mode dom age stale sup unit rec natts ec em lj lstate lzone
  j=$(kc status --name "$CUR")
  lj=$(kc tunnel login --status)
  lstate=$(jget "$lj" state); [ -n "$lstate" ] || lstate="none"
  lzone=$(jget "$lj" zone_name); [ -n "$lzone" ] || lzone=$(jget "$lj" zone)

  running=$(jget_bool "$j" running)
  mode=$(jget "$j" mode); [ -n "$mode" ] || mode="-"
  dom=$(jget "$j" domain)
  age=$(jget_num "$j" domain_age_s)
  stale=$(jget_bool "$j" stale)
  sup=$(jget "$j" supervisor); [ -n "$sup" ] || sup="-"
  unit=$(jget "$j" unit); [ -n "$unit" ] || unit="-"
  rec=$(jget_num "$j" reconnects)
  natts=$(jget_num "$j" attachments_count)
  em=$(jget "$j" last_error_message)
  ec=$(jget "$(sub_obj "$j" last_error)" code)

  printf '\n%s╔══════════════════════════════════════════════════════╗%s\n' "$C_M" "$C_RESET"
  printf '%s║%s %sArgo 隧道面板%s  %s\n' "$C_M" "$C_RESET" "$C_B" "$C_RESET" ""
  printf '%s╚══════════════════════════════════════════════════════╝%s\n' "$C_M" "$C_RESET"
  printf '  %s   模式: %-6s 当前隧道: %s%s%s\n' \
    "$(ok_mark "$running")" "$mode" "$C_B" "$CUR" "$C_RESET"
  if [ -n "$dom" ]; then
    if [ "$stale" = "1" ]; then
      printf '  域名: %s%s%s  %s(已 %s 未刷新，可能已失效)%s\n' \
        "$C_C" "$dom" "$C_RESET" "$C_Y" "$(fmt_age "$age")" "$C_RESET"
    else
      printf '  域名: %s%s%s  （%s前刷新）\n' "$C_C" "$dom" "$C_RESET" "$(fmt_age "$age")"
    fi
  else
    printf '  域名: %s（尚未拿到）%s\n' "$C_Y" "$C_RESET"
  fi
  if [ "$lstate" = "done" ]; then
    printf '  登录: %s已登录（网页授权%s）%s\n' "$C_G" "$( [ -n "$lzone" ] && printf '，zone: %s' "$lzone" )" "$C_RESET"
  elif [ "$lstate" = "waiting" ]; then
    printf '  登录: %s等待浏览器确认（剩余 %ss）%s\n' "$C_Y" "$(jget_num "$lj" expires_in)" "$C_RESET"
  else
    printf '  登录: %s未登录（%s；临时 quick 免登录，固定 named 需网页授权或 Token）%s\n' "$C_Y" "$(login_state_word "$lstate")" "$C_RESET"
  fi
  printf '  守护: %s / %s   重连: %s   挂载: %s 项\n' "$sup" "$unit" "$rec" "$natts"
  if [ -n "$ec" ] || [ -n "$em" ]; then
    printf '  上次错误: %s%s%s %s\n' "$C_Y" "${ec:--}" "$C_RESET" "${em:-（无描述）}"
  else
    printf '  上次错误: %s无%s\n' "$C_G" "$C_RESET"
  fi
  printf '%s\n' "$LINE"
}

# ============================================================
# 1) 快速上手 / 环境自检
# ============================================================
act_onboard() {
  local ver caps login state reason startok unitok sup ntunnels
  ver=$(kc version)
  caps=$(kc capabilities)
  login=$(kc tunnel login --status)
  state=$(jget "$login" state)
  reason=$(jget "$login" reason)

  printf '\n%s[环境自检]%s 全部来自 kctl.sh（version / capabilities / tunnel login --status）\n' "$C_B" "$C_RESET"
  printf '  kctl: %s  schema=%s\n' "$(jget "$ver" version)" "$(jget "$ver" schema)"
  printf '  代码目录: %s\n' "$(jget "$ver" code_dir)"
  printf '  状态目录: %s\n' "$(jget "$ver" state_dir)"

  startok=$(cap_supported "$caps" tunnel.start)
  unitok=$(jget_bool "$caps" unit_installed)
  sup=$(jget "$caps" supervisor)

  if [ "$startok" = "1" ]; then
    printf '  %s✓%s 隧道客户端可用，守护方式: %s（systemd 单元: %s）\n' \
      "$C_G" "$C_RESET" "$sup" "$( [ "$unitok" = "1" ] && printf '已安装' || printf '未安装/降级' )"
  else
    printf '  %s✗%s 隧道客户端不可用：%s\n' "$C_R" "$C_RESET" "$(cap_reason "$caps" tunnel.start)"
  fi

  if [ "$state" = "done" ]; then
    printf '  %s✓%s 网页授权: 已授权（账号 zone: %s）\n' "$C_G" "$C_RESET" "$(jget "$login" zone)"
  elif [ "$state" = "waiting" ]; then
    printf '  %s…%s 网页授权: 等待浏览器确认（剩余 %ss）；去 3) 新建隧道 里刷新\n' \
      "$C_Y" "$C_RESET" "$(jget_num "$login" expires_in)"
  else
    printf '  %s✗%s 网页授权: %s%s\n' "$C_Y" "$C_RESET" \
      "$(login_state_word "$state")" "$( [ -n "$reason" ] && printf '（%s）' "$reason" )"
  fi

  if [ "$(cap_supported "$caps" tunnel.attach)" = "1" ]; then
    printf '  %s✓%s 内核挂载: 可用\n' "$C_G" "$C_RESET"
  else
    printf '  %s✗%s 内核挂载: 不可用（%s）\n' "$C_Y" "$C_RESET" "$(cap_reason "$caps" tunnel.attach)"
  fi

  ntunnels=$(jget_num "$(kc tunnels list)" count)
  printf '  隧道数量: %s（default 之外的都是命名隧道）\n' "$ntunnels"

  printf '\n%s建议下一步%s\n' "$C_B" "$C_RESET"
  if [ "$startok" != "1" ]; then
    printf '  → 7) 安装/更新 Argo\n'
  elif [ "$state" != "done" ]; then
    printf '  → 3) 新建隧道 → 2) 固定隧道 named（网页登录一次，域名长期固定）\n'
    printf '  → 只想先跑通？3) 新建隧道 → 1) 临时隧道 quick（免登录，域名会变）\n'
  elif [ "$ntunnels" = "0" ]; then
    printf '  → 3) 新建隧道（named 固定域名 或 quick 临时）\n'
  else
    printf '  → 2) 查看/切换隧道，4) 起停/同步/回滚，5) 挂载内核节点\n'
  fi
  pause
}

# ============================================================
# 2) 隧道列表 + 切换当前隧道
# ============================================================
ensure_cur() {
  [ "$CUR" = "default" ] && return 0
  local j
  j=$(kc tunnels list)
  if ! printf '%s' "$j" | grep -qF "\"name\":\"$CUR\""; then
    printf '%s当前隧道 %s 在 kctl 里已不存在，回到 default%s\n' "$C_Y" "$CUR" "$C_RESET"
    CUR="default"
  fi
}

act_tunnels() {
  local j names=() i=0 rec nm mode running dom stale recn routes ourl mark pick st
  while true; do
    header
    j=$(kc tunnels list)
    names=()
    i=0
    printf '\n%s[隧道列表]%s\n' "$C_B" "$C_RESET"
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      i=$((i + 1))
      nm=$(jget "$rec" name); [ -n "$nm" ] || nm="(未命名)"
      names+=("$nm")
      mode=$(jget "$rec" mode); [ -n "$mode" ] || mode="-"
      running=$(jget_bool "$rec" running)
      dom=$(jget "$rec" domain)
      stale=$(jget_bool "$rec" stale)
      recn=$(jget_num "$rec" reconnects)
      routes=$(jget_num "$rec" routes)
      ourl=$(jget "$(sub_obj "$rec" origin)" url)
      mark="  "
      [ "$nm" = "$CUR" ] && mark="→ "
      printf '  %s[%2d]%s%s%-16s 模式 %-6s %s\n' \
        "$C_G" "$i" "$C_RESET" "$mark" "$nm" "$mode" "$(ok_mark "$running")"
      if [ -n "$dom" ]; then
        printf '        域名 %s%s%s%s\n' "$C_C" "$dom" "$C_RESET" \
          "$( [ "$stale" = "1" ] && printf '  %s(可能已失效)%s' "$C_Y" "$C_RESET" )"
      else
        printf '        域名 %s（未拿到）%s\n' "$C_Y" "$C_RESET"
      fi
      printf '        入口 %-26s 重连 %-3s 路由 %s\n' "${ourl:--}" "$recn" "$routes"
    done < <(json_array_objects "$j" tunnels)

    if [ "$i" = "0" ]; then
      printf '  %s还没有任何隧道记录%s（先 3) 新建隧道）\n' "$C_Y" "$C_RESET"
    fi
    printf '\n  输入编号切换当前隧道（回车刷新），%s0)%s 返回: ' "$C_Y" "$C_RESET"
    read -r pick || return 0
    case "${pick:-}" in
      0) return 0 ;;
      '') continue ;;
      *[!0-9]*) printf '%s请输入编号%s\n' "$C_R" "$C_RESET"; pause; continue ;;
    esac
    if [ "$pick" -ge 1 ] && [ "$pick" -le "${#names[@]}" ]; then
      CUR="${names[$((pick - 1))]}"
      printf '%s当前隧道已切换为 %s%s\n' "$C_G" "$CUR" "$C_RESET"
      st=$(kc status --name "$CUR")
      printf '  模式 %s | %s | 域名 %s\n' \
        "$(jget "$st" mode)" "$(ok_mark "$(jget_bool "$st" running)")" "$(jget "$st" domain)"
    else
      printf '%s编号超出范围%s\n' "$C_R" "$C_RESET"
    fi
    pause
  done
}

# ============================================================
# 3) 新建隧道
# ============================================================
# 域名候选：所有隧道已用 hostname + 现有域名（去重、只留合法 hostname 字符）
known_hosts() {
  local j rec h d
  j=$(kc tunnels list)
  {
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      json_array_strings "$rec" hosts
      d=$(jget "$rec" domain)
      [ -n "$d" ] && printf '%s\n' "$d"
    done < <(json_array_objects "$j" tunnels)
  } | grep -E '^[A-Za-z0-9][A-Za-z0-9.-]*$' | sort -u
}

name_taken() {
  local j
  j=$(kc tunnels list)
  printf '%s' "$j" | grep -qF "\"name\":\"$1\""
}

rand_name() { printf 't%s' "$(tr -dc 'a-z0-9' </dev/urandom | head -c 5)"; }

# 建好后切过去，并问要不要立刻启动
after_create() {
  local name="$1" port="$2" j
  CUR="$name"
  printf '\n当前隧道已切换为 %s%s%s\n' "$C_B" "$name" "$C_RESET"
  if yes_no "现在启动它？"; then
    j=$(kc tunnel start --name "$name" --tunnel named --port "$port" --timeout 45)
    show_result "$j" "启动命名隧道 $name"
  fi
}

new_quick() {
  local caps j port st origin cur_port
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.start "临时隧道"; then pause; return 1; fi
  # 默认端口取"当前回源端口"（origin.port）：Argo+PCC 实际回源通常是 18080，
  # 写死 8080 是历史值，会让 quick 隧道指向一个没人监听的端口。
  st=$(kc status --name default)
  cur_port=$(jget_num "$(sub_obj "$st" origin)" port)
  [ "$cur_port" = "0" ] && cur_port="8080"
  printf '\n%s临时隧道 quick%s：免登录；每次重建域名都会变（只适合验证，不适合长期）。\n' "$C_Y" "$C_RESET"
  printf '  注：quick 只有一条（default），没有 hostname 可挂，因此固定用 default。\n'
  printf '  当前回源端口：%s（来自 status.origin.port；没有配置时才是历史默认 8080）\n' "$cur_port"
  port=$(ask "本机回源端口（隧道客户端连接它，不对外监听）" "$cur_port")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  printf '启动中（最多 60s 拿域名）…\n'
  j=$(kc tunnel start --name default --tunnel quick --port "$port" --timeout 60)
  show_result "$j" "临时隧道（default）"
  if jok "$j"; then
    CUR="default"
    printf '提示: 域名变化后要 4-5) 同步，或等健康巡检（6）自动回写\n'
  else
    printf '提示: 若原因是 RATE_LIMITED，重启没用 —— 等限流窗口过去，或改用命名隧道\n'
  fi
  pause
}

# 网页登录（非阻塞）：打印 URL → 回车刷新 --status → q 放弃
login_flow() {
  local j state url left ans
  # 先看状态，不急着新开 worker：
  #   done    → 已授权，直接返回
  #   waiting → 复用现有会话（否则每进一次菜单就会新起一次网页授权，覆盖掉正在用的链接）
  #   其它    → 才真正发起一次新的网页授权
  j=$(kc tunnel login --status)
  state=$(jget "$j" state)
  case "$state" in
    done)
      printf '%s已授权%s（zone: %s）\n' "$C_G" "$C_RESET" "$(jget "$j" zone)"
      return 0 ;;
    waiting)
      url=$(jget "$j" url)
      printf '复用正在等待的授权会话（剩余 %ss）\n' "$(jget_num "$j" expires_in)"
      ;;
    *)
      j=$(kc tunnel login)
      state=$(jget "$j" state)
      case "$state" in
        done)
          printf '%s已授权%s（zone: %s）\n' "$C_G" "$C_RESET" "$(jget "$j" zone)"
          return 0 ;;
        waiting)
          url=$(jget "$j" url)
          ;;
        *)
          printf '%s登录未开始：state=%s reason=%s%s\n' "$C_R" "$C_RESET" "$state" "$(jget "$j" reason)"
          return 1 ;;
      esac
      ;;
  esac

  # waiting 的记录可能没带 url（worker 还没吐出来），再取一次状态补上
  [ -n "$url" ] || url=$(jget "$(kc tunnel login --status)" url)
  printf '\n%s请在浏览器打开下面的授权链接（一次性，勿外传）：%s\n  %s\n\n' \
    "$C_Y" "$C_RESET" "${url:-（本次没拿到 url，可回车重试或 q 退出）}"
  while true; do
    left=$(jget_num "$j" expires_in)
    printf '状态: %s（剩余 %ss）  回车刷新，q 放弃: ' "$(login_state_word "$(jget "$j" state)")" "$left"
    if ! read -r ans; then printf '\n（输入结束，返回）\n'; return 1; fi
    case "${ans:-}" in
      q|Q) printf '已放弃本次等待（后台授权状态仍保留，稍后可再次进入本菜单刷新）\n'; return 1 ;;
    esac
    j=$(kc tunnel login --status)
    state=$(jget "$j" state)
    case "$state" in
      done)
        printf '%s已授权%s（zone: %s）\n' "$C_G" "$C_RESET" "$(jget "$j" zone)"
        return 0 ;;
      failed|expired)
        printf '%s授权%s：%s\n' "$C_R" "$C_RESET" "$(login_state_word "$state")" "$(jget "$j" reason)"
        return 1 ;;
    esac
  done
}

new_named_cert() {
  local caps j hosts=() h name port proto zone n i host_pick
  caps=$(kc capabilities)
  # 先只查"能不能登录"：没有 cert.pem 时 capabilities 会如实把 tunnel.create 报成 false，
  # 但那条路本来就要先登录才成立 —— 所以 create 的能力等登录成功后再查（见下）。
  if ! need_cap "$caps" tunnel.login "网页授权（cert.pem）"; then pause; return 1; fi

  printf '\n%s固定隧道 named（网页登录 + 本地新建）%s\n' "$C_B" "$C_RESET"
  printf '  用 Cloudflare 账号证书建隧道、自动配 DNS，并把 ingress 落在本机。\n'
  if ! login_flow; then pause; return 1; fi

  # 登录成功/已授权后重新取能力表：此时 cert.pem 才存在，tunnel.create 才是真判据
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.create "新建命名隧道"; then pause; return 1; fi

  zone=$(jget "$(kc tunnel login --status)" zone_name)
  [ -n "$zone" ] && printf '账号 zone: %s\n' "$zone"

  mapfile -t hosts < <(known_hosts)
  host_pick=""
  while true; do
    if [ "${#hosts[@]}" -gt 0 ]; then
      printf '\n已用过的 hostname（可复用，也可输入新的）：\n'
      i=1
      for h in "${hosts[@]}"; do printf '  %d) %s\n' "$i" "$h"; i=$((i + 1)); done
      printf '  %d) 输入新的 hostname\n' "$i"
      printf '选择 [1]: '
      read -r n || return 1
      case "${n:-1}" in *[!0-9]*) printf '%s请输入编号%s\n' "$C_R" "$C_RESET"; continue ;; esac
      if [ "${n:-1}" -ge 1 ] && [ "${n:-1}" -lt "$i" ]; then
        host_pick="${hosts[$(( ${n:-1} - 1 ))]}"
        break
      fi
    fi
    host_pick=$(ask "hostname（只填子域名前缀自动补 .$zone，如 tun；也可填完整域名）")
    [ -n "$host_pick" ] || { printf '%shostname 不能为空%s\n' "$C_R" "$C_RESET"; continue; }
    break
  done
  case "$host_pick" in *.*) ;; *) [ -n "$zone" ] && host_pick="$host_pick.$zone" ;; esac
  printf '\n将使用 hostname: %s%s%s\n' "$C_C" "$host_pick" "$C_RESET"

  name=$(ask "隧道名（字母数字._-，≤32；默认随机）" "$(rand_name)")
  if name_taken "$name"; then
    printf '%s隧道名 %s 已存在；换一个名字再建%s\n' "$C_R" "$name" "$C_RESET"; pause; return 1
  fi
  port=$(ask "本机回源端口（隧道客户端连接它，不对外监听）" "8080")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  proto=$(ask "入口协议 http/https" "http")

  j=$(kc tunnel create --name "$name" --hostname "$host_pick" --origin-port "$port" --origin-proto "$proto")
  show_result "$j" "新建命名隧道 $name"
  jok "$j" || { pause; return 1; }
  after_create "$name" "$port"
  pause
}

new_named_token() {
  local caps j name domain token port
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.start "命名隧道（token）"; then pause; return 1; fi
  printf '\n%s固定隧道 named（面板 token）%s：隧道与 ingress 在 Cloudflare 侧配好，这里只负责拉起。\n' "$C_B" "$C_RESET"
  name=$(ask "隧道名（本机标识，默认随机）" "$(rand_name)")
  if name_taken "$name"; then printf '%s隧道名 %s 已存在%s\n' "$C_R" "$name" "$C_RESET"; pause; return 1; fi
  domain=$(ask "该隧道在 Cloudflare 上绑定的域名（如 tun.example.com）")
  [ -n "$domain" ] || { printf '%s域名不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  printf 'Token（Zero Trust → Tunnels → 复制；输入不回显）: '
  read -r -s token || true; printf '\n'
  [ -n "$token" ] || { printf '%sToken 不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  port=$(ask "本机回源端口（隧道客户端连接它，不对外监听）" "8080")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  j=$(kc tunnel start --name "$name" --tunnel named --token "$token" --domain "$domain" --port "$port" --timeout 45)
  show_result "$j" "启动命名隧道 $name"
  if jok "$j"; then CUR="$name"; printf '当前隧道已切换为 %s%s%s\n' "$C_B" "$name" "$C_RESET"; fi
  pause
}

new_named_creds() {
  local caps j name domain creds port
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.start "命名隧道（credentials）"; then pause; return 1; fi
  printf '\n%s固定隧道 named（已有 credentials JSON）%s\n' "$C_B" "$C_RESET"
  name=$(ask "隧道名（本机标识，默认随机）" "$(rand_name)")
  if name_taken "$name"; then printf '%s隧道名 %s 已存在%s\n' "$C_R" "$name" "$C_RESET"; pause; return 1; fi
  domain=$(ask "隧道域名（如 tun.example.com）")
  [ -n "$domain" ] || { printf '%s域名不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  creds=$(ask "credentials JSON 路径（含 .json）")
  [ -n "$creds" ] || { printf '%s路径不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  port=$(ask "本机回源端口（隧道客户端连接它，不对外监听）" "8080")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  j=$(kc tunnel start --name "$name" --tunnel named --creds "$creds" --domain "$domain" --port "$port" --timeout 45)
  show_result "$j" "启动命名隧道 $name"
  if jok "$j"; then CUR="$name"; printf '当前隧道已切换为 %s%s%s\n' "$C_B" "$name" "$C_RESET"; fi
  pause
}

act_new() {
  local c
  while true; do
    header
    printf '\n%s[新建隧道]%s\n' "$C_B" "$C_RESET"
    printf '  1) 临时隧道 quick（免登录；域名每次重建都会变）\n'
    printf '  2) 固定隧道 named —— 网页登录 → 选/填 hostname → 新建（推荐长期用）\n'
    printf '  3) 固定隧道 named —— 面板 token（Cloudflare 侧已配好 ingress）\n'
    printf '  4) 固定隧道 named —— 已有 credentials JSON\n'
    printf '  0) 返回\n'
    printf '选择: '
    read -r c || return 0
    case "${c:-}" in
      1) new_quick ;;
      2) new_named_cert ;;
      3) new_named_token ;;
      4) new_named_creds ;;
      0) return 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

# ============================================================
# 4) 当前隧道：状态 / 启动 / 停止 / 重启 / 同步 / 回滚
# ============================================================
cur_status_detail() {
  local j dom age stale port ourl sup unit up rec ec em syncf syerr
  j=$(kc status --name "$CUR")
  dom=$(jget "$j" domain); age=$(jget_num "$j" domain_age_s); stale=$(jget_bool "$j" stale)
  port=$(jget_num "$j" port); ourl=$(jget "$(sub_obj "$j" origin)" url)
  sup=$(jget "$j" supervisor); unit=$(jget "$j" unit)
  up=$(jget_num "$j" uptime_s); rec=$(jget_num "$j" reconnects)
  ec=$(jget "$(sub_obj "$j" last_error)" code); em=$(jget "$j" last_error_message)
  syncf=$(jget_bool "$(sub_obj "$j" sync)" failed); syerr=$(jget "$(sub_obj "$j" sync)" error)

  printf '\n%s[当前隧道 %s 状态]%s\n' "$C_B" "$CUR" "$C_RESET"
  printf '  %s   模式 %s   守护 %s / %s\n' "$(ok_mark "$(jget_bool "$j" running)")" "$(jget "$j" mode)" "$sup" "$unit"
  printf '  域名 %s（%s前刷新%s）\n' "${dom:--}" "$(fmt_age "$age")" "$( [ "$stale" = "1" ] && printf '，可能已失效' )"
  printf '  入口 %s（端口 %s）\n' "${ourl:--}" "$port"
  printf '  uptime %s   重连 %s\n' "$(fmt_age "$up")" "$rec"
  printf '  上次错误 %s %s\n' "${ec:-无}" "${em:-}"
  printf '  同步 %s%s\n' "$( [ "$syncf" = "1" ] && printf '失败: ' || printf '正常' )" "$syerr"
}

start_current() {
  local caps j st mode port
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.start "启动隧道"; then pause; return 1; fi
  st=$(kc status --name "$CUR")
  mode=$(jget "$st" mode); [ -n "$mode" ] || mode="quick"
  # kctl 的硬规则：非 default 的隧道必须是 named（quick 没有 hostname 可挂）
  [ "$CUR" != "default" ] && mode="named"
  port=$(jget_num "$st" port); [ "$port" = "0" ] && port=8080
  printf '\n%s启动隧道 %s%s（模式 %s；token/creds 由 kctl 从存档凭据复用）\n' "$C_B" "$CUR" "$C_RESET" "$mode"
  port=$(ask "本机回源端口（隧道客户端连接它，不对外监听）" "$port")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  if [ "$mode" = "named" ]; then
    j=$(kc tunnel start --name "$CUR" --tunnel named --port "$port" --timeout 45)
  else
    j=$(kc tunnel start --name "$CUR" --tunnel quick --port "$port" --timeout 60)
  fi
  show_result "$j" "启动 $CUR"
  printf '提示: 启动成功会自动回写一次域名（sync）；失败先看 6) 日志\n'
  pause
}

act_current() {
  local c j
  while true; do
    header
    printf '\n%s[当前隧道: %s]%s\n' "$C_B" "$CUR" "$C_RESET"
    printf '  1) 看详细状态\n'
    printf '  2) 启动 / 重连\n'
    printf '  3) 停止\n'
    printf '  4) 重启\n'
    printf '  5) 同步（把当前域名回写订阅/已挂节点）\n'
    printf '  6) 回滚到上一份可用域名/订阅快照\n'
    printf '  7) 只看域名\n'
    printf '  0) 返回\n'
    printf '选择: '
    read -r c || return 0
    case "${c:-}" in
      1) cur_status_detail; pause ;;
      2) start_current ;;
      3)
        if yes_no "确认停止隧道 $CUR 并关闭守护？"; then
          j=$(kc tunnel stop --name "$CUR")
          show_result "$j" "停止 $CUR"
        else printf '已取消\n'; fi
        pause ;;
      4)
        if yes_no "确认重启隧道 $CUR？"; then
          j=$(kc tunnel restart --name "$CUR")
          show_result "$j" "重启 $CUR"
        else printf '已取消\n'; fi
        pause ;;
      5)
        j=$(kc tunnel sync --name "$CUR")
        show_result "$j" "同步 $CUR"
        printf '  域名 %s  变更 %s  目标 %s\n' \
          "$(jget "$j" domain)" "$(jget_bool "$j" changed)" "$(jget "$j" target)"
        pause ;;
      6)
        if yes_no "回滚 = 恢复上一份可用域名 + 订阅快照（不重启进程），继续？"; then
          j=$(kc tunnel rollback --name "$CUR")
          show_result "$j" "回滚 $CUR"
        else printf '已取消\n'; fi
        pause ;;
      7)
        j=$(kc tunnel domain --name "$CUR")
        if [ "$(jget_bool "$j" available)" = "1" ]; then
          printf '\n域名: %s%s%s\n完整地址: %s\n' "$C_C" "$(jget "$j" domain)" "$C_RESET" "$(jget "$j" url)"
        else
          printf '\n%s尚未拿到域名%s（原因: %s）\n' "$C_Y" "$C_RESET" "$(jget "$j" reason)"
        fi
        pause ;;
      0) return 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

# ============================================================
# 5) 挂载与路由
# ============================================================
show_links() {
  local j rec n=0 kind ref tun host path ourl dom synced mark
  j=$(kc links list)
  printf '\n%s[挂载总览]%s（谁挂在哪条隧道上；真源 kctl links list）\n' "$C_B" "$C_RESET"
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    kind=$(jget "$rec" kind); ref=$(jget "$rec" ref); tun=$(jget "$rec" tunnel)
    host=$(jget "$rec" host); path=$(jget "$rec" path)
    ourl=$(jget "$(sub_obj "$rec" origin)" url)
    dom=$(jget "$rec" domain); synced=$(jget "$rec" synced_domain)
    mark="${C_Y}≠${C_RESET}"
    [ -n "$dom" ] && [ "$dom" = "$synced" ] && mark="${C_G}✓${C_RESET}"
    printf '  %s[%d]%s %-13s %s\n' "$C_G" "$n" "$C_RESET" "$kind" "$ref"
    printf '       隧道 %-16s 地址 %s%s%s\n' "$tun" "$C_C" "${host}${path}" "$C_RESET"
    printf '       入口 %-28s 当前域名 %s   已同步 %s %s\n' \
      "${ourl:--}" "${dom:--}" "${synced:--}" "$mark"
  done < <(json_array_objects "$j" links)
  [ "$n" = "0" ] && printf '  %s还没有挂载关系%s（用 5) 挂内核节点 / 6) 挂本地服务）\n' "$C_Y" "$C_RESET"
}

route_list_show() {
  local j rec n=0 host path port proto sdir updated svc
  j=$(kc route list --name "$CUR")
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    host=$(jget "$rec" host); path=$(jget "$rec" path)
    port=$(jget_num "$rec" origin_port); proto=$(jget "$rec" origin_proto)
    sdir=$(jget "$rec" static_dir); updated=$(jget "$rec" updated_at)
    svc=$(jget "$rec" service)
    printf '  %s[%d]%s %s%s%s  →  %s\n' "$C_G" "$n" "$C_RESET" "$C_B" "$host" "$path" "$C_RESET" \
      "${svc:-${proto}://127.0.0.1:$port}"
    [ -n "$sdir" ] && printf '       静态伪装页: %s\n' "$sdir"
    [ -n "$updated" ] && printf '       更新于: %s\n' "$updated"
  done < <(json_array_objects "$j" routes)
  [ "$n" = "0" ] && printf '  %s这条隧道还没有 ingress 路由%s（默认 404 兜底）\n' "$C_Y" "$C_RESET"
  printf '  ingress 管理方式: %s（local=本机生成 / remote=Cloudflare 侧）\n' "$(jget "$j" ingress_managed)"
}

route_add_flow() {
  local caps dom host path port proto sdir j
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.route "ingress 路由"; then pause; return 1; fi
  dom=$(jget "$(kc status --name "$CUR")" domain)
  host=$(ask "hostname（必须由这条隧道承载，如 tun.example.com）" "${dom:-}")
  [ -n "$host" ] || { printf '%shostname 不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  path=$(ask "路径前缀" "/")
  port=$(ask "本地端口（origin）" "8080")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  proto=$(ask "协议 http/https" "http")
  sdir=$(ask "静态伪装页目录（留空=不启用）" "")
  if [ -n "$sdir" ]; then
    j=$(kc route add --name "$CUR" --host "$host" --path "$path" --origin-port "$port" --origin-proto "$proto" --static-dir "$sdir")
  else
    j=$(kc route add --name "$CUR" --host "$host" --path "$path" --origin-port "$port" --origin-proto "$proto")
  fi
  show_result "$j" "新增路由 $host$path"
  pause
}

route_remove_flow() {
  local j host
  printf '\n现有路由：\n'
  route_list_show
  host=$(ask "要删除的 hostname" "")
  [ -n "$host" ] || { printf '已取消\n'; pause; return 0; }
  if ! yes_no "确认删除 $host 这条 ingress 路由？"; then printf '已取消\n'; pause; return 0; fi
  j=$(kc route remove --name "$CUR" --host "$host")
  show_result "$j" "删除路由 $host"
  pause
}

attach_node_flow() {
  local caps project node port j
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.attach "内核节点挂载"; then pause; return 1; fi
  printf '\n%s把内核节点挂到当前 Argo 域名%s\n' "$C_B" "$C_RESET"
  printf '  kctl 只调用内核契约命令（server node set-endpoint），不改内核配置；\n'
  printf '  内核不支持时如实返回 rc=3，不会假装改过。\n'
  project=$(ask "内核（xray/mihomo/sing-box/hysteria2）" "xray")
  node=$(ask "节点名（内核里的 node key）")
  [ -n "$node" ] || { printf '%s节点名不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  port=$(ask "节点对外端口" "443")
  case "$port" in ''|*[!0-9]*) printf '%s端口必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  j=$(kc tunnel attach --kind kernel-node --name "$CUR" --project "$project" --node "$node" --port "$port")
  show_result "$j" "挂载节点 $project:$node"
  printf '提示: 之后域名一变，4-5) 同步 会把它一起回写\n'
  pause
}

attach_service_flow() {
  local caps svc host path j
  caps=$(kc capabilities)
  if ! need_cap "$caps" tunnel.attach "本地服务挂载"; then pause; return 1; fi
  printf '\n%s把本地服务挂到隧道上%s（会同时补一条 ingress 路由；仅命名隧道支持）\n' "$C_B" "$C_RESET"
  svc=$(ask "本地服务地址" "http://127.0.0.1:8080")
  host=$(ask "它的公网 hostname（如 svc.example.com）")
  [ -n "$host" ] || { printf '%shostname 不能为空%s\n' "$C_R" "$C_RESET"; pause; return 1; }
  path=$(ask "路径前缀" "/")
  j=$(kc tunnel attach --kind local-service --name "$CUR" --service "$svc" --host "$host" --path "$path")
  show_result "$j" "挂载本地服务 $host$path"
  pause
}

act_mount() {
  local c
  while true; do
    header
    printf '\n%s[挂载与路由]%s 当前隧道: %s%s%s\n' "$C_B" "$C_RESET" "$C_C" "$CUR" "$C_RESET"
    printf '  1) 挂载总览（links list）\n'
    printf '  2) 查看本隧道路由（route list）\n'
    printf '  3) 新增路由（hostname → 本地端口）\n'
    printf '  4) 删除路由\n'
    printf '  5) 挂内核节点（attach kernel-node）\n'
    printf '  6) 挂本地服务（attach local-service）\n'
    printf '  0) 返回\n'
    printf '  %s注：解除挂载需要 kctl links remove（本版尚未提供），这里不放按钮。%s\n' "$C_Y" "$C_RESET"
    printf '选择: '
    read -r c || return 0
    case "${c:-}" in
      1) show_links; pause ;;
      2) route_list_show; pause ;;
      3) route_add_flow ;;
      4) route_remove_flow ;;
      5) attach_node_flow ;;
      6) attach_service_flow ;;
      0) return 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

# ============================================================
# 6) 健康与日志
# ============================================================
health_all() {
  local j rec n=0 name running dom changed restarted actions
  j=$(kc health --all)
  printf '\n%s[健康巡检 --all]%s（kctl health --all；只报告，误判不会乱重启）\n' "$C_B" "$C_RESET"
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    name=$(jget "$rec" name); running=$(jget_bool "$rec" running)
    dom=$(jget "$rec" domain); changed=$(jget_bool "$rec" domain_changed)
    restarted=$(jget_bool "$rec" restarted); actions=$(jget "$rec" actions)
    printf '  %s[%d]%s %-16s %s  域名 %s\n' "$C_G" "$n" "$C_RESET" "$name" "$(ok_mark "$running")" "${dom:--}"
    [ "$changed" = "1" ] && printf '       %s域名变了（已触发同步）%s\n' "$C_Y" "$C_RESET"
    [ "$restarted" = "1" ] && printf '       已自动重启（actions: %s）\n' "${actions:-restarted}"
  done < <(json_array_objects "$j" tunnels)
  [ "$n" = "0" ] && printf '  %s没有任何隧道记录（health 会跳过）%s\n' "$C_Y" "$C_RESET"
}

health_one() {
  local j
  j=$(kc health --name "$CUR")
  printf '\n%s[当前隧道 %s 巡检]%s\n' "$C_B" "$CUR" "$C_RESET"
  if [ "$(jget_bool "$j" skipped)" = "1" ]; then
    printf '  %s跳过%s（%s）\n' "$C_Y" "$C_RESET" "$(jget "$j" reason)"
    return 0
  fi
  printf '  %s\n' "$(ok_mark "$(jget_bool "$j" running)")"
  printf '  域名变更: %s   已重启: %s\n' "$(jget_bool "$j" domain_changed)" "$(jget_bool "$j" restarted)"
  printf '  退避剩余: %ss   actions: %s\n' "$(jget_num "$j" backoff_remaining)" "$(jget "$j" actions)"
}

journal_show() {
  local j rec n=0 ts ev code msg
  j=$(kc journal --limit 15 --name "$CUR")
  printf '\n%s[最近事件 journal]%s 当前隧道: %s%s%s（共 %s 条，保留 %s）\n' \
    "$C_B" "$C_RESET" "$C_C" "$CUR" "$C_RESET" "$(jget_num "$j" total)" "$(jget_num "$j" keep)"
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    n=$((n + 1))
    ts=$(jget "$rec" ts); ev=$(jget "$rec" event); code=$(jget "$rec" code); msg=$(jget "$rec" message)
    printf '  %s  %-18s %-22s %s\n' "${ts:--}" "${ev:--}" "${code:--}" "${msg:--}"
  done < <(json_array_objects "$j" events)
  [ "$n" = "0" ] && printf '  %s还没有事件%s\n' "$C_Y" "$C_RESET"
}

logs_show() {
  local caps lines j n l
  caps=$(kc capabilities)
  if ! need_cap "$caps" logs "隧道日志"; then pause; return 1; fi
  lines=$(ask "看末尾多少行（默认 40，上限 200）" "40")
  case "$lines" in ''|*[!0-9]*) printf '%s行数必须是数字%s\n' "$C_R" "$C_RESET"; pause; return 1 ;; esac
  j=$(kc logs --name "$CUR" --lines "$lines")
  if ! jok "$j"; then show_result "$j" "读取日志"; pause; return 1; fi
  n=$(jget_num "$j" count)
  printf '\n%s[隧道日志]%s %s（末尾 %s 行）\n' "$C_B" "$C_RESET" "$(jget "$j" path)" "$n"
  if [ "$n" = "0" ]; then
    printf '  %s暂时没有日志%s（可能从未启动过）\n' "$C_Y" "$C_RESET"
  else
    while IFS= read -r l; do printf '  %s\n' "$l"; done < <(json_array_strings "$j" lines)
  fi
  pause
}

act_health() {
  local c
  while true; do
    header
    printf '\n%s[健康与日志]%s 当前隧道: %s%s%s\n' "$C_B" "$C_RESET" "$C_C" "$CUR" "$C_RESET"
    printf '  1) 全量巡检（health --all）\n'
    printf '  2) 巡检当前隧道（health --name）\n'
    printf '  3) 最近事件（journal）\n'
    printf '  4) 隧道日志（logs）\n'
    printf '  0) 返回\n'
    printf '选择: '
    read -r c || return 0
    case "${c:-}" in
      1) health_all; pause ;;
      2) health_one; pause ;;
      3) journal_show; pause ;;
      4) logs_show ;;
      0) return 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

# ============================================================
# 7) 安装 / 更新 / 卸载（install.sh 是本文件唯一的非 kctl 调用）
# ============================================================
act_install() {
  local caps c inst
  caps=$(kc capabilities)
  inst=$(jget_bool "$caps" unit_installed)
  printf '\n%s[安装 / 更新 / 卸载]%s\n' "$C_B" "$C_RESET"
  printf '  systemd 单元: %s   守护方式: %s\n' \
    "$( [ "$inst" = "1" ] && printf '已安装' || printf '未安装' )" "$(jget "$caps" supervisor)"
  printf '  安装脚本: %s\n' "$INSTALL_SH"
  printf '  1) 安装 / 更新（install.sh --yes）\n'
  printf '  2) 卸载代码与单元（install.sh --uninstall，保留状态历史）\n'
  printf '  0) 返回\n'
  printf '选择: '
  read -r c || return 0
  case "${c:-}" in
    1)
      [ -f "$INSTALL_SH" ] || { printf '%s找不到安装脚本: %s%s\n' "$C_R" "$INSTALL_SH" "$C_RESET"; pause; return 1; }
      if yes_no "将写入 ${CATMI_ROOT:-/root/catmi}/argo 与 systemd 单元（Restart=always），确认安装/更新？"; then
        # 唯一例外：安装发生在 kctl 可用之前，因此直接调用仓库自带安装器。
        bash "$INSTALL_SH" --yes
      else
        printf '已取消\n'
      fi
      pause ;;
    2)
      [ -f "$INSTALL_SH" ] || { printf '%s找不到安装脚本: %s%s\n' "$C_R" "$INSTALL_SH" "$C_RESET"; pause; return 1; }
      printf '%s注意%s：卸载会删掉 %s 与 systemd 单元；%s保留状态目录历史与配置目录%s（install.sh --uninstall 的默认行为）。\n' \
        "$C_Y" "$C_RESET" "$ROOT_DIR" "$C_G" "$C_RESET"
      printf '（本面板不执行 --purge；要连历史一起删请自己跑 install.sh --uninstall --purge）\n'
      if yes_no "确认卸载？"; then
        bash "$INSTALL_SH" --uninstall
      else
        printf '已取消\n'
      fi
      pause ;;
    0) return 0 ;;
    *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
  esac
}

# ============================================================
# 8) 诊断：version + capabilities（逐条 supported/reason）
# ============================================================
act_diag() {
  local ver caps key val total=0 bad=0
  ver=$(kc version)
  caps=$(kc capabilities)
  printf '\n%s[诊断]%s\n' "$C_B" "$C_RESET"
  printf '\n版本（kctl version）：\n'
  jpretty "$ver" | sed 's/^/  /'
  printf '\n能力表（kctl capabilities）：✗ 为当前不可用，后面是 capabilities 给的 reason\n'
  while read -r key val; do
    [ -n "$key" ] || continue
    total=$((total + 1))
    if [ "$val" = "true" ]; then
      printf '  %s✓%s %s\n' "$C_G" "$C_RESET" "$key"
    else
      bad=$((bad + 1))
      printf '  %s✗%s %s  %s\n' "$C_Y" "$C_RESET" "$key" "$(cap_reason "$caps" "$key")"
    fi
  done < <(caps_rows "$caps")
  printf '\n  合计 %s 项能力，其中 %s 项当前不可用。\n' "$total" "$bad"
  printf '  注：以上全部来自 kctl.sh --json；面板不读任何状态文件。\n'
  pause
}

# ============================================================
# 主循环
# ============================================================
main() {
  if [ ! -x "$KCTL" ] && [ ! -f "$KCTL" ] && ! command -v "$KCTL" >/dev/null 2>&1; then
    printf '%s找不到 kctl.sh（%s）。先跑 install.sh%s\n' "$C_R" "$KCTL" "$C_RESET"
    exit 1
  fi

  while true; do
    ensure_cur
    header
    printf '  1) 快速上手 / 环境自检\n'
    printf '  2) 隧道列表（切换当前隧道）\n'
    printf '  3) 新建隧道（quick / named）\n'
    printf '  4) 当前隧道：启动 / 停止 / 重启 / 同步 / 回滚\n'
    printf '  5) 挂载与路由（links / route / attach）\n'
    printf '  6) 健康与日志（health / journal / logs）\n'
    printf '  7) 安装 / 更新 / 卸载 Argo\n'
    printf '  8) 诊断（version + capabilities）\n'
    printf '  0) 退出\n'
    printf '选择: '
    if ! read -r ch; then printf '\n'; exit 0; fi
    case "${ch:-}" in
      1) act_onboard ;;
      2) act_tunnels ;;
      3) act_new ;;
      4) act_current ;;
      5) act_mount ;;
      6) act_health ;;
      7) act_install ;;
      8) act_diag ;;
      0|q|Q) printf '再见。\n'; exit 0 ;;
      '') ;;
      *) printf '%s无效选项%s\n' "$C_R" "$C_RESET" ;;
    esac
  done
}

main "$@"

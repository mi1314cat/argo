#!/usr/bin/env bash
# install.sh —— 装 cloudflared + 落 systemd 单元（Restart=always / RestartSec=30）
#
# 用法：
#   bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/argo/main/install.sh)
#                                         # 一键入口（自动拉仓库包后进交互确认）
#   bash install.sh --yes                 # 非交互安装（TUI 与 PCC 都用这个）
#   bash install.sh --yes --dry-run       # 只打印将要做什么，不写盘
#   bash install.sh --yes --no-start      # 装代码与单元，但不启动/不 enable 隧道
#   bash install.sh --uninstall           # 停服务、删单元、删代码（保留 etc/state 与登录态）
#   bash install.sh --uninstall --purge   # 连状态与订阅快照一起删
#   bash install.sh --version 2024.12.0   # 指定 cloudflared 版本（默认 latest）
#
# 安装后布局（统一 /root/catmi 方案，CATMI_ROOT 可改根）：
#   /root/catmi/argo/{kctl.sh,lib/*,bin/argo-run,bin/cloudflared,panel/menu.sh}
#   /root/catmi/argo/etc/{argo.conf,token.env(0600),cert.pem(0600)} ← token 只走 EnvironmentFile
#   /root/catmi/argo/state/{state.env,login.json,journal.jsonl,cloudflared.log,subscription/...}
#   旧路径 /opt/argo、/etc/argo、/var/lib/argo 迁移后留软链兼容（登录态原样搬移）
#   /etc/systemd/system/{argo-tunnel.service,argo-tunnel@.service,argo-health.service,argo-health.timer}（单元仍在 /etc）
#   /usr/local/bin/{argo,argo-kctl} 命令软链 → 安装根
#   （argo-tunnel@.service 是模板单元：命名隧道 instance = argo-tunnel@<name>.service）

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 一键入口 bash <(curl -fsSL .../main/install.sh) 只有这一个文件，
# 同目录没有 lib/。此时先拉整个仓库包，解到临时目录后原样 re-exec
# （参数与 ARGO_* 环境变量都保留），否则 source lib 必失败。
# 从已安装目录运行（面板“安装/更新”走 /root/catmi/argo/install.sh 或旧软链）时本地就是
# 旧缓存：照装只会把旧文件再装一遍、进程不换新代码（SB 实锤同类）。
# 除卸载外强制拉远端仓库；ARGO_BOOTSTRAP=1 表示已是拉下来的新副本。
_argo_from_prefix=0
case "$SELF_DIR" in
  "${ARGO_PREFIX:-}"|"${CATMI_ROOT:-/root/catmi}/argo"|/opt/argo) _argo_from_prefix=1 ;;
esac
case " $* " in *" --uninstall "*) _argo_from_prefix=0 ;; esac
if [ ! -f "$SELF_DIR/lib/common.sh" ] || [ "$_argo_from_prefix" = "1" ]; then
  if [ "${ARGO_BOOTSTRAP:-}" = "1" ]; then
    echo "install.sh: 拉取仓库后仍找不到 lib/common.sh" >&2; exit 7
  fi
  _argo_repo="${ARGO_REPO_URL:-https://github.com/mi1314cat/argo}"
  _argo_tmp="$(mktemp -d)" || { echo "install.sh: mktemp 失败" >&2; exit 7; }
  echo "install.sh: 一键模式，拉取 $_argo_repo ..."
  _argo_ok=0
  for _argo_url in \
    "https://codeload.github.com/mi1314cat/argo/tar.gz/refs/heads/main" \
    "$_argo_repo/archive/refs/heads/main.tar.gz" \
    "https://ghproxy.net/$_argo_repo/archive/refs/heads/main.tar.gz" \
    "https://gh-proxy.com/$_argo_repo/archive/refs/heads/main.tar.gz"; do
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --connect-timeout 8 -m 120 "$_argo_url" -o "$_argo_tmp/repo.tgz" 2>/dev/null \
        || curl -fsSL --noproxy '*' --connect-timeout 8 -m 120 "$_argo_url" -o "$_argo_tmp/repo.tgz" 2>/dev/null || continue
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "$_argo_tmp/repo.tgz" --timeout=120 "$_argo_url" 2>/dev/null \
        || wget -qO "$_argo_tmp/repo.tgz" --no-proxy --timeout=120 "$_argo_url" 2>/dev/null || continue
    else
      echo "install.sh: 需要 curl 或 wget" >&2; exit 7
    fi
    if tar -xzf "$_argo_tmp/repo.tgz" -C "$_argo_tmp" --strip-components=1 2>/dev/null \
       && [ -f "$_argo_tmp/lib/common.sh" ] && [ -f "$_argo_tmp/install.sh" ] \
       && bash -n "$_argo_tmp/install.sh" 2>/dev/null \
       && bash -n "$_argo_tmp/lib/common.sh" 2>/dev/null; then
      _argo_ok=1; break
    fi
  done
  [ "$_argo_ok" = "1" ] || { echo "install.sh: 下载仓库失败" >&2; rm -rf "$_argo_tmp"; exit 7; }
  ARGO_BOOTSTRAP=1 exec bash "$_argo_tmp/install.sh" "$@"
fi
# shellcheck source=lib/common.sh
. "$SELF_DIR/lib/common.sh"
# shellcheck source=lib/json.sh
. "$SELF_DIR/lib/json.sh"
# shellcheck source=lib/tunnel.sh
. "$SELF_DIR/lib/tunnel.sh"   # 复用 argo_kill_leftovers（唯一实现，不复制粘贴）

# 安装位置（默认与生产一致；显式覆盖便于容器/离线/自动化测试安装到临时树里）
ARGO_SYSTEMD_DIR="${ARGO_SYSTEMD_DIR:-/etc/systemd/system}"
ARGO_BIN_DIR="${ARGO_BIN_DIR:-/usr/local/bin}"

ASSUME_YES=0
DRY_RUN=0
DO_START=1
UNINSTALL=0
PURGE=0
JSON_MODE=0
CFD_VER="${ARGO_CFD_VERSION:-latest}"

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-start) DO_START=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) PURGE=1; shift ;;
    --version) CFD_VER="${2:-latest}"; shift 2 ;;
    --json) JSON_MODE=1; shift ;;
    -h|--help)
      sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install.sh: 未知参数 $1" >&2; exit "$ARGO_E_ARG" ;;
  esac
done

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
run()  { if [ "$DRY_RUN" = "1" ]; then printf '   [dry-run] %s\n' "$*"; else printf '   + %s\n' "$*"; "$@"; fi; }

need_root() {
  [ "$(id -u)" = "0" ] && return 0
  if [ "$DRY_RUN" = "1" ]; then say "（dry-run：非 root，跳过权限检查）"; return 0; fi
  echo "install.sh: 需要 root（当前 uid=$(id -u)）" >&2
  exit "$ARGO_E_UNSUPPORTED"
}


# ============================================================
# 旧布局迁移（/opt/argo + /etc/argo + /var/lib/argo → $CATMI_ROOT/argo）
# 只在默认布局时自动做；显式覆盖安装根的隔离安装绝不碰真实旧路径，
# 测试可用 ARGO_MIGRATE_LEGACY=1 + ARGO_LEGACY_* 指到临时树验证。
# cert/token/login 原样搬移（mv/cp -a 保权限），冲突（两边都有且不同）
# 时在动任何文件之前中止，宁可不迁也不丢登录态。
# ============================================================
if [ -n "${ARGO_MIGRATE_LEGACY:-}" ]; then
  DO_MIGRATE="$ARGO_MIGRATE_LEGACY"
elif [ "$CATMI_ROOT" = "/root/catmi" ] && [ "$ARGO_PREFIX" = "$CATMI_ROOT/argo" ] \
     && [ "$ARGO_ETC_BASE" = "$ARGO_PREFIX/etc" ] && [ "$ARGO_STATE_BASE" = "$ARGO_PREFIX/state" ]; then
  DO_MIGRATE=1
else
  DO_MIGRATE=0
fi

# 敏感文件冲突预检：legacy 与 target 同名且内容不同 → 返回 1
migrate_conflict_check() { # <legacy> <target>
  local legacy="$1" target="$2" f rel
  [ -d "$legacy" ] && [ ! -L "$legacy" ] && [ -d "$target" ] || return 0
  for f in $(cd "$legacy" && find . -type f \( -name cert.pem -o -name token.env \
              -o -name login.json -o -name argo.conf \) 2>/dev/null); do
    rel="${f#./}"
    if [ -f "$target/$rel" ] && ! cmp -s "$legacy/$rel" "$target/$rel"; then
      echo "install.sh: 迁移冲突 $legacy/$rel 与 $target/$rel 内容不同，中止（请人工确认保留哪份登录态）" >&2
      return 1
    fi
  done
  return 0
}

migrate_one() { # <legacy> <target> <label>
  local legacy="$1" target="$2" label="$3"
  [ "$DO_MIGRATE" = "1" ] || return 0
  [ "$legacy" != "$target" ] || return 0
  if [ "$DRY_RUN" = "1" ]; then
    say "   [dry-run] 迁移 $label: $legacy → $target，旧路径留软链"
    return 0
  fi
  if [ -L "$legacy" ]; then
    if [ "$(readlink -f "$legacy" 2>/dev/null)" = "$(readlink -f "$target" 2>/dev/null)" ]; then
      say "   $label: $legacy 已是软链 → $target"
      return 0
    fi
    say "   warning: $label 旧路径 $legacy 是指向别处的软链，保留不动"
    return 0
  fi
  if [ -d "$legacy" ]; then
    mkdir -p "$(dirname "$target")" || return 1
    if [ ! -e "$target" ]; then
      mv "$legacy" "$target" || return 1
      say "   $label: 已迁移 $legacy → $target"
    else
      # target 已存在（如 etc/state 先建）：无覆盖合并，敏感文件已预检无冲突
      cp -a -n "$legacy/." "$target/" || return 1
      rm -rf "$legacy"
      say "   $label: 已合并迁移 $legacy → $target"
    fi
  fi
  mkdir -p "$target" "$(dirname "$legacy")" || return 1
  ln -sfn "$target" "$legacy" || return 1
  say "   $label: 旧路径软链 $legacy → $target"
}

do_migrate_legacy() {
  [ "$DO_MIGRATE" = "1" ] || return 0
  step "0/6 旧布局迁移到 $ARGO_PREFIX（cert/token/login 原样保留）"
  migrate_conflict_check "$ARGO_LEGACY_ETC" "$ARGO_ETC_BASE" || exit "$ARGO_E_INTERNAL"
  migrate_conflict_check "$ARGO_LEGACY_STATE" "$ARGO_STATE_BASE" || exit "$ARGO_E_INTERNAL"
  # health 定时器迁移瞬间别触发；隧道进程由后面更新逻辑重启加载新路径
  if [ "$DRY_RUN" != "1" ] && argo_systemd_ok; then
    systemctl stop "$ARGO_HEALTH_TIMER" 2>/dev/null || true
  fi
  migrate_one "$ARGO_LEGACY_ETC" "$ARGO_ETC_BASE" "配置/凭据" || exit "$ARGO_E_INTERNAL"
  migrate_one "$ARGO_LEGACY_STATE" "$ARGO_STATE_BASE" "状态/登录" || exit "$ARGO_E_INTERNAL"
  migrate_one "$ARGO_LEGACY_PREFIX" "$ARGO_PREFIX" "代码" || exit "$ARGO_E_INTERNAL"
}

arch_slug() {
  case "$(uname -m)" in
    x86_64|amd64)   printf 'amd64' ;;
    aarch64|arm64)  printf 'arm64' ;;
    armv7l|armv7)   printf 'arm' ;;
    armv6l|armhf)   printf 'arm' ;;
    *) return 1 ;;
  esac
}

cfd_url() {
  local slug="$1"
  if [ "$CFD_VER" = "latest" ]; then
    printf 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-%s' "$slug"
  else
    printf 'https://github.com/cloudflare/cloudflared/releases/download/%s/cloudflared-linux-%s' "$CFD_VER" "$slug"
  fi
}

# ============================================================
# 卸载
# ============================================================
do_uninstall() {
  need_root
  step "停止并移除服务"
  if [ "$DRY_RUN" != "1" ]; then
    systemctl stop "$ARGO_HEALTH_TIMER" 2>/dev/null || true
    systemctl disable "$ARGO_HEALTH_TIMER" 2>/dev/null || true
    systemctl stop "$ARGO_HEALTH_SVC" 2>/dev/null || true
    systemctl stop "$ARGO_UNIT" 2>/dev/null || true
    systemctl disable "$ARGO_UNIT" 2>/dev/null || true
    # 命名隧道实例（argo-tunnel@<name>.service）
    local _inst
    for _inst in "$ARGO_STATE_BASE"/tunnels/*/; do
      [ -d "$_inst" ] || continue
      _inst="${_inst%/}"; _inst="${_inst##*/}"
      systemctl stop "argo-tunnel@${_inst}.service" 2>/dev/null || true
      systemctl disable "argo-tunnel@${_inst}.service" 2>/dev/null || true
    done
    rm -f "$ARGO_SYSTEMD_DIR/$ARGO_UNIT" "$ARGO_SYSTEMD_DIR/argo-tunnel@.service" \
          "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_SVC" "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_TIMER"
    systemctl daemon-reload 2>/dev/null || true
  else
    say "   [dry-run] systemctl stop/disable + 删除 $ARGO_UNIT / argo-tunnel@.service / $ARGO_HEALTH_SVC / $ARGO_HEALTH_TIMER"
  fi

  step "清理残余进程（验收第 7 条）"
  local n=0
  if [ "$DRY_RUN" = "1" ]; then
    say "   [dry-run] pgrep -f 'cloudflared .*$ARGO_STATE' → TERM/KILL"
  else
    n=$(argo_kill_leftovers)
    for _sc in "$ARGO_STATE_BASE"/tunnels/*/; do
      [ -d "$_sc" ] || continue
      _sc="${_sc%/}"; _sc="${_sc##*/}"
      ARGO_TUNNEL_NAME="$_sc" argo_kill_leftovers >/dev/null 2>&1 || true
    done
    say "   TERM 了 $n 个 cloudflared 进程（含命名隧道）"
  fi

  step "删除代码"
  if [ "$DRY_RUN" != "1" ]; then
    if [ "$PURGE" = "1" ]; then
      rm -rf "$ARGO_PREFIX"
    else
      # etc/state 在安装根内（catmi 布局）：只删代码，保留配置与登录态，
      # 绝不能 rm -rf 整个安装根把 cert/token/login 一起删掉。
      case "$ARGO_ETC_BASE" in "$ARGO_PREFIX"/*) _etc_inside=1 ;; *) _etc_inside=0 ;; esac
      case "$ARGO_STATE_BASE" in "$ARGO_PREFIX"/*) _state_inside=1 ;; *) _state_inside=0 ;; esac
      if [ "$_etc_inside" = "1" ] || [ "$_state_inside" = "1" ]; then
        rm -rf "$ARGO_PREFIX/kctl.sh" "$ARGO_PREFIX/install.sh" "$ARGO_PREFIX/lib" \
               "$ARGO_PREFIX/panel" "$ARGO_PREFIX/bin" "$ARGO_PREFIX/docs"
      else
        rm -rf "$ARGO_PREFIX"
      fi
    fi
    # 快捷方式 symlink 只删指向本安装根的，别误删用户自己的同名命令
    local _link _target
    for _link in "$ARGO_BIN_DIR/argo" "$ARGO_BIN_DIR/argo-kctl"; do
      _target="$(readlink "$_link" 2>/dev/null || true)"
      case "$_target" in "$ARGO_PREFIX"/*) rm -f "$_link" ;; esac
    done
    # 旧路径兼容软链：代码软链随卸载删；etc/state 软链保留（数据还在），
    # --purge 时全删。只删指向本安装根的，别动用户自己的软链。
    if [ "$DO_MIGRATE" = "1" ]; then
      _target="$(readlink "$ARGO_LEGACY_PREFIX" 2>/dev/null || true)"
      [ "$_target" = "$ARGO_PREFIX" ] && rm -f "$ARGO_LEGACY_PREFIX"
      if [ "$PURGE" = "1" ]; then
        _target="$(readlink "$ARGO_LEGACY_ETC" 2>/dev/null || true)"
        [ "$_target" = "$ARGO_ETC_BASE" ] && rm -f "$ARGO_LEGACY_ETC"
        _target="$(readlink "$ARGO_LEGACY_STATE" 2>/dev/null || true)"
        [ "$_target" = "$ARGO_STATE_BASE" ] && rm -f "$ARGO_LEGACY_STATE"
      fi
    fi
  else say "   [dry-run] 删 $ARGO_PREFIX 代码（保留 etc/state，--purge 全删）+ 删 $ARGO_BIN_DIR/{argo,argo-kctl} 快捷方式"; fi

  if [ "$PURGE" = "1" ]; then
    step "删除状态、订阅快照与凭据（--purge）"
    if [ "$DRY_RUN" != "1" ]; then
      rm -rf "$ARGO_STATE_BASE"; rm -rf "$ARGO_ETC_BASE"
    else
      say "   [dry-run] rm -rf $ARGO_STATE_BASE $ARGO_ETC_BASE"
    fi
  else
    say "   保留 $ARGO_ETC_BASE 与 $ARGO_STATE_BASE（加 --purge 才删）"
  fi

  # 验收：确认没有残余 cloudflared
  if [ "$DRY_RUN" != "1" ]; then
    if pgrep -f "cloudflared .*$ARGO_STATE" >/dev/null 2>&1; then
      say "结果: FAIL（仍有残余进程）"
      exit "$ARGO_E_INTERNAL"
    fi
  fi
  say "结果: OK（已卸载，无残余进程）"
  exit 0
}

if [ "$PURGE" = "1" ] && [ "$UNINSTALL" != "1" ]; then
  echo "install.sh: --purge 只能和 --uninstall 一起用" >&2
  exit "$ARGO_E_ARG"
fi
[ "$UNINSTALL" = "1" ] && do_uninstall

# ============================================================
# 安装
# ============================================================
need_root

if [ "$ASSUME_YES" != "1" ] && [ "$DRY_RUN" != "1" ]; then
  printf '将安装到 %s（cloudflared %s）。继续？[y/N] ' "$ARGO_PREFIX" "$CFD_VER"
  read -r ans
  case "$ans" in y|Y|yes|YES) ;; *) echo "已取消"; exit 0 ;; esac
fi

do_migrate_legacy

step "1/6 环境检查"
slug=$(arch_slug) || { echo "不支持的架构: $(uname -m)" >&2; exit "$ARGO_E_UNSUPPORTED"; }
say "   架构: $(uname -m) → cloudflared-linux-$slug"
say "   代码源: $SELF_DIR"
say "   安装根: $ARGO_PREFIX"
say "   配置:   $ARGO_ETC"
say "   状态:   $ARGO_STATE"
if argo_systemd_ok; then say "   supervisor: systemd"; else say "   supervisor: nohup（未检测到运行中的 systemd，等价守护）"; fi
command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || {
  echo "需要 curl 或 wget" >&2; exit "$ARGO_E_UNSUPPORTED"; }

step "2/6 安装 cloudflared 到 $ARGO_PREFIX/bin"
tmpbin=""
if [ "$DRY_RUN" != "1" ]; then
  mkdir -p "$ARGO_PREFIX/bin" "$ARGO_PREFIX/lib" "$ARGO_PREFIX/panel" || exit "$ARGO_E_INTERNAL"
  url=$(cfd_url "$slug")
  tmpbin="$ARGO_PREFIX/bin/.cloudflared.$$"
  if [ -n "${ARGO_CF_SRC:-}" ]; then
    # 离线/内网安装：给一个已经落地的 cloudflared，就别再下载（也便于自动化测试）
    say "   使用预置二进制: $ARGO_CF_SRC"
    cp -f "$ARGO_CF_SRC" "$tmpbin" || { rm -f "$tmpbin"; echo "复制 $ARGO_CF_SRC 失败" >&2; exit "$ARGO_E_INTERNAL"; }
  else
    say "   下载 $url"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --max-time 180 -o "$tmpbin" "$url" 2>/dev/null \
        || curl -fsSL --noproxy '*' --max-time 180 -o "$tmpbin" "$url" \
        || { rm -f "$tmpbin"; echo "下载失败" >&2; exit "$ARGO_E_INTERNAL"; }
    else
      wget -qO "$tmpbin" "$url" 2>/dev/null || wget -qO "$tmpbin" --no-proxy "$url" \
        || { rm -f "$tmpbin"; echo "下载失败" >&2; exit "$ARGO_E_INTERNAL"; }
    fi
  fi
  chmod 0755 "$tmpbin"
  if ! "$tmpbin" --version >/dev/null 2>&1; then
    rm -f "$tmpbin"; echo "下载的 cloudflared 无法执行（架构/网络代理？）" >&2; exit "$ARGO_E_UNSUPPORTED"
  fi
  mv -f "$tmpbin" "$ARGO_PREFIX/bin/cloudflared"
  say "   已安装: $("$ARGO_PREFIX/bin/cloudflared" --version 2>/dev/null | head -n1)"
else
  say "   [dry-run] 下载 $(cfd_url "$slug") → $ARGO_PREFIX/bin/cloudflared"
fi

step "3/6 铺代码（kctl.sh / lib / panel / run 包装）"
# 启动前校验：源文件齐全且语法过关才动现网；拷贝失败如实退出不假成功。
if [ "$DRY_RUN" != "1" ]; then
  for f in kctl.sh install.sh panel/menu.sh lib/common.sh lib/run.sh; do
    [ -s "$SELF_DIR/$f" ] && bash -n "$SELF_DIR/$f" 2>/dev/null \
      || { echo "install.sh: 源文件缺失或语法错误: $f，拒绝安装" >&2; exit "$ARGO_E_INTERNAL"; }
  done
fi
for f in kctl.sh install.sh; do
  run install -m 0755 "$SELF_DIR/$f" "$ARGO_PREFIX/$f" || { echo "install.sh: 拷贝 $f 失败" >&2; exit "$ARGO_E_INTERNAL"; }
done
for f in "$SELF_DIR"/lib/*.sh; do
  run install -m 0644 "$f" "$ARGO_PREFIX/lib/$(basename "$f")" || { echo "install.sh: 拷贝 lib/$(basename "$f") 失败" >&2; exit "$ARGO_E_INTERNAL"; }
done
run install -m 0755 "$SELF_DIR/panel/menu.sh" "$ARGO_PREFIX/panel/menu.sh" || { echo "install.sh: 拷贝 panel/menu.sh 失败" >&2; exit "$ARGO_E_INTERNAL"; }
# 唯一构造 cloudflared 命令行的入口：systemd 的 ExecStart 指向它（静态单元，切模式不重写）
run install -m 0755 "$SELF_DIR/lib/run.sh" "$ARGO_PREFIX/bin/argo-run"
# 终端面板快捷方式（可选，失败不影响）
[ "$DRY_RUN" != "1" ] && mkdir -p "$ARGO_BIN_DIR" 2>/dev/null || true
run ln -sf "$ARGO_PREFIX/kctl.sh" "$ARGO_BIN_DIR/argo-kctl"
run ln -sf "$ARGO_PREFIX/panel/menu.sh" "$ARGO_BIN_DIR/argo"

step "4/6 写配置与目录"
if [ "$DRY_RUN" != "1" ]; then
  mkdir -p "$ARGO_ETC" "$ARGO_STATE/subscription" || exit "$ARGO_E_INTERNAL"
  # 统一根权限：catmi 0751（o+x 穿透不可列目录，其它项目服务用户如 xcore
  # 需穿过它读自己的目录；0750 会掐死 xray landing），项目根/etc/state 0750
  if [ "$ARGO_PREFIX" = "$CATMI_ROOT/argo" ]; then
    mkdir -p "$CATMI_ROOT" 2>/dev/null || true
    chmod 0751 "$CATMI_ROOT" 2>/dev/null || true
  fi
  chmod 0750 "$ARGO_PREFIX" "$ARGO_ETC" "$ARGO_STATE" 2>/dev/null || true
  chmod 0750 "$ARGO_ETC_BASE" "$ARGO_STATE_BASE" 2>/dev/null || true
  find "$ARGO_ETC_BASE" \( -name cert.pem -o -name token.env -o -name '*.json' \) \
    -type f -exec chmod 0600 {} + 2>/dev/null || true
  [ -f "$ARGO_STATE_BASE/login.json" ] && chmod 0600 "$ARGO_STATE_BASE/login.json" 2>/dev/null || true
  if [ ! -f "$ARGO_CONF" ]; then
    cat >"$ARGO_CONF" <<'CONF'
# Argo 运行配置（kctl.sh / argo-run 读取；改完 systemctl restart argo-tunnel 或 kctl tunnel restart）
MODE=
PORT=8080
PROTOCOL=http2
PROBE_PATH=/
DOMAIN=
CREDS=
SYNC_TARGET=pcc-subscription
# SYNC_HOOK：域名变更后额外执行的命令（可含 {domain} 占位符），例如 PCC 内核的 share 重生成
SYNC_HOOK=
CONF
    chmod 0640 "$ARGO_CONF"
    say "   写入 $ARGO_CONF"
  else
    say "   保留已有 $ARGO_CONF"
  fi
  # token 文件只保证存在与权限位，绝不截断：更新时清空会让 named token
  # 隧道重启即失效（旧数据迁移实锤）。
  [ -f "$ARGO_TOKEN_ENV" ] || : >"$ARGO_TOKEN_ENV"
  chmod 0600 "$ARGO_TOKEN_ENV"
else
  say "   [dry-run] mkdir -p $ARGO_ETC $ARGO_STATE/subscription; 写 $ARGO_CONF; touch $ARGO_TOKEN_ENV(0600)"
fi

step "5/6 落 systemd 单元（Restart=always / RestartSec=30）"
unit_tunnel=$(cat <<UNIT
[Unit]
Description=Argo Tunnel (cloudflared) — managed by kctl.sh
Documentation=file://$ARGO_PREFIX/docs/PCC-INTEGRATION.md
After=network-online.target
Wants=network-online.target
# 永不因为"重启太频繁"被 systemd 放弃（0 = 不限制）
StartLimitIntervalSec=0

[Service]
Type=simple
# token 只从这里进环境变量，不进 argv / 不进 unit 文件内容
EnvironmentFile=-$ARGO_TOKEN_ENV
# argo-run 装成 bin/argo-run 后，库在 ../lib；显式给一份 ARGO_LIB 做双保险
# （R1 真机缺陷 #3：没有它时会 conf_get command-not-found → unit 3/NOTIMPLEMENTED）
Environment=ARGO_LIB=$ARGO_PREFIX/lib
ExecStart=$ARGO_PREFIX/bin/argo-run
Restart=always
# RestartSec=5 在"被 Cloudflare 429 限流"时会把限流刷成持续失败（自己打自己）：
# cloudflared 每 5s 重新申请一次 quick 隧道，只会让限流窗口更长。
# 改成 30s：拿到域名后进程是长活的，正常重连不受影响，限流时又给了恢复窗口。
# （[Unit] 里的 StartLimitIntervalSec=0 是**故意**保留的：不因为"重启太频繁"被 systemd
#   永久放弃；节奏交给 RestartSec 与 health 定时器的退避控制。）
RestartSec=30
KillSignal=SIGTERM
TimeoutStopSec=20
StandardOutput=append:$ARGO_CF_LOG
StandardError=append:$ARGO_CF_LOG
# 只保留最小权限集
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=read-only
# 安装根在 /root/catmi 下：ProtectHome 会把 /root 挂只读，必须显式放行本项目目录
ReadWritePaths=$ARGO_PREFIX $ARGO_ETC_BASE $ARGO_STATE_BASE

[Install]
WantedBy=multi-user.target
UNIT
)

unit_health_svc=$(cat <<UNIT
[Unit]
Description=Argo tunnel health check (domain change → journal → sync)
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
EnvironmentFile=-$ARGO_TOKEN_ENV
ExecStart=$ARGO_PREFIX/kctl.sh health --json
TimeoutStartSec=120
UNIT
)

unit_health_timer=$(cat <<UNIT
[Unit]
Description=Run Argo health check every 60s

[Timer]
OnBootSec=30
OnUnitActiveSec=60
AccuracySec=5s

[Install]
WantedBy=timers.target
UNIT
)

# 多隧道：模板单元。一个 instance = 一条命名隧道（一个 cloudflared 进程）。
# 作用域只靠 ARGO_TUNNEL_NAME，路径由 lib/common.sh 的 argo_scope_apply 统一算，
# 因此 ExecStart 仍是同一个静态 argo-run（切模式/换域名都不改写单元）。
unit_tunnel_multi=$(cat <<UNIT
[Unit]
Description=Argo Tunnel %i (cloudflared) — managed by kctl.sh
Documentation=file://$ARGO_PREFIX/docs/PCC-INTEGRATION.md
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
# %i = 隧道名（argo-tunnel@home.service → home）
Environment=ARGO_TUNNEL_NAME=%i
Environment=ARGO_ETC_DIR=$ARGO_ETC
Environment=ARGO_STATE_DIR=$ARGO_STATE
# 每个 instance 自己的 token（0600），不进 argv / 不进单元内容
EnvironmentFile=-$ARGO_ETC/tunnels/%i/token.env
# argo-run 装成 bin/argo-run 后，库在 ../lib；显式给一份 ARGO_LIB 做双保险
# （R1 真机缺陷 #3：没有它时会 conf_get command-not-found → unit 3/NOTIMPLEMENTED）
Environment=ARGO_LIB=$ARGO_PREFIX/lib
ExecStart=$ARGO_PREFIX/bin/argo-run
Restart=always
# RestartSec=5 在"被 Cloudflare 429 限流"时会把限流刷成持续失败（自己打自己）：
# cloudflared 每 5s 重新申请一次 quick 隧道，只会让限流窗口更长。
# 改成 30s：拿到域名后进程是长活的，正常重连不受影响，限流时又给了恢复窗口。
# （[Unit] 里的 StartLimitIntervalSec=0 是**故意**保留的：不因为"重启太频繁"被 systemd
#   永久放弃；节奏交给 RestartSec 与 health 定时器的退避控制。）
RestartSec=30
KillSignal=SIGTERM
TimeoutStopSec=20
# systemd >= 236 才会在 StandardOutput 路径里展开 %i
StandardOutput=append:$ARGO_STATE/tunnels/%i/cloudflared.log
StandardError=append:$ARGO_STATE/tunnels/%i/cloudflared.log
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=read-only
ReadWritePaths=$ARGO_PREFIX $ARGO_ETC_BASE $ARGO_STATE_BASE

[Install]
WantedBy=multi-user.target
UNIT
)

if [ "$DRY_RUN" != "1" ]; then
  mkdir -p "$ARGO_SYSTEMD_DIR" 2>/dev/null || true
  printf '%s\n' "$unit_tunnel"     >"$ARGO_SYSTEMD_DIR/$ARGO_UNIT"
  printf '%s\n' "$unit_health_svc" >"$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_SVC"
  printf '%s\n' "$unit_health_timer" >"$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_TIMER"
  printf '%s\n' "$unit_tunnel_multi" >"$ARGO_SYSTEMD_DIR/argo-tunnel@.service"
  chmod 0644 "$ARGO_SYSTEMD_DIR/$ARGO_UNIT" "$ARGO_SYSTEMD_DIR/argo-tunnel@.service" \
             "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_SVC" "$ARGO_SYSTEMD_DIR/$ARGO_HEALTH_TIMER"
  say "   写入 $ARGO_SYSTEMD_DIR/{$ARGO_UNIT,argo-tunnel@.service,$ARGO_HEALTH_SVC,$ARGO_HEALTH_TIMER}"
  if argo_systemd_ok; then
    systemctl daemon-reload || say "   warning: daemon-reload 失败"
    # health 定时器常开：隧道没在跑时它什么也不做（INTENT!=running 直接跳过）
    if systemctl enable --now "$ARGO_HEALTH_TIMER" 2>/dev/null; then
      say "   已启用 $ARGO_HEALTH_TIMER（60s 一次）"
    else
      say "   warning: enable $ARGO_HEALTH_TIMER 失败（单元已落盘）"
    fi
  else
    say "   未检测到运行中的 systemd：单元已写好，稍后 systemd 起来会生效"
  fi
else
  say "   [dry-run] 写 unit（含多隧道模板 argo-tunnel@.service）到 $ARGO_SYSTEMD_DIR/，daemon-reload，enable $ARGO_HEALTH_TIMER"
fi

step "6/6 自检"
if [ "$DRY_RUN" != "1" ]; then
  # 布局检查（R1 缺陷 #3 的回归点：argo-run 必须能找到 lib/common.sh）
  if [ -f "$ARGO_PREFIX/lib/common.sh" ] && [ -f "$ARGO_PREFIX/bin/argo-run" ]; then
    say "   布局: $ARGO_PREFIX/bin/argo-run + $ARGO_PREFIX/lib/common.sh 都在"
  else
    say "   warning: 安装布局不完整（bin/argo-run 或 lib/common.sh 缺失）"
  fi
  # 自检只读：ARGO_DRY_RUN=1 保证**不**真的拉起 cloudflared（否则会白占一条 quick 隧道）
  ARGO_DRY_RUN=1 "$ARGO_PREFIX/bin/argo-run" >/dev/null 2>&1
  rc=$?
  case "$rc" in
    2) say "   argo-run: 尚未配置 MODE（正常，等 kctl tunnel start）" ;;
    3) say "   argo-run: cloudflared 不可用或找不到 lib/common.sh —— 安装可能失败" ;;
    0|*) say "   argo-run: 就绪" ;;
  esac
  ARGO_CONF="$ARGO_CONF" ARGO_STATE_DIR="$ARGO_STATE" ARGO_ETC_DIR="$ARGO_ETC" \
    "$ARGO_PREFIX/kctl.sh" capabilities --json >/dev/null 2>&1 && say "   capabilities: OK" || say "   capabilities: 异常"
else
  say "   [dry-run] 跳过"
fi

# ------------------------------------------------------------
# --no-start / start 参数的真实接线（R1 真机缺陷 #6）
#   * PCC 的面板参数 `start` 由 manifest 翻成 `--no-start`（false 时）；
#     以前 install.sh 收下了这个参数却什么也不做 → 单元永远是 disabled/inactive。
#   * 语义：start=1 且 argo.conf 里已有 MODE（= 之前配过隧道）→ 真启动；
#            start=1 但没配过 MODE → 只能 enable（没有隧道方式可启动，quick 会白占配额）；
#            start=0（--no-start）→ 明确 disable + intent=stopped，装完不启。
# ------------------------------------------------------------
if [ "$DRY_RUN" != "1" ]; then
  _mode_conf=$(conf_get MODE "")
  if [ "$DO_START" = "1" ]; then
    if argo_systemd_ok; then
      systemctl enable "$ARGO_UNIT" >/dev/null 2>&1 || say "   warning: enable $ARGO_UNIT 失败"
    fi
    if [ -n "$_mode_conf" ]; then
      ARGO_STATE_DIR="$ARGO_STATE" ARGO_ETC_DIR="$ARGO_ETC" \
        "$ARGO_PREFIX/kctl.sh" tunnel restart --json >/dev/null 2>&1 \
        && say "   已启动隧道（MODE=$_mode_conf）" \
        || say "   warning: 启动隧道失败（MODE=$_mode_conf），用 kctl.sh tunnel start 重试"
      # 命名隧道实例同样重启，否则旧进程继续跑旧代码/旧 cloudflared。
      for _td in "$ARGO_ETC_BASE"/tunnels/*/; do
        [ -d "$_td" ] || continue
        _tn="${_td%/}"; _tn="${_tn##*/}"
        _tm=$(ARGO_ETC_DIR="$ARGO_ETC_BASE" ARGO_STATE_DIR="$ARGO_STATE_BASE" \
          bash -c '. "$1/lib/common.sh" >/dev/null 2>&1; argo_scope_apply "$2"; conf_get MODE ""' _ "$ARGO_PREFIX" "$_tn" 2>/dev/null)
        [ -n "$_tm" ] || continue
        ARGO_STATE_DIR="$ARGO_STATE_BASE" ARGO_ETC_DIR="$ARGO_ETC_BASE" \
          "$ARGO_PREFIX/kctl.sh" tunnel restart --name "$_tn" --json >/dev/null 2>&1 \
          && say "   已重启命名隧道 $_tn" || say "   warning: 命名隧道 $_tn 重启失败"
      done
    else
      ARGO_STATE_DIR="$ARGO_STATE" "$ARGO_PREFIX/kctl.sh" status --json >/dev/null 2>&1 || true
      say "   已 enable $ARGO_UNIT；尚未配置 MODE（用 kctl.sh tunnel start --tunnel quick|named）"
    fi
  else
    # --no-start = 不新启动，不是停掉已在跑的：更新时保留运行中隧道与
    # health timer（旧版 tunnel stop 会连带禁用 health timer 且杀隧道）。
    if argo_systemd_ok && systemctl is-active --quiet "$ARGO_UNIT" 2>/dev/null; then
      systemctl restart "$ARGO_UNIT" >/dev/null 2>&1 || say "   warning: 重启运行中隧道失败"
      systemctl enable "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
      systemctl start "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
      say "   只装不新启（--no-start）：已保留运行中隧道（已重启加载新代码）与 health timer"
    else
      if argo_systemd_ok; then
        systemctl disable "$ARGO_UNIT" >/dev/null 2>&1 || true
      fi
      ARGO_STATE_DIR="$ARGO_STATE" "$ARGO_PREFIX/kctl.sh" tunnel stop --json >/dev/null 2>&1 || true
      # health timer 独立于隧道启停：恢复 enable+active，不被 stop 连带禁用
      if argo_systemd_ok; then
        systemctl enable "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
        systemctl start "$ARGO_HEALTH_TIMER" >/dev/null 2>&1 || true
      fi
      say "   只装不启（--no-start）：$ARGO_UNIT 已落盘但不 enable、不启动（health timer 保持）"
    fi
  fi
fi

step "完成"
say "  机器接口: $ARGO_PREFIX/kctl.sh status --json"
say "  终端面板: $ARGO_PREFIX/panel/menu.sh   （或 argo 命令）"
say "  下一步  : kctl.sh tunnel start --tunnel quick --json"

if [ "$JSON_MODE" = "1" ]; then
  emit_ok "OK" "installed" "{\"prefix\":$(jstr "$ARGO_PREFIX"),\"state\":$(jstr "$ARGO_STATE"),\"etc\":$(jstr "$ARGO_ETC"),\"unit\":$(jstr "$ARGO_UNIT"),\"cloudflared\":$(jstr "$CFD_VER"),\"dry_run\":$(jbool "$DRY_RUN")}"
fi
exit 0

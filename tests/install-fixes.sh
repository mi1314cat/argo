#!/usr/bin/env bash
# tests/install-fixes.sh —— R1 真机缺陷（2026-12-10）的离线回归测试
#
# 只测**真机验证报告**里点名的四个缺陷，不重复 smoke/multi-tunnel 已覆盖的契约：
#   #3 `lib/run.sh` 装成 `bin/argo-run` 后找不到 `common.sh`（隧道永远 3/NOTIMPLEMENTED）
#   #4 `tunnel start` 竞态：返回上一轮的旧域名（旧域名 530、新域名 200）
#   #5 内核发现只认 /opt/<project>（RN 的 xray 在 /root/catmi/xray → 回写静默失败）
#   #6 `--no-start` / `--purge` 没接线（面板传了参数，脚本什么也不做）
#
# 手段（全部离线、不联网、不碰真 /opt/argo 与真 /etc）：
#   * 假 cloudflared：按 $FAKE_DOMAIN 打印一条 trycloudflare URL（可延迟 $FAKE_DELAY 秒）；
#   * 假 systemctl：把调用记进 $SYSTEMCTL_LOG 并返回 0（"假 systemd"），
#     这样 install.sh 的 enable/disable/restart 接线可以被断言，而不真的动这台机器；
#   * 安装根/配置/状态/单元目录全部指到临时树（ARGO_PREFIX / ARGO_ETC_DIR /
#     ARGO_STATE_DIR / ARGO_SYSTEMD_DIR / ARGO_BIN_DIR / ARGO_CF_SRC）。
#
# 用法：bash tests/install-fixes.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-install-fixes.XXXXXX")"
STUB="$TMP/stub"
FAKE_CF="$TMP/fake-cloudflared"
SYSTEMCTL_LOG="$TMP/systemctl.log"
KLOG="$TMP/kernel.argv.log"
export SYSTEMCTL_LOG KLOG
export PATH="$STUB:$PATH"

export ARGO_PREFIX="$TMP/opt"
export ARGO_ETC_DIR="$TMP/etc"
export ARGO_STATE_DIR="$TMP/state"
export ARGO_SYSTEMD_DIR="$TMP/units"
export ARGO_BIN_DIR="$TMP/bin-links"
export ARGO_CF_SRC="$FAKE_CF"
export ARGO_PROBE_TIMEOUT=2
export ARGO_JOURNAL_KEEP=80
# 同一域名复用的宽限调小，测试不用等 6s
export ARGO_DOMAIN_SAME_GRACE=2
# 让 "start=1 且已配置 MODE" 的那一步不真的起隧道（假 systemctl 的 restart 是空操作，
# 但 kctl 的 sup_start 会等 unit active —— 假的 systemctl 永远返回 0，所以能过）
export ARGO_SUPERVISOR=systemd

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
chkjson() {
  if command -v jq >/dev/null 2>&1; then
    if printf '%s' "$2" | jq -e . >/dev/null 2>&1; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi
  else
    ok "$1（无 jq，跳过严格校验）"
  fi
}
KC()  { bash "$ARGO_PREFIX/kctl.sh" "$@"; }
ins() { bash "$REPO_DIR/install.sh" "$@"; }
jqf() { # jqf <json> <jq 表达式>
  command -v jq >/dev/null 2>&1 || { printf 'SKIP'; return 0; }
  printf '%s' "$1" | jq -r "$2" 2>/dev/null
}

cleanup() {
  KC tunnel stop --json >/dev/null 2>&1 || true
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  pkill -f "argo-install-fixes" 2>/dev/null || true
  rm -rf "$TMP"
  # 只在"我们真的建了它"的时候清理（见 #5 的默认探测用例）
  [ -f "$TMP/opt-xray-created" ] || true
  if [ "${CREATED_OPT_XRAY:-0}" = "1" ]; then rm -rf /opt/xray; fi
}
trap cleanup EXIT

mkdir -p "$STUB" "$TMP/bin-links" "$TMP/units" "$TMP/state" "$TMP/etc"

# ---- 假 systemd：一个**真的会跑单元**的 systemctl ----
# 只记录日志的假 systemctl 测不出"start 真把隧道拉起来"，所以这里把单元的
# ExecStart / Environment / EnvironmentFile 解析出来真的 spawn（仍不碰真 systemd）。
export FAKE_SYSD_UNIT_DIR="$ARGO_SYSTEMD_DIR"
cat >"$STUB/systemctl" <<'FAKE'
#!/usr/bin/env bash
log() { printf '%s\n' "$*" >>"${SYSTEMCTL_LOG:-/dev/null}"; }
log "$*"
cmd="${1:-}"; shift 2>/dev/null || true
unit=""
for a in "$@"; do case "$a" in -*) ;; *) unit="$a" ;; esac; done
pidf="${FAKE_SYSD_UNIT_DIR:-/nonexistent}/$unit.pid"
stop_unit() { [ -f "$pidf" ] && kill -TERM "$(cat "$pidf" 2>/dev/null)" 2>/dev/null; rm -f "$pidf"; }
start_unit() {
  stop_unit
  f="${FAKE_SYSD_UNIT_DIR:-/nonexistent}/$unit"
  [ -f "$f" ] || { log "!! 单元不存在: $f"; exit 5; }
  exec_start=$(sed -n 's/^ExecStart=//p' "$f" | head -n1)
  envs=()
  while IFS= read -r line; do
    case "$line" in Environment=*) envs+=("${line#Environment=}") ;; esac
  done <"$f"
  while IFS= read -r line; do
    case "$line" in
      EnvironmentFile=-*)
        ef="${line#EnvironmentFile=-}"
        [ -f "$ef" ] || continue
        while IFS= read -r kv; do [ -n "$kv" ] && envs+=("$kv"); done <"$ef"
        ;;
    esac
  done <"$f"
  # 单元里的 StandardOutput/StandardError=append:<log> 也要照做，
  # 否则 quick 域名永远不会出现在 cloudflared.log（这正是 start 抓不到域名的现场）
  out_file=$(sed -n 's/^StandardOutput=append://p' "$f" | head -n1)
  [ -n "$out_file" ] || out_file=/dev/null
  [ "$out_file" = "/dev/null" ] || mkdir -p "$(dirname "$out_file")" 2>/dev/null || true
  setsid env "${envs[@]}" "$exec_start" >>"$out_file" 2>&1 &
  printf '%s\n' "$!" >"$pidf"
}
case "$cmd" in
  restart|start) start_unit ;;
  stop) stop_unit ;;
  is-active)
    if [ -f "$pidf" ] && kill -0 "$(cat "$pidf" 2>/dev/null)" 2>/dev/null; then printf 'active\n'; else printf 'inactive\n'; exit 3; fi ;;
  is-enabled) printf 'enabled\n' ;;
  show) printf 'MainPID=%s\n' "$(cat "$pidf" 2>/dev/null || echo 0)" ;;
  show-environment|daemon-reload|enable|disable|try-restart|reload) : ;;
esac
exit 0
FAKE
chmod +x "$STUB/systemctl"

# ---- 假 cloudflared：--version + 打印一条 quick URL 后常驻 ----
cat >"$FAKE_CF" <<FAKE
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-install-fixes)"; exit 0; fi
[ "\${FAKE_DELAY:-0}" -gt 0 ] 2>/dev/null && sleep "\${FAKE_DELAY}"
if [ -n "\${FAKE_DOMAIN:-}" ]; then
  echo "2026-01-01T00:00:00Z INF |  https://\$FAKE_DOMAIN  |"
fi
trap 'exit 0' TERM
while :; do sleep 1; done
FAKE
chmod +x "$FAKE_CF"

dom_of() { printf '%s' "$1" | sed -n 's/.*"domain":"\([^"]*\)".*/\1/p'; }

# ============================================================
echo "== 0 安装（--no-start）→ 真实布局 =="
: >"$SYSTEMCTL_LOG"
out=$(ins --yes --no-start 2>&1); rc=$?
chkrc "install.sh --yes --no-start 退出码 0" "$rc" 0
check "装出 $ARGO_PREFIX/bin/argo-run" "[ -x \"$ARGO_PREFIX/bin/argo-run\" ]"
check "装出 $ARGO_PREFIX/lib/common.sh" "[ -f \"$ARGO_PREFIX/lib/common.sh\" ]"
check "单元落进 ARGO_SYSTEMD_DIR" "[ -f \"$ARGO_SYSTEMD_DIR/argo-tunnel.service\" ]"
check "单元里有 Environment=ARGO_LIB（缺陷 3 的双保险）" \
  "grep -q '^Environment=ARGO_LIB=' \"$ARGO_SYSTEMD_DIR/argo-tunnel.service\""
check "自检不再误报 cloudflared 不可用" "! printf '%s' \"\$out\" | grep -q 'cloudflared 不可用'"

# ============================================================
echo "== 3 bin/argo-run 能找到库（真机缺陷：3/NOTIMPLEMENTED）=="
printf 'MODE=quick\nPORT=18080\nPROTOCOL=http2\nORIGIN_PORT=18080\nORIGIN_PROTO=http\nORIGIN_HOST=127.0.0.1\n' \
  >"$ARGO_ETC_DIR/argo.conf"
j=$(ARGO_DRY_RUN=1 "$ARGO_PREFIX/bin/argo-run" 2>&1); rc=$?
chkrc "装成 bin/argo-run 后 dry-run 退出码 0（MODE 已配置）" "$rc" 0
check "dry-run 打出 CMD（说明 conf_get/argo_cf_bin 都在）" "printf '%s' \"\$j\" | grep -q 'CMD:'"
check "没有 'command not found'" "! printf '%s' \"\$j\" | grep -q 'command not found'"
check "没有 'common.sh: No such file'" "! printf '%s' \"\$j\" | grep -q 'common.sh: No such'"
# ARGO_LIB 显式指定也要能用（unit 里就是这么给的）
mkdir -p "$TMP/libtest/bin" "$TMP/libtest/lib"
cp -f "$REPO_DIR/lib/run.sh" "$TMP/libtest/bin/argo-run"
cp -f "$REPO_DIR"/lib/*.sh "$TMP/libtest/lib/"
j=$(ARGO_DRY_RUN=1 ARGO_LIB="$TMP/libtest/lib" "$TMP/libtest/bin/argo-run" 2>&1); rc=$?
chkrc "ARGO_LIB 显式指向 lib 时退出码 0" "$rc" 0
check "ARGO_LIB 时打出 CMD" "printf '%s' \"\$j\" | grep -q 'CMD:'"
# 布局真的坏掉时必须**明确报错**，不能静默 3/NOTIMPLEMENTED
mkdir -p "$TMP/broken"
cp -f "$REPO_DIR/lib/run.sh" "$TMP/broken/argo-run"
j=$(ARGO_DRY_RUN=1 ARGO_PREFIX=/nonexistent-argo bash "$TMP/broken/argo-run" 2>&1); rc=$?
chkrc "库缺失时 argo-run 退出码 3" "$rc" 3
check "库缺失时报出找不到 common.sh" "printf '%s' \"\$j\" | grep -q '找不到 lib/common.sh'"

# ============================================================
echo "== 4 tunnel start 不能返回上一轮旧域名（竞态）=="
export FAKE_DOMAIN="round-one.trycloudflare.com"
j=$(FAKE_DOMAIN="round-one.trycloudflare.com" KC tunnel start --tunnel quick --port 18080 --timeout 20 --json)
chkjson "第一次 start" "$j"
d1=$(dom_of "$j")
check "第一次 start 返回 round-one" "[ \"$d1\" = 'round-one.trycloudflare.com' ]"
check "第一次 start 写进 state 的就是它" "grep -qx 'DOMAIN_CURRENT=round-one.trycloudflare.com' \"$ARGO_STATE_DIR/state.env\""
KC tunnel stop --json >/dev/null 2>&1

t0=$(date +%s)
j=$(FAKE_DOMAIN="round-two.trycloudflare.com" FAKE_DELAY=3 KC tunnel start --tunnel quick --port 18080 --timeout 25 --json)
t1=$(date +%s); elapsed=$((t1 - t0))
d2=$(dom_of "$j")
chkjson "第二次 start" "$j"
check "第二次 start 返回**新**域名 round-two（不是旧域名）" "[ \"$d2\" = 'round-two.trycloudflare.com' ]"
check "第二次 start 真的等到新域名出现（≥3s，不是抓上一轮）" "[ \"$elapsed\" -ge 3 ]"
check "state 里的域名也换成了 round-two" "grep -qx 'DOMAIN_CURRENT=round-two.trycloudflare.com' \"$ARGO_STATE_DIR/state.env\""
s=$(KC status --json)
check "status.domain 是 round-two" "printf '%s' \"\$s\" | grep -q '\"domain\":\"round-two.trycloudflare.com\"'"
age=$(jqf "$s" '.data.domain_age_s')
check "domain_age_s 从新域名首次出现算（≤5s，不是上一轮的年龄）" \
  "{ [ \"$age\" = 'SKIP' ] || [ \"$age\" -le 5 ]; }"
check "journal 记了 domain_changed，from=round-one" \
  "KC journal --limit 50 --json | grep -q '\"event\":\"domain_changed\".*\"from\":\"round-one.trycloudflare.com\".*\"to\":\"round-two.trycloudflare.com\"'"

# 同一域名复用（罕见）：不能被当成"新域名"而白等到超时
KC tunnel stop --json >/dev/null 2>&1
t0=$(date +%s)
j=$(FAKE_DOMAIN="round-two.trycloudflare.com" KC tunnel start --tunnel quick --port 18080 --timeout 25 --json)
t1=$(date +%s); elapsed=$((t1 - t0))
d3=$(dom_of "$j")
check "域名没变时 start 仍返回该域名（不超时）" "[ \"$d3\" = 'round-two.trycloudflare.com' ]"
check "域名没变时 domain_changed=false" "printf '%s' \"\$j\" | grep -q '\"domain_changed\":false'"
check "域名没变时不会白等到 timeout（< 20s）" "[ \"$elapsed\" -lt 20 ]"

# ============================================================
echo "== 5 内核发现：ARGO_KERNEL_DIR / state / argo.conf / 默认探测 =="
FAKE_KERNEL_ROOT="$TMP/catmi"
mkdir -p "$FAKE_KERNEL_ROOT/xray"
cat >"$FAKE_KERNEL_ROOT/xray/kctl.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${KLOG:-/dev/null}"
if [ "${1:-}" = "--version" ]; then echo "fake-kernel 0.0.1"; exit 0; fi
case "${1:-}" in
  capabilities)
    printf '{"ok":true,"code":"OK","data":{"commands":{"server.node.set-endpoint":{"supported":true,"since":1}}},"meta":{"schema":1,"project":"xray"}}\n'; exit 0 ;;
  server)
    if [ "${2:-}" = "node" ] && [ "${3:-}" = "set-endpoint" ]; then
      printf '{"ok":true,"code":"OK","message":"endpoint updated","data":{}}\n'; exit 0
    fi ;;
esac
printf '{"ok":false,"code":"INVALID_ARGUMENT","message":"fake kernel: unsupported"}\n'; exit 2
FAKE
chmod +x "$FAKE_KERNEL_ROOT/xray/kctl.sh"

j=$(ARGO_KERNEL_DIR="$FAKE_KERNEL_ROOT" KC capabilities --json)
check "ARGO_KERNEL_DIR 下能发现 xray → attach supported=true" \
  "printf '%s' \"\$j\" | grep -q '\"tunnel.attach\":{\"supported\":true'"
check "capabilities 报出真实的 kernel_kctl 路径" \
  "printf '%s' \"\$j\" | grep -q \"$FAKE_KERNEL_ROOT/xray/kctl.sh\""
check "找到的内核路径记进 state（KERNEL_KCTL_XRAY）" \
  "grep -qx \"KERNEL_KCTL_XRAY=$FAKE_KERNEL_ROOT/xray/kctl.sh\" \"$ARGO_STATE_DIR/state.env\""
# 关键回归：健康定时器/PCC 派发**不带**环境变量，只能靠 state
j=$(KC capabilities --json)
check "不设 ARGO_KERNEL_DIR 也能从 state 找到内核" \
  "printf '%s' \"\$j\" | grep -q '\"tunnel.attach\":{\"supported\":true'"

# 配置文件级 KERNEL_DIR（argo.conf），同样不依赖环境变量
FAKE2="$TMP/catmi2"; mkdir -p "$FAKE2/xray"
sed "s#^KERNEL_DIR=.*##" "$ARGO_ETC_DIR/argo.conf" >"$TMP/conf.tmp" 2>/dev/null || true
grep -v '^KERNEL_DIR=' "$ARGO_ETC_DIR/argo.conf" >"$TMP/conf.tmp" 2>/dev/null || true
printf 'KERNEL_DIR=%s\n' "$FAKE2" >>"$TMP/conf.tmp"
mv -f "$TMP/conf.tmp" "$ARGO_ETC_DIR/argo.conf"
cp -f "$FAKE_KERNEL_ROOT/xray/kctl.sh" "$FAKE2/xray/kctl.sh"
sed -i '/^KERNEL_KCTL_XRAY=/d' "$ARGO_STATE_DIR/state.env" 2>/dev/null || true
j=$(KC capabilities --json)
check "argo.conf 的 KERNEL_DIR 生效" "printf '%s' \"\$j\" | grep -q \"$FAKE2/xray/kctl.sh\""

# 默认探测链必须含 /opt/<project> 与 /root/catmi/<project>（真机缺陷的直接证据）
cands=$(ARGO_KERNEL_DIR="$FAKE_KERNEL_ROOT" KC 2>/dev/null; \
  ARGO_KERNEL_DIR="$FAKE_KERNEL_ROOT" bash -c ". '$REPO_DIR/lib/common.sh'; . '$REPO_DIR/lib/kernel.sh'; kernel_kctl_candidates xray")
check "默认探测链含 /opt/xray/kctl.sh" "printf '%s' \"\$cands\" | grep -qx '/opt/xray/kctl.sh'"
check "默认探测链含 /root/catmi/xray/kctl.sh" "printf '%s' \"\$cands\" | grep -qx '/root/catmi/xray/kctl.sh'"

# 真默认探测：/opt/xray（本机没有才建，测完删）
if [ ! -e /opt/xray ]; then
  mkdir -p /opt/xray
  cp -f "$FAKE_KERNEL_ROOT/xray/kctl.sh" /opt/xray/kctl.sh
  CREATED_OPT_XRAY=1
  sed -i '/^KERNEL_KCTL_XRAY=/d' "$ARGO_STATE_DIR/state.env" 2>/dev/null || true
  grep -v '^KERNEL_DIR=' "$ARGO_ETC_DIR/argo.conf" >"$TMP/conf.tmp"
  mv -f "$TMP/conf.tmp" "$ARGO_ETC_DIR/argo.conf"
  unset ARGO_KERNEL_DIR
  j=$(KC capabilities --json)
  check "默认探测到 /opt/xray/kctl.sh（不靠任何环境变量）" \
    "printf '%s' \"\$j\" | grep -q '/opt/xray/kctl.sh'"
else
  ok "默认探测 /opt/xray：本机已有 /opt/xray，跳过（不覆盖真实内核）"
fi

# sync 也要能用同样的发现逻辑回写（health 定时器走的就是这条链）
: >"$KLOG"
ARGO_KERNEL_DIR="$FAKE_KERNEL_ROOT" KC tunnel attach --node n1 --project xray --json >/dev/null 2>&1
check "attach 成功后内核被真的调用（set-endpoint 留痕）" \
  "grep -q 'server node set-endpoint --name n1' \"$KLOG\""
s=$(KC status --json); cur=$(dom_of "$s")
echo "2026-01-01T00:00:09Z INF |  https://round-three.trycloudflare.com  |" >>"$ARGO_STATE_DIR/cloudflared.log"
: >"$KLOG"
ARGO_KERNEL_DIR="$FAKE_KERNEL_ROOT" KC health --json >/dev/null 2>&1
check "health 把域名变更回写到内核（不带 ARGO_KERNEL_DIR 也走 state）" \
  "grep -q 'set-endpoint --name n1 --server round-three.trycloudflare.com' \"$KLOG\""

# ============================================================
echo "== 6 --no-start / --purge 接线 =="
check "install.sh 认 --no-start（帮助里列出）" "ins --help | grep -q -- '--no-start'"
check "install.sh 认 --purge（帮助里列出）" "ins --help | grep -q -- '--purge'"
ins --purge >/dev/null 2>&1; chkrc "只给 --purge 不给 --uninstall → 退出码 2" "$?" 2
: >"$SYSTEMCTL_LOG"
ins --yes --no-start >/dev/null 2>&1; chkrc "--no-start 重装退出码 0" "$?" 0
check "--no-start 更新保留运行中隧道（restart 加载新代码，不 disable 杀隧道）" \
  "grep -qx 'restart argo-tunnel.service' \"$SYSTEMCTL_LOG\" && ! grep -qx 'disable argo-tunnel.service' \"$SYSTEMCTL_LOG\""
check "--no-start 时 health timer 保持 enable" "grep -q 'enable argo-health.timer' \"$SYSTEMCTL_LOG\""

: >"$SYSTEMCTL_LOG"
ins --yes >/dev/null 2>&1; chkrc "install.sh --yes（start=1）退出码 0" "$?" 0
check "start=1 时单元被 enable" "grep -qx 'enable argo-tunnel.service' \"$SYSTEMCTL_LOG\""
check "MODE 已配置时 start=1 真去拉起隧道（restart）" \
  "grep -qx 'restart argo-tunnel.service' \"$SYSTEMCTL_LOG\""

# purge 的真语义：在临时树里跑一次卸载，别碰真的 /etc/argo
mkdir -p "$ARGO_ETC_DIR" "$ARGO_STATE_DIR/subscription"
: >"$ARGO_ETC_DIR/argo.conf"; : >"$ARGO_STATE_DIR/state.env"
ins --uninstall --yes >/dev/null 2>&1; chkrc "默认卸载退出码 0" "$?" 0
check "默认卸载保留配置与状态（--purge 才删）" "[ -f \"$ARGO_ETC_DIR/argo.conf\" ] && [ -f \"$ARGO_STATE_DIR/state.env\" ]"
check "默认卸载删掉代码根" "! [ -d \"$ARGO_PREFIX\" ]"

# 重装后再用 --purge 卸载
ins --yes --no-start >/dev/null 2>&1
mkdir -p "$ARGO_ETC_DIR" "$ARGO_STATE_DIR/subscription"
: >"$ARGO_ETC_DIR/argo.conf"; : >"$ARGO_STATE_DIR/state.env"
ins --uninstall --purge --yes >/dev/null 2>&1; chkrc "--uninstall --purge 退出码 0" "$?" 0
check "--purge 真的删了 /etc/argo 与状态目录" \
  "[ ! -d \"$ARGO_ETC_DIR\" ] && [ ! -d \"$ARGO_STATE_DIR\" ]"

echo
printf '结果: %sPASS %s  %sFAIL %s\n' $'\033[32m' "$PASS" $'\033[31m' "$FAIL"$'\033[0m'
[ "$FAIL" -eq 0 ] || exit 1

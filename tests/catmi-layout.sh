#!/usr/bin/env bash
# tests/catmi-layout.sh —— /root/catmi 统一布局回归（离线、临时树）
# 旧 /opt/argo + /etc/argo + /var/lib/argo → $CATMI_ROOT/argo/{代码,etc,state}
# 断言：cert/token/login 原样迁移、旧路径软链、unit 指向新根且留在
# systemd 目录、命令软链、权限、卸载保数据/--purge 全删、冲突中止不丢数据。
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-catmi.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  PASS %s\n' "$*"; }
bad(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

# 假 systemctl（只记日志、恒成功）+ 假 cloudflared
mkdir -p "$TMP/stub" "$TMP/units" "$TMP/bin-links"
printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/stub/systemctl"
printf '#!/usr/bin/env bash\necho "cloudflared version 2026.12.2 (fake)"\n' >"$TMP/fake-cf"
chmod +x "$TMP/stub/systemctl" "$TMP/fake-cf"
export PATH="$TMP/stub:$PATH"
export CATMI_ROOT="$TMP/catmi"
export ARGO_LEGACY_PREFIX="$TMP/legacy/opt-argo"
export ARGO_LEGACY_ETC="$TMP/legacy/etc-argo"
export ARGO_LEGACY_STATE="$TMP/legacy/var-argo"
export ARGO_MIGRATE_LEGACY=1
export ARGO_SYSTEMD_DIR="$TMP/units"
export ARGO_BIN_DIR="$TMP/bin-links"
export ARGO_CF_SRC="$TMP/fake-cf"
unset ARGO_PREFIX ARGO_ETC_DIR ARGO_STATE_DIR

# 旧布局 + 登录态
mkdir -p "$ARGO_LEGACY_PREFIX/bin" "$ARGO_LEGACY_ETC/tunnels/home" "$ARGO_LEGACY_STATE/subscription"
printf 'OLD-CODE\n' >"$ARGO_LEGACY_PREFIX/kctl.sh"
printf 'FAKE-CERT-CONTENT\n' >"$ARGO_LEGACY_ETC/cert.pem"; chmod 600 "$ARGO_LEGACY_ETC/cert.pem"
printf 'TUNNEL_TOKEN=fake-token\n' >"$ARGO_LEGACY_ETC/token.env"; chmod 600 "$ARGO_LEGACY_ETC/token.env"
printf 'MODE=\nPORT=8080\n' >"$ARGO_LEGACY_ETC/argo.conf"
printf '{"state":"done","zone":"example.com"}\n' >"$ARGO_LEGACY_STATE/login.json"; chmod 600 "$ARGO_LEGACY_STATE/login.json"
printf 'DOMAIN_CURRENT=x.example.com\n' >"$ARGO_LEGACY_STATE/state.env"
CERT_SUM=$(sha256sum "$ARGO_LEGACY_ETC/cert.pem" | cut -d' ' -f1)
TOKEN_SUM=$(sha256sum "$ARGO_LEGACY_ETC/token.env" | cut -d' ' -f1)
LOGIN_SUM=$(sha256sum "$ARGO_LEGACY_STATE/login.json" | cut -d' ' -f1)

bash "$REPO_DIR/install.sh" --yes --no-start >"$TMP/install.log" 2>&1
check "安装退出码 0" "[ $? -eq 0 ]"
P="$CATMI_ROOT/argo"
check "代码落 catmi/argo" "[ -x $P/kctl.sh ] && [ -x $P/bin/argo-run ]"
check "cert 原样迁移" "[ \$(sha256sum $P/etc/cert.pem | cut -d' ' -f1) = $CERT_SUM ]"
check "token 原样迁移" "[ \$(sha256sum $P/etc/token.env | cut -d' ' -f1) = $TOKEN_SUM ]"
check "login 原样迁移" "[ \$(sha256sum $P/state/login.json | cut -d' ' -f1) = $LOGIN_SUM ]"
check "旧代码路径软链" "[ \$(readlink $ARGO_LEGACY_PREFIX) = $P ]"
check "旧 etc 路径软链" "[ \$(readlink $ARGO_LEGACY_ETC) = $P/etc ]"
check "旧 state 路径软链" "[ \$(readlink $ARGO_LEGACY_STATE) = $P/state ]"
check "旧路径读 cert 仍通" "[ \$(sha256sum $ARGO_LEGACY_ETC/cert.pem | cut -d' ' -f1) = $CERT_SUM ]"
check "unit 在 systemd 目录且指向新根" "grep -qx ExecStart=$P/bin/argo-run $TMP/units/argo-tunnel.service"
check "unit EnvironmentFile 指向新 etc" "grep -qx EnvironmentFile=-$P/etc/token.env $TMP/units/argo-tunnel.service"
check "unit ReadWritePaths 放行 catmi" "grep -q ^ReadWritePaths=$P $TMP/units/argo-tunnel.service"
check "命令软链 argo" "[ \$(readlink $TMP/bin-links/argo) = $P/panel/menu.sh ]"
check "命令软链 argo-kctl" "[ \$(readlink $TMP/bin-links/argo-kctl) = $P/kctl.sh ]"
check "权限 catmi/argo/etc/state 0750" "[ \$(stat -c %a $CATMI_ROOT) = 750 ] && [ \$(stat -c %a $P) = 750 ] && [ \$(stat -c %a $P/etc) = 750 ] && [ \$(stat -c %a $P/state) = 750 ]"
check "权限 cert/token/login 0600" "[ \$(stat -c %a $P/etc/cert.pem) = 600 ] && [ \$(stat -c %a $P/etc/token.env) = 600 ] && [ \$(stat -c %a $P/state/login.json) = 600 ]"
check "kctl capabilities 可跑" "$P/kctl.sh capabilities --json | grep -q '\"ok\":true'"

# 冲突：两边 cert 不同 → 中止且旧数据完好
mkdir -p "$TMP/conflict/legacy-etc" "$TMP/conflict/catmi/argo/etc"
printf 'LEGACY-CERT\n' >"$TMP/conflict/legacy-etc/cert.pem"
printf 'OTHER-CERT\n' >"$TMP/conflict/catmi/argo/etc/cert.pem"
CATMI_ROOT="$TMP/conflict/catmi" ARGO_LEGACY_ETC="$TMP/conflict/legacy-etc" \
  ARGO_LEGACY_PREFIX="$TMP/conflict/nope1" ARGO_LEGACY_STATE="$TMP/conflict/nope2" \
  bash "$REPO_DIR/install.sh" --yes --no-start >"$TMP/conflict.log" 2>&1
check "cert 冲突中止安装" "[ $? -ne 0 ]"
check "冲突时旧 cert 完好" "grep -qx LEGACY-CERT $TMP/conflict/legacy-etc/cert.pem"

# 卸载保数据 → purge 全删
bash "$REPO_DIR/install.sh" --uninstall --yes >"$TMP/uninstall.log" 2>&1
check "卸载退出码 0" "[ $? -eq 0 ]"
check "卸载删代码保 etc/state" "[ ! -e $P/kctl.sh ] && [ -f $P/etc/cert.pem ] && [ -f $P/state/login.json ]"
check "卸载删命令软链与旧代码软链" "[ ! -e $TMP/bin-links/argo ] && [ ! -L $ARGO_LEGACY_PREFIX ]"
check "卸载保留旧 etc/state 软链" "[ -L $ARGO_LEGACY_ETC ] && [ -L $ARGO_LEGACY_STATE ]"
bash "$REPO_DIR/install.sh" --uninstall --purge --yes >"$TMP/purge.log" 2>&1
check "purge 退出码 0" "[ $? -eq 0 ]"
check "purge 全删含软链" "[ ! -e $P ] && [ ! -L $ARGO_LEGACY_ETC ] && [ ! -L $ARGO_LEGACY_STATE ]"

printf 'catmi-layout: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

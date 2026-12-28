#!/usr/bin/env bash
# tests/cflogin.sh —— 网页授权（cert.pem）与本地 named 隧道创建（全程假 cloudflared）
#
# 不联网、不需要浏览器、不碰 /etc/argo 与 /var/lib/argo。
# 假 cloudflared 模拟：
#   login  → 打印授权 URL → 若干秒后写 cert.pem（或超时/失败）
#   list   → 校验 cert 后输出隧道表
#   create → 写 credentials JSON
#   route dns → 写假 DNS 表（同目标重复调用视为成功）
#
# 用法：bash tests/cflogin.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/argo-cflogin.XXXXXX")"
export ARGO_STATE_DIR="$TMP/state"
export ARGO_ETC_DIR="$TMP/etc"
export ARGO_CFD_BIN="$TMP/bin/cloudflared"
export ARGO_SUPERVISOR=nohup
export ARGO_FORCE_NO_SYSTEMD=1
export ARGO_LOGIN_URL_WAIT=6
export FAKE_DIR="$TMP/fake"
export FAKE_STATE_ROOT="$TMP"
mkdir -p "$FAKE_DIR"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
chkrc(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望退出码 $3，实际 $2）"; fi; }
KC()   { bash "$REPO_DIR/kctl.sh" "$@"; }
jstate(){ printf '%s' "$1" | grep -o '"state":"[^"]*"' | head -n1 | cut -d'"' -f4; }
cleanup() {
  KC tunnel stop --name home --json >/dev/null 2>&1 || true
  pkill -f "login.sh worker --cert $TMP" 2>/dev/null || true
  pkill -f "cloudflared .*$TMP" 2>/dev/null || true
  pkill -f "$TMP/fake/cloudflared" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$ARGO_STATE_DIR" "$ARGO_ETC_DIR" "$FAKE_DIR"

# ---- 假 cloudflared ----
cat >"$ARGO_CFD_BIN" <<'FAKE'
#!/usr/bin/env bash
set -uo pipefail
D="${FAKE_DIR:?}"
mkdir -p "$D"
all=("$@")
if [ "${1:-}" = "--version" ]; then echo "cloudflared version 2099.1.0 (fake-cflogin)"; exit 0; fi

sub=""
for ((i=0;i<${#all[@]};i++)); do
  case "${all[$i]}" in
    login|list|create|token|run) sub="${all[$i]}"; break ;;
    route)
      [ "${all[$((i+1))]:-}" = "dns" ] && sub="route-dns"
      break ;;
  esac
done

origincert="${TUNNEL_ORIGIN_CERT:-}"
credfile=""
namefilter=""
overwrite=0
for ((i=0;i<${#all[@]};i++)); do
  case "${all[$i]}" in
    --origincert) origincert="${all[$((i+1))]:-}" ;;
    --credentials-file|--cred-file) credfile="${all[$((i+1))]:-}" ;;
    --name) namefilter="${all[$((i+1))]:-}" ;;
    --overwrite-dns|-f) overwrite=1 ;;
  esac
done

require_cert() {
  if [ -z "$origincert" ] || [ ! -s "$origincert" ] || ! grep -q 'ARGO TUNNEL TOKEN' "$origincert" 2>/dev/null; then
    echo "Cannot find a valid certificate for your origin" >&2
    exit 1
  fi
}

case "$sub" in
  login)
    mode="${FAKE_LOGIN_MODE:-wait}"
    echo "Please open the following URL and log in with your Cloudflare account:"
    echo
    echo "https://dash.cloudflare.com/argotunnel?aud=&callback=https%3A%2F%2Flogin.cloudflareaccess.org%2Ffake-callback-token%3D"
    echo
    echo "Leave cloudflared running to download the cert automatically."
    case "$mode" in
      timeout) sleep 300; exit 0 ;;
      fail)    sleep 1; echo "login failed: fake" >&2; exit 1 ;;
      *)
        sleep "${FAKE_LOGIN_DELAY:-2}"
        # 模拟 cloudflared 2026.12 的真实行为：证书写到 $HOME/.cloudflared/cert.pem，
        # 不看 --origincert。HOME 必须被 Argo 隔离到临时目录（否则拒绝写，避免碰真 HOME）。
        case "${HOME:-}" in
          "$FAKE_STATE_ROOT"/*) ;;
          *) echo "fake cloudflared: HOME 没有被隔离: ${HOME:-<empty>}" >&2; exit 1 ;;
        esac
        mkdir -p "$HOME/.cloudflared" 2>/dev/null || exit 1
        json='{"zoneID":"fake-zone-id","accountID":"fake-account-id","apiToken":"FAKE_API_TOKEN_SECRET_123"}'
        b64=$(printf '%s' "$json" | base64 -w0)
        {
          echo '-----BEGIN CERTIFICATE-----'
          echo 'FAKE-CERTIFICATE-NOT-REAL'
          echo '-----END CERTIFICATE-----'
          echo '-----BEGIN ARGO TUNNEL TOKEN-----'
          echo "$b64"
          echo '-----END ARGO TUNNEL TOKEN-----'
        } >"$HOME/.cloudflared/cert.pem"
        echo "Successfully logged in."
        exit 0
        ;;
    esac
    ;;
  list)
    require_cert
    echo 'You can obtain more detailed information for each tunnel with `cloudflared tunnel info <name/uuid>`'
    printf 'ID\tNAME\tCREATED\tCONNECTIONS\n'
    if [ -f "$D/tunnels" ]; then
      while read -r id name; do
        [ -n "${id:-}" ] || continue
        if [ -n "$namefilter" ] && [ "$name" != "$namefilter" ]; then continue; fi
        printf '%s\t%s\t2026-01-01T00:00:00Z\t\n' "$id" "$name"
      done <"$D/tunnels"
    fi
    exit 0
    ;;
  create)
    require_cert
    n=${#all[@]}
    name="${all[$((n-1))]}"
    if awk -v n="$name" '$2==n{f=1} END{exit !f}' "$D/tunnels" 2>/dev/null; then
      echo "tunnel with name $name already exists" >&2
      exit 1
    fi
    case "$name" in
      home)   id="11111111-1111-1111-1111-111111111111" ;;
      second) id="22222222-2222-2222-2222-222222222222" ;;
      *)      id="33333333-3333-3333-3333-333333333333" ;;
    esac
    [ -n "$credfile" ] || { echo "missing --credentials-file" >&2; exit 1; }
    printf '%s\n' "$id $name" >>"$D/tunnels"
    printf '%s\n' "1" >>"$D/create-count"
    printf '{"AccountTag":"fake-account-id","TunnelSecret":"FAKE_TUNNEL_SECRET_MARKER","TunnelID":"%s","TunnelName":"%s"}\n' "$id" "$name" >"$credfile"
    echo "Created tunnel $name with id $id"
    exit 0
    ;;
  route-dns)
    require_cert
    n=${#all[@]}
    host="${all[$((n-1))]}"
    name="${all[$((n-2))]}"
    id=$(awk -v n="$name" '$2==n{print $1; exit}' "$D/tunnels" 2>/dev/null)
    [ -n "$id" ] || { echo "tunnel not found: $name" >&2; exit 1; }
    existing=$(awk -v h="$host" '$1==h{print $2; exit}' "$D/dns" 2>/dev/null)
    if [ -n "$existing" ]; then
      if [ "$existing" = "$id" ]; then
        echo "$host is already configured to route to your tunnel"
        exit 0
      fi
      [ "$overwrite" = "1" ] || { echo "record $host already exists" >&2; exit 1; }
      awk -v h="$host" '$1!=h' "$D/dns" >"$D/dns.tmp" 2>/dev/null || true
      mv -f "$D/dns.tmp" "$D/dns"
    fi
    printf '%s %s\n' "$host" "$id" >>"$D/dns"
    echo "Added CNAME $host which will route to this tunnel"
    exit 0
    ;;
  token)
    require_cert
    echo "FAKE_TUNNEL_TOKEN_SECRET_789"
    exit 0
    ;;
  run)
    echo "2026-01-01T00:00:01Z INF Registered tunnel connection connIndex=0 location=fake"
trap 'exit 0' TERM TERM INT
    while :; do sleep 1; done
    ;;
esac
exit 0
FAKE
chmod +x "$ARGO_CFD_BIN"

jqok() { command -v jq >/dev/null 2>&1 && printf '%s' "$1" | jq -e . >/dev/null 2>&1; }
json_ok() { if jqok "$2"; then ok "$1（JSON 合法）"; else bad "$1（JSON 非法）: $2"; fi; }

wait_state() { # wait_state <state> <state_dir> <etc_dir> [max_loops]
  local want="$1" sd="$2" ed="$3" max="${4:-60}" i=0 j st
  while [ "$i" -lt "$max" ]; do
    j=$(ARGO_STATE_DIR="$sd" ARGO_ETC_DIR="$ed" KC tunnel login --status --json 2>/dev/null)
    st=$(jstate "$j")
    if [ "$st" = "$want" ]; then printf '%s' "$j"; return 0; fi
    sleep 0.25
    i=$((i + 1))
  done
  printf '%s' "$j"
  return 1
}

echo "== 0 环境隔离 =="
check "假 cloudflared 可执行" "[ -x '$ARGO_CFD_BIN' ]"
check "初始没有 cert.pem" "[ ! -e '$ARGO_ETC_DIR/cert.pem' ]"
# systemd/PCC 子进程可能没有 HOME；login 不能用 ${HOME} 直接展开（set -u 会炸）
out=$(env -u HOME bash "$REPO_DIR/kctl.sh" tunnel login --status --json 2>&1); rc=$?
check "没有 HOME 时 --status 不报 unbound" "! printf '%s' \"\$out\" | grep -q 'unbound variable'"
check "没有 HOME 时 --status 仍返回 JSON/退出码 4" "[ \"\$rc\" = 4 ] && printf '%s' \"\$out\" | grep -q '\"state\":\"none\"'"

echo "== 1 capabilities：登录前 =="
j=$(KC capabilities --json); json_ok "capabilities" "$j"
check "tunnel.login.supported=true" "printf '%s' \"\$j\" | grep -q '\"tunnel.login\":{\"supported\":true'"
check "tunnel.login.logged_in=false" "printf '%s' \"\$j\" | grep -q '\"logged_in\":false'"
check "tunnel.create.supported=false（未授权）" "printf '%s' \"\$j\" | grep -q '\"tunnel.create\":{\"supported\":false'"
check "tunnel.create 给 reason" "printf '%s' \"\$j\" | grep -q '尚未网页授权'"

echo "== 2 没有 login 记录时 --status → 4 =="
j=$(KC tunnel login --status --json); rc=$?
chkrc "未登录 status 退出码 4" "$rc" 4
json_ok "status 无记录 JSON" "$j"
check "state=none" "[ \"\$(jstate \"\$j\")\" = none ]"

echo "== 3 登录前 create 明确拒绝 =="
FC="$TMP/fresh1"; mkdir -p "$FC/state" "$FC/etc"
j=$(ARGO_STATE_DIR="$FC/state" ARGO_ETC_DIR="$FC/etc" KC tunnel create --name home --hostname app.example.com --json); rc=$?
chkrc "无 cert 时 create → 2" "$rc" 2
json_ok "create 拒绝 JSON" "$j"
check "reason=NOT_LOGGED_IN" "printf '%s' \"\$j\" | grep -q '\"reason\":\"NOT_LOGGED_IN\"'"

echo "== 4 启动网页授权（非阻塞）=="
t0=$(date +%s)
j=$(FAKE_LOGIN_MODE=wait FAKE_LOGIN_DELAY=2 KC tunnel login --timeout 20 --json); rc=$?
t1=$(date +%s)
chkrc "tunnel login 启动退出码 0" "$rc" 0
json_ok "login 启动 JSON" "$j"
check "state=waiting" "[ \"\$(jstate \"\$j\")\" = waiting ]"
check "url 是真实形状的授权链接" "printf '%s' \"\$j\" | grep -q '\"url\":\"https://dash.cloudflare.com/argotunnel'"
check "cert 指向默认 cert.pem" "printf '%s' \"\$j\" | grep -q '\"cert\":\"$ARGO_ETC_DIR/cert.pem\"'"
check "expires_in 在 1..20" "[ \"\$(printf '%s' \"\$j\" | grep -o '\"expires_in\":[0-9]*' | head -n1 | cut -d: -f2)\" -ge 1 ] && [ \"\$(printf '%s' \"\$j\" | grep -o '\"expires_in\":[0-9]*' | head -n1 | cut -d: -f2)\" -le 20 ]"
check "启动命令没有等浏览器（≤6s）" "[ $((t1 - t0)) -le 6 ]"
check "login.json 权限 0600" "[ \"\$(stat -c %a '$ARGO_STATE_DIR/login.json')\" = 600 ]"
check "login.log 权限 0600" "[ \"\$(stat -c %a '$ARGO_STATE_DIR/login.log')\" = 600 ]"
check "状态文件不含 apiToken/私钥" "! grep -q 'FAKE_API_TOKEN_SECRET\\|BEGIN PRIVATE KEY\\|ARGO TUNNEL TOKEN' '$ARGO_STATE_DIR/login.json'"
check "login 回执不含 apiToken/私钥" "! printf '%s' \"\$j\" | grep -q 'FAKE_API_TOKEN_SECRET\\|BEGIN PRIVATE KEY\\|ARGO TUNNEL TOKEN'"

echo "== 5 等待授权完成 → done =="
j=$(wait_state done "$ARGO_STATE_DIR" "$ARGO_ETC_DIR" 80); rc=$?
chkrc "轮询到 done" "$rc" 0
json_ok "login done JSON" "$j"
check "state=done" "[ \"\$(jstate \"\$j\")\" = done ]"
check "account=fake-account-id" "printf '%s' \"\$j\" | grep -q '\"account\":\"fake-account-id\"'"
check "zone=fake-zone-id" "printf '%s' \"\$j\" | grep -q '\"zone\":\"fake-zone-id\"'"
check "validated=true" "printf '%s' \"\$j\" | grep -q '\"validated\":true'"
check "cert.pem 存在" "[ -s '$ARGO_ETC_DIR/cert.pem' ]"
check "cert.pem 权限 0600" "[ \"\$(stat -c %a '$ARGO_ETC_DIR/cert.pem')\" = 600 ]"
check "登录临时 HOME 已清理" "[ ! -e '$ARGO_STATE_DIR/login.home' ]"
check "回执不含 apiToken/私钥" "! printf '%s' \"\$j\" | grep -q 'FAKE_API_TOKEN_SECRET\\|BEGIN PRIVATE KEY\\|ARGO TUNNEL TOKEN'"

echo "== 6 已授权后重复 login 幂等 =="
j=$(FAKE_LOGIN_MODE=fail KC tunnel login --json); rc=$?
chkrc "重复 login 退出码 0" "$rc" 0
json_ok "重复 login JSON" "$j"
check "仍为 done（没有新开浏览器授权）" "[ \"\$(jstate \"\$j\")\" = done ]"

echo "== 7 用 cert 创建 named 隧道 + DNS + 本地配置 =="
j=$(KC tunnel create --name home --hostname app.example.com --origin-port 18080 --json); rc=$?
chkrc "tunnel create 退出码 0" "$rc" 0
json_ok "create JSON" "$j"
check "created=true" "printf '%s' \"\$j\" | grep -q '\"created\":true'"
check "reused=false" "printf '%s' \"\$j\" | grep -q '\"reused\":false'"
check "tunnel_id=111...111" "printf '%s' \"\$j\" | grep -q '11111111-1111-1111-1111-111111111111'"
check "account/zone 回执" "printf '%s' \"\$j\" | grep -q 'fake-account-id' && printf '%s' \"\$j\" | grep -q 'fake-zone-id'"
check "credentials 文件存在" "[ -s '$ARGO_ETC_DIR/tunnels/home/11111111-1111-1111-1111-111111111111.json' ]"
check "credentials 权限 0600" "[ \"\$(stat -c %a '$ARGO_ETC_DIR/tunnels/home/11111111-1111-1111-1111-111111111111.json')\" = 600 ]"
check "argo.conf MODE=named" "grep -q '^MODE=named$' '$ARGO_ETC_DIR/tunnels/home/argo.conf'"
check "argo.conf TUNNEL_ID 落盘" "grep -q '^TUNNEL_ID=11111111-1111-1111-1111-111111111111$' '$ARGO_ETC_DIR/tunnels/home/argo.conf'"
check "argo.conf DOMAIN 落盘" "grep -q '^DOMAIN=app.example.com$' '$ARGO_ETC_DIR/tunnels/home/argo.conf'"
check "ingress 写 hostname" "grep -q 'hostname: app.example.com' '$ARGO_ETC_DIR/tunnels/home/ingress.yml'"
check "ingress 写 credentials-file" "grep -q 'credentials-file: $ARGO_ETC_DIR/tunnels/home/11111111-1111-1111-1111-111111111111.json' '$ARGO_ETC_DIR/tunnels/home/ingress.yml'"
check "假 DNS 表写入 app.example.com" "grep -q '^app.example.com 11111111-1111-1111-1111-111111111111$' '$FAKE_DIR/dns'"
check "假 create 只发生一次" "[ \"\$(wc -l <'$FAKE_DIR/create-count' | tr -d ' ')\" = 1 ]"
check "create 回执不含 token/凭据内容" "! printf '%s' \"\$j\" | grep -q 'FAKE_TUNNEL_TOKEN_SECRET\\|FAKE_TUNNEL_SECRET_MARKER\\|TunnelSecret'"

echo "== 8 同名 create 幂等（复用，不重复建）=="
j=$(KC tunnel create --name home --hostname app.example.com --origin-port 18080 --json); rc=$?
chkrc "重复 create 退出码 0" "$rc" 0
json_ok "重复 create JSON" "$j"
check "reused=true" "printf '%s' \"\$j\" | grep -q '\"reused\":true'"
check "created=false" "printf '%s' \"\$j\" | grep -q '\"created\":false'"
check "仍然只有一个 tunnel_id" "printf '%s' \"\$j\" | grep -q '11111111-1111-1111-1111-111111111111'"
check "create 次数仍为 1" "[ \"\$(wc -l <'$FAKE_DIR/create-count' | tr -d ' ')\" = 1 ]"

echo "== 9 第二条隧道（相同流程）=="
j=$(KC tunnel create --name second --hostname second.example.com --origin-port 18081 --json); rc=$?
chkrc "第二条 create 退出码 0" "$rc" 0
check "tunnel_id=222...222" "printf '%s' \"\$j\" | grep -q '22222222-2222-2222-2222-222222222222'"
check "第二条 DNS 写入" "grep -q '^second.example.com 22222222-2222-2222-2222-222222222222$' '$FAKE_DIR/dns'"

echo "== 10 建好后直接 start named（复用已落盘 credentials）=="
j=$(KC tunnel start --name home --tunnel named --json); rc=$?
chkrc "start named（不带 --token/--creds）退出码 0" "$rc" 0
json_ok "start named JSON" "$j"
check "mode=named" "printf '%s' \"\$j\" | grep -q '\"mode\":\"named\"'"
check "domain=app.example.com" "printf '%s' \"\$j\" | grep -q '\"domain\":\"app.example.com\"'"
sleep 1
j=$(KC status --name home --json); json_ok "status named" "$j"
check "named 在跑" "printf '%s' \"\$j\" | grep -q '\"running\":true'"
check "status.mode=named" "printf '%s' \"\$j\" | grep -q '\"mode\":\"named\"'"
j=$(KC tunnel domain --name home --json)
check "tunnel domain=app.example.com" "printf '%s' \"\$j\" | grep -q '\"domain\":\"app.example.com\"'"
KC tunnel stop --name home --json >/dev/null 2>&1 || true
sleep 1
check "stop 后 home 无残留" "! pgrep -f 'cloudflared .*$ARGO_STATE_DIR/tunnels/home' >/dev/null 2>&1"

echo "== 11 超时：state=expired，退出码 6，不写 cert =="
T2="$TMP/to"; mkdir -p "$T2/state" "$T2/etc"
j=$(ARGO_STATE_DIR="$T2/state" ARGO_ETC_DIR="$T2/etc" FAKE_LOGIN_MODE=timeout KC tunnel login --timeout 2 --json); rc=$?
chkrc "超时场景 login 启动 0" "$rc" 0
json_ok "超时启动 JSON" "$j"
check "先给 waiting + url" "printf '%s' \"\$j\" | grep -q '\"state\":\"waiting\"' && printf '%s' \"\$j\" | grep -q 'dash.cloudflare.com/argotunnel'"
check "expires_in≤2" "[ \"\$(printf '%s' \"\$j\" | grep -o '\"expires_in\":[0-9]*' | head -n1 | cut -d: -f2)\" -le 2 ]"
sleep 3
j=$(ARGO_STATE_DIR="$T2/state" ARGO_ETC_DIR="$T2/etc" KC tunnel login --status --json); rc=$?
chkrc "超时后 status 退出码 6" "$rc" 6
json_ok "超时 status JSON" "$j"
check "state=expired" "[ \"\$(jstate \"\$j\")\" = expired ]"
check "reason=LOGIN_TIMEOUT" "printf '%s' \"\$j\" | grep -q '\"reason\":\"LOGIN_TIMEOUT\"'"
check "超时没有写 cert.pem" "[ ! -e '$T2/etc/cert.pem' ]"
check "超时临时 HOME 已清理" "[ ! -e '$T2/state/login.home' ]"
check "超时 worker 已退出" "! pgrep -f 'login.sh worker --cert $T2' >/dev/null 2>&1"

echo "== 12 失败：state=failed，退出码非 0，写原因 =="
T3="$TMP/fail"; mkdir -p "$T3/state" "$T3/etc"
j=$(ARGO_STATE_DIR="$T3/state" ARGO_ETC_DIR="$T3/etc" FAKE_LOGIN_MODE=fail KC tunnel login --timeout 10 --json); rc=$?
chkrc "失败场景 login 启动 0" "$rc" 0
sleep 2
j=$(ARGO_STATE_DIR="$T3/state" ARGO_ETC_DIR="$T3/etc" KC tunnel login --status --json); rc=$?
chkrc "失败后 status 退出码 1" "$rc" 1
json_ok "失败 status JSON" "$j"
check "state=failed" "[ \"\$(jstate \"\$j\")\" = failed ]"
check "reason=CLOUDFLARED_FAILED" "printf '%s' \"\$j\" | grep -q '\"reason\":\"CLOUDFLARED_FAILED\"'"
check "失败没有写 cert.pem" "[ ! -e '$T3/etc/cert.pem' ]"

echo "== 13 错误输出仍只有一行 JSON =="
n=$(ARGO_STATE_DIR="$T3/state" ARGO_ETC_DIR="$T3/etc" KC tunnel login --status --json 2>/dev/null | wc -l | tr -d ' ')
chkrc "错误路径 stdout 只有一行" "$n" 1
KC tunnel create --name bad --hostname 'not a host' --json >/dev/null 2>&1; rc=$?
chkrc "非法 hostname → 2" "$rc" 2
KC tunnel login --timeout abc --json >/dev/null 2>&1; rc=$?
chkrc "非法 --timeout → 2" "$rc" 2

echo "== 结果 =="
printf 'PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ]

#!/usr/bin/env bash
# lib/run.sh —— 唯一构造 cloudflared 命令行的位置（systemd / supervisor 都走这里）
#
# 为什么单独成文件：
#   * systemd 的 ExecStart 保持**静态**（指向本脚本），切换 quick/named、换端口、
#     换 token 都只改 /etc/argo/argo.conf + restart，不需要重写 unit（少一次 root 写单元）；
#   * token 只从 $ARGO_TOKEN_ENV(0600) 读入环境变量 TUNNEL_TOKEN，**从不进 argv**，
#     避免 `ps aux` / `systemctl cat` 泄露（历史 token_panel.sh 的缺陷）。
#
# 环境变量：
#   ARGO_DRY_RUN=1  只打印将要执行的命令（不 exec，用于安装自检与验收）

set -uo pipefail

_libdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$_libdir/common.sh"

MODE="$(conf_get MODE "")"
PORT="$(conf_get PORT "$ARGO_DEF_PORT")"
PROTO="$(conf_get PROTOCOL "$ARGO_DEF_PROTOCOL")"
CREDS="$(conf_get CREDS "")"
PROBE_PATH="$(conf_get PROBE_PATH "$ARGO_DEF_PROBE_PATH")"

BIN="$(argo_cf_bin)" || {
  echo "argo-run: cloudflared not installed (run install.sh)" >&2
  exit 3
}

args=(tunnel --no-autoupdate)
export TUNNEL_ORIGIN_CERT="${TUNNEL_ORIGIN_CERT:-$ARGO_ETC/cert.pem}"

case "$MODE" in
  quick)
    argo_valid_port "$PORT" || { echo "argo-run: invalid PORT '$PORT'" >&2; exit 2; }
    args+=(--url "http://127.0.0.1:$PORT" --protocol "$PROTO" --loglevel info)
    ;;
  named)
    if [ -n "$CREDS" ] && [ -f "$CREDS" ]; then
      # 文件模式：credentials JSON 的文件名即 tunnel UUID
      tid="$(basename "$CREDS" .json)"
      args+=(--credentials-file "$CREDS" run "$tid")
    else
      TUNNEL_TOKEN="$(token_load)"
      [ -n "$TUNNEL_TOKEN" ] || { echo "argo-run: named mode needs token or creds" >&2; exit 2; }
      export TUNNEL_TOKEN
      args+=(run)
    fi
    ;;
  *)
    echo "argo-run: MODE must be quick|named (got '${MODE:-<empty>}')" >&2
    exit 2
    ;;
esac

if [ "${ARGO_DRY_RUN:-0}" = "1" ]; then
  # 只暴露"有无 token"，绝不打印 token 本身
  printf 'MODE=%s PORT=%s PROTO=%s CREDS=%s PROBE=%s\n' "$MODE" "$PORT" "$PROTO" "${CREDS:-none}" "$PROBE_PATH"
  printf 'CMD: %s' "$BIN"
  printf ' %q' "${args[@]}"
  printf '\n'
  printf 'TOKEN: %s\n' "$( [ -n "${TUNNEL_TOKEN:-}" ] && echo 'set(env,0600)' || echo 'unset' )"
  exit 0
fi

exec "$BIN" "${args[@]}"

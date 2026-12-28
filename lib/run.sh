#!/usr/bin/env bash
# lib/run.sh —— 唯一构造 cloudflared 命令行的位置（systemd / supervisor 都走这里）
#
# 为什么单独成文件：
#   * systemd 的 ExecStart 保持**静态**（指向本脚本），切换 quick/named、换端口、
#     换 token 都只改 /etc/argo/argo.conf + restart，不需要重写 unit（少一次 root 写单元）；
#   * token 只从 $ARGO_TOKEN_ENV(0600) 读入环境变量 TUNNEL_TOKEN，**从不进 argv**，
#     避免 `ps aux` / `systemctl cat` 泄露（历史 token_panel.sh 的缺陷）。
#
# origin（入口层的关键）：
#   内核在自己的机器上起一个**本地 HTTP/WS 入站**（只监听 127.0.0.1），
#   Argo 把 `http://127.0.0.1:<origin-port>` 挂到 Cloudflare 域名上。
#   ORIGIN_PORT / ORIGIN_PROTO / ORIGIN_HOST 三个键来自 argo.conf：
#     * quick：`--url <origin>`（临时隧道本来就只有 --url 一个入口）
#     * named：显式给过 --origin-port（ORIGIN_EXPLICIT=1）时也加 `--url <origin>`，
#       用本地 ingress 覆盖 dashboard 里的远端 ingress；
#       没显式给过就保持原样（完全走 Cloudflare 侧 ingress 配置，行为不变）。
#
# 环境变量：
#   ARGO_DRY_RUN=1  只打印将要执行的命令（不 exec，用于安装自检与验收）

set -uo pipefail

_libdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# R1 真机缺陷（2026-12-10）：本文件被 install.sh 复制成 $PREFIX/bin/argo-run，
# 此时 dirname = /opt/argo/bin，同级**没有** common.sh →
# `conf_get/argo_cf_bin: command not found`，cloudflared 根本没被拉起，
# unit 每 5s 以 3/NOTIMPLEMENTED 重启，上层只能看到 DOMAIN_TIMEOUT（真因被掩盖）。
# 解析顺序：同级（源码树里 lib/run.sh 直接跑）→ ARGO_LIB（unit Environment= 显式给）
#          → 上一级 lib/（装成 bin/argo-run 的布局）→ 安装根下的 lib/。
if [ ! -f "$_libdir/common.sh" ]; then
  for _cand in "${ARGO_LIB:-}" "$_libdir/../lib" "${ARGO_PREFIX:-}/lib"; do
    [ -n "$_cand" ] || continue
    if [ -f "$_cand/common.sh" ]; then _libdir="$(cd "$_cand" && pwd)"; break; fi
  done
fi
if [ ! -f "$_libdir/common.sh" ]; then
  echo "argo-run: 找不到 lib/common.sh（试过 ${ARGO_LIB:-<未设置>}、$_libdir/../lib、${ARGO_PREFIX:-<未设置>}/lib）" >&2
  exit 3
fi
# shellcheck source=lib/common.sh
. "$_libdir/common.sh"

MODE="$(conf_get MODE "")"
PORT="$(conf_get PORT "$ARGO_DEF_PORT")"
PROTO="$(conf_get PROTOCOL "$ARGO_DEF_PROTOCOL")"
CREDS="$(conf_get CREDS "")"
PROBE_PATH="$(conf_get PROBE_PATH "$ARGO_DEF_PROBE_PATH")"

ORIGIN_PORT="$(conf_get ORIGIN_PORT "$PORT")"
ORIGIN_PROTO="$(conf_get ORIGIN_PROTO "$ARGO_DEF_ORIGIN_PROTO")"
ORIGIN_HOST="$(conf_get ORIGIN_HOST "$ARGO_DEF_ORIGIN_HOST")"
ORIGIN_EXPLICIT="$(conf_get ORIGIN_EXPLICIT "0")"

BIN="$(argo_cf_bin)" || {
  echo "argo-run: cloudflared not installed (run install.sh)" >&2
  exit 3
}

args=(tunnel --no-autoupdate)
# cert.pem 是**账号级**授权证书，所有隧道共用（放 /etc/argo/cert.pem，不在每条隧道
# 自己的 etc 目录下）；named+credentials 运行时不依赖它，但管理命令/open 存储需要。
# 默认隧道 ARGO_ETC 就是 ARGO_ETC_BASE，路径与旧版一致。
export TUNNEL_ORIGIN_CERT="${TUNNEL_ORIGIN_CERT:-$ARGO_ETC_BASE/cert.pem}"

# origin URL：IPv6 字面量要加方括号，否则 `http://::1:8080` 解析不了
argo_valid_port "$ORIGIN_PORT" || { echo "argo-run: invalid ORIGIN_PORT '$ORIGIN_PORT'" >&2; exit 2; }
case "$ORIGIN_PROTO" in
  http|https) ;;
  *) echo "argo-run: ORIGIN_PROTO must be http|https (got '$ORIGIN_PROTO')" >&2; exit 2 ;;
esac
case "$ORIGIN_HOST" in
  *:*) ORIGIN_URL="${ORIGIN_PROTO}://[${ORIGIN_HOST}]:${ORIGIN_PORT}" ;;
  *)   ORIGIN_URL="${ORIGIN_PROTO}://${ORIGIN_HOST}:${ORIGIN_PORT}" ;;
esac

case "$MODE" in
  quick)
    argo_valid_port "$PORT" || { echo "argo-run: invalid PORT '$PORT'" >&2; exit 2; }
    args+=(--url "$ORIGIN_URL" --protocol "$PROTO" --loglevel info)
    [ "$ORIGIN_PROTO" = "https" ] && args+=(--no-tls-verify)
    ;;
  named)
    # ---- ingress（模型①：一条隧道多 hostname）----
    # route add / attach --kind local-service 会生成 $ARGO_INGRESS_FILE；
    # 只有**本地管理**的隧道（有 credentials 文件）才会真正吃这份配置——
    # 纯 token 的隧道 ingress 在 Cloudflare 侧（remote），本地 config 会被忽略，
    # 因此这里不强制加 --config（ARGO_INGRESS_FORCE=1 可强制）。
    INGRESS_USED=0
    if [ -s "${ARGO_INGRESS_FILE:-}" ]; then
      if { [ -n "$CREDS" ] && [ -f "$CREDS" ]; } || [ "${ARGO_INGRESS_FORCE:-0}" = "1" ]; then
        INGRESS_USED=1
        args+=(--config "$ARGO_INGRESS_FILE")
      fi
    fi
    # 显式指定过 origin 才加 --url；否则行为与旧版完全一致（走 dashboard ingress）
    if [ "$INGRESS_USED" != "1" ] && [ "$ORIGIN_EXPLICIT" = "1" ]; then
      args+=(--url "$ORIGIN_URL")
    fi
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
  printf 'ORIGIN=%s EXPLICIT=%s\n' "$ORIGIN_URL" "$ORIGIN_EXPLICIT"
  printf 'TUNNEL=%s INGRESS=%s USED=%s\n' "${ARGO_TUNNEL_NAME:-default}" "${ARGO_INGRESS_FILE:-none}" "${INGRESS_USED:-0}"
  printf 'CMD: %s' "$BIN"
  printf ' %q' "${args[@]}"
  printf '\n'
  printf 'TOKEN: %s\n' "$( [ -n "${TUNNEL_TOKEN:-}" ] && echo 'set(env,0600)' || echo 'unset' )"
  exit 0
fi

exec "$BIN" "${args[@]}"

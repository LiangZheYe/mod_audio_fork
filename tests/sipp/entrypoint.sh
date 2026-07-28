#!/bin/sh
set -eu

# ============================================================
# SIPp UAS 入口脚本
# 所有参数通过环境变量传入，可在 `docker run -e` 时覆盖。
# 见 README.docker.md 的参数表。
# ============================================================

SIP_IP="${SIP_IP:-}"
SIP_PORT="${SIP_PORT:-5099}"
SIP_MEDIA_IP="${SIP_MEDIA_IP:-}"
SIP_MIN_RTP_PORT="${SIP_MIN_RTP_PORT:-6000}"
SIP_MAX_RTP_PORT="${SIP_MAX_RTP_PORT:-12000}"
SIP_CONCURRENCY="${SIP_CONCURRENCY:-1000}"
SIP_MAX_SOCKET="${SIP_MAX_SOCKET:-3000}"
SIP_TRANSPORT="${SIP_TRANSPORT:-tn}"
SIP_BYE_TIMEOUT="${SIP_BYE_TIMEOUT:-15000}"
SIP_AUDIO_FILE="${SIP_AUDIO_FILE:-test.alaw}"
SIP_EXTRA_ARGS="${SIP_EXTRA_ARGS:-}"

SCENARIO_DIR="/opt/sipp"
SCENARIO_SRC="${SCENARIO_DIR}/uas.xml"
SCENARIO_RUN="/tmp/uas.runtime.xml"

log() { printf '[entrypoint] %s\n' "$*"; }
err() { printf '[entrypoint] 错误: %s\n' "$*" >&2; }

# ---- 数值校验 ----
check_num() {
    case "$2" in
        ''|*[!0-9]*) err "$1 必须是正整数，当前为: '$2'"; exit 1 ;;
    esac
}
check_num SIP_PORT          "$SIP_PORT"
check_num SIP_MIN_RTP_PORT  "$SIP_MIN_RTP_PORT"
check_num SIP_MAX_RTP_PORT  "$SIP_MAX_RTP_PORT"
check_num SIP_CONCURRENCY   "$SIP_CONCURRENCY"
check_num SIP_MAX_SOCKET    "$SIP_MAX_SOCKET"
check_num SIP_BYE_TIMEOUT   "$SIP_BYE_TIMEOUT"

if [ "$SIP_MIN_RTP_PORT" -gt "$SIP_MAX_RTP_PORT" ]; then
    err "SIP_MIN_RTP_PORT($SIP_MIN_RTP_PORT) 不能大于 SIP_MAX_RTP_PORT($SIP_MAX_RTP_PORT)"
    exit 1
fi

# ---- 音频文件路径：解析 rtp_stream 里使用的写法 ----
# 裸文件名(如 test.alaw) 补 ./；绝对路径或已带 ./ 的原样使用
case "$SIP_AUDIO_FILE" in
    /*|./*) audio_path="$SIP_AUDIO_FILE" ;;
    *)      audio_path="./$SIP_AUDIO_FILE" ;;
esac
# 相对路径时检查容器内是否存在（绝对路径/挂载路径无法预判，交给 sipp 报错）
case "$audio_path" in
    ./*)
        rel="${audio_path#./}"
        [ -f "${SCENARIO_DIR}/${rel}" ] || log "警告: 音频文件不存在: ${SCENARIO_DIR}/${rel}（请用 -v 挂载或改 SIP_AUDIO_FILE）"
        ;;
esac

# ---- 自动探测 IP（未显式指定时）----
# 多级兜底，避免某些环境 hostname -I 为空：
#   1) ip route get 的源地址（最可靠，反映主网卡）
#   2) ip addr 第一个全局(scope global) IPv4
#   3) hostname -I
if [ -z "$SIP_IP" ]; then
    SIP_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [ -z "$SIP_IP" ] && SIP_IP=$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]; exit}')
    [ -z "$SIP_IP" ] && SIP_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    log "SIP_IP 未指定，自动探测: ${SIP_IP:-<空>}"
fi
if [ -z "$SIP_MEDIA_IP" ]; then
    SIP_MEDIA_IP="$SIP_IP"
    log "SIP_MEDIA_IP 未指定，使用 SIP_IP: $SIP_MEDIA_IP"
fi
if [ -z "$SIP_IP" ] || [ -z "$SIP_MEDIA_IP" ]; then
    err "无法确定 SIP/媒体 IP，请用 -e SIP_IP=... -e SIP_MEDIA_IP=... 显式指定"
    exit 1
fi

# ---- 预检：SIP_IP 必须在本机网卡上，否则 sipp bind 会 EADDRNOTAVAIL(errno 99) ----
if command -v ip >/dev/null 2>&1; then
    if ! ip -4 addr show 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]}' | grep -qx "$SIP_IP"; then
        avail=$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{split($2,a,"/"); printf "%s ", a[1]}')
        err "SIP_IP=$SIP_IP 不在本机任何网卡上，sipp 将无法 bind (errno 99 / EADDRNOTAVAIL)。"
        err "本机可用 IP: ${avail:-（无）}"
        err "请把 SIP_IP 改为上述之一，或留空让其自动探测。"
        exit 1
    fi
fi

[ -f "$SCENARIO_SRC" ] || { err "场景文件不存在: $SCENARIO_SRC"; exit 1; }

# ---- 生成运行时场景文件 ----
# 1) 仅替换 <recv request="BYE" .../> 中的 timeout 为 SIP_BYE_TIMEOUT
#    源文件 uas.xml 保持 15000 原值不动；正则只锁定 BYE 行，属性顺序变化也不影响。
# 2) 把 rtp_stream 里的默认文件名 ./test.alaw 替换为 SIP_AUDIO_FILE
#    只字面匹配 ./test.alaw，故挂载的自定义场景若用别的文件名不会被误改；
#    codec 固定 PCMA/8000(payload 8)，须与场景 SDP(m=audio ... 8) 一致。
sed -E "s/(<recv request=\"BYE\"[^>]*)timeout=\"[0-9]+\"/\1timeout=\"${SIP_BYE_TIMEOUT}\"/" "$SCENARIO_SRC" \
    | sed -E "s|(rtp_stream=\")[.]/test\.alaw|\1${audio_path}|" > "$SCENARIO_RUN"

log "场景: $SCENARIO_RUN (BYE timeout=${SIP_BYE_TIMEOUT}ms, audio=${audio_path})"
log "信号 ${SIP_IP}:${SIP_PORT} | 媒体 ${SIP_MEDIA_IP} RTP[${SIP_MIN_RTP_PORT}-${SIP_MAX_RTP_PORT}] | 并发 ${SIP_CONCURRENCY} | 传输 ${SIP_TRANSPORT} | max_socket ${SIP_MAX_SOCKET}"

# ---- 构造 sipp 命令行（exec 使 sipp 成为 PID 1，直接接收 SIGTERM）----
set -- /opt/sipp/sipp \
    -sf "$SCENARIO_RUN" \
    -i  "$SIP_IP" \
    -p  "$SIP_PORT" \
    -mi "$SIP_MEDIA_IP" \
    -min_rtp_port "$SIP_MIN_RTP_PORT" \
    -max_rtp_port "$SIP_MAX_RTP_PORT" \
    -l  "$SIP_CONCURRENCY" \
    -t  "$SIP_TRANSPORT" \
    -max_socket "$SIP_MAX_SOCKET"

# 追加自定义参数（按空白拆分），如 -rtp_echo / -trace_err 等
if [ -n "$SIP_EXTRA_ARGS" ]; then
    # shellcheck disable=SC2086
    set -- "$@" $SIP_EXTRA_ARGS
fi

log "执行: $*"
exec "$@"

#!/bin/bash
# originate_test.sh - originate 建立通话 + uuid_audio_inject 双向音频 + uuid_kill 结束通话 循环测试
#
# 用法:
#   ./originate_test.sh [选项]
#
# 选项:
#   --loops N              循环次数 (默认: 10)
#   --duration SECS        每次通话持续时间/秒 (默认: 30)
#   --ws-host HOST         WebSocket 服务端地址 (默认: 192.168.0.168)
#   --ws-port PORT         WebSocket 服务端端口 (默认: 8080)
#   --sipp-host HOST       SIPp 被叫地址 (默认: 192.168.0.9)
#   --sipp-port PORT       SIPp 被叫端口 (默认: 5091)
#   --fs-host HOST         FreeSWITCH ESL 地址 (默认: 192.168.0.9)
#   --fs-port PORT         FreeSWITCH ESL 端口 (默认: 8021)
#   --fs-password PASS     FreeSWITCH ESL 密码 (默认: 空，使用 fs_cli 默认配置)
#   --caller NUM           主叫号码 (默认: 1888)
#   --codec CODEC          编解码 (默认: PCMA)
#   --mix-type TYPE        音频混合类型 mono/mixed/stereo (默认: mono)
#   --sample-rate RATE     采样率 (默认: 8000)
#   --bidir-enabled BOOL   双向开关 true/false (默认: true)
#   --bidir-stream BOOL    双向音频流开关 true/false (默认: false)
#   --bidir-rate RATE      双向流采样率 (默认: 8000)
#   -h, --help             显示帮助
#
# 示例:
#   # 默认参数，10 次循环
#   ./originate_test.sh
#
#   # 自定义循环和 WS 地址
#   ./originate_test.sh --loops 50 --ws-host 10.0.0.5 --ws-port 9090
#
#   # 自定义 SIPp 和通话时长
#   ./originate_test.sh --sipp-host 10.0.0.2 --sipp-port 6060 --duration 60 --loops 5

set -euo pipefail

# ── 默认参数 ──
LOOPS=10
DURATION=30
WS_HOST="192.168.0.168"
WS_PORT=8080
SIPP_HOST="192.168.0.9"
SIPP_PORT=5091
FS_HOST="192.168.0.9"
FS_PORT=8021
FS_PASSWORD=""
CALLER="1888"
CODEC="PCMA"
MIX_TYPE="mono"
SAMPLE_RATE=8000
BIDIR_ENABLED="true"
BIDIR_STREAM="false"
BIDIR_RATE=8000

# ── 解析参数 ──
while [[ $# -gt 0 ]]; do
  case "$1" in
    --loops)         LOOPS="$2";         shift 2 ;;
    --duration)      DURATION="$2";      shift 2 ;;
    --ws-host)       WS_HOST="$2";       shift 2 ;;
    --ws-port)       WS_PORT="$2";       shift 2 ;;
    --sipp-host)     SIPP_HOST="$2";     shift 2 ;;
    --sipp-port)     SIPP_PORT="$2";     shift 2 ;;
    --fs-host)       FS_HOST="$2";       shift 2 ;;
    --fs-port)       FS_PORT="$2";       shift 2 ;;
    --fs-password)   FS_PASSWORD="$2";   shift 2 ;;
    --caller)        CALLER="$2";        shift 2 ;;
    --codec)         CODEC="$2";         shift 2 ;;
    --mix-type)      MIX_TYPE="$2";      shift 2 ;;
    --sample-rate)   SAMPLE_RATE="$2";   shift 2 ;;
    --bidir-enabled) BIDIR_ENABLED="$2"; shift 2 ;;
    --bidir-stream)  BIDIR_STREAM="$2";  shift 2 ;;
    --bidir-rate)    BIDIR_RATE="$2";    shift 2 ;;
    -h|--help)
      sed -n '2,/^$/s/^# //p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数: $1"
      exit 1
      ;;
  esac
done

# ── 辅助函数 ──
FS_CLI="fs_cli -H $FS_HOST -P $FS_PORT"
[ -n "$FS_PASSWORD" ] && FS_CLI="$FS_CLI -p $FS_PASSWORD"

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

log()   { echo "[$(timestamp)] $*"; }
pass()  { echo "[$(timestamp)] [PASS] $*"; }
fail()  { echo "[$(timestamp)] [FAIL] $*"; }

# ── 汇总变量 ──
TOTAL=0
OK=0
FAIL_COUNT=0

# ── 打印配置 ──
log "=========================================="
log "originate_test 启动"
log "=========================================="
log "FreeSWITCH  : $FS_HOST:$FS_PORT"
log "ESL 密码    : $([ -n "$FS_PASSWORD" ] && echo '已设置' || echo '未设置(使用默认)')"
log "WS Server   : $WS_HOST:$WS_PORT"
log "SIPp        : $SIPP_HOST:$SIPP_PORT"
log "主叫号码    : $CALLER"
log "编解码      : $CODEC"
log "音频参数    : $MIX_TYPE ${SAMPLE_RATE}Hz"
log "双向        : enabled=$BIDIR_ENABLED stream=$BIDIR_STREAM rate=${BIDIR_RATE}Hz"
log "每次通话时长: ${DURATION}s"
log "循环次数    : $LOOPS"
log "=========================================="

# ── 前置检查 ──
log "检查 FreeSWITCH 连通性..."
if ! $FS_CLI -x "status" > /dev/null 2>&1; then
  fail "无法连接 FreeSWITCH ($FS_HOST:$FS_PORT)，请检查 ESL 配置"
  exit 1
fi
log "FreeSWITCH 连接正常"

# ── 主循环 ──
for i in $(seq 1 "$LOOPS"); do
  TOTAL=$((TOTAL + 1))
  UUID=$(cat /proc/sys/kernel/random/uuid)

  log "--- 第 ${i}/${LOOPS} 轮 ---"
  log "UUID: $UUID"

  WS_URL="ws://${WS_HOST}:${WS_PORT}"
  ORIGINATE_VARS="origination_uuid=${UUID},origination_caller_id_number=${CALLER},origination_caller_id_name='${CALLER}',absolute_codec_string='${CODEC}',api_on_answer='uuid_audio_inject ${UUID} start ${WS_URL} ${MIX_TYPE} ${SAMPLE_RATE} audio_inject ${BIDIR_ENABLED} ${BIDIR_STREAM} ${BIDIR_RATE}'"

  # 1. originate 建立通话
  log "发起 originate..."
  ORIG_RESULT=$($FS_CLI -x "originate {${ORIGINATE_VARS}}sofia/internal/sip:${SIPP_HOST}:${SIPP_PORT};transport=tcp &playback({loops=-1}tone_stream://%(20000,0,1))" 2>&1) || true

  if echo "$ORIG_RESULT" | grep -q "+OK"; then
    log "originate 成功: $ORIG_RESULT"
  else
    # originate 可能返回 UUID 本身（被应答时），也算成功
    if echo "$ORIG_RESULT" | grep -qiE "$UUID|OK"; then
      log "originate 成功 (UUID): $ORIG_RESULT"
    else
      fail "originate 失败: $ORIG_RESULT"
      FAIL_COUNT=$((FAIL_COUNT + 1))
      # 清理可能的残留 session
      $FS_CLI -x "uuid_kill $UUID" > /dev/null 2>&1 || true
      continue
    fi
  fi

  # 2. 等待 WebSocket 连接建立
  sleep 2

  # 3. 检查 session 是否存在
  if ! $FS_CLI -x "uuid_exists $UUID" 2>/dev/null | grep -q "true"; then
    fail "session 不存在，通话可能已断开"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    continue
  fi

  log "通话建立中，保持 ${DURATION}s..."

  # 4. 等待指定时长
  sleep "$DURATION"

  # 5. 再次检查 session 是否仍在
  if ! $FS_CLI -x "uuid_exists $UUID" 2>/dev/null | grep -q "true"; then
    fail "通话在保持期间异常断开"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    continue
  fi

  # 6. uuid_kill 结束通话
  log "uuid_kill 结束通话..."
  KILL_RESULT=$($FS_CLI -x "uuid_kill $UUID" 2>&1) || true

  if echo "$KILL_RESULT" | grep -q "+OK"; then
    pass "第 ${i} 轮完成: originate → ${DURATION}s 通话 → uuid_kill 成功"
    OK=$((OK + 1))
  else
    fail "uuid_kill 失败: $KILL_RESULT"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # 7. 等待清理，避免后端压力
  sleep 2
done

# ── 汇总 ──
log "=========================================="
log "测试完成"
log "=========================================="
log "总轮次  : $TOTAL"
log "成功    : $OK"
log "失败    : $FAIL_COUNT"
log "成功率  : $(awk "BEGIN {printf \"%.1f%%\", ($OK/$TOTAL)*100}")"
log "=========================================="

if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi

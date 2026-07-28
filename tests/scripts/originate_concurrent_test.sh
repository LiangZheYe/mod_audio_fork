#!/bin/bash
# originate_concurrent_test.sh - originate_test.sh 的并发版本
# 同时发起多路通话 (originate + api_on_answer 触发 uuid_audio_inject 双向音频 + uuid_kill)
# 验证 mod_audio_inject 在并发下的稳定性与资源占用
#
# 用法:
#   ./originate_concurrent_test.sh [选项]
#
# 选项:
#   --concurrent N         并发通话数 (默认: 10)
#   --waves N              并发批次轮次，每轮重新发起全部并发 (默认: 1)
#   --stagger SECS         每路通话发起间隔/秒，避免瞬时压垮 ESL (默认: 0.5)
#   --wave-gap SECS        批次之间的间隔/秒 (默认: 5)
#   --duration SECS        每次通话持续时间/秒 (默认: 30)
#   --fs-timeout SECS      单条 fs_cli 命令超时/秒，超时即视为失败 (默认: 30)
#   --log-file PATH        失败明细日志路径 (默认: originate_concurrent_<时间戳>.log)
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
#   --monitor-interval SECS 资源采样间隔/秒 (默认: 5)
#   --no-monitor           关闭资源采样 (FS 内存/WS 连接数)
#   -h, --help             显示帮助
#
# 失败明细日志格式 (每行一条失败):
#   time|wave=N|call=N|uuid=xxxxxxxx|step=<step>|reason=<fs_cli 原始输出>
#   step 取值: originate | no_session | dropped | uuid_kill
#
# 示例:
#   # 默认 10 路并发，保持 30s
#   ./originate_concurrent_test.sh
#
#   # 50 路并发，3 轮批次，每路保持 60s
#   ./originate_concurrent_test.sh --concurrent 50 --waves 3 --duration 60
#
#   # 真正 500 路并发: stagger 必须足够小，使全部通话在 duration 内同时存活
#   ./originate_concurrent_test.sh --concurrent 500 --stagger 0 --duration 60

set -euo pipefail

# ── 默认参数 ──
CONCURRENT=10
WAVES=1
STAGGER=0.5
WAVE_GAP=5
DURATION=30
FS_TIMEOUT=30
LOG_FILE=""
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
MONITOR=1
MONITOR_INTERVAL=5
PROGRESS_INTERVAL=10

# ── 解析参数 ──
while [[ $# -gt 0 ]]; do
  case "$1" in
    --concurrent)       CONCURRENT="$2";       shift 2 ;;
    --waves)            WAVES="$2";            shift 2 ;;
    --stagger)          STAGGER="$2";          shift 2 ;;
    --wave-gap)         WAVE_GAP="$2";         shift 2 ;;
    --duration)         DURATION="$2";         shift 2 ;;
    --fs-timeout)       FS_TIMEOUT="$2";       shift 2 ;;
    --log-file)         LOG_FILE="$2";         shift 2 ;;
    --ws-host)          WS_HOST="$2";          shift 2 ;;
    --ws-port)          WS_PORT="$2";          shift 2 ;;
    --sipp-host)        SIPP_HOST="$2";        shift 2 ;;
    --sipp-port)        SIPP_PORT="$2";        shift 2 ;;
    --fs-host)          FS_HOST="$2";          shift 2 ;;
    --fs-port)          FS_PORT="$2";          shift 2 ;;
    --fs-password)      FS_PASSWORD="$2";      shift 2 ;;
    --caller)           CALLER="$2";           shift 2 ;;
    --codec)            CODEC="$2";            shift 2 ;;
    --mix-type)         MIX_TYPE="$2";         shift 2 ;;
    --sample-rate)      SAMPLE_RATE="$2";      shift 2 ;;
    --bidir-enabled)    BIDIR_ENABLED="$2";    shift 2 ;;
    --bidir-stream)     BIDIR_STREAM="$2";     shift 2 ;;
    --bidir-rate)       BIDIR_RATE="$2";       shift 2 ;;
    --monitor-interval) MONITOR_INTERVAL="$2"; shift 2 ;;
    --no-monitor)       MONITOR=0;             shift ;;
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

# ── 参数校验 ──
if ! [[ "$CONCURRENT" =~ ^[0-9]+$ ]] || [ "$CONCURRENT" -lt 1 ]; then
  echo "错误: --concurrent 需为 >=1 的整数" >&2; exit 1
fi
if ! [[ "$WAVES" =~ ^[0-9]+$ ]] || [ "$WAVES" -lt 1 ]; then
  echo "错误: --waves 需为 >=1 的整数" >&2; exit 1
fi

# ── 辅助函数 ──
FS_CLI="fs_cli -H $FS_HOST -P $FS_PORT"
[ -n "$FS_PASSWORD" ] && FS_CLI="$FS_CLI -p $FS_PASSWORD"

# fs_cli 包装: 用 timeout -k 兜底，防止 ESL 拥塞时 fs_cli 永久挂起把整批 wait 卡死。
# -k 5: 超时后先 SIGTERM，5s 仍未退出则 SIGKILL，确保子 shell 一定解锁。
fs() { timeout -k 5 "$FS_TIMEOUT" $FS_CLI -x "$1"; }

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }
log()   { echo "[$(timestamp)] $*"; }
pass()  { echo "[$(timestamp)] [PASS] $*"; }
fail()  { echo "[$(timestamp)] [FAIL] $*"; }

# ── 日志路径解析 ──
if [ -z "$LOG_FILE" ]; then
  LOG_FILE="originate_concurrent_$(date +%Y%m%d_%H%M%S).log"
fi
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
# 资源采样 CSV 也落到持久路径 (避免随临时目录被清理)
MONITOR_FILE="${LOG_FILE}.resources.csv"

# 追加一条失败明细到日志 (并发安全: 单行截断到 < PIPE_BUF)
# $1=wave $2=idx $3=uuid $4=step $5=reason
log_fail_detail() {
  local reason="$5"
  reason="${reason//$'\n'/ }"
  reason="${reason//$'\r'/ }"
  reason="${reason//$'\t'/ }"
  reason=$(printf '%s' "$reason" | tr -s ' ' | head -c 500)
  printf '%s|wave=%s|call=%s|uuid=%s|step=%s|reason=%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" "$3" "$4" "$reason" >> "$LOG_FILE"
}

# ── 资源采样 (仅本地 FreeSWITCH 可用; 远程 FS 显示 n/a) ──
FS_PID=$(pgrep -x freeswitch 2>/dev/null | head -1 || true)

sample_csv() {
  local mem="0" conns="0" v
  if [ -n "$FS_PID" ]; then
    v=$(ps -o rss= -p "$FS_PID" 2>/dev/null | tr -d '[:space:]')
    [ -n "$v" ] && mem="$v"
  fi
  if command -v ss >/dev/null 2>&1; then
    conns=$(ss -tn 2>/dev/null | grep -cE ":${WS_PORT}\b" || true)
  fi
  echo "$(date '+%H:%M:%S'),${mem},${conns}"
}

# ── 结果目录 & 清理 ──
RESULT_DIR=$(mktemp -d)
UUIDS_FILE="$RESULT_DIR/uuids"
MONITOR_FLAG="$RESULT_DIR/monitor_on"
: > "$UUIDS_FILE"
ALL_PIDS=()
MONITOR_PID=""
PROG_PID=""
WAVE_NUM=0
CLEANED=0

cleanup() {
  [ "$CLEANED" -eq 1 ] && return
  CLEANED=1
  trap '' EXIT INT TERM
  echo ""
  log "清理中: 终止残留通话与后台任务..."
  rm -f "$MONITOR_FLAG" "$RESULT_DIR"/prog_on_* 2>/dev/null || true
  [ -n "$MONITOR_PID" ] && kill "$MONITOR_PID" >/dev/null 2>&1 || true
  [ -n "$PROG_PID" ]   && kill "$PROG_PID"   >/dev/null 2>&1 || true
  for pid in "${ALL_PIDS[@]}"; do
    kill "$pid" >/dev/null 2>&1 || true
  done
  if [ -f "$UUIDS_FILE" ]; then
    while read -r u; do
      [ -n "$u" ] && timeout -k 3 10 $FS_CLI -x "uuid_kill $u" >/dev/null 2>&1 || true
    done < "$UUIDS_FILE"
  fi
  rm -rf "$RESULT_DIR"   # 仅清理临时工作目录; LOG_FILE / MONITOR_FILE 在其外，保留
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# ── 资源监控 (后台持续采样到 CSV) ──
start_monitor() {
  [ "$MONITOR" -eq 1 ] || return 0
  echo "time,rss_kb,ws_conns" > "$MONITOR_FILE"
  : > "$MONITOR_FLAG"
  (
    while [ -f "$MONITOR_FLAG" ]; do
      sample_csv >> "$MONITOR_FILE"
      sleep "$MONITOR_INTERVAL"
    done
  ) &
  MONITOR_PID=$!
}

stop_monitor() {
  [ "$MONITOR" -eq 1 ] || return 0
  rm -f "$MONITOR_FLAG"
  [ -n "$MONITOR_PID" ] && wait "$MONITOR_PID" 2>/dev/null || true
  MONITOR_PID=""
}

# ── 单路通话生命周期 (后台子 shell 执行) ──
# 每路写入独立结果文件 $RESULT_DIR/call_<idx> (用于聚合):
#   OK | FAIL:originate | FAIL:no_session | FAIL:dropped | FAIL:uuid_kill
# 失败时另写一条明细到 $LOG_FILE (含 fs_cli 原始输出)
run_one_call() {
  set +e   # 子 shell 内禁用 errexit，确保每条路径都写出结果文件
  local idx="$1"
  local uuid
  uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)
  echo "$uuid" >> "$UUIDS_FILE"   # 追加 (行长 << PIPE_BUF，并发安全)

  local ws_url="ws://${WS_HOST}:${WS_PORT}"
  local originate_vars="origination_uuid=${uuid},origination_caller_id_number=${CALLER},origination_caller_id_name='${CALLER}',absolute_codec_string='${CODEC}',api_on_answer='uuid_audio_inject ${uuid} start ${ws_url} ${MIX_TYPE} ${SAMPLE_RATE} audio_inject ${BIDIR_ENABLED} ${BIDIR_STREAM} ${BIDIR_RATE}'"
  local result_file="$RESULT_DIR/call_${idx}"
  echo "PENDING" > "$result_file"

  local ts; ts=$(date '+%H:%M:%S')
  echo "[$ts] [call#${idx} ${uuid:0:8}] originate..."

  # 1. originate 建立通话
  local orig
  orig=$(fs "originate {${originate_vars}}sofia/internal/sip:${SIPP_HOST}:${SIPP_PORT};transport=tcp &playback({loops=-1}tone_stream://%(20000,0,1))" 2>&1) || true

  if echo "$orig" | grep -q "+OK"; then
    : # originate 成功
  elif echo "$orig" | grep -qiE "${uuid}|OK"; then
    : # originate 成功 (返回 UUID)
  else
    echo "FAIL:originate" > "$result_file"
    log_fail_detail "$WAVE_NUM" "$idx" "$uuid" originate "$orig"
    fs "uuid_kill $uuid" >/dev/null 2>&1 || true
    return
  fi

  sleep 2  # 等待 WebSocket 连接建立

  # 2. 检查 session 是否存在
  local exists_out
  exists_out=$(fs "uuid_exists $uuid" 2>&1) || true
  if ! echo "$exists_out" | grep -q "true"; then
    echo "FAIL:no_session" > "$result_file"
    log_fail_detail "$WAVE_NUM" "$idx" "$uuid" no_session "session 不存在 (uuid_exists 返回: $exists_out)"
    return
  fi

  sleep "$DURATION"  # 保持通话

  # 3. 保持期间再次检查
  exists_out=$(fs "uuid_exists $uuid" 2>&1) || true
  if ! echo "$exists_out" | grep -q "true"; then
    echo "FAIL:dropped" > "$result_file"
    log_fail_detail "$WAVE_NUM" "$idx" "$uuid" dropped "通话在保持期间异常断开 (uuid_exists 返回: $exists_out)"
    return
  fi

  # 4. uuid_kill 结束通话
  local kill_res
  kill_res=$(fs "uuid_kill $uuid" 2>&1) || true
  if echo "$kill_res" | grep -q "+OK"; then
    echo "OK" > "$result_file"
  else
    echo "FAIL:uuid_kill" > "$result_file"
    log_fail_detail "$WAVE_NUM" "$idx" "$uuid" uuid_kill "$kill_res"
  fi
}

# ── 打印配置 (同时写入日志头) ──
{
  echo "# originate_concurrent_test 失败明细日志"
  echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
  echo "# 并发=$CONCURRENT  波次=$WAVES  时长=${DURATION}s  stagger=${STAGGER}s  fs_timeout=${FS_TIMEOUT}s"
  echo "# FS=$FS_HOST:$FS_PORT  WS=$WS_HOST:$WS_PORT  SIPp=$SIPP_HOST:$SIPP_PORT"
  echo "# 编解码=$CODEC  音频=$MIX_TYPE ${SAMPLE_RATE}Hz  双向=enabled=$BIDIR_ENABLED stream=$BIDIR_STREAM rate=${BIDIR_RATE}Hz"
  echo "# 字段: time|wave=N|call=N|uuid=xxxxxxxx|step=<step>|reason=<原因>"
  echo "# step: originate(发起失败) | no_session(应答后无 session) | dropped(保持期间掉线) | uuid_kill(挂断失败)"
  echo "----------------------------------------"
} > "$LOG_FILE"

log "=========================================="
log "originate_concurrent_test 启动"
log "=========================================="
log "失败明细日志: $LOG_FILE"
log "FreeSWITCH  : $FS_HOST:$FS_PORT"
log "ESL 密码    : $([ -n "$FS_PASSWORD" ] && echo '已设置' || echo '未设置(使用默认)')"
log "WS Server   : $WS_HOST:$WS_PORT"
log "SIPp        : $SIPP_HOST:$SIPP_PORT"
log "主叫号码    : $CALLER"
log "编解码      : $CODEC"
log "音频参数    : $MIX_TYPE ${SAMPLE_RATE}Hz"
log "双向        : enabled=$BIDIR_ENABLED stream=$BIDIR_STREAM rate=${BIDIR_RATE}Hz"
log "并发数      : $CONCURRENT"
log "批次轮次    : $WAVES"
log "发起间隔    : ${STAGGER}s"
log "批次间隔    : ${WAVE_GAP}s"
log "通话时长    : ${DURATION}s"
log "fs_cli 超时 : ${FS_TIMEOUT}s"
log "资源采样    : $([ "$MONITOR" -eq 1 ] && echo "开启 (间隔 ${MONITOR_INTERVAL}s, $MONITOR_FILE)" || echo '关闭')"
log "=========================================="

# ── 前置检查 ──
log "检查 FreeSWITCH 连通性..."
if ! fs "status" > /dev/null 2>&1; then
  fail "无法连接 FreeSWITCH ($FS_HOST:$FS_PORT)，请检查 ESL 配置"
  exit 1
fi
log "FreeSWITCH 连接正常"
if [ "$MONITOR" -eq 1 ] && [ -z "$FS_PID" ]; then
  log "提示: 未在本地找到 freeswitch 进程，资源采样将显示 n/a (FS 可能远程部署)"
fi

# ── 并发可达性提示 ──
# 发起总时长 (CONCURRENT*STAGGER) 若 >= 通话时长，则早发的通话已结束、晚发的还没开始，
# 实际峰值并发远低于 --concurrent。提示用户调整 stagger/duration。
if awk "BEGIN{exit !(${STAGGER}>0 && ${CONCURRENT}*${STAGGER}>=${DURATION})}"; then
  launch_secs=$(awk "BEGIN{printf \"%.1f\", ${CONCURRENT}*${STAGGER}}")
  peak_est=$(awk "BEGIN{printf \"%d\", (${DURATION}+2)/${STAGGER}}")
  [ "$peak_est" -gt "$CONCURRENT" ] && peak_est="$CONCURRENT"
  log "⚠ 发起总时长 ${launch_secs}s >= 通话时长 ${DURATION}s，实际峰值并发约 ${peak_est} (而非 ${CONCURRENT})。"
  log "  若需真正达到 ${CONCURRENT} 路并发，请减小 --stagger (如 0.05 或 0) 或增大 --duration。"
fi

# ── 汇总变量 ──
GRAND_TOTAL=0
GRAND_OK=0
GRAND_FAIL=0

start_monitor

# ── 主循环: 批次 ──
for w in $(seq 1 "$WAVES"); do
  WAVE_NUM="$w"
  log "========== 第 ${w}/${WAVES} 批次: ${CONCURRENT} 路并发 =========="

  rm -f "$RESULT_DIR"/call_* 2>/dev/null || true
  ALL_PIDS=()

  # 并发发起 (按 stagger 间隔铺开)
  for i in $(seq 1 "$CONCURRENT"); do
    run_one_call "$i" &
    ALL_PIDS+=($!)
    sleep "$STAGGER"
  done

  # 等待连接建立后做一次稳态采样
  sleep 3
  if [ "$MONITOR" -eq 1 ]; then
    log "批次 ${w} 稳态采样: $(sample_csv | awk -F, '{print "FS_MEM="sprintf("%.1f MB",$2/1024)" | WS_CONNS="$3}')"
  fi

  # 进度日志: 周期性打印已完成数，避免长时间 wait 看似卡死
  PROG_FLAG="$RESULT_DIR/prog_on_$w"
  : > "$PROG_FLAG"
  (
    set +e
    while [ -f "$PROG_FLAG" ]; do
      dc=$(grep -L PENDING "$RESULT_DIR"/call_* 2>/dev/null | wc -l | tr -d '[:space:]')
      log "批次 ${w} 进度: ${dc}/${CONCURRENT} 已完成"
      sleep "$PROGRESS_INTERVAL"
    done
  ) &
  PROG_PID=$!

  # 等待全部完成 (fs_cli 已有 timeout -k 兜底，子 shell 不会永久挂起)
  wave_start=$(date +%s)
  for pid in "${ALL_PIDS[@]}"; do
    wait "$pid" || true
  done
  wave_elapsed=$(( $(date +%s) - wave_start ))

  rm -f "$PROG_FLAG"
  kill "$PROG_PID" 2>/dev/null || true
  wait "$PROG_PID" 2>/dev/null || true
  PROG_PID=""

  max_wave=$(awk "BEGIN{printf \"%d\", ${CONCURRENT}*${STAGGER}+${FS_TIMEOUT}*2+${DURATION}+60}")
  if [ "$wave_elapsed" -gt "$max_wave" ]; then
    log "警告: 批次 ${w} 耗时 ${wave_elapsed}s 超过预期上限 ${max_wave}s (可能存在 fs_cli 超时或 SIPp 处理不过来)"
  fi

  # 统计本批次
  wave_ok=0; wave_total=0
  declare -A fail_reasons=()
  for rf in "$RESULT_DIR"/call_*; do
    [ -f "$rf" ] || continue
    wave_total=$((wave_total + 1))
    case "$(cat "$rf")" in
      OK)               wave_ok=$((wave_ok + 1)) ;;
      FAIL:originate)   fail_reasons[originate]=$((${fail_reasons[originate]:-0}+1)) ;;
      FAIL:no_session)  fail_reasons[no_session]=$((${fail_reasons[no_session]:-0}+1)) ;;
      FAIL:dropped)     fail_reasons[dropped]=$((${fail_reasons[dropped]:-0}+1)) ;;
      FAIL:uuid_kill)   fail_reasons[uuid_kill]=$((${fail_reasons[uuid_kill]:-0}+1)) ;;
      *)                fail_reasons[other]=$((${fail_reasons[other]:-0}+1)) ;;
    esac
  done
  wave_fail=$((wave_total - wave_ok))

  rate="0.0"
  [ "$wave_total" -gt 0 ] && rate=$(awk "BEGIN {printf \"%.1f%%\", ($wave_ok/$wave_total)*100}")
  log "--- 批次 ${w} 结果: 成功 ${wave_ok}/${wave_total} (${rate}) | 等待 ${wave_elapsed}s ---"
  if [ "$wave_fail" -gt 0 ]; then
    local_reasons=""
    for k in "${!fail_reasons[@]}"; do
      local_reasons="${local_reasons}${k}=${fail_reasons[$k]} "
    done
    fail "失败明细: $local_reasons (详见 $LOG_FILE)"
  else
    pass "批次 ${w} 全部成功"
  fi

  GRAND_TOTAL=$((GRAND_TOTAL + wave_total))
  GRAND_OK=$((GRAND_OK + wave_ok))
  GRAND_FAIL=$((GRAND_FAIL + wave_fail))

  if [ "$w" -lt "$WAVES" ]; then
    log "批次间隔 ${WAVE_GAP}s..."
    sleep "$WAVE_GAP"
  fi
done

stop_monitor

# ── 计算资源峰值 ──
peak_mem="n/a"; peak_conns="n/a"; final_mem="n/a"
if [ "$MONITOR" -eq 1 ] && [ -f "$MONITOR_FILE" ]; then
  peak_mem=$(awk -F, 'NR>1 && $2+0>max{max=$2+0} END{if(max>0)printf "%.1f MB", max/1024; else print "n/a"}' "$MONITOR_FILE")
  peak_conns=$(awk -F, 'NR>1 && $3+0>max{max=$3+0} END{if(max>0)print max; else print "n/a"}' "$MONITOR_FILE")
  final_mem=$(awk -F, 'END{if($2+0>0)printf "%.1f MB", $2/1024; else print "n/a"}' "$MONITOR_FILE")
fi
success_rate="0.0"
[ "$GRAND_TOTAL" -gt 0 ] && success_rate=$(awk "BEGIN {printf \"%.1f%%\", ($GRAND_OK/$GRAND_TOTAL)*100}")

# ── 汇总 (控制台) ──
log "=========================================="
log "测试完成"
log "=========================================="
log "总通话数  : $GRAND_TOTAL"
log "成功      : $GRAND_OK"
log "失败      : $GRAND_FAIL"
log "成功率    : $success_rate"
log "峰值 FS 内存: $peak_mem"
log "峰值 WS 连接: $peak_conns"
log "末次 FS 内存: $final_mem"
log "失败明细日志: $LOG_FILE"
log "资源采样    : $MONITOR_FILE"
log "=========================================="

# ── 汇总 (追加到日志文件) ──
{
  echo "========================================"
  echo "# 汇总"
  echo "# 总通话数: $GRAND_TOTAL"
  echo "# 成功    : $GRAND_OK"
  echo "# 失败    : $GRAND_FAIL"
  echo "# 成功率  : $success_rate"
  echo "# 峰值 FS 内存: $peak_mem"
  echo "# 峰值 WS 连接: $peak_conns"
  echo "# 末次 FS 内存: $final_mem"
  echo "# 资源采样明细: $MONITOR_FILE"
  echo "========================================"
} >> "$LOG_FILE"

if [ "$GRAND_FAIL" -gt 0 ]; then
  exit 1
fi

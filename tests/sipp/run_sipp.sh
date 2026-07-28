#!/bin/bash
# 启动 sipp-uas 容器（参考 fs-ai-agent 启动脚本风格）
# 需先构建镜像:  docker build -t sipp-uas tests/sipp/
# 推送到仓库后可将 IMAGE 改为 registry.cn-shenzhen.aliyuncs.com/<命名空间>/sipp-uas:<tag>

# ===== 可配置参数（按环境修改）=====
CONTAINER_NAME="sipp-uas"
IMAGE="sipp-uas"

SIP_IP=""          # 留空=自动探测(ip route/addr 优先)；填具体值须为容器网卡上的 IP
SIP_PORT="5099"
SIP_MEDIA_IP=""    # 留空则同 SIP_IP
SIP_MIN_RTP_PORT="6000"
SIP_MAX_RTP_PORT="12000"
SIP_CONCURRENCY="1000"
SIP_MAX_SOCKET="3000"
SIP_TRANSPORT="tn"            # tn=TCP每通话一socket; t1=TCP共享; 留空=UDP
SIP_BYE_TIMEOUT="15000"       # 等待对端 BYE 的超时(ms)，超时主动发 BYE
SIP_AUDIO_FILE="test.alaw"    # 播放音频文件名(须 PCMA/8000，即 G.711a)

# 可选：自定义音频文件宿主机路径；留空则用镜像内置 test.alaw
# 注意：挂载目标固定为 /opt/sipp/$SIP_AUDIO_FILE，故文件名应与 SIP_AUDIO_FILE 一致
AUDIO_FILE_HOST=""
# AUDIO_FILE_HOST="/data/sipp/welcome.alaw"   # 此时配合 -e SIP_AUDIO_FILE=welcome.alaw

# 可选：自定义场景文件宿主机路径；留空则用镜像内置 uas.xml
SCENARIO_FILE_HOST=""
# SCENARIO_FILE_HOST="/data/sipp/uas.xml"
# ===== 参数结束 =====

# 清理旧容器（不存在时忽略报错）
docker rm -f "$CONTAINER_NAME" 2>/dev/null || true

# 组装可选挂载
MOUNT_ARGS=()
if [ -n "$AUDIO_FILE_HOST" ]; then
  MOUNT_ARGS+=(-v "$AUDIO_FILE_HOST:/opt/sipp/$SIP_AUDIO_FILE:ro")
fi
if [ -n "$SCENARIO_FILE_HOST" ]; then
  MOUNT_ARGS+=(-v "$SCENARIO_FILE_HOST:/opt/sipp/uas.xml:ro")
fi

docker run -d --name "$CONTAINER_NAME" --network host \
  -e SIP_IP="$SIP_IP" \
  -e SIP_PORT="$SIP_PORT" \
  -e SIP_MEDIA_IP="$SIP_MEDIA_IP" \
  -e SIP_MIN_RTP_PORT="$SIP_MIN_RTP_PORT" \
  -e SIP_MAX_RTP_PORT="$SIP_MAX_RTP_PORT" \
  -e SIP_CONCURRENCY="$SIP_CONCURRENCY" \
  -e SIP_MAX_SOCKET="$SIP_MAX_SOCKET" \
  -e SIP_TRANSPORT="$SIP_TRANSPORT" \
  -e SIP_BYE_TIMEOUT="$SIP_BYE_TIMEOUT" \
  -e SIP_AUDIO_FILE="$SIP_AUDIO_FILE" \
  "${MOUNT_ARGS[@]}" \
  "$IMAGE"

echo "已启动容器 $CONTAINER_NAME (镜像 $IMAGE)"
echo "查看日志: docker logs -f $CONTAINER_NAME"
echo "停止删除: docker rm -f $CONTAINER_NAME"

# syntax=docker/dockerfile:1
# SIPp UAS 镜像 -- 播放音频的被叫场景
# sipp 为静态链接 ELF（file: "statically linked"），无动态库依赖，
# 故可使用极小的 alpine 基镜像；busybox 已提供 sh/sed/awk/hostname。

FROM alpine:3.20

LABEL org.opencontainers.image.title="sipp-uas" \
      org.opencontainers.image.description="SIPp UAS playing PCMA audio; all params configurable via env" \
      maintainer="liangzy"

WORKDIR /opt/sipp

# 拷贝静态 sipp 二进制、场景文件、默认媒体文件、入口脚本
COPY sipp           /opt/sipp/sipp
COPY uas.xml        /opt/sipp/uas.xml
COPY test.alaw      /opt/sipp/test.alaw
COPY entrypoint.sh  /opt/sipp/entrypoint.sh

# Windows 检出的源文件无可执行位且可能带 CRLF，统一处理：
# 去掉 entrypoint.sh 的 CR（避免 /bin/sh^M bad interpreter），再补可执行位
RUN sed -i 's/\r$//' /opt/sipp/entrypoint.sh \
 && chmod +x /opt/sipp/sipp /opt/sipp/entrypoint.sh

# ---- 运行时可配置参数（docker run -e 覆盖）----
# SIP_IP / SIP_MEDIA_IP 留空时由 entrypoint 自动探测（hostname -I）
ENV SIP_IP="" \
    SIP_PORT=5099 \
    SIP_MEDIA_IP="" \
    SIP_MIN_RTP_PORT=6000 \
    SIP_MAX_RTP_PORT=12000 \
    SIP_CONCURRENCY=1000 \
    SIP_MAX_SOCKET=3000 \
    SIP_TRANSPORT=tn \
    SIP_BYE_TIMEOUT=15000 \
    SIP_AUDIO_FILE="test.alaw" \
    SIP_EXTRA_ARGS=""

# 信令端口（TCP）。RTP 端口范围 6000-12000 较大，建议用 --network host 运行，见 README.docker.md
EXPOSE 5099/tcp

ENTRYPOINT ["/opt/sipp/entrypoint.sh"]

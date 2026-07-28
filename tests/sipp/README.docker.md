# sipp-uas 镜像

把 `sipp` + `uas.xml` + 音频文件打包成一个 Docker 镜像，
对外提供「播放 PCMA 音频的 SIP UAS」服务。所有可调参数都通过
**运行时环境变量**（`docker run -e`）配置，镜像只需构建一次。

---

## 1. 构建镜像

```bash
# 在仓库根目录执行（构建上下文 = tests/sipp/）
docker build -t sipp-uas tests/sipp/
```

> `tests/sipp/.dockerignore` 已排除 `*.pcap`，避免 87MB 抓包文件进入上下文。

## 2. 运行容器

**强烈建议用 `--network host`**：SIPp 的 RTP 端口范围很大（默认 6000–12000，6000 个端口），
且 SDP 里会写 `-mi` 指定的媒体 IP，bridge 模式下端口映射 + NAT 无法让对端 RTP 正常到达。
host 模式下容器直接用宿主机网络，`-i`/`-mi` 直接用宿主机 IP 即可。

```bash
# 最简：IP 自动探测（host 模式下即宿主机 IP），其余用默认值
docker run --rm --network host sipp-uas

# 显式指定全部参数（等价于原始命令）
docker run --rm --network host \
  -e SIP_IP=192.168.0.9 \
  -e SIP_PORT=5099 \
  -e SIP_MEDIA_IP=192.168.0.9 \
  -e SIP_MIN_RTP_PORT=6000 \
  -e SIP_MAX_RTP_PORT=12000 \
  -e SIP_CONCURRENCY=1000 \
  -e SIP_BYE_TIMEOUT=15000 \
  -e SIP_AUDIO_FILE=test.alaw \
  sipp-uas
```

> 干净退出建议加 `--init`（让 sipp 作为 PID 1 也能正确响应 SIGTERM）：
> `docker run --rm --init --network host sipp-uas`

## 3. 参数表（环境变量）

| 环境变量 | 默认值 | 对应原始参数 | 说明 |
|---------|--------|------------|------|
| `SIP_IP` | 自动探测 | `-i` | SIP 信令绑定/通告 IP；留空时用 `hostname -I` |
| `SIP_PORT` | `5099` | `-p` | SIP 信令端口 |
| `SIP_MEDIA_IP` | = `SIP_IP` | `-mi` | RTP 媒体 IP（写入 SDP `c=`）；留空时跟 `SIP_IP` |
| `SIP_MIN_RTP_PORT` | `6000` | `-min_rtp_port` | RTP 端口下限（`[auto_media_port]`） |
| `SIP_MAX_RTP_PORT` | `12000` | `-max_rtp_port` | RTP 端口上限 |
| `SIP_CONCURRENCY` | `1000` | `-l` | 最大并发呼叫数 |
| `SIP_MAX_SOCKET` | `3000` | `-max_socket` | 最大 socket 数 |
| `SIP_TRANSPORT` | `tn` | `-t` | 传输：`tn`=TCP 每通话一 socket；`t1`=TCP 共享；留空=UDP |
| `SIP_BYE_TIMEOUT` | `15000` | 场景内 `timeout` | 等待对端 BYE 的超时（ms），超时则主动发 BYE 挂断 |
| `SIP_AUDIO_FILE` | `test.alaw` | 场景内 `rtp_stream` | 播放的音频文件名（须 PCMA/8000，见第 5 节） |
| `SIP_EXTRA_ARGS` | 空 | - | 透传给 sipp 的额外参数，如 `-rtp_echo -trace_err` |

## 4. `SIP_BYE_TIMEOUT` 是如何生效的

原始场景文件 `uas.xml` 第 90 行写死了：

```xml
<recv request="BYE" timeout="15000" ontimeout="send_bye"/>
```

容器启动时，入口脚本会把该文件复制成 `/tmp/uas.runtime.xml`，
并用 `sed` **只替换 `<recv request="BYE" .../>` 这一行的 `timeout` 值**为
`SIP_BYE_TIMEOUT`，源文件本身保持 `15000` 不变。例如：

```bash
docker run --rm --network host -e SIP_BYE_TIMEOUT=30000 sipp-uas
# 运行副本里变成: <recv request="BYE" timeout="30000" ontimeout="send_bye"/>
```

## 5. `SIP_AUDIO_FILE` 是如何生效的

场景里播放音频的指令（`uas.xml` 第 85 行）：

```xml
<exec rtp_stream="./test.alaw,-1,8,PCMA/8000"/>
```

格式为 `rtp_stream="<文件>,<循环次数>,<payloadtype>,<payloadparam>"`。入口脚本在生成
运行副本时，用 `sed` 把**默认文件名 `./test.alaw` 替换为 `SIP_AUDIO_FILE`**（裸文件名自动补 `./`），
其余 `,-1,8,PCMA/8000`（无限循环 / PCMA / 8000Hz）保持不变。例如：

```bash
docker run --rm --network host -e SIP_AUDIO_FILE=welcome.alaw sipp-uas
# 运行副本里变成: <exec rtp_stream="./welcome.alaw,-1,8,PCMA/8000"/>
```

> **编码必须为 PCMA/8000**（即 G.711a / alaw）：场景的 SDP 写死了 `m=audio ... RTP/AVP 8`
> 与 `a=rtpmap:8 PCMA/8000`，所以 `SIP_AUDIO_FILE` 只能换文件名，不能换编码。
> 可用 ffmpeg 转换：`ffmpeg -i xxx.wav -f alaw -ar 8000 -ac 1 welcome.alaw`。
> 若要换编码或循环次数等，请挂载自定义场景覆盖 `/opt/sipp/uas.xml`。
>
> 该 `sed` 只字面匹配 `./test.alaw`，所以**挂载的自定义场景若用别的文件名不会被误改**。

音频文件需放在容器内 `/opt/sipp/` 下（默认 `test.alaw` 已内置）；换文件时挂载即可：

```bash
docker run --rm --network host \
  -v "$PWD/welcome.alaw:/opt/sipp/welcome.alaw:ro" \
  -e SIP_AUDIO_FILE=welcome.alaw \
  sipp-uas
```

## 6. 场景文件 / 媒体文件位置（容器内）

| 容器路径 | 说明 |
|---------|------|
| `/opt/sipp/sipp` | 静态链接的 sipp 可执行文件 |
| `/opt/sipp/uas.xml` | 原始场景（timeout=15000、rtp_stream=./test.alaw，只读模板） |
| `/opt/sipp/test.alaw` | 默认播放素材（PCMA）；可用 `SIP_AUDIO_FILE` + 挂载替换 |
| `/opt/sipp/entrypoint.sh` | 入口脚本 |
| `/tmp/uas.runtime.xml` | 运行时生成的场景（注入了 `SIP_BYE_TIMEOUT` 与 `SIP_AUDIO_FILE`） |

如需同时替换素材与场景，挂载覆盖即可：

```bash
docker run --rm --network host \
  -v "$PWD/my_audio.alaw:/opt/sipp/test.alaw:ro" \
  -v "$PWD/my_scene.xml:/opt/sipp/uas.xml:ro" \
  -e SIP_BYE_TIMEOUT=20000 \
  sipp-uas
```

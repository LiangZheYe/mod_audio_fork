# mod_audio_inject 测试工具

本目录包含 `mod_audio_inject` 的端到端测试工具:

- [`ws_server/`](ws_server/) — WebSocket 测试服务端,模拟上行接收 + 下行注入音源
- [`scripts/`](scripts/) — 基于 `fs_cli`/ESL 的测试脚本(originate 循环、并发、稳定性、源码回归)

## 前置条件

- **FreeSWITCH** 已安装并 `load mod_audio_inject`(确认:`fs_cli -x "module_exists mod_audio_inject"`)
- **Node.js** >= 16(运行 `ws_server`,依赖 `ws` 库)
- **SIPp**(或任意 SIP 应答端)——`originate_test.sh` 需要一个 SIP 被叫来应答通话,启动命令见下方[第三节](#三完整测试流程)步骤 2
- `fs_cli` 能连到 FreeSWITCH ESL

---

## 一、启动 WebSocket 测试服务端

### 安装依赖

```bash
cd tests/ws_server
pnpm install        # 或 npm install
```

### 两个服务端

| 服务 | 文件 | 用途 |
|------|------|------|
| 双向(推荐) | [`ws_bidir_server.js`](ws_server/ws_bidir_server.js) | 下行循环播放 `test_audio.pcm` + 接收上行音频(统计 + 落盘) |
| 上行单向 | [`ws_test_server.js`](ws_server/ws_test_server.js) | 只接收上行音频,打印连接/断开日志(另有 `ws_test_server.py` 版) |

### 运行

```bash
cd tests/ws_server

# 双向(配合 originate_test 最常用)
pnpm run bidir            # 等价于: node ws_bidir_server.js

# 上行单向
pnpm run uplink           # 等价于: node ws_test_server.js
python3 ws_test_server.py # Python 版(需 pip install websockets)
```

启动成功会打印:`WebSocket bidir test server listening on port 8080, audio: test_audio.pcm`

### `ws_bidir_server.js` 环境变量

| 变量 | 默认 | 说明 |
|------|------|------|
| `WS_PORT` | `8080` | 监听端口 |
| `AUDIO_FILE` | `test_audio.pcm` | 下行注入用的 PCM 音频(8kHz/16bit/mono) |
| `SAVE_UPLINK` | `1` | 是否落盘保存上行 PCM(`0` 关闭,仅统计) |
| `UPLINK_DIR` | `uplink` | 上行音频保存目录 |
| `UPLINK_SAMPLE_RATE` | `8000` | 上行采样率,仅用于估算音频时长(需与 inject 的 sampling-rate 一致) |

**行为说明**

- **下行(注入)**:每个客户端连入后,每 20ms 发送一帧 320 字节(20ms @ 8kHz/16bit)PCM,文件读到末尾从头无缝循环。
- **上行(接收)**:累计帧数/字节数,落盘到 `uplink/uplink_<id>_<时间戳>.pcm`(可用 Audacity/ffplay 按 8kHz 16-bit mono 回放验证),每秒打印一次统计,断开时汇总。

换端口示例:

```bash
WS_PORT=9090 SAVE_UPLINK=0 node ws_bidir_server.js
```

---

## 二、`originate_test.sh` 端到端循环测试

### 它做什么

`originate` 发起一路通话到 SIPp 被叫 → 对方应答后由 `api_on_answer` 触发 `uuid_audio_inject ... start` → 保持 `DURATION` 秒 → `uuid_kill` 结束。循环 `LOOPS` 次,统计成功率。

每轮会校验 `uuid_exists`,通话异常断开或 `uuid_kill` 失败都计入失败。

### 默认拓扑

| 角色 | 默认地址 |
|------|----------|
| FreeSWITCH ESL | `192.168.0.9:8021` |
| SIPp 被叫 | `192.168.0.9:5091` |
| WebSocket 服务端 | `192.168.0.168:8080` |

> 单机自测:把 `ws_bidir_server.js` 跑在本机,加 `--ws-host 127.0.0.1`,SIPp/FS 也在本机即可。

### 用法

```bash
cd tests/scripts
./originate_test.sh --help          # 查看帮助

# 默认参数,10 轮 × 30s
./originate_test.sh

# 带 ESL 密码 + 自定义 WS 地址和轮次
./originate_test.sh --fs-password ClueCon --ws-host 127.0.0.1 --loops 50

# 长通话、少轮次
./originate_test.sh --duration 60 --loops 5

# 关闭双向(仅上行 fork)
./originate_test.sh --bidir-enabled false
```

### 完整选项

| 选项 | 默认 | 说明 |
|------|------|------|
| `--loops N` | `10` | 循环次数 |
| `--duration SECS` | `30` | 每次通话保持秒数 |
| `--ws-host HOST` | `192.168.0.168` | WebSocket 服务端地址 |
| `--ws-port PORT` | `8080` | WebSocket 服务端端口 |
| `--sipp-host HOST` | `192.168.0.9` | SIPp 被叫地址 |
| `--sipp-port PORT` | `5091` | SIPp 被叫端口 |
| `--fs-host HOST` | `192.168.0.9` | FreeSWITCH ESL 地址 |
| `--fs-port PORT` | `8021` | FreeSWITCH ESL 端口 |
| `--fs-password PASS` | 空 | FreeSWITCH ESL 密码(空则用 fs_cli 默认配置) |
| `--caller NUM` | `1888` | 主叫号码 |
| `--codec CODEC` | `PCMA` | 编解码 |
| `--mix-type TYPE` | `mono` | 音频混合类型:`mono`/`mixed`/`stereo` |
| `--sample-rate RATE` | `8000` | 上行采样率 |
| `--bidir-enabled BOOL` | `true` | 双向开关 |
| `--bidir-stream BOOL` | `false` | 双向音频流开关 |
| `--bidir-rate RATE` | `8000` | 双向流采样率 |

注入命令实际形如:
`uuid_audio_inject <uuid> start ws://<ws-host>:<ws-port> <mix-type> <sample-rate> audio_inject <bidir-enabled> <bidir-stream> <bidir-rate>`

---

## 三、完整测试流程

1. **启 WS 服务端**(在 `192.168.0.168` 或本机):
   ```bash
   cd tests/ws_server && pnpm run bidir
   ```
2. **启 SIPp UAS**(在 `192.168.0.9:5091`)应答通话:
   ```bash
   sipp -sf uas_keep_call.xml -p 5091 -rtp_echo \
        -min_rtp_port 8000 -max_rtp_port 9000 -trace_err -i 192.168.0.9
   ```
   - `-sf uas_keep_call.xml`: UAS 场景脚本(接听并保持通话,需自行准备该场景文件)
   - `-p 5091`: 本地 SIP 监听端口(对应 `--sipp-port`)
   - `-rtp_echo`: 回显 RTP,把收到的媒体原样发回,用于验证双向通路
   - `-min_rtp_port 8000 -max_rtp_port 9000`: RTP 媒体端口范围
   - `-trace_err`: 打印错误跟踪
   - `-i 192.168.0.9`: 本地 IP(对应 `--sipp-host`)
3. **确认 FS 已加载模块**:`fs_cli -x "module_exists mod_audio_inject"`
4. **跑测试**:
   ```bash
   cd tests/scripts
   ./originate_test.sh --fs-password <你的ESL密码> --ws-host <WS服务端IP>
   ```
5. **观察**:
   - WS 服务端:`[CONNECT]` / `[UPLINK] frames=... bytes=...` 持续增长说明上行在流动;下行 `test_audio.pcm` 循环注入。
   - FreeSWITCH 日志:不应出现 `LWS_CALLBACK_CLIENT_CONNECTION_ERROR`。
   - 脚本末尾汇总:总轮次 / 成功 / 失败 / 成功率。

---

## 四、其他测试脚本

> 除 `originate_test.sh` 外,以下脚本直接调用 `fs_cli -x`(不带 `-H/-P/-p`),需在 FS 本机执行,或事先配好 `~/.fs_cli_conf`。`regression_*` 为纯源码检查,无需 FS。

| 脚本 | 用法 | 说明 |
|------|------|------|
| [`concurrent_test.sh`](scripts/concurrent_test.sh) | `<并发数> [WS_URL]` | 多路并发连接 |
| [`cross_operation_test.sh`](scripts/cross_operation_test.sh) | `[并发数] [WS_URL]` | 并发流下交叉 pause/resume/stop 等操作 |
| [`flash_test.sh`](scripts/flash_test.sh) | `<UUID> [WS_URL] [次数]` | 单路快速启停循环(测内存泄漏) |
| [`staircase_test.sh`](scripts/staircase_test.sh) | `[WS_URL]` | 阶梯并发(10/25/50/100/200,每级保持 120s) |
| [`leak_detector.sh`](scripts/leak_detector.sh) | `[WS_PORT] [预期上限]` | 监控 WebSocket 连接是否泄漏 |
| [`resource_monitor.sh`](scripts/resource_monitor.sh) | `[WS_PORT] [间隔]` | 采集 FS 内存/CPU/连接/FD/线程到 `resource_log.csv` |
| [`soak_monitor.sh`](scripts/soak_monitor.sh) | `<UUID> [WS_PORT]` | 单路长时间 soak 监控 |
| [`regression_audio_pipe_lifecycle_logs.sh`](scripts/regression_audio_pipe_lifecycle_logs.sh) | — | 源码级:校验 AudioPipe 构造/析构日志 |
| [`regression_connect_client_null_wsi.sh`](scripts/regression_connect_client_null_wsi.sh) | — | 源码级:校验 `connect_client()` 同步失败路径的引用释放 |
| [`regression_playout_counters_per_session.sh`](scripts/regression_playout_counters_per_session.sh) | — | 源码级:校验 playout 计数器为每会话独立 |

回归脚本运行方式:

```bash
cd tests/scripts
./regression_audio_pipe_lifecycle_logs.sh
./regression_connect_client_null_wsi.sh
./regression_playout_counters_per_session.sh
```

---

## 五、常见问题

**`LWS_CALLBACK_CLIENT_CONNECTION_ERROR: Unable to connect, response status 0`**

WebSocket 连不上服务端。`response status 0` 表示 LWS 没收到任何 HTTP 响应(传输层失败,非服务端拒绝)。从 FreeSWITCH 机器测连通性:`nc -zv <ws-host> <ws-port>` 或 `curl -v http://<ws-host>:<ws-port>`。常见原因:服务端没启动、IP/端口不对、防火墙拦截。

**日志刷 `SISTEMA ATIVO #N: Buffer=0 samples, Underruns=...`**

这是**症状不是原因**:下行 playout 缓冲恒空,因为 WS 没连上、服务端音频没进来,每个 20ms 都填静音。修好连接后自然消失。(注:这条 WARNING 是调试残留日志,见 [`docs/BUG_ANALYSIS.md`](../docs/BUG_ANALYSIS.md) B11,生产建议降级为 DEBUG。)

**`originate` 失败 / session 不存在**

检查 SIPp 被叫是否在 `--sipp-host:--sipp-port` 正常应答、`--codec` 是否匹配、FS SIP profile(`sofia/internal`)是否指向被叫。

**ESL 连不上 FreeSWITCH**

`无法连接 FreeSWITCH (...)` → 检查 `--fs-host/--fs-port` 以及 ESL 密码(`--fs-password`),或配好 `~/.fs_cli_conf`。

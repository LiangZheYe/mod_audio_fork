# mod_audio_inject 模块 — 潜在 Bug 与性能问题分析

## 1. 模块概述

FreeSWITCH 可加载模块，通过 WebSocket（L16/PCM）双向流式传输呼叫音频：上行 fork 呼叫音频到服务器，下行通过二进制 WebSocket 帧把服务器音频注入回呼叫。涉及三类线程：FS 媒体线程（每会话 20ms 回调）、FS API 线程（CLI/ESL 命令）、全局单例 LWS 服务线程。线程安全是核心关注点。

代码整体经过一轮 bug 修复（注释中大量 `BUG-XX fix`、refcount 双所有权模型），质量基底不错，但仍有若干真实缺陷，集中在 **URI 解析后未短路、LWS_PRE 重置错误、立体声重采样溢出、事件子类未注册、LWS 回调与 FS 侧生命周期竞态**。

---

## 2. 严重 Bug（建议优先修复）

### B1. `start` 命令 URI/采样率校验失败仍继续执行，使用未初始化栈变量
`mod_audio_inject.c:279-292`

```c
if (!parse_ws_uri(channel, argv[2], &host[0], &path[0], &port, &sslFlags)) {
  // 仅打印 error 日志，没有 goto done / return
} else if (sampling % 8000 != 0) {
  // 同样仅打印日志
}
status = start_capture(lsession, flags, host, port, path, sampling,
                       sslFlags, ...);   // 总是被调用
```

`host`/`path`/`port`/`sslFlags` 是 `start` 分支内的栈变量，**未初始化**。`parse_ws_uri` 失败时不写入这些变量，却继续 `start_capture` → `inject_session_init` → 用垃圾值构造连接。后果：连接到随机 host/port、读未初始化内存（UB）、可能崩溃。
**修复**：校验失败时 `switch_core_session_rwunlock(lsession); goto done;`。

### B2. `binaryWritePtrResetToZero` 重置为 0 而非 LWS_PRE，overrun 后音频错位/损坏
`audio_pipe.hpp:68`、`lws_glue.cpp:743-755`

构造时 `m_audio_buffer_write_offset(LWS_PRE)`，正常数据从 `LWS_PRE` 开始写，`lws_write` 从 `m_audio_buffer+LWS_PRE` 读取（`audio_pipe.cpp:245-258`），LWS 协议头需要 `[0, LWS_PRE)` 作为 scratch。

但 overrun 时：
```c
pAudioPipe->binaryWritePtrResetToZero();          // write_offset = 0
frame.data = pAudioPipe->binaryWritePtr();        // m_audio_buffer + 0
```
随后数据从偏移 0 写入，覆盖 LWS_PRE 区。下一次 `CLIENT_WRITEABLE`：
- `if (write_offset > LWS_PRE)` 之前不发送，数据在 `[0, write_offset)` 累积；
- 一旦 `write_offset > LWS_PRE`，发送 `write_offset - LWS_PRE` 字节，但起始指针是 `m_audio_buffer+LWS_PRE` —— 真实音频从 0 开始，**指针错位**，前 `LWS_PRE` 字节音频丢失，且 LWS 可能向 `[0,LWS_PRE)` 写协议头覆盖音频。

overrun 恰是缓冲压力大时触发，此时损坏最致命。
**修复**：`binaryWritePtrResetToZero` 改为重置到 `LWS_PRE`，或新增 `binaryWritePtrResetToLwsPre()`。

### B3. 立体声（stereo）上行重采样路径缓冲区溢出
`lws_glue.cpp:775-787`

```c
spx_uint32_t out_len = available >> 1;        // 按 mono：字节/2 = 样本帧数
spx_uint32_t in_len  = frame.samples;
speex_resampler_process_interleaved_int(..., &binaryWritePtr(), &out_len);
size_t bytes_written = out_len << tech_pvt->channels;   // out_len * 2^channels
```

`available` 是缓冲区剩余**字节**。`speex_resampler_process_interleaved_int` 的 `out_len` 是**帧数**，每帧 = `channels` 个样本，实际写入字节 = `out_len * channels * 2`。
- mono (channels=1)：`out_len*2 = available`，刚好。
- **stereo (channels=2)**：`out_len = available/2`，写出 `(available/2)*4 = 2*available` 字节，**溢出 `m_audio_buffer` 2 倍** → 堆缓冲区溢出。

触发条件：`mix-type=stereo`（`SMBF_STEREO`，channels=2）且 `desiredSampling != sampling`（启用 resampler）。`start` 命令支持 stereo + 任意采样率，可达。
**修复**：`out_len = available >> (1 + (channels-1))` 即 `available / (channels*2)`；或改用 `speex_resampler_process_int` 按通道处理并精确计算。

### B4. 三个事件子类未 reserve/free
`mod_audio_inject.c:327-334, 356-357`

`mod_audio_inject_load` 只 `switch_event_reserve_subclass(EVENT_ERROR)` 和 `EVENT_DISCONNECT`，但 `responseHandler` 实际还会 fire `EVENT_CONNECT_SUCCESS`、`EVENT_CONNECT_FAIL`、`EVENT_BUFFER_OVERRUN`（见 `mod_audio_inject.h:17-19` 与 `lws_glue.cpp:224,231,238,746,796`）。`switch_event_create_subclass` 对未 reserve 的子类会失败/告警；shutdown 也只 free 两个。
**修复**：补齐 5 个子类的 reserve（load）与 free（shutdown）。

---

## 3. 中高严重度（并发 / 生命周期）

### B5. `eventCallback` 访问 `tech_pvt` 未加锁，与 `destroy_tech_pvt` 存在 UAF 竞态
`lws_glue.cpp:208-256`

LWS 线程在 `eventCallback` 中：`switch_core_session_locate` → `switch_channel_get_private` → `switch_core_media_bug_get_user_data` → 直接读 `tech_pvt->responseHandler` / 调用 `processIncomingBinary`。`CONNECT_FAIL`、`CONNECTION_DROPPED` 等分支**不持 `tech_pvt->mutex`**。

同时 API/媒体线程走 `inject_session_cleanup` → `destroy_tech_pvt`（`lws_glue.cpp:666`）释放 `tech_pvt`（session pool 内存 + 内部对象）。`switch_core_session_locate` 的读锁与 `do_stop` 的读锁兼容（多读并发），**不能**阻止并发释放。窗口：eventCallback 拿到 `tech_pvt` 指针后、使用前，cleanup 把 `set_private(NULL)` 并 `destroy_tech_pvt` → 解引用已释放内存。

`processIncomingBinary` 虽加锁，但取锁本身已解引用 `tech_pvt->mutex`，同样在窗口内。
**修复**：eventCallback 取 `tech_pvt` 后先 `switch_mutex_lock(tech_pvt->mutex)` 再访问；或在 cleanup 中先置一个"已销毁"标志并加锁同步。更稳妥：让 `tech_pvt` 自身引用计数化，或在 cleanup 前确保 LWS 侧已完全关闭（`close()` 同步等待 CLOSED）。

### B6. `inject_session_graceful_shutdown` 读 `pAudioPipe` 未加锁
`lws_glue.cpp:705-709`

```c
tech_pvt->graceful_shutdown = 1;
drachtio::AudioPipe *pAudioPipe = static_cast<...>(tech_pvt->pAudioPipe);
if (pAudioPipe) pAudioPipe->do_graceful_shutdown();
```
与 `inject_session_cleanup`/`destroy_tech_pvt`（把 `pAudioPipe=nullptr` 并 `release()`）并发时，可能读到正在释放的 AudioPipe → UAF。
**修复**：加 `tech_pvt->mutex` 后读取 `pAudioPipe`（与 cleanup 一致）。

### B7. `idxCallCount` 非原子自增（数据竞争 UB）
`lws_glue.cpp:40, 294`

`static unsigned int idxCallCount = 0;` 在 `inject_data_init` 中 `++idxCallCount`。多个 API 线程并发 `start` 不同会话时并发自增 → 数据竞争（C/C++ UB）。后果仅为 id 可能重复，但属未定义行为。
**修复**：改为 `std::atomic<unsigned int>`。

---

## 4. 中严重度（功能 / 性能）

### B8. `dub_speech_frame` 每 20ms 堆分配 `std::vector`（每会话每秒 50 次）
`lws_glue.cpp:840-847`

```c
std::vector<int16_t> data(samples_needed, 0);   // 零填 + 堆分配
std::copy_n(cBuffer->begin(), samplesToCopy, data.begin());
cBuffer->erase(cBuffer->begin(), cBuffer->begin() + samplesToCopy);
memcpy(fp, data.data(), samples_needed * sizeof(int16_t));
```
媒体线程热路径上的堆分配 + 零填 + 二次拷贝。高并发会话下 malloc 抖动明显。`cBuffer->erase(begin, begin+n)` 对 `circular_buffer` 是 O(n) 线性搬移，每帧 320 样本也非平凡。
**修复**：`memset(fp, 0, samples_needed*2)` 后直接 `std::copy_n(cBuffer->begin(), samplesToCopy, fp)`；用 `cBuffer->rarray()` 或两段拷贝处理环形回绕，避免中间 vector 与 erase。

### B9. `dub_speech_frame` 强制 `rframe->channels = 1`
`lws_glue.cpp:848-849, 858-859`
下行 playout buffer 始终单声道（双向 resampler 以 channels=1 初始化，`lws_glue.cpp:372`）。若呼叫写编解码为立体声，强制 channels=1 但 datalen 按单声道填 → 帧通道数与数据长度错配，下游可能损坏或告警。
**修复**：限定 bidirectional 仅用于单声道写路，或在立体声呼叫上拒绝/混缩。

### B10. `dub_speech_frame` 改 `datalen` 不改 `samples`
`lws_glue.cpp:847-849`
`rframe->datalen = samples_needed * sizeof(int16_t)` 但 `rframe->samples` 保持原值。若后续按 samples 重新编码会错配。
**修复**：同步 `rframe->samples = samples_needed`。

### B11. 调试日志残留：每 50 帧 WARNING 级 "SISTEMA ATIVO"
`lws_glue.cpp:821-827`
每秒/会话一条 WARNING（葡语 "系统活动中"），明显是调试残留。WARNING 级在生产会污染日志、抬高磁盘 I/O。
**修复**：降为 DEBUG 或删除。

### B12. `stop_play` 用 `trylock`，抢锁失败静默返回 SUCCESS 未清缓冲
`lws_glue.cpp:887-895`
若 LWS 线程正持锁（`processIncomingBinary` 写 playoutBuffer），`trylock` 失败 → 直接返回 `SWITCH_STATUS_SUCCESS` 但缓冲未清。调用方以为已停止播放。
**修复**：用阻塞锁，或失败时返回 `SWITCH_STATUS_FALSE`/重试。

### B13. `streamingPreBuffer` 容量只增不减
`lws_glue.cpp:73-77`
突发后 `set_capacity` 扩容，`cBuffer->clear()`（行 191）只清 size 不缩 capacity。长会话 + 服务器突发 → 单会话内存常驻偏大。
**修复**：扩容到固定上限后改为丢旧样本，或定期缩回标称容量。

### B14. `processIncomingBinary` `reinterpret_cast<uint16_t*>(data.data())` 对齐/严格别名
`lws_glue.cpp:65`
`std::vector<uint8_t>` 内存按 `uint8_t` 对齐，转 `uint16_t*` 读取在 x86 可工作，但是严格别名 UB，跨平台/带 TSAN 可能告警。
**修复**：用 `memcpy` 到 `std::vector<uint16_t>` 或 `__attribute__((aligned))`/C++20 `std::bit_cast`。

### B15. 忽略 speex 返回的 `in_len`，超大上采样丢样本
`lws_glue.cpp:127-141`
`out.resize(in.size() * 6)`（注释"最大 8k→48k"），但 `speex_resampler_process_interleaved_int` 可能未消费全部输入（`in_len < in.size()`），代码只 `out.resize(out_len)`，**未把未消费输入回退到 prebuffer** → 丢样本。上行比 >6x（如 8k→48k 边界、或 16k→96k）时复现。`downscale_factor` 手工切分逻辑与 resampler 内部样本保持重复，增加混淆。
**修复**：读 `in_len`，把 `in.data()+in_len` 起的剩余样本留到下次；或直接用 resampler 自带的内部缓冲，去掉手工 leftover 切分。

### B16. `dub_speech_frame` 不检查 `audio_paused`/`graceful_shutdown`
`lws_glue.cpp:810-866`
`pause` 只在上行 `inject_frame` 生效（`lws_glue.cpp:718`），下行仍继续播放 playout buffer。pause 语义不对称，可能不符合预期。
**修复**：明确 pause 语义文档；若 pause 应同时停下行，则在此处检查 `audio_paused`。

### B17. 模块卸载未保证无活跃会话
`lws_glue.cpp:486-495`、`mod_audio_inject.c:353-360`
`inject_cleanup` → `deinitialize` 设 `stopFlag=true` 并 join 服务线程。若有活跃会话/未关闭的 AudioPipe，`lws_context_destroy` 与残留连接/回调冲突。FS 通常在通道关闭后卸载，但不保证。
**修复**：卸载前拒绝/等待活跃 bug 清零，或文档强制先 stop 所有会话。

---

## 5. 低严重度 / 代码质量

### B18. `vector_math.cpp` 全部函数未被调用（死代码但仍编译）
`CMakeLists.txt:125` 编译入产物，但 `grep` 全仓无任何调用方（`vector_add`/`vector_normalize`/`vector_change_sln_volume_granular`）。SIMX 分支 (AVX2/SSE2) 亦无入口。
**建议**：移除文件与 CMake 条目，或接入音量/混音路径。

### B19. `raw_write_codec` / `write_ts` / `raw_write_codec_initialized` 残留
`mod_audio_inject.h:54-56`、`lws_glue.cpp:304-305,411-413`
声明、置 0、销毁判断齐全，但**从未真正 `switch_core_codec_init`**。纯死字段，徒增 `private_t` 体积与混淆。
**建议**：删除。

### B20. `inject_service_threads` 声明未定义；服务线程数配置无效
`lws_glue.h:28`、`lws_glue.cpp:36-39`、`audio_pipe.cpp:483`
`MOD_AUDIO_INJECT_SERVICE_THREADS` 被解析到 `nServiceThreads`（标记 `__attribute__((unused))`），但 `initialize` 始终只 `std::thread` 起一个服务线程，runtime 函数被注释（`mod_audio_inject.c:367-373`）。**与 CLAUDE.md "1–5 服务线程" 文档不符**。
**建议**：要么实现多线程，要么删除配置项与文档。

### B21. `parse_ws_uri` 每次调用重新编译 `std::regex`；不支持 IPv6
`lws_glue.cpp:518`
`std::regex` 构造昂贵，且 `([^/:]+)` 排除冒号 → IPv6 字面量解析失败。`start` 频率低，性能影响小，但 IPv6 是功能性缺口。
**建议**：`static const std::regex`；IPv6 用 `\[...\]` 语法扩展正则。

### B22. `vector_math` AVX2 分支变量遮蔽、未用 typedef
`vector_math.cpp:96,107`（外层 `i` 与内层 `for i` 同名）、`vector_data_t`（行 62/178）从未使用。
**建议**：重命名内层索引，删除 typedef。（若按 B18 整体移除则一并解决。）

### B23. `bufLen` 计算在 32 位下整型溢出
`lws_glue.cpp:321-323`
`FRAME_SIZE_8000 * desiredSampling / 8000 * channels * 1000 / ... * nAudioBufferSecs` 中间值在 64 位安全，但 32 位构建下 `320*64000*2*1000` 已超 32 位。FS 现多为 64 位，影响有限。
**建议**：显式 `(size_t)` 强转或重排运算顺序。

### B24. `dch_lws_http_basic_auth_gen` 固定 `b[128]`
`audio_pipe.cpp:25`
超长 `user:pw` 截断，但有长度检查返回错误（已修复 BUG-06），实际安全。仅样式问题。

---

## 6. 汇总表

| 编号 | 严重度 | 位置 | 问题 |
|------|--------|------|------|
| B1 | 严重 | mod_audio_inject.c:279-292 | URI/采样率校验失败仍 start，用未初始化栈变量 |
| B2 | 严重 | audio_pipe.hpp:68, lws_glue.cpp:751 | overrun 重置到 0 而非 LWS_PRE，音频错位 |
| B3 | 严重 | lws_glue.cpp:775-787 | 立体声重采样写出 2×available，缓冲区溢出 |
| B4 | 严重 | mod_audio_inject.c:327-357 | 3 个事件子类未 reserve/free |
| B5 | 中高 | lws_glue.cpp:208-256 | eventCallback 与 destroy_tech_pvt UAF 竞态 |
| B6 | 中高 | lws_glue.cpp:705-709 | graceful_shutdown 读 pAudioPipe 未加锁 |
| B7 | 中高 | lws_glue.cpp:40,294 | idxCallCount 非原子自增 |
| B8 | 中 | lws_glue.cpp:840-847 | dub_speech_frame 每 20ms 堆分配 + O(n) erase |
| B9 | 中 | lws_glue.cpp:848 | 强制 channels=1，立体声呼叫损坏 |
| B10 | 中 | lws_glue.cpp:849 | 改 datalen 不改 samples |
| B11 | 中 | lws_glue.cpp:821-827 | WARNING 级调试日志残留 |
| B12 | 中 | lws_glue.cpp:887-895 | stop_play trylock 失败静默返回 SUCCESS |
| B13 | 中 | lws_glue.cpp:73-77 | 预缓冲容量只增不减 |
| B14 | 中 | lws_glue.cpp:65 | uint8_t*→uint16_t* 别名 UB |
| B15 | 中 | lws_glue.cpp:127-141 | 忽略 speex in_len，超大上采样丢样本 |
| B16 | 中 | lws_glue.cpp:810-866 | pause 不停下行，语义不对称 |
| B17 | 中 | lws_glue.cpp:486-495 | 卸载未保证无活跃会话 |
| B18-24 | 低 | 见上 | 死代码、配置失效、IPv6、整型溢出等 |

## 7. 建议修复优先级
1. **立即修**：B1（未初始化→崩溃/乱连）、B3（堆溢出）、B2（音频损坏）、B4（事件注册）。
2. **本轮内修**：B5/B6/B7（并发安全）、B8/B11（热路径性能与日志）。
3. **随后清理**：B9-B17 功能语义，B18-B24 死代码与文档对齐。

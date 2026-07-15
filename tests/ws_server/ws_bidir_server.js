const WebSocket = require('ws');
const fs = require('fs');
const path = require('path');

const PORT = process.env.WS_PORT || 8090;
const AUDIO_FILE = process.env.AUDIO_FILE || 'test_audio.pcm';
// 上行音频(通话 -> 服务端)处理
const SAVE_UPLINK = (process.env.SAVE_UPLINK || '1') !== '0';        // 是否落盘保存上行 PCM
const UPLINK_DIR = process.env.UPLINK_DIR || 'uplink';               // 保存目录
const UPLINK_SAMPLE_RATE = parseInt(process.env.UPLINK_SAMPLE_RATE || '8000', 10); // 用于估算音频时长(16bit mono)

const server = new WebSocket.Server({ port: PORT });
let connCount = 0;

server.on('connection', (ws) => {
  connCount++;
  const id = connCount;
  console.log(`[CONNECT] ${new Date().toISOString()} #${id} (total: ${server.clients.size})`);

  let audioData;
  try {
    audioData = fs.readFileSync(AUDIO_FILE);
  } catch (e) {
    console.error(`[ERROR] #${id} Cannot read audio file: ${AUDIO_FILE}`);
    ws.close();
    return;
  }

  let offset = 0;
  const frameSize = 320; // 20ms @ 8kHz 16bit = 320 bytes

  const interval = setInterval(() => {
    if (ws.readyState === WebSocket.OPEN) {
      const remaining = audioData.length - offset;
      if (remaining >= frameSize) {
        ws.send(audioData.slice(offset, offset + frameSize));
        offset += frameSize;
      } else {
        // 末尾不足一帧，拼凑后从头补齐，保持循环无缝
        const tail = audioData.slice(offset);
        const head = audioData.slice(0, frameSize - remaining);
        ws.send(Buffer.concat([tail, head]));
        offset = frameSize - remaining;
      }
    }
  }, 20);

  // ── 上行音频接收:统计 + 落盘 ──
  let uplinkBytes = 0;
  let uplinkFrames = 0;
  let uplinkStart = null;
  let uplinkLastLog = 0;
  let uplinkStream = null;

  if (SAVE_UPLINK) {
    try {
      if (!fs.existsSync(UPLINK_DIR)) fs.mkdirSync(UPLINK_DIR, { recursive: true });
      const stamp = new Date().toISOString().replace(/[:.]/g, '-');
      uplinkStream = fs.createWriteStream(path.join(UPLINK_DIR, `uplink_${id}_${stamp}.pcm`));
    } catch (e) {
      console.error(`[ERROR] #${id} 创建上行音频文件失败: ${e.message}`);
    }
  }

  ws.on('message', (data) => {
    // 接收上行音频:mod_audio_inject 以二进制帧发送 L16/PCM
    const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
    uplinkBytes += buf.length;
    uplinkFrames++;
    if (uplinkStart === null) uplinkStart = Date.now();
    if (uplinkStream) uplinkStream.write(buf);

    // 每秒打印一次上行统计
    const now = Date.now();
    if (now - uplinkLastLog >= 1000) {
      uplinkLastLog = now;
      const audioSec = uplinkBytes / (UPLINK_SAMPLE_RATE * 2); // 16bit mono: 每秒 sampleRate*2 字节
      const realSec = ((now - uplinkStart) / 1000).toFixed(1);
      console.log(`[UPLINK] #${id} frames=${uplinkFrames} bytes=${uplinkBytes} 音频≈${audioSec.toFixed(2)}s 实时=${realSec}s`);
    }
  });

  ws.on('close', () => {
    clearInterval(interval);
    if (uplinkFrames > 0) {
      const audioSec = uplinkBytes / (UPLINK_SAMPLE_RATE * 2);
      const summary = `frames=${uplinkFrames} bytes=${uplinkBytes} 音频≈${audioSec.toFixed(2)}s`;
      if (uplinkStream) {
        console.log(`[UPLINK] #${id} 完成: ${summary} 已保存到 ${uplinkStream.path}`);
        uplinkStream.end();
      } else {
        console.log(`[UPLINK] #${id} 完成: ${summary} (未落盘)`);
      }
    }
    console.log(`[DISCONNECT] ${new Date().toISOString()} #${id} (total: ${server.clients.size})`);
  });

  ws.on('error', (err) => {
    clearInterval(interval);
    console.error(`[ERROR] #${id} ${err.message}`);
  });
});

console.log(`WebSocket bidir test server listening on port ${PORT}, audio: ${AUDIO_FILE}`);

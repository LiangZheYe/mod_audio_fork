#ifndef __MOD_FORK_H__
#define __MOD_FORK_H__

#include <libwebsockets.h>
#include <speex/speex_resampler.h>
#include <switch.h>
#include <unistd.h>

#define MY_BUG_NAME "audio_inject"
#define MAX_BUG_LEN (64)
#define MAX_SESSION_ID (256)
#define MAX_WS_URL_LEN (512)
#define MAX_PATH_LEN (4096)

#define EVENT_DISCONNECT "mod_audio_inject::disconnect"
#define EVENT_ERROR "mod_audio_inject::error"
#define EVENT_CONNECT_SUCCESS "mod_audio_inject::connect"
#define EVENT_CONNECT_FAIL "mod_audio_inject::connect_failed"
#define EVENT_BUFFER_OVERRUN "mod_audio_inject::buffer_overrun"

typedef void (*responseHandler_t)(switch_core_session_t *session,
                                  const char *eventName, char *json);

struct private_data {
  switch_mutex_t *mutex;
  char sessionId[MAX_SESSION_ID];
  char bugname[MAX_BUG_LEN + 1];
  SpeexResamplerState *resampler;
  responseHandler_t responseHandler;
  void *pAudioPipe;
  /* Opaque pointer to a C++ TechPvtHandle (refcounted lifecycle guard).
     Kept as void* so this header stays C-compatible; managed in lws_glue.cpp. */
  void *refctrl;
  int ws_state;
  char host[MAX_WS_URL_LEN];
  unsigned int port;
  char path[MAX_PATH_LEN];
  int sampling;
  int channels;
  unsigned int id;
  int buffer_overrun_notified : 1;
  int audio_paused : 1;
  int graceful_shutdown : 1;

  // bidirectional audio
  void *streamingPlayoutBuffer;
  void *streamingPreBuffer;
  int streamingPreBufSize;
  uint8_t set_aside_byte;
  int has_set_aside_byte;
  int downscale_factor;
  SpeexResamplerState *bidirectional_audio_resampler;
  int bidirectional_audio_enable;
  int bidirectional_audio_stream;
  int bidirectional_audio_sample_rate;

  switch_codec_t raw_write_codec;
  int raw_write_codec_initialized;
  uint32_t write_ts;
  uint32_t playout_call_count;
  uint32_t playout_underrun_count;
};

typedef struct private_data private_t;

#endif

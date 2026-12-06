// Android backend: NDK MediaCodec + MediaMuxer, fed through EGL.
//
// The encoder reads from an input Surface (API 26+). Each RGBA frame is
// uploaded into a GL texture and drawn onto that Surface with its
// presentation time (eglPresentationTimeANDROID), so the driver does the
// colour conversion and the timestamps reach the file unchanged.
//
// vep_encoder_append runs on the caller's thread: it copies the frame
// into a free slot and queues a job. One worker thread per encoder owns
// the EGL context, the codec and the muxer, and makes every callback,
// so a terminal event is always the last one.
//
// Audio is an AAC track: PCM from vep_encoder_append_audio (or decoded
// from a file) goes through an AAC encoder; a file that is already AAC is
// copied as is. Audio is written only up to the video written so far, so
// it can be cut where the video ends. The muxer starts once both tracks
// know their format; samples made before then wait in a queue.
//
// Built against the app's minimum API (24): API 26 symbols are weak and
// guarded, and on older devices vep_encoder_open reports unsupported.
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <android/log.h>
#include <android/native_window.h>
#include <errno.h>
#include <fcntl.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#include <media/NdkMediaMuxer.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "vep_internal.h"

#define TAG "video_encoder_plus"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

#ifndef EGL_RECORDABLE_ANDROID
#define EGL_RECORDABLE_ANDROID 0x3142
#endif

const char* vep_backend(void) { return "android"; }

// Below API 26 vep_encoder_open refuses every size (no input surface),
// so the probe does too; above, it configures an encoder at the size.
int32_t vep_h264_probe(int32_t width, int32_t height) {
  if (__builtin_available(android 26, *)) {
    if (width <= 0 || height <= 0 || width > VEP_MAX_DIMENSION ||
        height > VEP_MAX_DIMENSION) {
      return 0;
    }
    AMediaCodec* codec = AMediaCodec_createEncoderByType("video/avc");
    if (codec == NULL) return 0;
    AMediaFormat* format = AMediaFormat_new();
    AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, "video/avc");
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_COLOR_FORMAT,
                          0x7F000789);  // COLOR_FormatSurface
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, 4000000);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_FRAME_RATE, 30);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_I_FRAME_INTERVAL, 1);
    media_status_t status = AMediaCodec_configure(
        codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
    AMediaFormat_delete(format);
    AMediaCodec_delete(codec);
    return status == AMEDIA_OK ? 1 : 0;
  }
  return 0;
}

int32_t vep_rgba_to_bgra(const uint8_t* src, uint8_t* dst, int32_t width,
                         int32_t height, int32_t dst_stride) {
  return vep_rgba_to_bgra_portable(src, dst, width, height, dst_stride);
}

// ---- Encoder ----------------------------------------------------------------

enum { STATE_OPEN = 0, STATE_FINISHING, STATE_CANCELLING, STATE_DONE };
enum { JOB_FRAME = 1, JOB_FINISH, JOB_CANCEL };

typedef struct job {
  int type;
  int slot;
  int64_t pts;
} job;

typedef struct ring {
  job* items;
  int capacity, head, count;
} ring;

enum { AUDIO_NONE = 0, AUDIO_PCM, AUDIO_DECODE, AUDIO_COPY };

// Interleaved 16-bit PCM, counted in frames.
typedef struct pcm_buffer {
  int16_t* data;
  int64_t length, capacity;
} pcm_buffer;

// An encoded sample made before the muxer started.
typedef struct sample {
  bool audio;
  uint8_t* data;
  AMediaCodecBufferInfo info;
} sample;

struct vep_encoder {
  vep_config config;
  int64_t user;
  vep_callback callback;
  char* path;
  int fd;
  bool created;  // the file at path was opened (and truncated) by us

  AMediaCodec* codec;
  AMediaMuxer* muxer;
  ANativeWindow* window;
  ssize_t track;
  bool muxing;

  EGLDisplay display;
  EGLContext context;
  EGLSurface surface;
  GLuint program, texture;
  // Picture size in the file: the config's, or padded up to 16 when the
  // encoder refused it. quad maps the frame 1:1 to the top-left corner;
  // the texture's clamp repeats its edge into the padding.
  int32_t out_width, out_height;
  GLfloat quad[16];

  // Slots: frame memory handed from the caller to the worker.
  uint8_t** slots;
  int* free_slots;  // stack of free slot indices
  int free_count;

  pthread_t worker;
  pthread_mutex_t lock;
  pthread_cond_t wake;
  ring jobs;
  atomic_int state;
  // Under notify_lock: set by vep_encoder_destroy, after which the
  // callback (a Dart NativeCallable that may be closed) is never called.
  pthread_mutex_t notify_lock;
  bool abandoned;
  bool terminal;      // under lock: terminal event reported
  bool worker_frees;  // under lock: worker frees the encoder on exit

  // Open handshake.
  pthread_cond_t opened;
  bool open_done;
  int32_t open_code;

  // Caller thread only.
  int64_t last_queued_pts;
  bool has_queued;

  // Audio. pcm_in is under lock; the rest is the worker's.
  pcm_buffer pcm_in;
  int audio_mode;
  char* audio_path;
  int audio_fd;
  int32_t audio_rate, audio_channels;
  AMediaExtractor* extractor;
  AMediaCodec* decoder;      // AUDIO_DECODE: the file's codec, to PCM
  AMediaCodec* audio_codec;  // AUDIO_PCM, AUDIO_DECODE: PCM to AAC
  bool extractor_done, decoder_done;
  pcm_buffer pcm;            // waiting to be encoded, from pcm_offset
  int64_t pcm_offset;
  int64_t pcm_written;       // frames given to the AAC encoder
  int64_t audio_end_us;      // audio samples from here on are dropped
  ssize_t audio_track;

  // Until the muxer starts: the tracks' formats, and samples made.
  AMediaFormat* video_format;
  AMediaFormat* audio_format;
  sample* pending;
  int pending_count, pending_capacity;

  // Worker only.
  int64_t last_pts, last_delta;
  bool has_frame;
  int32_t frames_written;

  char error[256];
};

static int64_t ticks_to_ns(const vep_config* c, int64_t pts) {
  return pts * 1000000000LL / c->timescale;
}

static void set_error(vep_encoder* e, const char* message) {
  snprintf(e->error, sizeof(e->error), "%s", message);
}

// Calls back unless the encoder was abandoned. The check and the call are
// one step under the lock, so destroy cannot slip between them.
static void notify(vep_encoder* e, int32_t event, int32_t code,
                   int64_t value) {
  pthread_mutex_lock(&e->notify_lock);
  if (!e->abandoned) e->callback(e->user, event, code, value);
  pthread_mutex_unlock(&e->notify_lock);
}

// ---- EGL / GLES ---------------------------------------------------------------

static const char* kVertex =
    "attribute vec2 position;\n"
    "attribute vec2 coord;\n"
    "varying vec2 uv;\n"
    "void main() { uv = coord; gl_Position = vec4(position, 0.0, 1.0); }\n";

static const char* kFragment =
    "precision mediump float;\n"
    "varying vec2 uv;\n"
    "uniform sampler2D frame;\n"
    "void main() { gl_FragColor = texture2D(frame, uv); }\n";

// x, y, u, v. Row 0 of the RGBA frame is the top of the picture, so the
// top of the screen samples v = 0. With padding, u and v run past 1 and
// the texture's clamp repeats the frame's last column and row.
static void set_quad(vep_encoder* e) {
  GLfloat u = (GLfloat)e->out_width / (GLfloat)e->config.width;
  GLfloat v = (GLfloat)e->out_height / (GLfloat)e->config.height;
  const GLfloat quad[16] = {
      -1.f, -1.f, 0.f, v,    //
      1.f,  -1.f, u,   v,    //
      -1.f, 1.f,  0.f, 0.f,  //
      1.f,  1.f,  u,   0.f,  //
  };
  memcpy(e->quad, quad, sizeof(quad));
}

static GLuint compile(GLenum type, const char* source) {
  GLuint shader = glCreateShader(type);
  glShaderSource(shader, 1, &source, NULL);
  glCompileShader(shader);
  GLint ok = 0;
  glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
  if (!ok) {
    glDeleteShader(shader);
    return 0;
  }
  return shader;
}

static bool egl_setup(vep_encoder* e) {
  e->display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
  if (e->display == EGL_NO_DISPLAY || !eglInitialize(e->display, NULL, NULL)) {
    return false;
  }
  const EGLint attributes[] = {
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RECORDABLE_ANDROID, 1,
      EGL_NONE,
  };
  EGLConfig config;
  EGLint count = 0;
  if (!eglChooseConfig(e->display, attributes, &config, 1, &count) ||
      count < 1) {
    return false;
  }
  const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2,
                                       EGL_NONE};
  e->context =
      eglCreateContext(e->display, config, EGL_NO_CONTEXT, context_attributes);
  if (e->context == EGL_NO_CONTEXT) return false;
  e->surface = eglCreateWindowSurface(e->display, config, e->window, NULL);
  if (e->surface == EGL_NO_SURFACE) return false;
  if (!eglMakeCurrent(e->display, e->surface, e->surface, e->context)) {
    return false;
  }

  GLuint vertex = compile(GL_VERTEX_SHADER, kVertex);
  GLuint fragment = compile(GL_FRAGMENT_SHADER, kFragment);
  if (vertex == 0 || fragment == 0) return false;
  e->program = glCreateProgram();
  glAttachShader(e->program, vertex);
  glAttachShader(e->program, fragment);
  glBindAttribLocation(e->program, 0, "position");
  glBindAttribLocation(e->program, 1, "coord");
  glLinkProgram(e->program);
  glDeleteShader(vertex);
  glDeleteShader(fragment);
  GLint linked = 0;
  glGetProgramiv(e->program, GL_LINK_STATUS, &linked);
  if (!linked) return false;
  glUseProgram(e->program);
  glUniform1i(glGetUniformLocation(e->program, "frame"), 0);
  set_quad(e);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat), e->quad);
  glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat),
                        e->quad + 2);
  glEnableVertexAttribArray(0);
  glEnableVertexAttribArray(1);

  glGenTextures(1, &e->texture);
  glActiveTexture(GL_TEXTURE0);
  glBindTexture(GL_TEXTURE_2D, e->texture);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, e->config.width, e->config.height,
               0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  glViewport(0, 0, e->out_width, e->out_height);
  return glGetError() == GL_NO_ERROR;
}

static void egl_teardown(vep_encoder* e) {
  if (e->display == EGL_NO_DISPLAY) return;
  eglMakeCurrent(e->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  if (e->surface != EGL_NO_SURFACE) eglDestroySurface(e->display, e->surface);
  if (e->context != EGL_NO_CONTEXT) eglDestroyContext(e->display, e->context);
  eglReleaseThread();
  e->display = EGL_NO_DISPLAY;
  e->surface = EGL_NO_SURFACE;
  e->context = EGL_NO_CONTEXT;
}

// Draws the texture onto the encoder's Surface shown at pts.
static bool draw(vep_encoder* e, int64_t pts) {
  glClear(GL_COLOR_BUFFER_BIT);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  PFNEGLPRESENTATIONTIMEANDROIDPROC presentation_time =
      (PFNEGLPRESENTATIONTIMEANDROIDPROC)eglGetProcAddress(
          "eglPresentationTimeANDROID");
  if (presentation_time == NULL) return false;
  presentation_time(e->display, e->surface, ticks_to_ns(&e->config, pts));
  return eglSwapBuffers(e->display, e->surface) == EGL_TRUE;
}

// ---- Codec / muxer ----------------------------------------------------------

static bool write_sample(vep_encoder* e, bool audio, const uint8_t* data,
                         const AMediaCodecBufferInfo* info) {
  ssize_t track = audio ? e->audio_track : e->track;
  if (AMediaMuxer_writeSampleData(e->muxer, track, data, info) != AMEDIA_OK) {
    set_error(e, "cannot write to the file");
    return false;
  }
  return true;
}

// Starts the muxer once every track knows its format (or, with force,
// with the tracks that do), then writes what waited. Returns false on
// failure; true also while it still waits.
static bool try_start(vep_encoder* e, bool force) {
  if (e->muxing) return true;
  bool audio = e->audio_mode != AUDIO_NONE;
  if (e->video_format == NULL || (audio && e->audio_format == NULL && !force)) {
    if (force) set_error(e, "the video has no format");
    return !force;
  }
  e->track = AMediaMuxer_addTrack(e->muxer, e->video_format);
  bool ok = e->track >= 0;
  if (ok && e->audio_format != NULL) {
    e->audio_track = AMediaMuxer_addTrack(e->muxer, e->audio_format);
    ok = e->audio_track >= 0;
  }
  if (!ok || AMediaMuxer_start(e->muxer) != AMEDIA_OK) {
    set_error(e, "cannot start the muxer");
    return false;
  }
  e->muxing = true;
  for (int i = 0; i < e->pending_count; i++) {
    sample* s = &e->pending[i];
    if (ok && (!s->audio || e->audio_track >= 0)) {
      ok = write_sample(e, s->audio, s->data, &s->info);
    }
    free(s->data);
  }
  e->pending_count = 0;
  return ok;
}

// Writes an encoded sample, or keeps a copy until the muxer starts.
static bool emit(vep_encoder* e, bool audio, const uint8_t* data,
                 const AMediaCodecBufferInfo* info) {
  // The AAC encoder's priming delays its output: the packets it makes
  // from the last input start after the end of the video.
  if (audio && info->presentationTimeUs >= e->audio_end_us) return true;
  if (e->muxing) return write_sample(e, audio, data, info);
  if (e->pending_count == e->pending_capacity) {
    int capacity = e->pending_capacity > 0 ? e->pending_capacity * 2 : 64;
    sample* grown = realloc(e->pending, (size_t)capacity * sizeof(sample));
    if (grown == NULL) {
      set_error(e, "out of memory");
      return false;
    }
    e->pending = grown;
    e->pending_capacity = capacity;
  }
  uint8_t* copy = malloc(info->size > 0 ? (size_t)info->size : 1);
  if (copy == NULL) {
    set_error(e, "out of memory");
    return false;
  }
  memcpy(copy, data + info->offset, (size_t)info->size);
  sample* s = &e->pending[e->pending_count++];
  s->audio = audio;
  s->data = copy;
  s->info = *info;
  s->info.offset = 0;
  return true;
}

// Moves what codec produced into the file (or the queue). With end,
// waits (bounded) for the end of stream. Returns false on failure.
static bool drain_codec(vep_encoder* e, AMediaCodec* codec, bool audio,
                        bool end) {
  int idle = 0;
  while (true) {
    AMediaCodecBufferInfo info;
    ssize_t index =
        AMediaCodec_dequeueOutputBuffer(codec, &info, end ? 10000 : 0);
    if (index == AMEDIACODEC_INFO_TRY_AGAIN_LATER) {
      if (!end) return true;
      if (++idle > 500) {  // 5 s without output
        set_error(e, "encoder stalled at the end of the stream");
        return false;
      }
      continue;
    }
    idle = 0;
    if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
      AMediaFormat* format = AMediaCodec_getOutputFormat(codec);
      AMediaFormat** slot = audio ? &e->audio_format : &e->video_format;
      if (*slot == NULL && !e->muxing) {
        *slot = format;
        if (!try_start(e, false)) return false;
      } else {
        if (audio && *slot != NULL) {
          // The format made at open must say what the encoder says.
          void *mine = NULL, *theirs = NULL;
          size_t mine_size = 0, theirs_size = 0;
          AMediaFormat_getBuffer(*slot, "csd-0", &mine, &mine_size);
          AMediaFormat_getBuffer(format, "csd-0", &theirs, &theirs_size);
          if (theirs != NULL && (mine_size != theirs_size ||
                                 memcmp(mine, theirs, mine_size) != 0)) {
            set_error(e, "the AAC encoder's config differs from the track's");
            AMediaFormat_delete(format);
            return false;
          }
        }
        AMediaFormat_delete(format);
      }
      continue;
    }
    if (index < 0) continue;  // buffers changed, or other info
    size_t capacity = 0;
    uint8_t* data = AMediaCodec_getOutputBuffer(codec, index, &capacity);
    bool config = (info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG) != 0;
    if (!config && info.size > 0 && data != NULL) {
      if (!emit(e, audio, data, &info)) {
        AMediaCodec_releaseOutputBuffer(codec, index, false);
        return false;
      }
    }
    AMediaCodec_releaseOutputBuffer(codec, index, false);
    if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) return true;
  }
}

static bool drain(vep_encoder* e, bool end) {
  return drain_codec(e, e->codec, false, end);
}

// ---- Audio ------------------------------------------------------------------

static bool pcm_push(pcm_buffer* b, const int16_t* src, int64_t frames,
                     int32_t channels) {
  if (b->length + frames > b->capacity) {
    int64_t capacity = b->capacity > 0 ? b->capacity : 8192;
    while (capacity < b->length + frames) capacity *= 2;
    int16_t* grown =
        realloc(b->data, (size_t)capacity * (size_t)channels * sizeof(int16_t));
    if (grown == NULL) return false;
    b->data = grown;
    b->capacity = capacity;
  }
  if (src != NULL) {
    memcpy(b->data + b->length * channels, src,
           (size_t)frames * (size_t)channels * sizeof(int16_t));
  } else {
    memset(b->data + b->length * channels, 0,
           (size_t)frames * (size_t)channels * sizeof(int16_t));
  }
  b->length += frames;
  return true;
}

// Adds PCM to what waits to be encoded (src NULL: silence).
static bool pcm_queue(vep_encoder* e, const int16_t* src, int64_t frames) {
  if (e->pcm_offset > 0) {  // drop what was encoded
    int64_t left = e->pcm.length - e->pcm_offset;
    memmove(e->pcm.data, e->pcm.data + e->pcm_offset * e->audio_channels,
            (size_t)left * (size_t)e->audio_channels * sizeof(int16_t));
    e->pcm.length = left;
    e->pcm_offset = 0;
  }
  if (!pcm_push(&e->pcm, src, frames, e->audio_channels)) {
    set_error(e, "out of memory");
    return false;
  }
  return true;
}

// Audio frames before us microseconds, rounded up.
static int64_t frames_before(vep_encoder* e, int64_t us) {
  return (us * e->audio_rate + 999999) / 1000000;
}

static AMediaCodec* create_aac(int32_t rate, int32_t channels,
                               int64_t bitrate) {
  AMediaCodec* codec = AMediaCodec_createEncoderByType("audio/mp4a-latm");
  if (codec == NULL) return NULL;
  AMediaFormat* format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, "audio/mp4a-latm");
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, rate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, channels);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, (int32_t)bitrate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_AAC_PROFILE, 2);  // LC
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 16384);
  media_status_t status = AMediaCodec_configure(
      codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
  AMediaFormat_delete(format);
  if (status != AMEDIA_OK || AMediaCodec_start(codec) != AMEDIA_OK) {
    AMediaCodec_delete(codec);
    return NULL;
  }
  return codec;
}

// The track format of AAC-LC at rate and channels, with its
// AudioSpecificConfig, so the muxer can start before the encoder's first
// output. NULL for a rate AAC has no index for (then the encoder's own
// format is waited for).
static AMediaFormat* aac_track_format(int32_t rate, int32_t channels) {
  int index = vep_aac_rate_index(rate);
  if (index < 0) return NULL;
  // 5 bits object type (2: LC), 4 bits rate index, 4 bits channels.
  uint8_t config[2] = {(uint8_t)((2 << 3) | (index >> 1)),
                       (uint8_t)(((index & 1) << 7) | (channels << 3))};
  AMediaFormat* format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, "audio/mp4a-latm");
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, rate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, channels);
  AMediaFormat_setBuffer(format, "csd-0", config, sizeof(config));
  return format;
}

// A free input buffer of codec, draining output while there is none.
static ssize_t audio_input(vep_encoder* e, AMediaCodec* codec) {
  for (int tries = 0; tries < 500; tries++) {  // 5 s
    ssize_t index = AMediaCodec_dequeueInputBuffer(codec, 10000);
    if (index >= 0) return index;
    if (!drain_codec(e, e->audio_codec, true, false)) return -1;
  }
  set_error(e, "the audio encoder stalled");
  return -1;
}

// Encodes the waiting PCM up to frame limit.
static bool encode_pcm(vep_encoder* e, int64_t limit) {
  int64_t frame_bytes = (int64_t)e->audio_channels * 2;
  while (e->pcm_written < limit && e->pcm_offset < e->pcm.length) {
    ssize_t index = audio_input(e, e->audio_codec);
    if (index < 0) return false;
    size_t capacity = 0;
    uint8_t* buffer =
        AMediaCodec_getInputBuffer(e->audio_codec, index, &capacity);
    int64_t frames = e->pcm.length - e->pcm_offset;
    if (frames > limit - e->pcm_written) frames = limit - e->pcm_written;
    if (frames > (int64_t)capacity / frame_bytes) {
      frames = (int64_t)capacity / frame_bytes;
    }
    if (buffer == NULL || frames <= 0) {
      set_error(e, "the audio encoder has no input buffer");
      return false;
    }
    memcpy(buffer, e->pcm.data + e->pcm_offset * e->audio_channels,
           (size_t)(frames * frame_bytes));
    uint64_t pts = (uint64_t)(e->pcm_written * 1000000 / e->audio_rate);
    if (AMediaCodec_queueInputBuffer(e->audio_codec, index, 0,
                                     (size_t)(frames * frame_bytes), pts,
                                     0) != AMEDIA_OK) {
      set_error(e, "cannot encode the audio");
      return false;
    }
    e->pcm_offset += frames;
    e->pcm_written += frames;
    if (!drain_codec(e, e->audio_codec, true, false)) return false;
  }
  return true;
}

// Decodes the file until frame limit is reached (encoded or waiting).
static bool decode_until(vep_encoder* e, int64_t limit) {
  int idle = 0;
  while (!e->decoder_done &&
         e->pcm_written + (e->pcm.length - e->pcm_offset) < limit) {
    bool progress = false;
    if (!e->extractor_done) {
      ssize_t index = AMediaCodec_dequeueInputBuffer(e->decoder, 0);
      if (index >= 0) {
        size_t capacity = 0;
        uint8_t* buffer =
            AMediaCodec_getInputBuffer(e->decoder, index, &capacity);
        ssize_t size = AMediaExtractor_readSampleData(e->extractor, buffer,
                                                      capacity);
        if (size < 0) {
          AMediaCodec_queueInputBuffer(e->decoder, index, 0, 0, 0,
                                       AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
          e->extractor_done = true;
        } else {
          int64_t time = AMediaExtractor_getSampleTime(e->extractor);
          AMediaCodec_queueInputBuffer(e->decoder, index, 0, (size_t)size,
                                       (uint64_t)(time > 0 ? time : 0), 0);
          AMediaExtractor_advance(e->extractor);
        }
        progress = true;
      }
    }
    AMediaCodecBufferInfo info;
    ssize_t index =
        AMediaCodec_dequeueOutputBuffer(e->decoder, &info, progress ? 0 : 10000);
    if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
      AMediaFormat* format = AMediaCodec_getOutputFormat(e->decoder);
      int32_t rate = 0, channels = 0, encoding = 2;
      AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, &rate);
      AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &channels);
      AMediaFormat_getInt32(format, "pcm-encoding", &encoding);
      AMediaFormat_delete(format);
      if (rate != e->audio_rate || channels != e->audio_channels ||
          encoding != 2) {
        set_error(e, "the audio file decodes to an unexpected format");
        return false;
      }
      progress = true;
    } else if (index >= 0) {
      size_t capacity = 0;
      uint8_t* data = AMediaCodec_getOutputBuffer(e->decoder, index, &capacity);
      int64_t frames = info.size / (e->audio_channels * 2);
      bool ok = data == NULL || frames == 0 ||
                pcm_queue(e, (const int16_t*)(data + info.offset), frames);
      AMediaCodec_releaseOutputBuffer(e->decoder, index, false);
      if (!ok) return false;
      if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) {
        e->decoder_done = true;
      }
      progress = true;
    }
    if (progress) {
      idle = 0;
    } else if (++idle > 500) {
      set_error(e, "the audio decoder stalled");
      return false;
    }
  }
  return true;
}

// Copies the file's samples that start before us microseconds.
static bool copy_until(vep_encoder* e, int64_t us) {
  enum { kSampleCapacity = 1 << 16 };  // AAC packets are a few KB
  uint8_t local[kSampleCapacity];
  while (!e->extractor_done) {
    int64_t time = AMediaExtractor_getSampleTime(e->extractor);
    if (time < 0) {
      e->extractor_done = true;
      break;
    }
    if (time >= us) break;
    ssize_t size =
        AMediaExtractor_readSampleData(e->extractor, local, kSampleCapacity);
    if (size < 0) {
      set_error(e, "cannot read the audio file");
      return false;
    }
    AMediaCodecBufferInfo info = {
        .offset = 0, .size = (int32_t)size, .presentationTimeUs = time,
        .flags = 0};
    if (!emit(e, true, local, &info)) return false;
    AMediaExtractor_advance(e->extractor);
  }
  return true;
}

// Writes the audio that starts before us microseconds.
static bool pump_audio(vep_encoder* e, int64_t us) {
  switch (e->audio_mode) {
    case AUDIO_COPY:
      return copy_until(e, us);
    case AUDIO_DECODE:
      if (!decode_until(e, frames_before(e, us))) return false;
      return encode_pcm(e, frames_before(e, us));
    case AUDIO_PCM:
      return encode_pcm(e, frames_before(e, us));
    default:
      return true;
  }
}

// Writes the audio up to us microseconds and ends the track.
static bool end_audio(vep_encoder* e, int64_t us) {
  if (e->audio_mode == AUDIO_COPY) return copy_until(e, us);
  int64_t limit = frames_before(e, us);
  if (e->audio_mode == AUDIO_DECODE && !decode_until(e, limit)) return false;
  // No audio at all: a silent track as long as the video, a second at
  // a time.
  if (e->pcm_written == 0 && e->pcm.length == e->pcm_offset) {
    while (e->pcm_written < limit) {
      int64_t frames = limit - e->pcm_written;
      if (frames > e->audio_rate) frames = e->audio_rate;
      if (!pcm_queue(e, NULL, frames) || !encode_pcm(e, limit)) return false;
    }
  }
  if (!encode_pcm(e, limit)) return false;
  ssize_t index = audio_input(e, e->audio_codec);
  if (index < 0) return false;
  uint64_t pts = (uint64_t)(e->pcm_written * 1000000 / e->audio_rate);
  if (AMediaCodec_queueInputBuffer(e->audio_codec, index, 0, 0, pts,
                                   AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) !=
      AMEDIA_OK) {
    set_error(e, "cannot end the audio");
    return false;
  }
  return drain_codec(e, e->audio_codec, true, true);
}

// Opens audio_path: AAC is copied, anything else decoded to PCM and
// encoded to AAC.
static int32_t open_audio_file(vep_encoder* e) {
  e->audio_fd = open(e->audio_path, O_RDONLY);
  if (e->audio_fd < 0) {
    set_error(e, strerror(errno));
    return VEP_E_IO;
  }
  struct stat info;
  if (fstat(e->audio_fd, &info) != 0) {
    set_error(e, strerror(errno));
    return VEP_E_IO;
  }
  e->extractor = AMediaExtractor_new();
  if (e->extractor == NULL ||
      AMediaExtractor_setDataSourceFd(e->extractor, e->audio_fd, 0,
                                      info.st_size) != AMEDIA_OK) {
    set_error(e, "cannot read the audio file");
    return VEP_E_ARGUMENT;
  }
  size_t tracks = AMediaExtractor_getTrackCount(e->extractor);
  for (size_t i = 0; i < tracks; i++) {
    AMediaFormat* format = AMediaExtractor_getTrackFormat(e->extractor, i);
    const char* mime = NULL;
    AMediaFormat_getString(format, AMEDIAFORMAT_KEY_MIME, &mime);
    if (mime == NULL || strncmp(mime, "audio/", 6) != 0) {
      AMediaFormat_delete(format);
      continue;
    }
    AMediaExtractor_selectTrack(e->extractor, i);
    if (strcmp(mime, "audio/mp4a-latm") == 0) {
      e->audio_mode = AUDIO_COPY;
      e->audio_format = format;  // added to the muxer as is
      return VEP_OK;
    }
    AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE,
                          &e->audio_rate);
    AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT,
                          &e->audio_channels);
    if (e->audio_channels < 1 || e->audio_channels > 2) {
      AMediaFormat_delete(format);
      set_error(e, "audio with more than 2 channels is not supported");
      return VEP_E_UNSUPPORTED;
    }
    e->decoder = AMediaCodec_createDecoderByType(mime);
    media_status_t status =
        e->decoder == NULL
            ? AMEDIA_ERROR_UNSUPPORTED
            : AMediaCodec_configure(e->decoder, format, NULL, NULL, 0);
    AMediaFormat_delete(format);
    if (status != AMEDIA_OK || AMediaCodec_start(e->decoder) != AMEDIA_OK) {
      set_error(e, "no decoder for the audio file");
      return VEP_E_UNSUPPORTED;
    }
    e->audio_codec = create_aac(e->audio_rate, e->audio_channels, 128000);
    if (e->audio_codec == NULL) {
      set_error(e, "the AAC encoder refused the audio file's format");
      return VEP_E_UNSUPPORTED;
    }
    e->audio_mode = AUDIO_DECODE;
    e->audio_format = aac_track_format(e->audio_rate, e->audio_channels);
    return VEP_OK;
  }
  set_error(e, "the file has no audio track");
  return VEP_E_ARGUMENT;
}

static void release_media(vep_encoder* e, bool stop_muxer) {
  egl_teardown(e);
  if (e->codec != NULL) {
    AMediaCodec_stop(e->codec);
    AMediaCodec_delete(e->codec);
    e->codec = NULL;
  }
  if (e->window != NULL) {
    ANativeWindow_release(e->window);
    e->window = NULL;
  }
  if (e->audio_codec != NULL) {
    AMediaCodec_stop(e->audio_codec);
    AMediaCodec_delete(e->audio_codec);
    e->audio_codec = NULL;
  }
  if (e->decoder != NULL) {
    AMediaCodec_stop(e->decoder);
    AMediaCodec_delete(e->decoder);
    e->decoder = NULL;
  }
  if (e->extractor != NULL) {
    AMediaExtractor_delete(e->extractor);
    e->extractor = NULL;
  }
  if (e->audio_fd >= 0) {
    close(e->audio_fd);
    e->audio_fd = -1;
  }
  if (e->video_format != NULL) {
    AMediaFormat_delete(e->video_format);
    e->video_format = NULL;
  }
  if (e->audio_format != NULL) {
    AMediaFormat_delete(e->audio_format);
    e->audio_format = NULL;
  }
  for (int i = 0; i < e->pending_count; i++) free(e->pending[i].data);
  e->pending_count = 0;
  if (e->muxer != NULL) {
    if (stop_muxer && e->muxing) AMediaMuxer_stop(e->muxer);
    AMediaMuxer_delete(e->muxer);
    e->muxer = NULL;
  }
  if (e->fd >= 0) {
    close(e->fd);
    e->fd = -1;
  }
}

// Creates the codec configured for width x height, or NULL if refused.
static AMediaCodec* create_codec(const vep_config* c, const char* mime,
                                 int32_t profile, int32_t width,
                                 int32_t height) {
  AMediaCodec* codec = AMediaCodec_createEncoderByType(mime);
  if (codec == NULL) return NULL;
  AMediaFormat* format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, mime);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_COLOR_FORMAT,
                        0x7F000789);  // COLOR_FormatSurface
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, (int32_t)c->bitrate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_FRAME_RATE, c->frame_rate);
  AMediaFormat_setFloat(format, AMEDIAFORMAT_KEY_I_FRAME_INTERVAL,
                        c->keyframe_interval_ms / 1000.0f);
  AMediaFormat_setInt32(format, "bitrate-mode", 1);  // VBR
  AMediaFormat_setInt32(format, "profile", profile);
  // BT.709 / BT.601 (NTSC), limited range, SDR video transfer.
  AMediaFormat_setInt32(format, "color-standard",
                        c->color == VEP_COLOR_BT601 ? 4 : 1);
  AMediaFormat_setInt32(format, "color-range", 2);
  AMediaFormat_setInt32(format, "color-transfer", 3);
  media_status_t status = AMediaCodec_configure(
      codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
  AMediaFormat_delete(format);
  if (status != AMEDIA_OK) {
    AMediaCodec_delete(codec);
    return NULL;
  }
  return codec;
}

static int32_t align16(int32_t value) { return (value + 15) & ~15; }

static int32_t configure(vep_encoder* e) {
  const vep_config* c = &e->config;
  if (c->container != VEP_CONTAINER_MP4) {
    set_error(e, "Android writes MP4 only");
    return VEP_E_UNSUPPORTED;
  }
  if (c->alpha) {
    set_error(e, "video with alpha is Apple only");
    return VEP_E_UNSUPPORTED;
  }
  const char* mime = c->codec == VEP_CODEC_HEVC ? "video/hevc" : "video/avc";
  int32_t profile;
  if (c->codec == VEP_CODEC_HEVC) {
    if (c->profile == VEP_PROFILE_BASELINE) {
      set_error(e, "HEVC has no baseline profile");
      return VEP_E_UNSUPPORTED;
    }
    profile = 1;  // HEVCProfileMain
  } else {
    profile = c->profile == VEP_PROFILE_BASELINE ? 1   // AVCProfileBaseline
              : c->profile == VEP_PROFILE_MAIN   ? 2   // AVCProfileMain
                                                 : 8;  // AVCProfileHigh
  }

  // Some encoders refuse sizes that are not multiples of 16: then pad
  // the picture up to 16 (never scale it), and report the real size.
  e->out_width = c->width;
  e->out_height = c->height;
  if (!(c->flags & VEP_FLAG_FORCE_ALIGN)) {
    e->codec = create_codec(c, mime, profile, c->width, c->height);
  }
  if (e->codec == NULL &&
      (align16(c->width) != c->width || align16(c->height) != c->height ||
       (c->flags & VEP_FLAG_FORCE_ALIGN))) {
    e->out_width = align16(c->width);
    e->out_height = align16(c->height);
    e->codec = create_codec(c, mime, profile, e->out_width, e->out_height);
  }
  if (e->codec == NULL) {
    set_error(e, "the encoder refused these settings (codec, size, profile)");
    return VEP_E_UNSUPPORTED;
  }
  if (__builtin_available(android 26, *)) {
    if (AMediaCodec_createInputSurface(e->codec, &e->window) != AMEDIA_OK) {
      set_error(e, "cannot create the encoder's input surface");
      return VEP_E_ENCODER;
    }
  } else {
    set_error(e, "input surfaces need Android 8.0 (API 26)");
    return VEP_E_UNSUPPORTED;
  }
  if (AMediaCodec_start(e->codec) != AMEDIA_OK) {
    set_error(e, "cannot start the encoder");
    return VEP_E_ENCODER;
  }
  if (!egl_setup(e)) {
    set_error(e, "cannot set up EGL on the encoder's surface");
    return VEP_E_ENCODER;
  }
  if (c->audio_sample_rate > 0) {
    e->audio_rate = c->audio_sample_rate;
    e->audio_channels = c->audio_channels;
    e->audio_codec = create_aac(e->audio_rate, e->audio_channels,
                                c->audio_bitrate);
    if (e->audio_codec == NULL) {
      set_error(e, "the AAC encoder refused these audio settings");
      return VEP_E_UNSUPPORTED;
    }
    e->audio_mode = AUDIO_PCM;
    e->audio_format = aac_track_format(e->audio_rate, e->audio_channels);
  } else if (e->audio_path != NULL) {
    int32_t code = open_audio_file(e);
    if (code != VEP_OK) return code;
  }
  // Everything was accepted: only now replace the file at path, so a
  // refused open leaves it alone.
  e->fd = open(e->path, O_CREAT | O_TRUNC | O_RDWR, 0644);
  if (e->fd < 0) {
    set_error(e, strerror(errno));
    return VEP_E_IO;
  }
  e->created = true;
  e->muxer = AMediaMuxer_new(e->fd, AMEDIAMUXER_OUTPUT_FORMAT_MPEG_4);
  if (e->muxer == NULL) {
    set_error(e, "cannot create the muxer");
    return VEP_E_IO;
  }
  return VEP_OK;
}

// ---- Worker -------------------------------------------------------------------

static void give_back_slot(vep_encoder* e, int slot) {
  pthread_mutex_lock(&e->lock);
  e->free_slots[e->free_count++] = slot;
  pthread_mutex_unlock(&e->lock);
}

// Worker only. Reports a terminal event exactly once.
static void terminate(vep_encoder* e, int32_t event, int32_t code) {
  if (atomic_load(&e->state) == STATE_DONE) return;
  atomic_store(&e->state, STATE_DONE);
  release_media(e, event == VEP_EVENT_FINISHED);
  if (event != VEP_EVENT_FINISHED) unlink(e->path);
  pthread_mutex_lock(&e->lock);
  e->terminal = true;
  pthread_mutex_unlock(&e->lock);
  notify(e, event, code, 0);
}

static void fail(vep_encoder* e, int32_t code) {
  terminate(e, VEP_EVENT_FAILED, code);
}

static void write_frame(vep_encoder* e, int slot, int64_t pts) {
  glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, e->config.width, e->config.height,
                  GL_RGBA, GL_UNSIGNED_BYTE, e->slots[slot]);
  // glTexSubImage2D has copied the pixels: the slot is free again.
  give_back_slot(e, slot);
  if (atomic_load(&e->state) != STATE_DONE) {
    notify(e, VEP_EVENT_SLOT_FREE, VEP_OK, vep_encoder_free_slots(e));
  }
  if (e->config.test_fail_frame > 0 &&
      ++e->frames_written == e->config.test_fail_frame) {
    set_error(e, "failure forced by test_fail_frame");
    fail(e, VEP_E_ENCODER);
    return;
  }
  if (!drain(e, false) || !draw(e, pts) || !drain(e, false)) {
    if (e->error[0] == 0) set_error(e, "cannot draw the frame");
    fail(e, VEP_E_ENCODER);
    return;
  }
  e->last_delta = e->has_frame ? pts - e->last_pts : 0;
  e->last_pts = pts;
  e->has_frame = true;
  // Audio follows the video, never past it: the end may cut it.
  if (!pump_audio(e, ticks_to_ns(&e->config, pts) / 1000)) {
    fail(e, VEP_E_ENCODER);
  }
}

static void finish_at(vep_encoder* e, int64_t end_pts) {
  if (!e->has_frame) {
    set_error(e, "no frames were written");
    fail(e, VEP_E_ARGUMENT);
    return;
  }
  int64_t end = end_pts > e->last_pts
                    ? end_pts
                    : e->last_pts + vep_frame_ticks(&e->config);
  // The muxer gives the last frame the length of the gap before it. To
  // hold it until `end`, draw it again halfway through the remaining
  // time: both copies then last half of it. The texture still holds it.
  int64_t gap = end - e->last_pts;
  if (gap != e->last_delta && gap >= 2) {
    int64_t pts = e->last_pts + gap / 2;
    if (!draw(e, pts) || !drain(e, false)) {
      set_error(e, "cannot draw the last frame again");
      fail(e, VEP_E_ENCODER);
      return;
    }
    e->last_pts = pts;
  }
  if (__builtin_available(android 26, *)) {
    if (AMediaCodec_signalEndOfInputStream(e->codec) != AMEDIA_OK) {
      set_error(e, "cannot end the stream");
      fail(e, VEP_E_ENCODER);
      return;
    }
  }
  if (!drain(e, true)) {
    fail(e, VEP_E_ENCODER);
    return;
  }
  e->audio_end_us = ticks_to_ns(&e->config, end) / 1000;
  if (e->audio_mode != AUDIO_NONE && !end_audio(e, e->audio_end_us)) {
    fail(e, VEP_E_ENCODER);
    return;
  }
  if (!try_start(e, true)) {
    fail(e, VEP_E_ENCODER);
    return;
  }
  // MediaMuxer writes the index (moov) on stop: a full disk shows here,
  // and must not be reported as a finished file.
  media_status_t stopped = AMediaMuxer_stop(e->muxer);
  e->muxing = false;
  if (stopped != AMEDIA_OK) {
    set_error(e, "cannot finish the file (is the disk full?)");
    fail(e, VEP_E_IO);
    return;
  }
  terminate(e, VEP_EVENT_FINISHED, VEP_OK);
}

static void encoder_free(vep_encoder* e) {
  for (int i = 0; i < e->config.slots; i++) vep_buffer_free(e->slots[i]);
  free(e->slots);
  free(e->free_slots);
  free(e->jobs.items);
  free(e->path);
  free(e->audio_path);
  free(e->pcm_in.data);
  free(e->pcm.data);
  free(e->pending);
  pthread_mutex_destroy(&e->lock);
  pthread_mutex_destroy(&e->notify_lock);
  pthread_cond_destroy(&e->wake);
  pthread_cond_destroy(&e->opened);
  free(e);
}

static void* worker_main(void* argument) {
  vep_encoder* e = argument;
  int32_t code = configure(e);
  if (code != VEP_OK) {
    release_media(e, false);
    // Only a file this open created or truncated; never one it refused
    // to touch.
    if (e->created) unlink(e->path);
  }
  pthread_mutex_lock(&e->lock);
  e->open_code = code;
  e->open_done = true;
  pthread_cond_signal(&e->opened);
  pthread_mutex_unlock(&e->lock);
  if (code != VEP_OK) return NULL;  // vep_encoder_open joins and frees

  while (atomic_load(&e->state) != STATE_DONE) {
    pthread_mutex_lock(&e->lock);
    while (e->jobs.count == 0 && e->pcm_in.length == 0) {
      pthread_cond_wait(&e->wake, &e->lock);
    }
    // PCM first: it was given before any job that is queued now.
    bool got_pcm = e->pcm_in.length > 0;
    bool pcm_ok = !got_pcm || pcm_queue(e, e->pcm_in.data, e->pcm_in.length);
    e->pcm_in.length = 0;
    job next = {0};
    if (e->jobs.count > 0) {
      next = e->jobs.items[e->jobs.head];
      e->jobs.head = (e->jobs.head + 1) % e->jobs.capacity;
      e->jobs.count--;
    }
    pthread_mutex_unlock(&e->lock);

    int state = atomic_load(&e->state);
    if (got_pcm && (state == STATE_OPEN || state == STATE_FINISHING)) {
      int64_t us = e->has_frame ? ticks_to_ns(&e->config, e->last_pts) / 1000
                                : 0;
      if (!pcm_ok || !pump_audio(e, us)) fail(e, VEP_E_ENCODER);
    }
    state = atomic_load(&e->state);
    switch (next.type) {
      case JOB_FRAME:
        if (state == STATE_OPEN || state == STATE_FINISHING) {
          write_frame(e, next.slot, next.pts);
        } else {
          give_back_slot(e, next.slot);
        }
        break;
      case JOB_FINISH:
        if (state == STATE_FINISHING) finish_at(e, next.pts);
        break;
      case JOB_CANCEL:
        terminate(e, VEP_EVENT_CANCELLED, VEP_OK);
        break;
    }
  }

  pthread_mutex_lock(&e->lock);
  bool worker_frees = e->worker_frees;
  pthread_mutex_unlock(&e->lock);
  if (worker_frees) encoder_free(e);
  return NULL;
}

// Queues a job; the caller holds the lock. The ring holds every slot plus
// a finish and a cancel, so it never overflows.
static void push_locked(vep_encoder* e, job item) {
  if (e->jobs.count < e->jobs.capacity) {
    int tail = (e->jobs.head + e->jobs.count) % e->jobs.capacity;
    e->jobs.items[tail] = item;
    e->jobs.count++;
    pthread_cond_signal(&e->wake);
  }
}

static void push(vep_encoder* e, job item) {
  pthread_mutex_lock(&e->lock);
  push_locked(e, item);
  pthread_mutex_unlock(&e->lock);
}

// ---- C ABI ------------------------------------------------------------------

vep_encoder* vep_encoder_open(const char* path, const vep_config* config,
                              const char* audio_path, int64_t user,
                              vep_callback callback, int32_t* out_code,
                              char* out_error, int32_t error_capacity) {
  int32_t code = vep_check_config(config);
  const char* why = "invalid settings";
  if (code == VEP_OK && (path == NULL || callback == NULL)) {
    code = VEP_E_ARGUMENT;
    why = "no path or no callback";
  }
  if (code == VEP_OK && audio_path != NULL && config->audio_sample_rate > 0) {
    code = VEP_E_ARGUMENT;
    why = "an audio file and PCM audio cannot be combined";
  }
  if (code != VEP_OK) {
    if (out_code != NULL) *out_code = code;
    vep_set_message(out_error, error_capacity, why);
    return NULL;
  }

  vep_encoder* e = calloc(1, sizeof(vep_encoder));
  e->config = *config;
  e->user = user;
  e->callback = callback;
  e->path = strdup(path);
  e->audio_path = audio_path != NULL ? strdup(audio_path) : NULL;
  e->fd = -1;
  e->audio_fd = -1;
  e->track = -1;
  e->audio_track = -1;
  e->audio_end_us = INT64_MAX;
  e->display = EGL_NO_DISPLAY;
  e->context = EGL_NO_CONTEXT;
  e->surface = EGL_NO_SURFACE;
  int64_t frame_bytes = (int64_t)config->width * config->height * 4;
  e->slots = calloc(config->slots, sizeof(uint8_t*));
  e->free_slots = calloc(config->slots, sizeof(int));
  bool allocated = true;
  for (int i = 0; i < config->slots; i++) {
    e->slots[i] = vep_buffer_alloc(frame_bytes);
    e->free_slots[i] = config->slots - 1 - i;
    allocated = allocated && e->slots[i] != NULL;
  }
  e->free_count = config->slots;
  e->jobs.capacity = config->slots + 2;
  e->jobs.items = calloc(e->jobs.capacity, sizeof(job));
  atomic_init(&e->state, STATE_OPEN);
  e->abandoned = false;
  pthread_mutex_init(&e->lock, NULL);
  pthread_mutex_init(&e->notify_lock, NULL);
  pthread_cond_init(&e->wake, NULL);
  pthread_cond_init(&e->opened, NULL);

  if (!allocated || pthread_create(&e->worker, NULL, worker_main, e) != 0) {
    encoder_free(e);
    if (out_code != NULL) *out_code = VEP_E_ENCODER;
    vep_set_message(out_error, error_capacity,
                    "cannot allocate frame buffers or start the worker");
    return NULL;
  }
  pthread_mutex_lock(&e->lock);
  while (!e->open_done) pthread_cond_wait(&e->opened, &e->lock);
  code = e->open_code;
  pthread_mutex_unlock(&e->lock);
  if (code != VEP_OK) {
    LOGE("open failed: %s", e->error);
    pthread_join(e->worker, NULL);
    vep_set_message(out_error, error_capacity, e->error);
    encoder_free(e);
    if (out_code != NULL) *out_code = code;
    return NULL;
  }
  if (out_code != NULL) *out_code = VEP_OK;
  vep_set_message(out_error, error_capacity, "");
  return e;
}

int32_t vep_encoder_append(vep_encoder* e, const uint8_t* rgba, int64_t pts) {
  if (e == NULL || rgba == NULL) return VEP_E_ARGUMENT;
  if (atomic_load(&e->state) != STATE_OPEN) return VEP_E_STATE;
  if (pts < 0 || (e->has_queued && pts <= e->last_queued_pts)) {
    return VEP_E_ARGUMENT;
  }
  pthread_mutex_lock(&e->lock);
  if (e->free_count == 0) {
    pthread_mutex_unlock(&e->lock);
    return VEP_E_BUSY;
  }
  int slot = e->free_slots[--e->free_count];
  pthread_mutex_unlock(&e->lock);
  memcpy(e->slots[slot], rgba,
         (size_t)e->config.width * (size_t)e->config.height * 4);
  e->last_queued_pts = pts;
  e->has_queued = true;
  push(e, (job){.type = JOB_FRAME, .slot = slot, .pts = pts});
  return VEP_OK;
}

void vep_encoder_output_size(vep_encoder* e, int32_t* width,
                             int32_t* height) {
  if (width != NULL) *width = e != NULL ? e->out_width : 0;
  if (height != NULL) *height = e != NULL ? e->out_height : 0;
}

int32_t vep_encoder_append_audio(vep_encoder* e, const int16_t* pcm,
                                 int32_t frames) {
  if (e == NULL || (pcm == NULL && frames > 0) || frames < 0) {
    return VEP_E_ARGUMENT;
  }
  if (e->config.audio_sample_rate <= 0) return VEP_E_STATE;
  if (atomic_load(&e->state) != STATE_OPEN) return VEP_E_STATE;
  if (frames == 0) return VEP_OK;
  pthread_mutex_lock(&e->lock);
  bool ok = pcm_push(&e->pcm_in, pcm, frames, e->config.audio_channels);
  if (ok) pthread_cond_signal(&e->wake);
  pthread_mutex_unlock(&e->lock);
  return ok ? VEP_OK : VEP_E_ENCODER;
}

int32_t vep_encoder_free_slots(vep_encoder* e) {
  if (e == NULL) return 0;
  pthread_mutex_lock(&e->lock);
  int free = e->free_count;
  pthread_mutex_unlock(&e->lock);
  return free;
}

int32_t vep_encoder_finish(vep_encoder* e, int64_t end_pts) {
  if (e == NULL) return VEP_E_ARGUMENT;
  int expected = STATE_OPEN;
  if (!atomic_compare_exchange_strong(&e->state, &expected,
                                      STATE_FINISHING)) {
    return VEP_E_STATE;
  }
  push(e, (job){.type = JOB_FINISH, .pts = end_pts});
  return VEP_OK;
}

// Moves an open or finishing encoder to CANCELLING, atomically: a plain
// load-then-store could turn DONE back into CANCELLING, and the worker
// would then delete a file that was just finished. True if this call made
// the move.
static bool begin_cancel(vep_encoder* e) {
  int state = atomic_load(&e->state);
  while (state == STATE_OPEN || state == STATE_FINISHING) {
    if (atomic_compare_exchange_weak(&e->state, &state, STATE_CANCELLING)) {
      return true;
    }
  }
  return false;
}

void vep_encoder_cancel(vep_encoder* e) {
  if (e == NULL) return;
  if (begin_cancel(e)) push(e, (job){.type = JOB_CANCEL});
}

void vep_encoder_destroy(vep_encoder* e) {
  if (e == NULL) return;
  pthread_t worker = e->worker;
  // From here on nobody listens (e.g. the Dart isolate is gone): never
  // call back again.
  pthread_mutex_lock(&e->notify_lock);
  e->abandoned = true;
  pthread_mutex_unlock(&e->notify_lock);
  pthread_mutex_lock(&e->lock);
  bool terminal = e->terminal;
  if (!terminal) {
    // Drop the file if it is still open or finishing; the worker frees
    // the encoder on exit. All of it under the lock: once it is released,
    // e may be freed.
    e->worker_frees = true;
    if (begin_cancel(e)) push_locked(e, (job){.type = JOB_CANCEL});
  }
  pthread_mutex_unlock(&e->lock);
  if (terminal) {
    pthread_join(worker, NULL);
    encoder_free(e);
  } else {
    pthread_detach(worker);
  }
}

const char* vep_encoder_error(vep_encoder* e) {
  if (e == NULL) return "";
  return e->error;
}

uint8_t* vep_image_load(const char* path, int32_t width, int32_t height,
                        int32_t* out_width, int32_t* out_height,
                        int32_t* out_code) {
  (void)path;
  (void)width;
  (void)height;
  if (out_width != NULL) *out_width = 0;
  if (out_height != NULL) *out_height = 0;
  if (out_code != NULL) *out_code = VEP_E_UNSUPPORTED;
  return NULL;
}

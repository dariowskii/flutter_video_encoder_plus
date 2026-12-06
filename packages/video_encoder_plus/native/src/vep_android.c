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
#include <media/NdkMediaFormat.h>
#include <media/NdkMediaMuxer.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "vep_internal.h"

#define TAG "video_encoder_plus"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

#ifndef EGL_RECORDABLE_ANDROID
#define EGL_RECORDABLE_ANDROID 0x3142
#endif

const char* vep_backend(void) { return "android"; }

int32_t vep_h264_probe(int32_t width, int32_t height) {
  (void)width;
  (void)height;
  AMediaCodec* codec = AMediaCodec_createEncoderByType("video/avc");
  if (codec == NULL) return 0;
  AMediaCodec_delete(codec);
  return 1;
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

struct vep_encoder {
  vep_config config;
  int64_t user;
  vep_callback callback;
  char* path;
  int fd;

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
  atomic_bool abandoned;
  bool terminal;      // under lock: terminal event reported
  bool worker_frees;  // under lock: worker frees the encoder on exit

  // Open handshake.
  pthread_cond_t opened;
  bool open_done;
  int32_t open_code;

  // Caller thread only.
  int64_t last_queued_pts;
  bool has_queued;

  // Worker only.
  int64_t last_pts, last_delta;
  bool has_frame;

  char error[256];
};

static int64_t ticks_to_ns(const vep_config* c, int64_t pts) {
  return pts * 1000000000LL / c->timescale;
}

static void set_error(vep_encoder* e, const char* message) {
  snprintf(e->error, sizeof(e->error), "%s", message);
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

// Moves what the codec produced into the file. With end, waits (bounded)
// for the end of stream. Returns false on failure.
static bool drain(vep_encoder* e, bool end) {
  int idle = 0;
  while (true) {
    AMediaCodecBufferInfo info;
    ssize_t index =
        AMediaCodec_dequeueOutputBuffer(e->codec, &info, end ? 10000 : 0);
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
      AMediaFormat* format = AMediaCodec_getOutputFormat(e->codec);
      e->track = AMediaMuxer_addTrack(e->muxer, format);
      AMediaFormat_delete(format);
      if (e->track < 0 || AMediaMuxer_start(e->muxer) != AMEDIA_OK) {
        set_error(e, "cannot start the muxer");
        return false;
      }
      e->muxing = true;
      continue;
    }
    if (index < 0) continue;  // buffers changed, or other info
    size_t capacity = 0;
    uint8_t* data = AMediaCodec_getOutputBuffer(e->codec, index, &capacity);
    bool config = (info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG) != 0;
    if (!config && info.size > 0 && data != NULL) {
      if (!e->muxing) {
        AMediaCodec_releaseOutputBuffer(e->codec, index, false);
        set_error(e, "encoder output before its format");
        return false;
      }
      if (AMediaMuxer_writeSampleData(e->muxer, e->track, data, &info) !=
          AMEDIA_OK) {
        AMediaCodec_releaseOutputBuffer(e->codec, index, false);
        set_error(e, "cannot write to the file");
        return false;
      }
    }
    AMediaCodec_releaseOutputBuffer(e->codec, index, false);
    if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) return true;
  }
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
  if (c->audio_sample_rate > 0) {  // TODO(audio)
    set_error(e, "audio is not supported yet");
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
  e->fd = open(e->path, O_CREAT | O_TRUNC | O_RDWR, 0644);
  if (e->fd < 0) {
    set_error(e, strerror(errno));
    return VEP_E_IO;
  }
  e->muxer = AMediaMuxer_new(e->fd, AMEDIAMUXER_OUTPUT_FORMAT_MPEG_4);
  if (e->muxer == NULL) {
    set_error(e, "cannot create the muxer");
    return VEP_E_IO;
  }
  if (!egl_setup(e)) {
    set_error(e, "cannot set up EGL on the encoder's surface");
    return VEP_E_ENCODER;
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
  if (!atomic_load(&e->abandoned)) e->callback(e->user, event, code, 0);
}

static void fail(vep_encoder* e, int32_t code) {
  terminate(e, VEP_EVENT_FAILED, code);
}

static void write_frame(vep_encoder* e, int slot, int64_t pts) {
  glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, e->config.width, e->config.height,
                  GL_RGBA, GL_UNSIGNED_BYTE, e->slots[slot]);
  // glTexSubImage2D has copied the pixels: the slot is free again.
  give_back_slot(e, slot);
  if (!atomic_load(&e->abandoned) && atomic_load(&e->state) != STATE_DONE) {
    e->callback(e->user, VEP_EVENT_SLOT_FREE, VEP_OK,
                vep_encoder_free_slots(e));
  }
  if (!drain(e, false) || !draw(e, pts) || !drain(e, false)) {
    if (e->error[0] == 0) set_error(e, "cannot draw the frame");
    fail(e, VEP_E_ENCODER);
    return;
  }
  e->last_delta = e->has_frame ? pts - e->last_pts : 0;
  e->last_pts = pts;
  e->has_frame = true;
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
  terminate(e, VEP_EVENT_FINISHED, VEP_OK);
}

static void encoder_free(vep_encoder* e) {
  for (int i = 0; i < e->config.slots; i++) vep_buffer_free(e->slots[i]);
  free(e->slots);
  free(e->free_slots);
  free(e->jobs.items);
  free(e->path);
  pthread_mutex_destroy(&e->lock);
  pthread_cond_destroy(&e->wake);
  pthread_cond_destroy(&e->opened);
  free(e);
}

static void* worker_main(void* argument) {
  vep_encoder* e = argument;
  int32_t code = configure(e);
  if (code != VEP_OK) {
    release_media(e, false);
    unlink(e->path);
  }
  pthread_mutex_lock(&e->lock);
  e->open_code = code;
  e->open_done = true;
  pthread_cond_signal(&e->opened);
  pthread_mutex_unlock(&e->lock);
  if (code != VEP_OK) return NULL;  // vep_encoder_open joins and frees

  while (atomic_load(&e->state) != STATE_DONE) {
    pthread_mutex_lock(&e->lock);
    while (e->jobs.count == 0) pthread_cond_wait(&e->wake, &e->lock);
    job next = e->jobs.items[e->jobs.head];
    e->jobs.head = (e->jobs.head + 1) % e->jobs.capacity;
    e->jobs.count--;
    pthread_mutex_unlock(&e->lock);

    int state = atomic_load(&e->state);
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
                              vep_callback callback, int32_t* out_code) {
  int32_t code = vep_check_config(config);
  if (code == VEP_OK && (path == NULL || callback == NULL)) {
    code = VEP_E_ARGUMENT;
  }
  if (code == VEP_OK && audio_path != NULL && config->audio_sample_rate > 0) {
    code = VEP_E_ARGUMENT;  // one audio source
  }
  if (code == VEP_OK && audio_path != NULL) code = VEP_E_UNSUPPORTED;  // TODO(audio)
  if (code != VEP_OK) {
    if (out_code != NULL) *out_code = code;
    return NULL;
  }

  vep_encoder* e = calloc(1, sizeof(vep_encoder));
  e->config = *config;
  e->user = user;
  e->callback = callback;
  e->path = strdup(path);
  e->fd = -1;
  e->track = -1;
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
  atomic_init(&e->abandoned, false);
  pthread_mutex_init(&e->lock, NULL);
  pthread_cond_init(&e->wake, NULL);
  pthread_cond_init(&e->opened, NULL);

  if (!allocated || pthread_create(&e->worker, NULL, worker_main, e) != 0) {
    encoder_free(e);
    if (out_code != NULL) *out_code = VEP_E_ENCODER;
    return NULL;
  }
  pthread_mutex_lock(&e->lock);
  while (!e->open_done) pthread_cond_wait(&e->opened, &e->lock);
  code = e->open_code;
  pthread_mutex_unlock(&e->lock);
  if (code != VEP_OK) {
    LOGE("open failed: %s", e->error);
    pthread_join(e->worker, NULL);
    encoder_free(e);
    if (out_code != NULL) *out_code = code;
    return NULL;
  }
  if (out_code != NULL) *out_code = VEP_OK;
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
  (void)pcm;
  (void)frames;
  if (e == NULL) return VEP_E_ARGUMENT;
  return VEP_E_UNSUPPORTED;  // TODO(audio)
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

void vep_encoder_cancel(vep_encoder* e) {
  if (e == NULL) return;
  int state = atomic_load(&e->state);
  if (state == STATE_DONE || state == STATE_CANCELLING) return;
  atomic_store(&e->state, STATE_CANCELLING);
  push(e, (job){.type = JOB_CANCEL});
}

void vep_encoder_destroy(vep_encoder* e) {
  if (e == NULL) return;
  pthread_t worker = e->worker;
  pthread_mutex_lock(&e->lock);
  bool terminal = e->terminal;
  if (!terminal) {
    // Nobody listens any more (e.g. the Dart isolate is gone): drop the
    // file without calling back; the worker frees the encoder on exit.
    // All of it under the lock: once it is released, e may be freed.
    e->worker_frees = true;
    atomic_store(&e->abandoned, true);
    atomic_store(&e->state, STATE_CANCELLING);
    push_locked(e, (job){.type = JOB_CANCEL});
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

/**
 * Skydive native H.264 screen capture (OpenAI Skydive-style video stream source).
 *
 * Uses OHOS OH_AVScreenCapture in OH_ENCODED_STREAM mode (H.264 Annex B video),
 * delivering each encoded frame + nanosecond PTS to ArkTS via NAPI callback.
 * No HDC snapshot_display, no JPEG, no Base64, no canvas stitching.
 */
#include <cstdint>
#include <cstring>
#include <string>
#include <mutex>
#include <atomic>
#include <dlfcn.h>

#include <napi/native_api.h>
#include <hilog/log.h>

#include <multimedia/player_framework/native_avscreen_capture.h>
#include <multimedia/player_framework/native_avscreen_capture_base.h>
#include <multimedia/player_framework/native_avbuffer.h>

namespace skydive {
namespace {

constexpr int kLogDomain = 0x5300;
constexpr const char* kLogTag = "SkydiveCapture";

struct CaptureState {
  std::mutex mutex;
  OH_AVScreenCapture* capture = nullptr;
  napi_env env = nullptr;
  napi_ref callbackRef = nullptr;
  std::atomic<bool> started{false};
  int32_t width = 720;
  int32_t height = 1634;
  int32_t fps = 2;
  int64_t frames = 0;
  int64_t lastPtsNs = 0;
};

CaptureState g;

napi_value MakeInt32(napi_env env, int32_t value) {
  napi_value out = nullptr;
  napi_create_int32(env, value, &out);
  return out;
}

napi_value MakeInt64(napi_env env, int64_t value) {
  napi_value out = nullptr;
  napi_create_int64(env, value, &out);
  return out;
}

napi_value MakeBool(napi_env env, bool value) {
  napi_value out = nullptr;
  napi_get_boolean(env, value, &out);
  return out;
}

void EmitError(napi_env env, const char* message) {
  if (env == nullptr) return;
  napi_handle_scope scope = nullptr;
  if (napi_open_handle_scope(env, &scope) != napi_ok || scope == nullptr) return;
  napi_value err = nullptr;
  napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &err);
  napi_throw(env, err);
  napi_close_handle_scope(env, scope);
}

// OH_AVBuffer_* symbols are resolved from the runtime system image (not in the
// NDK stub library) to satisfy -Wl,--no-undefined at link time.
using GetAddrFn = uint8_t* (*)(OH_AVBuffer*);
using GetBufferAttrFn = int32_t (*)(OH_AVBuffer*, OH_AVCodecBufferAttr*);

static GetAddrFn ResolveGetAddr() {
  return reinterpret_cast<GetAddrFn>(dlsym(RTLD_DEFAULT, "OH_AVBuffer_GetAddr"));
}

static GetBufferAttrFn ResolveGetBufferAttr() {
  return reinterpret_cast<GetBufferAttrFn>(dlsym(RTLD_DEFAULT, "OH_AVBuffer_GetBufferAttr"));
}

void OnBufferAvailable(OH_AVScreenCapture* capture, OH_AVBuffer* buffer,
                       OH_AVScreenCaptureBufferType type, int64_t timestampNs,
                       void* userData) {
  (void)capture;
  (void)userData;
  if (type != OH_SCREEN_CAPTURE_BUFFERTYPE_VIDEO || buffer == nullptr) {
    return;
  }
  static GetAddrFn getAddr = ResolveGetAddr();
  static GetBufferAttrFn getAttr = ResolveGetBufferAttr();
  if (getAddr == nullptr || getAttr == nullptr) {
    return;
  }
  uint8_t* addr = getAddr(buffer);
  OH_AVCodecBufferAttr attr{};
  if (addr == nullptr || getAttr(buffer, &attr) != AV_ERR_OK || attr.size <= 0) {
    return;
  }
  std::lock_guard<std::mutex> lock(g.mutex);
  if (!g.started.load() || g.env == nullptr || g.callbackRef == nullptr) {
    return;
  }
  g.frames += 1;
  g.lastPtsNs = timestampNs;

  napi_env env = g.env;
  napi_handle_scope scope = nullptr;
  if (napi_open_handle_scope(env, &scope) != napi_ok || scope == nullptr) return;

  napi_value payload = nullptr;
  void* copy = nullptr;
  if (napi_create_arraybuffer(env, static_cast<size_t>(attr.size), &copy, &payload) == napi_ok && copy != nullptr) {
    std::memcpy(copy, addr, static_cast<size_t>(attr.size));
    napi_value cb = nullptr;
    if (napi_get_reference_value(env, g.callbackRef, &cb) == napi_ok && cb != nullptr) {
      napi_value args[4] = {
          payload,
          MakeInt64(env, timestampNs),
          MakeInt32(env, g.width),
          MakeInt32(env, g.height),
      };
      napi_value recv = nullptr;
      napi_get_undefined(env, &recv);
      napi_call_function(env, recv, cb, 4, args, nullptr);
    }
  }
  napi_close_handle_scope(env, scope);
}

void OnStateChange(OH_AVScreenCapture*, OH_AVScreenCaptureStateCode, void*) {}

void OnError(OH_AVScreenCapture*, int32_t errorCode, void*) {
  OH_LOG_ERROR(LOG_APP, "OH_AVScreenCapture error code=%{public}d", errorCode);
}

int32_t ReadInt32(napi_env env, napi_value obj, const char* key, int32_t fallback) {
  napi_value value = nullptr;
  if (obj == nullptr || napi_get_named_property(env, obj, key, &value) != napi_ok || value == nullptr) {
    return fallback;
  }
  int32_t result = fallback;
  if (napi_get_value_int32(env, value, &result) == napi_ok) return result;
  return fallback;
}

napi_value Start(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 2) {
    EmitError(env, "start(config, onFrame) requires 2 arguments");
    return nullptr;
  }
  napi_valuetype cbType = napi_undefined;
  napi_typeof(env, args[1], &cbType);
  if (cbType != napi_function) {
    EmitError(env, "onFrame must be a function");
    return nullptr;
  }
  int32_t width = ReadInt32(env, args[0], "width", 720);
  int32_t height = ReadInt32(env, args[0], "height", 1634);
  int32_t fps = ReadInt32(env, args[0], "fps", 2);
  int32_t bitrate = ReadInt32(env, args[0], "bitrate", 1200000);
  if (width <= 0 || height <= 0 || (width % 2) != 0 || (height % 2) != 0) {
    EmitError(env, "width/height must be positive even numbers");
    return nullptr;
  }
  if (fps < 1 || fps > 4) fps = 2;
  if (bitrate < 200000 || bitrate > 3000000) bitrate = 1200000;

  std::lock_guard<std::mutex> lock(g.mutex);
  if (g.capture != nullptr) {
    EmitError(env, "screen capture already started");
    return nullptr;
  }
  OH_AVScreenCapture* capture = OH_AVScreenCapture_Create();
  if (capture == nullptr) {
    EmitError(env, "OH_AVScreenCapture_Create failed");
    return nullptr;
  }
  OH_AVScreenCaptureConfig config{};
  config.captureMode = OH_CAPTURE_HOME_SCREEN;
  config.dataType = OH_ENCODED_STREAM;
  config.videoInfo.videoCapInfo.videoFrameWidth = width;
  config.videoInfo.videoCapInfo.videoFrameHeight = height;
  config.videoInfo.videoCapInfo.videoSource = OH_VIDEO_SOURCE_SURFACE_YUV;
  config.videoInfo.videoEncInfo.videoCodec = OH_H264;
  config.videoInfo.videoEncInfo.videoBitrate = bitrate;
  config.videoInfo.videoEncInfo.videoFrameRate = fps;
  // Zero audio info: mic is handled by the WebRTC audio track.
  if (OH_AVScreenCapture_Init(capture, config) != AV_SCREEN_CAPTURE_ERR_OK) {
    OH_AVScreenCapture_Release(capture);
    EmitError(env, "OH_AVScreenCapture_Init failed");
    return nullptr;
  }
  OH_AVScreenCapture_SetDataCallback(capture, OnBufferAvailable, nullptr);
  OH_AVScreenCapture_SetErrorCallback(capture, OnError, nullptr);
  OH_AVScreenCapture_SetStateCallback(capture, OnStateChange, nullptr);

  napi_ref ref = nullptr;
  if (napi_create_reference(env, args[1], 1, &ref) != napi_ok || ref == nullptr) {
    OH_AVScreenCapture_Release(capture);
    EmitError(env, "cannot retain onFrame callback");
    return nullptr;
  }
  OH_AVSCREEN_CAPTURE_ErrCode err = OH_AVScreenCapture_StartScreenCapture(capture);
  if (err != AV_SCREEN_CAPTURE_ERR_OK) {
    napi_delete_reference(env, ref);
    OH_AVScreenCapture_Release(capture);
    EmitError(env, "OH_AVScreenCapture_StartScreenCapture failed (check screen-capture permission / picker)");
    return nullptr;
  }
  g.capture = capture;
  g.env = env;
  g.callbackRef = ref;
  g.width = width;
  g.height = height;
  g.fps = fps;
  g.frames = 0;
  g.lastPtsNs = 0;
  g.started.store(true);
  OH_LOG_INFO(LOG_APP, "H264 screen capture started %{public}dx%{public}d @%{public}fps", width, height, fps);
  return MakeBool(env, true);
}

napi_value Stop(napi_env env, napi_callback_info) {
  std::lock_guard<std::mutex> lock(g.mutex);
  g.started.store(false);
  if (g.capture != nullptr) {
    OH_AVScreenCapture_StopScreenCapture(g.capture);
    OH_AVScreenCapture_Release(g.capture);
    g.capture = nullptr;
  }
  if (g.callbackRef != nullptr && g.env != nullptr) {
    napi_delete_reference(g.env, g.callbackRef);
    g.callbackRef = nullptr;
  }
  g.env = nullptr;
  g.lastPtsNs = 0;
  return MakeBool(env, true);
}

napi_value GetState(napi_env env, napi_callback_info) {
  std::lock_guard<std::mutex> lock(g.mutex);
  napi_value state = nullptr;
  napi_create_object(env, &state);
  napi_set_named_property(env, state, "started", MakeBool(env, g.started.load()));
  napi_set_named_property(env, state, "width", MakeInt32(env, g.width));
  napi_set_named_property(env, state, "height", MakeInt32(env, g.height));
  napi_set_named_property(env, state, "fps", MakeInt32(env, g.fps));
  napi_set_named_property(env, state, "frames", MakeInt64(env, g.frames));
  napi_set_named_property(env, state, "lastPtsNs", MakeInt64(env, g.lastPtsNs));
  return state;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"getState", nullptr, GetState, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace
}  // namespace skydive

NAPI_MODULE(SKYDIVE_CAPTURE, skydive::Init)

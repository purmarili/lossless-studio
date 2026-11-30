// JNI bridge for whisper.cpp (captions) and RNNoise (noise reduction).

#include <jni.h>
#include <android/log.h>

#include <atomic>
#include <string>
#include <thread>

#include "whisper.h"

extern "C" {
#include "rnnoise.h"
}

#define LOG(...) __android_log_print(ANDROID_LOG_INFO, "lsnative", __VA_ARGS__)

static std::atomic<bool> g_cancel{false};

static std::string json_escape(const char *s) {
  std::string out;
  for (const char *p = s; *p; ++p) {
    unsigned char c = (unsigned char) *p;
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': break;
      case '\t': out += ' '; break;
      default:
        if (c < 0x20) break;
        out += (char) c;
    }
  }
  return out;
}

extern "C" JNIEXPORT void JNICALL
Java_io_github_purmarili_lossless_1studio_Native_cancel(JNIEnv *, jclass) {
  g_cancel = true;
}

/**
 * Transcribes 16 kHz mono float samples. Returns JSON:
 * [{"t0":ms,"t1":ms,"text":"..."}, ...] or null on failure / cancel.
 */
extern "C" JNIEXPORT jstring JNICALL
Java_io_github_purmarili_lossless_1studio_Native_transcribe(
    JNIEnv *env, jclass, jstring jmodel, jfloatArray jpcm, jstring jlang, jint maxLen) {
  g_cancel = false;
  const char *model = env->GetStringUTFChars(jmodel, nullptr);
  const char *lang = env->GetStringUTFChars(jlang, nullptr);

  whisper_context_params cparams = whisper_context_default_params();
  whisper_context *ctx = whisper_init_from_file_with_params(model, cparams);
  env->ReleaseStringUTFChars(jmodel, model);
  if (!ctx) {
    env->ReleaseStringUTFChars(jlang, lang);
    return nullptr;
  }

  jsize n = env->GetArrayLength(jpcm);
  jfloat *pcm = env->GetFloatArrayElements(jpcm, nullptr);

  whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
  p.n_threads = (int) std::max(1u, std::min(6u, std::thread::hardware_concurrency()));
  p.language = lang;
  p.translate = false;
  p.print_progress = false;
  p.print_realtime = false;
  p.print_timestamps = false;
  p.print_special = false;
  p.no_context = true;           // avoids repetition loops across windows
  p.suppress_blank = true;
  p.suppress_nst = true;          // no [Music], (laughs) ...
  p.token_timestamps = true;
  p.max_len = maxLen;             // caption-sized lines
  p.split_on_word = true;
  p.abort_callback = [](void *) { return g_cancel.load(); };

  int rc = whisper_full(ctx, p, pcm, n);
  env->ReleaseFloatArrayElements(jpcm, pcm, JNI_ABORT);
  env->ReleaseStringUTFChars(jlang, lang);

  if (rc != 0 || g_cancel.load()) {
    whisper_free(ctx);
    return nullptr;
  }
  std::string json = "[";
  int segs = whisper_full_n_segments(ctx);
  for (int i = 0; i < segs; ++i) {
    if (i) json += ",";
    long t0 = (long) whisper_full_get_segment_t0(ctx, i) * 10;
    long t1 = (long) whisper_full_get_segment_t1(ctx, i) * 10;
    json += "{\"t0\":" + std::to_string(t0) + ",\"t1\":" + std::to_string(t1) + ",\"text\":\"" +
            json_escape(whisper_full_get_segment_text(ctx, i)) + "\"}";
  }
  json += "]";
  whisper_free(ctx);
  return env->NewStringUTF(json.c_str());
}

// --- RNNoise ------------------------------------------------------------------------------------

extern "C" JNIEXPORT jlong JNICALL
Java_io_github_purmarili_lossless_1studio_Native_rnnCreate(JNIEnv *, jclass) {
  return (jlong) rnnoise_create(nullptr);
}

extern "C" JNIEXPORT void JNICALL
Java_io_github_purmarili_lossless_1studio_Native_rnnDestroy(JNIEnv *, jclass, jlong st) {
  if (st) rnnoise_destroy((DenoiseState *) st);
}

/** Denoises one 480-sample frame in place (samples scaled like 16-bit PCM). */
extern "C" JNIEXPORT void JNICALL
Java_io_github_purmarili_lossless_1studio_Native_rnnProcess(JNIEnv *env, jclass, jlong st, jfloatArray jframe) {
  jfloat *f = env->GetFloatArrayElements(jframe, nullptr);
  rnnoise_process_frame((DenoiseState *) st, f, f);
  env->ReleaseFloatArrayElements(jframe, f, 0);
}

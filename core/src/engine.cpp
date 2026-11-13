// engine.cpp — the single translation unit of the realtime core.
//
// One TU on purpose: miniaudio, the stretcher and the decks are all header-only, so the
// compiler sees the entire audio path at once and can inline across it. It also removes a
// class of bug outright — there is no second place where MINIAUDIO_IMPLEMENTATION could be
// defined, and no link-order question about which stretcher instantiation survives.
//
// Memory reclamation: a track buffer can be several hundred megabytes and the audio thread
// may be reading it at the instant the UI swaps it out. Freeing it there would be a
// use-after-free; freeing it under a lock would put a lock on the audio thread. Instead the
// old pointer is retired with the callback counter's current value, and dj_collect() frees
// only entries whose counter is at least two callbacks in the past — by then the audio
// thread has provably re-read live_ and cannot still hold the old address.

#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#include <atomic>
#include <chrono>
#include <mutex>
#include <vector>

#include "dj_core.h"
#include "track.h"
#include "deck.h"

namespace {

struct Retired {
  dj::Track* track;
  uint64_t callback;
};

struct Engine {
  ma_device device{};
  bool running = false;
  int sampleRate = 0;
  int bufferFrames = 0;

  dj::Deck decks[DJ_MAX_DECKS];

  std::atomic<uint64_t> callbacks{0};
  std::atomic<double> cpuPeak{0.0};
  std::atomic<int> xruns{0};

  std::mutex retireLock;          // UI thread only; the audio thread never takes it
  std::vector<Retired> retired;
};

Engine g;

// AUDIO THREAD. Sums every deck into the device buffer and records what it cost.
void onAudio(ma_device* dev, void* out, const void* in, ma_uint32 frameCount) {
  (void)dev;
  (void)in;
  const auto t0 = std::chrono::steady_clock::now();

  float* dst = static_cast<float*>(out);
  for (ma_uint32 i = 0; i < frameCount * 2; ++i) dst[i] = 0.0f;
  for (int d = 0; d < DJ_MAX_DECKS; ++d) g.decks[d].render(dst, int(frameCount));

  // Hard clip. A DJ mixer's sum of four decks routinely exceeds unity and wrapping is the
  // one failure the speakers cannot survive.
  for (ma_uint32 i = 0; i < frameCount * 2; ++i) {
    dst[i] = dst[i] > 1.0f ? 1.0f : (dst[i] < -1.0f ? -1.0f : dst[i]);
  }

  const double elapsed =
      std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  const double budget = double(frameCount) / double(g.sampleRate);
  const double load = budget > 0.0 ? elapsed / budget : 0.0;

  double prev = g.cpuPeak.load(std::memory_order_relaxed);
  while (load > prev &&
         !g.cpuPeak.compare_exchange_weak(prev, load, std::memory_order_relaxed)) {
  }
  if (load >= 1.0) g.xruns.fetch_add(1, std::memory_order_relaxed);

  g.callbacks.fetch_add(1, std::memory_order_release);
}

inline bool validDeck(int d) { return d >= 0 && d < DJ_MAX_DECKS; }

void publish(int deck, dj::Track* next) {
  dj::Track* prev = g.decks[deck].live_.exchange(next, std::memory_order_acq_rel);
  if (!prev) return;
  std::lock_guard<std::mutex> lk(g.retireLock);
  g.retired.push_back({prev, g.callbacks.load(std::memory_order_acquire)});
}

}  // namespace

extern "C" {

int dj_engine_start(int sampleRate, int bufferFrames) {
  if (g.running) return 0;

  ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
  cfg.playback.format = ma_format_f32;
  cfg.playback.channels = 2;
  cfg.sampleRate = ma_uint32(sampleRate);
  cfg.periodSizeInFrames = ma_uint32(bufferFrames);
  cfg.dataCallback = onAudio;

  if (ma_device_init(nullptr, &cfg, &g.device) != MA_SUCCESS) return -1;

  // The device negotiates; the request was only a request. Everything sized below uses what
  // it actually gave us, because sizing scratch from the request is how a buffer overruns.
  g.sampleRate = int(g.device.sampleRate);
  g.bufferFrames = int(g.device.playback.internalPeriodSizeInFrames);
  if (g.bufferFrames <= 0) g.bufferFrames = bufferFrames;

  for (int d = 0; d < DJ_MAX_DECKS; ++d) g.decks[d].prepare(g.sampleRate, g.bufferFrames);

  if (ma_device_start(&g.device) != MA_SUCCESS) {
    ma_device_uninit(&g.device);
    return -2;
  }
  g.running = true;
  return 0;
}

void dj_engine_stop(void) {
  if (!g.running) return;
  ma_device_uninit(&g.device);
  g.running = false;
}

int dj_engine_sample_rate(void) { return g.sampleRate; }
int dj_engine_buffer_frames(void) { return g.bufferFrames; }
double dj_engine_cpu_peak(void) { return g.cpuPeak.load(std::memory_order_relaxed); }
void dj_engine_reset_peak(void) { g.cpuPeak.store(0.0, std::memory_order_relaxed); }
int dj_engine_xruns(void) { return g.xruns.load(std::memory_order_relaxed); }

int dj_deck_load(int deck, const char* path) {
  if (!validDeck(deck) || !path) return -1;
  const int rate = g.sampleRate > 0 ? g.sampleRate : 48000;
  dj::Track* t = dj::trackLoad(path, rate);
  if (!t) return -2;
  publish(deck, t);
  return 0;
}

void dj_deck_unload(int deck) {
  if (!validDeck(deck)) return;
  publish(deck, nullptr);
}

void dj_collect(void) {
  std::vector<dj::Track*> freeable;
  {
    std::lock_guard<std::mutex> lk(g.retireLock);
    const uint64_t now = g.callbacks.load(std::memory_order_acquire);
    // A stopped device never advances the counter, so nothing would ever be reclaimed.
    // When it is stopped the audio thread is not running at all and every retired buffer
    // is immediately safe.
    const bool quiescent = !g.running;
    auto it = g.retired.begin();
    while (it != g.retired.end()) {
      if (quiescent || now >= it->callback + 2) {
        freeable.push_back(it->track);
        it = g.retired.erase(it);
      } else {
        ++it;
      }
    }
  }
  for (dj::Track* t : freeable) delete t;
}

double dj_deck_duration(int deck) {
  if (!validDeck(deck)) return 0.0;
  dj::Track* t = g.decks[deck].live_.load(std::memory_order_acquire);
  return t ? t->duration() : 0.0;
}

int dj_deck_stem_count(int deck) {
  if (!validDeck(deck)) return 0;
  dj::Track* t = g.decks[deck].live_.load(std::memory_order_acquire);
  return t ? t->stemCount : 0;
}

void dj_deck_play(int deck, int on) {
  if (validDeck(deck)) g.decks[deck].playing_.store(on != 0, std::memory_order_relaxed);
}

int dj_deck_is_playing(int deck) {
  return validDeck(deck) && g.decks[deck].playing_.load(std::memory_order_relaxed) ? 1 : 0;
}

void dj_deck_seek(int deck, double seconds) {
  if (validDeck(deck)) {
    g.decks[deck].seek_.store(seconds < 0.0 ? 0.0 : seconds, std::memory_order_relaxed);
  }
}

double dj_deck_position(int deck) {
  if (!validDeck(deck)) return 0.0;
  dj::Track* t = g.decks[deck].live_.load(std::memory_order_acquire);
  if (!t || t->sampleRate <= 0) return 0.0;
  return double(g.decks[deck].pos_.load(std::memory_order_relaxed)) / t->sampleRate;
}

void dj_deck_set_tempo(int deck, double ratio) {
  if (validDeck(deck)) g.decks[deck].tempo_.store(ratio, std::memory_order_relaxed);
}

double dj_deck_tempo(int deck) {
  return validDeck(deck) ? g.decks[deck].tempo_.load(std::memory_order_relaxed) : 1.0;
}

void dj_deck_set_pitch(int deck, double semitones) {
  if (!validDeck(deck)) return;
  const double s = semitones < -24.0 ? -24.0 : (semitones > 24.0 ? 24.0 : semitones);
  g.decks[deck].pitch_.store(s, std::memory_order_relaxed);
}

void dj_deck_set_stem_gain(int deck, int stem, float gain) {
  if (!validDeck(deck) || stem < 0 || stem >= DJ_STEM_COUNT) return;
  g.decks[deck].stemGain_[stem].store(gain, std::memory_order_relaxed);
}

void dj_deck_set_gain(int deck, float gain) {
  if (validDeck(deck)) g.decks[deck].gain_.store(gain, std::memory_order_relaxed);
}

}  // extern "C"

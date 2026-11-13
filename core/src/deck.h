// deck.h — one playing track, rendered stem by stem.
//
// Everything the audio thread needs is sized in prepare(). render() is the hot path and is
// written to the rule that it performs no allocation, no lock, and no syscall. Two facts
// enforce that rule rather than merely asserting it:
//
//   1. Two stretchers are configured up front, one for a two-channel track and one for an
//      eight-channel stem set. Binding a track picks one. It never calls configure(),
//      because configure() resizes buffers and a resize on the audio thread is a dropout.
//   2. Scratch is sized for the worst case — the largest device buffer at the fastest
//      allowed tempo — so no block can ever ask for more room than already exists.

#ifndef DJ_DECK_H
#define DJ_DECK_H

#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>

#include "dj_core.h"
#include "track.h"
#include "signalsmith-stretch.h"

namespace dj {

constexpr double kMinTempo = 0.25;
constexpr double kMaxTempo = 4.0;
constexpr int kMaxChannels = DJ_STEM_COUNT * 2;

class Deck {
 public:
  // [blocking] Called once from dj_engine_start. Nothing after this allocates.
  void prepare(int sampleRate, int maxFrames) {
    sampleRate_ = sampleRate;

    // splitComputation spreads each FFT across successive calls. Without it a single
    // callback pays the whole transform and the cost curve is a sawtooth; with it the
    // per-callback cost is flat, which is the only shape a realtime budget can hold.
    stretch2_.presetDefault(2, float(sampleRate), /*splitComputation=*/true);
    stretch8_.presetDefault(kMaxChannels, float(sampleRate), /*splitComputation=*/true);

    maxIn_ = int(std::lround(maxFrames * kMaxTempo)) + 8;
    inFlat_.assign(size_t(kMaxChannels) * size_t(maxIn_), 0.0f);
    outFlat_.assign(size_t(kMaxChannels) * size_t(maxFrames), 0.0f);
    inPtr_.resize(kMaxChannels);
    outPtr_.resize(kMaxChannels);
    for (int c = 0; c < kMaxChannels; ++c) {
      inPtr_[c] = inFlat_.data() + size_t(c) * size_t(maxIn_);
      outPtr_[c] = outFlat_.data() + size_t(c) * size_t(maxFrames);
    }
    for (int s = 0; s < DJ_STEM_COUNT; ++s) stemGain_[s].store(1.0f);
  }

  // AUDIO THREAD. Adds this deck's contribution into `out` (interleaved stereo).
  void render(float* out, int frames) {
    Track* t = live_.load(std::memory_order_acquire);
    if (t != bound_) {
      bound_ = t;
      pos_.store(0, std::memory_order_relaxed);
      if (t) stretchFor(t)->reset();
    }
    if (!t || t->frames == 0) return;

    const double sk = seek_.exchange(-1.0, std::memory_order_relaxed);
    if (sk >= 0.0) {
      int64_t p = int64_t(sk * t->sampleRate);
      pos_.store(p < 0 ? 0 : (p > t->frames ? t->frames : p), std::memory_order_relaxed);
      stretchFor(t)->reset();
    }
    if (!playing_.load(std::memory_order_relaxed)) return;

    auto* st = stretchFor(t);
    const int stems = t->stemCount;
    double rate = tempo_.load(std::memory_order_relaxed);
    rate = rate < kMinTempo ? kMinTempo : (rate > kMaxTempo ? kMaxTempo : rate);
    st->setTransposeSemitones(float(pitch_.load(std::memory_order_relaxed)));

    int want = int(std::lround(frames * rate));
    if (want > maxIn_) want = maxIn_;

    // Deinterleave one block into planar scratch. Past the end of the track the tail is
    // zero-filled so the stretcher flushes its own latency instead of clicking.
    const int64_t p = pos_.load(std::memory_order_relaxed);
    const int64_t avail = t->frames - p;
    const int take = int(avail <= 0 ? 0 : (avail < want ? avail : want));
    for (int s = 0; s < stems; ++s) {
      const float* src = t->stems[s].data() + size_t(p) * 2;
      float* l = inPtr_[s * 2];
      float* r = inPtr_[s * 2 + 1];
      for (int i = 0; i < take; ++i) {
        l[i] = src[size_t(i) * 2];
        r[i] = src[size_t(i) * 2 + 1];
      }
      for (int i = take; i < want; ++i) {
        l[i] = 0.0f;
        r[i] = 0.0f;
      }
    }
    pos_.store(p + take, std::memory_order_relaxed);
    if (avail <= 0) playing_.store(false, std::memory_order_relaxed);

    st->process(inPtr_.data(), want, outPtr_.data(), frames);

    const float g = gain_.load(std::memory_order_relaxed);
    for (int s = 0; s < stems; ++s) {
      const float sg =
          (stems > 1 ? stemGain_[s].load(std::memory_order_relaxed) : 1.0f) * g;
      if (sg == 0.0f) continue;
      const float* l = outPtr_[s * 2];
      const float* r = outPtr_[s * 2 + 1];
      for (int i = 0; i < frames; ++i) {
        out[size_t(i) * 2] += l[i] * sg;
        out[size_t(i) * 2 + 1] += r[i] * sg;
      }
    }
  }

  // Control state. Public because every one of these is a lock-free scalar and wrapping
  // them in setters would add a layer that says nothing the type does not already say.
  std::atomic<Track*> live_{nullptr};
  std::atomic<bool> playing_{false};
  std::atomic<double> tempo_{1.0};
  std::atomic<double> pitch_{0.0};
  std::atomic<double> seek_{-1.0};
  std::atomic<float> gain_{1.0f};
  std::atomic<float> stemGain_[DJ_STEM_COUNT];
  std::atomic<int64_t> pos_{0};

  int sampleRate() const { return sampleRate_; }

 private:
  signalsmith::stretch::SignalsmithStretch<float>* stretchFor(const Track* t) {
    return t->stemCount > 1 ? &stretch8_ : &stretch2_;
  }

  signalsmith::stretch::SignalsmithStretch<float> stretch2_;
  signalsmith::stretch::SignalsmithStretch<float> stretch8_;
  std::vector<float> inFlat_, outFlat_;
  std::vector<float*> inPtr_, outPtr_;
  Track* bound_ = nullptr;  // audio thread's view of live_; compared to detect a swap
  int maxIn_ = 0;
  int sampleRate_ = 0;
};

}  // namespace dj

#endif  // DJ_DECK_H

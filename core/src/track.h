// track.h — decoded audio, owned by the loader thread until it is published to a deck.
//
// A Track is immutable once published. That is what makes the hand-off to the audio thread
// a single atomic pointer store instead of a lock: the audio thread only ever reads, and it
// only ever reads a pointer that was fully constructed before the store.

#ifndef DJ_TRACK_H
#define DJ_TRACK_H

#include <algorithm>
#include <cstdint>
#include <string>
#include <vector>

#include "dj_core.h"
// Declarations only. MINIAUDIO_IMPLEMENTATION is defined in exactly one translation unit
// (engine.cpp); including the header here keeps this file self-sufficient rather than
// dependent on include order somewhere else.
#include "miniaudio.h"

namespace dj {

struct Track {
  int stemCount = 1;   // 4 when a separated stem set was found, 1 otherwise
  int sampleRate = 0;  // always the engine rate; resampling happened at decode time
  int64_t frames = 0;  // per stem; short stems are zero-padded to this length

  // stems[s] is interleaved stereo of length frames*2. Interleaved rather than planar
  // because the decoder produces it that way and the deck deinterleaves one block at a
  // time into scratch it already owns — converting the whole file would double the memory
  // for no gain.
  std::vector<std::vector<float>> stems;

  double duration() const { return sampleRate > 0 ? double(frames) / sampleRate : 0.0; }
};

// Decodes any format miniaudio understands to f32 stereo at `targetRate`.
// Chunked rather than length-then-read: several container formats cannot report an exact
// frame count before decoding, and one code path that is always right beats two that
// disagree on VBR MP3.
inline bool decodeFile(const char* path, int targetRate, std::vector<float>& out,
                       int64_t& frames) {
  ma_decoder_config cfg = ma_decoder_config_init(ma_format_f32, 2, (ma_uint32)targetRate);
  ma_decoder dec;
  if (ma_decoder_init_file(path, &cfg, &dec) != MA_SUCCESS) return false;

  const ma_uint64 kChunk = 1u << 15;
  ma_uint64 total = 0;
  out.clear();
  for (;;) {
    const size_t base = out.size();
    out.resize(base + size_t(kChunk) * 2);
    ma_uint64 read = 0;
    const ma_result r = ma_decoder_read_pcm_frames(&dec, out.data() + base, kChunk, &read);
    total += read;
    if (r != MA_SUCCESS || read < kChunk) break;
  }
  out.resize(size_t(total) * 2);
  ma_decoder_uninit(&dec);
  frames = int64_t(total);
  return total > 0;
}

// Loads `path` as a stem-native track. A sibling directory `<path>.stems/` holding
// drums/bass/vocals/other .wav makes it a four-bus track; anything else makes it one bus.
// The sidecar convention exists so the separation model can be an offline step that writes
// files, never a dependency the realtime path has to link against.
inline Track* trackLoad(const char* path, int targetRate) {
  static const char* kStemNames[DJ_STEM_COUNT] = {"drums", "bass", "vocals", "other"};

  Track* t = new Track();
  t->sampleRate = targetRate;

  const std::string stemDir = std::string(path) + ".stems/";
  std::vector<std::vector<float>> stems;
  int64_t longest = 0;
  bool complete = true;
  for (int s = 0; s < DJ_STEM_COUNT; ++s) {
    std::vector<float> buf;
    int64_t f = 0;
    if (!decodeFile((stemDir + kStemNames[s] + ".wav").c_str(), targetRate, buf, f)) {
      complete = false;
      break;
    }
    longest = std::max(longest, f);
    stems.push_back(std::move(buf));
  }

  if (complete) {
    for (auto& s : stems) s.resize(size_t(longest) * 2, 0.0f);  // pad short stems
    t->stemCount = DJ_STEM_COUNT;
    t->frames = longest;
    t->stems = std::move(stems);
    return t;
  }

  std::vector<float> full;
  int64_t f = 0;
  if (!decodeFile(path, targetRate, full, f)) {
    delete t;
    return nullptr;
  }
  t->stemCount = 1;
  t->frames = f;
  t->stems.push_back(std::move(full));
  return t;
}

}  // namespace dj

#endif  // DJ_TRACK_H

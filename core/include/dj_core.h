// dj_core.h — the entire surface Haxe is allowed to touch.
//
// Why a flat C surface for a C++ core: hxcpp can bind C++ classes directly, but a flat
// `extern "C"` surface makes the ownership rule unmissable — every pointer stays on this
// side of the boundary. Haxe holds deck *indices*, never addresses, so a garbage collection
// pass can never move or free something the audio thread is reading.
//
// Threading contract, which is the whole design:
//   - Functions marked [rt-safe] are lock-free scalar writes. Call them from any thread,
//     including a UI frame callback, at any rate.
//   - Functions marked [blocking] decode or allocate. Never call them from an audio thread.
//   - The audio callback itself never allocates, locks, or makes a syscall. Everything it
//     needs was sized at dj_engine_start() or dj_deck_load().

#ifndef DJ_CORE_H
#define DJ_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

#define DJ_MAX_DECKS 4
#define DJ_STEM_COUNT 4

// Stem bus indices. A track without separated stems has one bus and ignores these.
#define DJ_STEM_DRUMS 0
#define DJ_STEM_BASS 1
#define DJ_STEM_VOCALS 2
#define DJ_STEM_OTHER 3

// --- engine lifecycle -------------------------------------------------------------------

// [blocking] Opens the default output device. `bufferFrames` is a request; the device may
// round it. Returns 0 on success, negative on failure.
int dj_engine_start(int sampleRate, int bufferFrames);

// [blocking] Stops the device and joins the audio thread. Decks keep their tracks.
void dj_engine_stop(void);

// [rt-safe] The rate the device actually negotiated, which may differ from the request.
int dj_engine_sample_rate(void);

// [rt-safe] Frames per callback the device actually negotiated.
int dj_engine_buffer_frames(void);

// [rt-safe] Worst callback cost since the last reset, as a fraction of the callback budget.
// 1.0 means the callback took exactly as long as the audio it produced — an xrun is certain.
// This is the number that decides whether stretching stays in the callback or moves to a
// worker thread, so it is a first-class part of the API rather than a debug afterthought.
double dj_engine_cpu_peak(void);

// [rt-safe] Clears the peak so the next measurement window starts fresh.
void dj_engine_reset_peak(void);

// [rt-safe] Count of callbacks that overran their budget since start.
int dj_engine_xruns(void);

// --- track loading ----------------------------------------------------------------------

// [blocking] Decodes `path` fully into memory and publishes it to `deck` with one atomic
// pointer store. If a sibling directory `<path>.stems/` holds drums.wav, bass.wav,
// vocals.wav and other.wav, the track loads as four buses instead of one.
// Returns 0 on success, negative on failure. Safe to call while the deck is playing.
int dj_deck_load(int deck, const char* path);

// [rt-safe] Detaches the track. The buffer is retired, not freed; call dj_collect() to free.
void dj_deck_unload(int deck);

// [blocking] Frees every track buffer the audio thread has provably stopped reading.
// Call from the UI thread on a slow cadence. Never call from the audio thread.
void dj_collect(void);

// [rt-safe] Length in seconds, or 0 if no track is loaded.
double dj_deck_duration(int deck);

// [rt-safe] 4 when the track carries separated stems, 1 otherwise, 0 when empty.
int dj_deck_stem_count(int deck);

// --- transport --------------------------------------------------------------------------

// [rt-safe]
void dj_deck_play(int deck, int on);
int dj_deck_is_playing(int deck);

// [rt-safe] Requests a jump. The audio thread consumes the request on its next callback and
// resets the stretcher, so the seek is heard within one buffer.
void dj_deck_seek(int deck, double seconds);

// [rt-safe] Playhead in seconds. Written by the audio thread, read by anyone.
double dj_deck_position(int deck);

// --- sound ------------------------------------------------------------------------------

// [rt-safe] Playback rate relative to the recording. 1.0 is original speed. Pitch is held
// constant, which is what separates a DJ tempo control from a tape-speed control.
// Clamped to [0.25, 4.0].
void dj_deck_set_tempo(int deck, double ratio);
double dj_deck_tempo(int deck);

// [rt-safe] Transposition in semitones, independent of tempo. Clamped to [-24, 24].
void dj_deck_set_pitch(int deck, double semitones);

// [rt-safe] Linear gain for one stem bus. Ignored on a single-bus track.
void dj_deck_set_stem_gain(int deck, int stem, float gain);

// [rt-safe] Linear gain for the whole deck, applied after the stem sum.
void dj_deck_set_gain(int deck, float gain);

#ifdef __cplusplus
}
#endif

#endif // DJ_CORE_H

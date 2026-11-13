# Ledger

Single ledger for the project. Status is derived from checkboxes, never hand-written.

## Stack (settled)

| Layer | Pick | Constraint it satisfies |
|---|---|---|
| Haxe target | hxcpp 4.3.2 | arm64 native; HashLink JIT does not exist on Apple Silicon (hashlink#557) |
| Realtime core | C++17, single translation unit | no allocation, no lock, no syscall inside the audio callback |
| Device I/O | miniaudio (MIT-0) | CoreAudio / WASAPI / ALSA / AAudio from one header |
| Decode | miniaudio `ma_decoder` | wav/flac/mp3 built in, no extra dependency |
| Time-stretch | signalsmith-stretch (MIT) | phase-locked across stems; `splitComputation` bounds per-callback FFT cost |
| Window + GPU | sokol_app + sokol_gfx (zlib) | Metal on macOS, D3D11 on Windows, GL elsewhere; no SDL dependency |
| Fast loop | `haxe --run` for DSP/logic, hxcpp incremental for the app | sub-second logic tests; `--run` and not `--interp` because only `--run` forwards `Sys.args()` |
| Analysis | pure Haxe, no native calls | runs interpreted, and compiles unchanged into the hxcpp app and into a future JS build |

## Architecture invariant

The deck is **stem-native**: four buses (drums, bass, vocals, other) rather than one stereo
stream. A track with no separated stems is a one-bus track and the stem gains collapse to a
master gain. Retrofitting four buses into a stereo deck later is a rewrite, so it is here first.

Control crosses the Haxe/C++ boundary as **atomic scalars plus one atomic track pointer** —
no command queue, because every control is a scalar and the only non-scalar is the track swap.

## v0 — spine (proves the risky boundary)

- [x] Vendor miniaudio, signalsmith-stretch, signalsmith-linear, sokol
- [x] C ABI surface `core/include/dj_core.h`
- [x] Track load: full decode + optional 4-stem sidecar set
- [x] Deck: stem-native render, stretch, tempo, pitch, per-stem gain
- [x] Engine: miniaudio device, mixer, callback-cost telemetry
- [x] Haxe externs `src/dj/Core.hx`
- [x] Headless `Main.hx`: load, play, retune tempo, print callback peak
- [x] Build green on macOS arm64
- [x] Measure: callback peak vs budget

## v1 — analysis and grid

- [x] Radix-2 FFT with real-input packing, WAVE reader, one-pass downmix and decimation
- [x] Spectral-flux onset detection
- [x] Comb-filter tempo estimate + downbeat phase
- [x] Beatgrid store, sidecar cache per track
- [x] Chromagram + Krumhansl key estimate

## v2 — surface

- [ ] sokol_gfx renderer: hairline, rect, text atlas, waveform shader
- [ ] Two-deck layout at the density bar (24px rows, 11/12/14px chrome)
- [ ] Direct manipulation: drag waveform to scrub, drag control to set

## v3 — stems

- [ ] Offline separation model, sidecar stem cache
- [ ] Realtime stem gain automation

## Review — v0

Device: CoreAudio, 48000 Hz, 256 frames. Budget per callback **5.33 ms**.
Source: 30 s, 128 BPM, synthetic. Peak is the worst single callback in a 1.5 s window.

| Path | 1.00x | 0.92x | 1.08x | 1.50x | xruns |
|---|---|---|---|---|---|
| 4-bus stem deck (8-channel phase-locked stretch) | 8.7% | 6.3% | 6.6% | 6.6% | 0 |
| 1-bus deck (2-channel stretch) | 2.3% | 3.0% | 2.9% | 4.1% | 0 |

**The finding that removes work:** at 8.7% worst case, four simultaneous stem decks cost
~35% of the callback budget, so time-stretching stays *in* the audio callback. The
worker-thread ring buffer that would have absorbed FFT jitter is not needed and is not
built — `splitComputation=true` already flattens the cost curve. One subsystem deleted
before it existed.

Second finding: hxcpp emits `-arch x86_64` on Apple Silicon unless `-D HXCPP_ARM64` is set.
Without it the entire audio path runs under Rosetta. Pinned in `build.hxml`.

Size: 8 files, 5 of them source. Native surface is 21 functions.

Not yet measured: allocation count on the audio thread. The design forbids it and the
xrun count is consistent with that, but consistency is not proof — this needs a malloc
interposer before the claim hardens.

## Review — v1 analysis

`make check` — 22 cases, all green, 2.8 s interpreted. Signals are fixed-seed synthetics with
a 55 Hz kick on every beat and a broadband hat on every offbeat; `loop.wav` is the bundled
30 s 128 BPM file.

| Case | BPM error | Beat phase error | Bound |
|---|---|---|---|
| 128 BPM, phase 137 ms | 0.015 | 2.7 ms | 0.5 BPM / 20 ms |
| 92 BPM, phase 400 ms | 0.032 | 5.2 ms | 0.5 BPM / 20 ms |
| 174 BPM, phase 51 ms | 0.041 | 3.4 ms | 0.5 BPM / 20 ms |
| 128 BPM + white noise | 0.043 | 1.5 ms | 0.5 BPM / 20 ms |
| loop.wav, 30 s | 0.043 | 0.6 ms | 0.5 BPM / 20 ms |

Interpreted cost for the 30 s file: decode 0.283 s, envelope 0.609 s, grid 0.069 s,
**0.96 s total**. The envelope is 2809 STFT frames; the grid is one length-8192 autocorrelation
plus a 201-point joint period search. No native code runs.

**The finding that fixed the phase:** a broadband onset curve locks the beat grid to the
*offbeats*. A hi-hat excites every bin and a kick excites eight, so broadband flux says the
hat is the larger event — measured 236 ms out at 128 BPM and 324 ms out at 92 BPM, half a beat
in both cases. Scoring beat phase on `full + 3·low` instead overrules it, because the deck's
job is aligning kicks. Tipping point is between weights 1 and 2; weight 8 changes no digit.

**Second finding, derived not fitted:** spectral flux peaks `0.75 · window` samples *before*
the transient that caused it. Flux is positive only while a transient sits in the second half
of the analysis window, and it is largest where the Hann slope is steepest — at three quarters
of the window. That is a fixed 32 ms grid offset at these settings, and it is now a field on
the envelope rather than a constant anyone has to remember.

**Third:** an integer autocorrelation lag is a bracket, not a tempo. One frame is 5 BPM wide at
174 BPM, and parabolic interpolation on the comb score still left 0.52 BPM of error — a whole
beat of drift over forty bars. Replacing it with a joint (period, phase) matched-filter search
over ±2 frames put every case under 0.05 BPM, because a matched filter's period resolution is
set by the track length rather than by the hop.

Size: 7 files, 5 of them library. No new native surface — the C ABI is still 21 functions.

Not measured: real recorded material. Every number above comes from synthetics or from the
bundled synthetic loop, so the detector is proven correct on signals whose answer was known in
advance and unproven on anything else. Also open: the interpreter reads WAVE only. mp3 and
flac analysis needs one native call handing back PCM, not a decoder written in Haxe.

## Review — v1 key

`make check` → 35/35 in 3.8 s. `make` still builds arm64.

| Case | Tonic | Mode | Gap to runner-up |
|---|---|---|---|
| I-V-vi-IV in C, bass-doubled | C | major | 0.123 |
| i-iv-V-i in A, major dominant | A | minor | 0.101 |
| the C progression, +6 semitones | F# | major | 0.097 |

| Chroma case | Leak out of the played class | Tuning error |
|---|---|---|
| A4 = 440 Hz | 0.076 | 0.3 cents |
| A4 sharp by 25 cents | 0.086 | 0.2 cents |

Interpreted cost on the 30 s loop: chroma + key **0.53 s**, against 0.62 s for the onset
envelope. 174 frames of a length-4096 STFT, plus a quarter-pass at stride 4 for tuning.

**The decision that set the range:** the chromagram starts at C3, not at C1. Below about
100 Hz a semitone is narrower than two FFT bins at this window, so a filterbank there cannot
tell notes apart, and widening the window to fix it costs time resolution across the whole
track. Nothing is lost, because folding to pitch classes removes the octave — a 65 Hz bass
note is counted through its second harmonic at 130 Hz, in the same class.

**Energy is split, not rounded.** Each bin's magnitude is divided between the two semitones it
falls between on the log-frequency axis, so adjacent filters sum to exactly one at every
frequency. Rounding each bin to its nearest semitone instead would drop most of a note at
C3, where a semitone spans 2.7 bins.

**Tuning is a circular mean, and its length is the guard.** A track mastered 40 cents flat
would otherwise put 40% of every note in the neighbouring class. The deviations are averaged
as unit vectors at angle `2πd`, which makes the ±50 cent wrap free; the resultant's length
then reports whether there was a tuning to find at all. On the percussive loop it is under
the 0.05 floor and the estimate correctly returns 0.

Size: 3 new files, 417 lines; `Grid` lost its sidecar block to `Sidecar`, which now owns the
one cache file for both facts. Cache renamed `<path>.grid.json` → `<path>.analysis.json`.
No new native surface — the C ABI is still 21 functions.

**Open, and now measurable:** the confidence gap does not separate a keyed track from an
unkeyed one. The percussive loop, which has no key, scores 0.09; the synthetic A minor
progression, which does, scores 0.10. So a threshold that would let the deck say "no key"
is not yet justified by anything measured, and finding it needs real material. Also unbuilt:
spectral whitening, which would stop a bass-heavy mix over-weighting its root.

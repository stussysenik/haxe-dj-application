package dj.analysis;

import dj.dsp.Fft;
import dj.dsp.Signal;
import haxe.ds.Vector;

/**
	Energy folded onto the twelve pitch classes, C at index 0.

	A chromagram throws away the octave and keeps the note. That single act is what makes a
	key estimate possible from a mixdown: a bass playing C1, a pad playing C4 and a lead
	playing C6 are three different spectra and one pitch class, and it is the pitch-class
	histogram — not the spectrum — that a listener hears as a key.
**/
typedef Chromagram = {
	final fps:Float;

	/**
		Cents the track is sharp of A=440 equal temperament, in (-50, 50].

		Not cosmetic. The filterbank below splits each bin's energy between the two nearest
		semitones, so a track mastered 40 cents flat would put 40% of every note into its
		neighbour and smear the histogram across the circle. Measuring the offset once and
		shifting the filter centres by it costs one extra quarter-pass over the spectrum.
	**/
	final tuning:Float;

	/** One 12-vector per frame, each summing to 1. **/
	final frames:Array<Vector<Float>>;

	/** Mean over the frames that were above the silence floor, summing to 1. **/
	final mean:Vector<Float>;
}

/**
	Chromagram from a linear STFT.

	Three decisions carry it.

	**A semitone filterbank, not a bin lookup.** At a 341 ms window and 12 kHz the spectrum
	is spaced 2.93 Hz, and a semitone at C3 is 7.8 Hz — under three bins. Rounding each bin to
	its nearest semitone would therefore quantise a note's energy onto whichever bin happened
	to be closest and lose the rest. Instead each bin's magnitude is split linearly between the
	two semitones it falls between, on the *log*-frequency axis. Adjacent triangles then sum to
	exactly one at every frequency — a partition of unity — so folding conserves energy and no
	bin is counted twice or dropped.

	**The bottom of the range is C3, not C1.** Below about 100 Hz a semitone is narrower than
	two bins and the filterbank stops being able to tell notes apart; going lower would need a
	window several times longer, which costs time resolution everywhere. Nothing is lost that
	matters, because folding removes the octave: a 65 Hz bass note has a strong second harmonic
	at 130 Hz that lands in the same pitch class. The bass is still counted — one octave up.

	**Every frame gets one vote.** Each frame is normalised to unit sum before averaging, so a
	loud drop and a quiet intro contribute equally and the key is decided by how long a pitch
	class is present rather than by how loud it got. Frames under 2% of the loudest are dropped
	instead of normalised, because scaling silence up to unit sum would let dither vote.

	What this deliberately does not do is whiten the spectral envelope. A mix with a very loud
	bass still weights the root more than a flat one would. The Krumhansl profiles downstream
	already expect the tonic to dominate, so the bias points the right way; correcting it is
	only worth doing if a measurement shows it overshooting.
**/
class Chroma {
	public static inline var CLASSES = 12;

	/** 341 ms at 12 kHz: 2.93 Hz bins, which resolves a semitone down to about 100 Hz. **/
	static inline var WINDOW = 4096;

	static inline var HOP = 2048;

	/** C3 (130.8 Hz) to C7 (2093 Hz). Four octaves is where pitched content lives. **/
	static inline var MIDI_LO = 48;

	static inline var MIDI_HI = 96;

	/** Frames sampled for the tuning estimate. A global constant does not need every frame. **/
	static inline var TUNING_STRIDE = 4;

	/** Below this resultant length the deviations are noise, not a tuning; report zero. **/
	static inline var TUNING_COHERENCE = 0.05;

	/** Fraction of the loudest frame under which a frame is silence and does not vote. **/
	static inline var SILENCE = 0.02;

	static final INV_LN2 = 1.0 / Math.log(2.0);

	public static function of(sig:Signal):Chromagram {
		final bins = (WINDOW >> 1) + 1;
		final frames = Std.int((sig.data.length - WINDOW) / HOP) + 1;
		if (frames < 2)
			throw "signal is too short for a chromagram";

		final fft = Fft.of(WINDOW >> 1);
		final win = Fft.hann(WINDOW);
		final mag = new Vector<Float>(bins, 0.0);
		final hz = sig.rate / WINDOW;

		var kLo = Std.int(midiHz(MIDI_LO - 0.5) / hz);
		if (kLo < 1)
			kLo = 1;
		var kHi = Std.int(midiHz(MIDI_HI + 0.5) / hz) + 1;
		if (kHi > bins - 1)
			kHi = bins - 1;
		if (kHi <= kLo)
			throw "analysis rate is too low for a chromagram";

		final semis = estimateTuning(fft, win, mag, sig, frames, kLo, kHi, hz);

		// Filterbank taps, precomputed once: which bin, which two pitch classes it straddles,
		// and how much of it belongs to the lower one.
		final tapBin = [];
		final tapLo = [];
		final tapHi = [];
		final tapW = [];
		for (k in kLo...kHi + 1) {
			final p = pitchOf(k * hz, semis);
			if (p < MIDI_LO || p >= MIDI_HI)
				continue;
			final i = Std.int(Math.ffloor(p));
			tapBin.push(k);
			tapLo.push(i % CLASSES);
			tapHi.push((i + 1) % CLASSES);
			tapW.push(1.0 - (p - i));
		}
		if (tapBin.length == 0)
			throw "no analysis bins fall inside the chroma range";

		final bin = Vector.fromArrayCopy(tapBin);
		final lo = Vector.fromArrayCopy(tapLo);
		final hi = Vector.fromArrayCopy(tapHi);
		final w = Vector.fromArrayCopy(tapW);
		final taps = bin.length;

		final out = new Array<Vector<Float>>();
		final sums = new Array<Float>();
		var loudest = 0.0;

		for (t in 0...frames) {
			fft.realMagnitudes(sig.data, t * HOP, win, mag);
			final c = new Vector<Float>(CLASSES, 0.0);
			var sum = 0.0;
			for (j in 0...taps) {
				final m = mag[bin[j]];
				c[lo[j]] += m * w[j];
				c[hi[j]] += m * (1.0 - w[j]);
				sum += m;
			}
			out.push(c);
			sums.push(sum);
			if (sum > loudest)
				loudest = sum;
		}

		final floor = loudest * SILENCE;
		final mean = new Vector<Float>(CLASSES, 0.0);
		var voted = 0;
		for (t in 0...frames) {
			final c = out[t];
			final sum = sums[t];
			if (sum <= 0)
				continue;
			for (i in 0...CLASSES)
				c[i] /= sum;
			if (sum < floor)
				continue;
			voted++;
			for (i in 0...CLASSES)
				mean[i] += c[i];
		}
		if (voted > 0)
			for (i in 0...CLASSES)
				mean[i] /= voted;

		return {fps: sig.rate / HOP, tuning: semis * 100.0, frames: out, mean: mean};
	}

	/**
		Reference-tuning offset in semitones, as the circular mean of every bin's deviation
		from the nearest equal-tempered pitch, weighted by magnitude.

		Circular rather than arithmetic because the deviation lives on a circle: -49 cents and
		+49 cents are two cents apart, and an arithmetic mean of the two is 0, which is the one
		answer that is wrong. Mapping a deviation `d` semitones to the angle `2πd` and summing
		unit vectors makes the wrap-around free. The resultant's *length* is the by-product that
		makes the estimate safe — a percussive track has deviations spread uniformly around the
		circle, they cancel, and a short resultant reports "no tuning found" rather than the
		angle of the noise.
	**/
	static function estimateTuning(fft:Fft, win:Vector<Float>, mag:Vector<Float>, sig:Signal, frames:Int, kLo:Int, kHi:Int,
			hz:Float):Float {
		final n = kHi - kLo + 1;
		final cos = new Vector<Float>(n, 0.0);
		final sin = new Vector<Float>(n, 0.0);
		for (j in 0...n) {
			final p = pitchOf((kLo + j) * hz, 0.0);
			final a = 2.0 * Math.PI * (p - Math.round(p));
			cos[j] = Math.cos(a);
			sin[j] = Math.sin(a);
		}

		var sr = 0.0;
		var si = 0.0;
		var total = 0.0;
		var t = 0;
		while (t < frames) {
			fft.realMagnitudes(sig.data, t * HOP, win, mag);
			for (j in 0...n) {
				final m = mag[kLo + j];
				sr += m * cos[j];
				si += m * sin[j];
				total += m;
			}
			t += TUNING_STRIDE;
		}

		if (total <= 0)
			return 0.0;
		if (Math.sqrt(sr * sr + si * si) / total < TUNING_COHERENCE)
			return 0.0;
		return Math.atan2(si, sr) / (2.0 * Math.PI);
	}

	/** MIDI pitch of a frequency, given a reference `semis` semitones sharp of A=440. **/
	static inline function pitchOf(f:Float, semis:Float):Float
		return 69.0 + 12.0 * Math.log(f / 440.0) * INV_LN2 - semis;

	static inline function midiHz(p:Float):Float
		return 440.0 * Math.pow(2.0, (p - 69.0) / 12.0);
}

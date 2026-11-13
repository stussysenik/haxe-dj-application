package dj.analysis;

import dj.analysis.Onsets.Envelope;
import dj.dsp.Fft;
import haxe.ds.Vector;

/**
	Tempo, beat phase and downbeat phase from an onset envelope.

	Three stages, each answering one question the previous one cannot.

	**How long is the period?** Autocorrelate the onset curve. A periodic envelope correlates
	with itself at its period and at every multiple of it, which is exactly the problem:
	the raw autocorrelation cannot tell 128 BPM from 64 BPM, and its highest peak is usually
	the wrong one. So the score for a candidate lag is a *harmonic comb* — the correlation at
	the lag plus a decaying share of the correlation at two, three and four times it. The true
	period collects every term; half the true period collects only the even ones; twice the
	true period misses the strongest term entirely.

	The comb narrows the octave ambiguity but does not close it, because a strict subdivision
	of the true tempo also lands on every comb tooth. That is closed by a prior — a
	log-Gaussian centred at 130 BPM, one of the few places where a musical convention rather
	than a signal property decides. It is stated as a number here rather than buried in a
	threshold so it can be argued with.

	**Where does the first beat fall, and what is the period exactly?** One question, not two.
	Sum the envelope at every beat position of a candidate impulse train and take the maximum —
	a matched filter — but sweep the period as well as the offset, because the comb only ever
	resolved the period to the integer lag it was searched on. One frame is 5 BPM wide at
	174 BPM, and half a frame of error is a whole beat of drift over forty bars. The matched
	filter spans the whole track, so its period resolution is set by the track length instead.
	This works only because the grid is isochronous, which it is by design (see `Grid`).

	**Which beat starts the bar?** The same matched filter over the low-band envelope, with a
	stride of `beatsPerBar` and only the beats already found as candidates. A kick on beat 1 is
	what makes a downbeat audible in almost all four-on-the-floor material; the broadband curve
	would score all four beats nearly equally, since every beat carries a transient.

	Both phases are sub-frame: a parabola through the winning score and its two neighbours puts
	the true maximum between samples, so a 10.7 ms hop yields a phase good to a few
	milliseconds.
**/
class Tempo {
	static inline var MIN_BPM = 70.0;
	static inline var MAX_BPM = 190.0;

	/** Centre of the tempo prior, in BPM, and its width in octaves. **/
	static inline var PRIOR_BPM = 130.0;

	static inline var PRIOR_OCTAVES = 0.7;

	/** Number of comb teeth. Beyond four, teeth land past the useful range of the ACF. **/
	static inline var TEETH = 4;

	/** Half-width and resolution of the joint period search, in analysis frames. **/
	static inline var REFINE_FRAMES = 2.0;

	static inline var REFINE_STEPS = 100;

	/**
		Vote weights for the beat-phase curve. The low band outvotes broadband 3:1 because a DJ
		deck aligns kicks; broadband is not zeroed so material with no kick still has a phase.
		Measured tipping point on the offbeat-hat test signals is between 1 and 2 — 3 is the
		margin, and 8 changes no measurement.
	**/
	static inline var FULL_W = 1.0;

	static inline var LOW_W = 3.0;

	public static function estimate(env:Envelope, beatsPerBar = 4):Grid {
		final acf = autocorrelation(env.full);
		final fps = env.fps;

		final minLag = Std.int(Math.ceil(60.0 * fps / MAX_BPM));
		final maxLag = Std.int(Math.ffloor(60.0 * fps / MIN_BPM));
		if (maxLag <= minLag + 2 || maxLag * TEETH + 1 >= acf.length)
			throw "signal is too short to hold a tempo estimate";

		final span = maxLag - minLag + 1;
		final scores = new Vector<Float>(span, 0.0);
		var total = 0.0;
		var bestAt = 0;
		for (i in 0...span) {
			final lag = minLag + i;
			var s = 0.0;
			for (k in 1...TEETH + 1) {
				// Widen each tooth by one frame: the true period is fractional, so its k-th
				// multiple drifts off the integer index the deeper into the comb it goes.
				final idx = lag * k;
				var m = acf[idx];
				if (acf[idx - 1] > m)
					m = acf[idx - 1];
				if (acf[idx + 1] > m)
					m = acf[idx + 1];
				s += m / k;
			}
			s *= prior(60.0 * fps / lag);
			scores[i] = s;
			total += s;
			if (s > scores[bestAt])
				bestAt = i;
		}

		final mean = total / span;
		final confidence = mean > 0 ? scores[bestAt] / mean : 0.0;

		// The comb resolves the period only to the integer lag it was searched on: at 174 BPM
		// one frame is 5 BPM wide, and a half-frame error accumulates into a whole beat over
		// forty bars. So the integer lag is a bracket, not an answer. Refine it by asking which
		// (period, phase) pair actually explains the envelope best — the matched filter spans
		// the entire track, so its period resolution is set by the track length rather than by
		// the hop.
		final pulse = beatPulse(env);
		var period = minLag + bestAt + 0.0;
		var beatPhase = 0.0;
		var best = -1.0;
		for (i in 0...REFINE_STEPS * 2 + 1) {
			final p = minLag + bestAt + REFINE_FRAMES * (i - REFINE_STEPS) / REFINE_STEPS;
			if (p < 2)
				continue;
			final m = matched(pulse, p);
			if (m.score > best) {
				best = m.score;
				period = p;
				beatPhase = m.phi;
			}
		}

		final bpm = 60.0 * fps / period;
		final seconds = 60.0 / bpm;
		final m = downbeat(env.low, period, beatPhase, beatsPerBar);

		var firstBeat = env.origin + beatPhase / fps;
		if (firstBeat >= seconds)
			firstBeat -= seconds;
		return new Grid(bpm, firstBeat, firstBeat + m * seconds, confidence, beatsPerBar);
	}

	/**
		Normalised autocorrelation of `v`, mean removed.

		Via the FFT because the direct form is O(n²): a 30 s track at 94 fps is 2800 frames, so
		direct autocorrelation is ~8 M multiply-adds against ~200 k for a pair of length-8192
		transforms. The mean is subtracted first — a rectified envelope is non-negative, and
		its DC component alone produces a triangular correlation that swamps the periodic part.

		Each lag is divided by the number of overlapping samples that produced it, so a long
		lag is not penalised for having fewer terms in its sum.
	**/
	static function autocorrelation(v:Vector<Float>):Vector<Float> {
		final len = v.length;
		var mean = 0.0;
		for (i in 0...len)
			mean += v[i];
		mean /= len;

		final n = Fft.nextPow2(len * 2);
		final fft = Fft.of(n);
		final re = new Vector<Float>(n, 0.0);
		final im = new Vector<Float>(n, 0.0);
		for (i in 0...len)
			re[i] = v[i] - mean;

		fft.forward(re, im);
		// |X|² is the transform of the autocorrelation — the Wiener-Khinchin identity. The
		// zero padding to 2n is what makes it the linear correlation rather than the circular
		// one, which would wrap the end of the track onto its beginning.
		for (i in 0...n) {
			re[i] = re[i] * re[i] + im[i] * im[i];
			im[i] = 0.0;
		}
		fft.inverse(re, im);

		final out = new Vector<Float>(len, 0.0);
		final zero = re[0];
		if (zero <= 0)
			return out;
		for (t in 0...len)
			out[t] = re[t] / zero * (len / (len - t));
		return out;
	}

	/**
		The curve the beat phase is matched against: broadband flux plus low-band flux.

		Both are unit RMS, so the weights are a straight vote between two questions — *did a
		transient happen* and *did it carry kick weight*. Broadband alone is ambiguous by half a
		beat on four-on-the-floor material: an offbeat hat is a wider-band event than a kick and
		produces more flux, so the broadband matched filter locks to the hats. Measured on the
		test signals, broadband-only lands 236 ms out at 128 BPM and 324 ms out at 92 BPM — half
		a beat in both cases, exactly the failure the low-band vote exists to overrule.
	**/
	static function beatPulse(env:Envelope):Vector<Float> {
		final n = env.full.length;
		final out = new Vector<Float>(n, 0.0);
		for (i in 0...n)
			out[i] = env.full[i] * FULL_W + env.low[i] * LOW_W;
		return out;
	}

	/**
		Matched filter: the best phase for an impulse train of the given `period`, and the mean
		envelope value under its taps.

		Every candidate offset is scored over the same number of taps, so offsets compare
		directly — scoring "as many taps as fit" would reward early offsets for sampling the
		envelope more often. The score is divided by the tap count so that *periods* compare
		directly too, which is what makes the joint search possible.

		The returned score is the parabola's peak value, not the winning sample's value.
		Without that, the score curve across period candidates is quantised by the same integer
		phase grid the refinement exists to escape.
	**/
	static function matched(v:Vector<Float>, period:Float):{phi:Float, score:Float} {
		final offsets = Std.int(Math.ceil(period));
		final taps = Std.int((v.length - 2 - offsets) / period);
		if (taps < 1)
			return {phi: 0.0, score: 0.0};

		final scores = new Vector<Float>(offsets, 0.0);
		var bestAt = 0;
		for (p in 0...offsets) {
			var s = 0.0;
			var x = p + 0.0;
			for (_ in 0...taps) {
				s += lerp(v, x);
				x += period;
			}
			scores[p] = s;
			if (s > scores[bestAt])
				bestAt = p;
		}

		// Neighbours wrap: beat phase is circular modulo one period.
		final lo = scores[(bestAt - 1 + offsets) % offsets];
		final mid = scores[bestAt];
		final hi = scores[(bestAt + 1) % offsets];
		final d = parabolic(lo, mid, hi);

		var phi = bestAt + d;
		if (phi < 0)
			phi += period;
		if (phi >= period)
			phi -= period;
		return {phi: phi, score: (mid - 0.25 * (lo - hi) * d) / taps};
	}

	/**
		Which of the first `beatsPerBar` beats starts the bar.

		Candidates are beats, not arbitrary offsets: the bar phase is a choice among the beats
		the previous stage already located, so searching between them could only produce a
		downbeat that is not on the grid.
	**/
	static function downbeat(v:Vector<Float>, period:Float, beatPhase:Float, beatsPerBar:Int):Int {
		final step = period * beatsPerBar;
		final taps = Std.int((v.length - 2 - beatPhase - step) / step);
		if (taps < 1)
			return 0;

		var best = 0;
		var bestScore = -1.0;
		for (m in 0...beatsPerBar) {
			var s = 0.0;
			var x = beatPhase + m * period;
			for (_ in 0...taps) {
				s += lerp(v, x);
				x += step;
			}
			if (s > bestScore) {
				bestScore = s;
				best = m;
			}
		}
		return best;
	}

	static inline function prior(bpm:Float):Float {
		final d = Math.log(bpm / PRIOR_BPM) / 0.6931471805599453; // log2
		return Math.exp(-0.5 * d * d / (PRIOR_OCTAVES * PRIOR_OCTAVES));
	}

	/** Offset in [-0.5, 0.5] of the parabola's vertex through three evenly spaced points. **/
	static inline function parabolic(lo:Float, mid:Float, hi:Float):Float {
		final d = lo - 2.0 * mid + hi;
		return d == 0.0 ? 0.0 : 0.5 * (lo - hi) / d;
	}

	static inline function lerp(v:Vector<Float>, x:Float):Float {
		final i = Std.int(x);
		final f = x - i;
		return v[i] * (1.0 - f) + v[i + 1] * f;
	}
}

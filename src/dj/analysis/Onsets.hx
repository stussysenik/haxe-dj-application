package dj.analysis;

import dj.dsp.Fft;
import dj.dsp.Signal;
import haxe.ds.Vector;

/**
	Two onset-strength curves sampled at `fps` frames per second.

	`full` is broadband spectral flux — every transient in the mix, which is what a tempo
	estimate wants. `low` is the same measurement restricted to bins under 200 Hz, which is
	the kick drum's band, and that is what a downbeat estimate wants. Producing both from one
	STFT pass costs a second accumulator inside a loop that was already running.
**/
typedef Envelope = {
	final fps:Float;

	/**
		Seconds to add to `frame / fps` to get the time of the transient that produced it.

		Not a fudge factor — it falls out of the window shape. A transient at sample `s`
		contributes to frame `t` with Hann weight `w(s - t·hop)`, so as `t` advances the weight
		climbs, peaks when the transient sits mid-window, then falls. Flux is the frame-to-frame
		*increase*, so it is positive only while the transient is in the second half of the
		window, and it is largest where Hann's slope is steepest — at three quarters of the
		window. The flux peak therefore lands `0.75 · window` samples before the transient, on
		every transient, at every tempo. Ignoring it costs 32 ms of grid offset at these
		settings, which is audible.
	**/
	final origin:Float;

	final full:Vector<Float>;
	final low:Vector<Float>;
}

/**
	Spectral-flux onset detection.

	The measurement is one idea: a transient is a moment when energy *appears* in many
	frequency bins at once. So take the short-time magnitude spectrum, subtract the previous
	frame's, keep only the increases, and sum across bins. Decreases are discarded because a
	note ending is not an onset — that half-wave rectification is the entire difference
	between a flux curve and a naive spectral-difference curve, and without it a steady rhythm
	produces a flat line.

	Three refinements, each earning its place:

	- **Logarithmic compression** `log(1 + λ·m)`. Perceived loudness is roughly logarithmic, so
	  a linear flux is dominated by whatever is loudest and goes blind to a hi-hat under a bass
	  line. λ sets where compression starts biting; 1000 puts -60 dBFS comfortably above zero.

	- **Local-mean subtraction.** A dense section has a higher flux floor than a sparse one.
	  Subtracting a moving mean over roughly half a second and rectifying makes the curve
	  measure *contrast against its neighbourhood* rather than absolute level, so one threshold
	  works across an entire track.

	- **Unit RMS.** Downstream comparisons — comb scores, peak thresholds — are then in units
	  of the track's own onset strength rather than in units of its mastering level.

	Parameters are fixed rather than exposed. A 42.7 ms window at 12 kHz resolves 23 Hz, which
	separates a kick fundamental from its first harmonic; a 10.7 ms hop is finer than the
	~30 ms window in which human beat perception is unanimous, so the grid's resolution is
	limited by the parabolic refinement downstream and not by this hop.
**/
class Onsets {
	/** Rate the signal is decimated to before analysis. **/
	public static inline var ANALYSIS_RATE = 12000.0;

	static inline var WINDOW = 512;
	static inline var HOP = 128;
	static inline var LOW_HZ = 200.0;
	static inline var COMPRESS = 1000.0;
	static inline var CONTRAST_SECONDS = 0.5;

	/** Runs the STFT and returns the broadband and low-band onset-strength curves. **/
	public static function envelope(sig:Signal):Envelope {
		final bins = (WINDOW >> 1) + 1;
		final frames = Std.int((sig.data.length - WINDOW) / HOP) + 1;
		if (frames < 4)
			throw "signal is too short for onset detection";

		final fft = Fft.of(WINDOW >> 1);
		final win = Fft.hann(WINDOW);
		final fps = sig.rate / HOP;

		// Highest bin still inside the kick band. At least 1, so a downsampled signal with
		// coarse bins still has something to sum.
		var lowBin = Std.int(LOW_HZ * WINDOW / sig.rate);
		if (lowBin < 1)
			lowBin = 1;

		var cur = new Vector<Float>(bins, 0.0);
		var prev = new Vector<Float>(bins, 0.0);
		final full = new Vector<Float>(frames, 0.0);
		final low = new Vector<Float>(frames, 0.0);

		for (t in 0...frames) {
			fft.realMagnitudes(sig.data, t * HOP, win, cur);
			for (k in 0...bins)
				cur[k] = Math.log(1.0 + COMPRESS * cur[k]);

			if (t > 0) {
				var fSum = 0.0;
				var lSum = 0.0;
				for (k in 0...bins) {
					final d = cur[k] - prev[k];
					if (d > 0) {
						fSum += d;
						if (k <= lowBin)
							lSum += d;
					}
				}
				full[t] = fSum;
				low[t] = lSum;
			}

			final swap = prev;
			prev = cur;
			cur = swap;
		}

		final half = Std.int(CONTRAST_SECONDS * fps);
		contrast(full, half);
		contrast(low, half);
		return {fps: fps, origin: 0.75 * WINDOW / sig.rate, full: full, low: low};
	}

	/**
		Onset times in seconds.

		The grid does not use these — a comb filter reads the continuous curve, which carries
		more information than a thresholded peak list. They exist because the surface draws
		them, and because a peak list is the cheapest way to see by eye whether the envelope
		is picking up the right moments.
	**/
	public static function peaks(env:Envelope, threshold = 0.9, minGapSeconds = 0.04):Array<Float> {
		final v = env.full;
		final n = v.length;
		final gap = Std.int(minGapSeconds * env.fps);
		final out = [];
		var last = -gap - 1;
		for (i in 1...n - 1) {
			if (v[i] < threshold || i - last <= gap)
				continue;
			// Strict on the left, non-strict on the right, so a plateau reports once.
			if (v[i] <= v[i - 1] || v[i] < v[i + 1])
				continue;
			if (i > 1 && v[i] <= v[i - 2])
				continue;
			if (i < n - 2 && v[i] < v[i + 2])
				continue;
			out.push(env.origin + i / env.fps);
			last = i;
		}
		return out;
	}

	/**
		Rectified contrast against a moving mean, then scaled to unit RMS. In place.

		Prefix sums make the moving mean O(n) rather than O(n·window); at 94 fps over a 30
		minute set that is the difference between a millisecond and a second.
	**/
	static function contrast(v:Vector<Float>, halfWin:Int):Void {
		final n = v.length;
		if (halfWin < 1)
			halfWin = 1;

		final ps = new Vector<Float>(n + 1, 0.0);
		for (i in 0...n)
			ps[i + 1] = ps[i] + v[i];

		for (i in 0...n) {
			final a = i - halfWin < 0 ? 0 : i - halfWin;
			final b = i + halfWin + 1 > n ? n : i + halfWin + 1;
			final d = v[i] - (ps[b] - ps[a]) / (b - a);
			v[i] = d > 0 ? d : 0.0;
		}

		var sum = 0.0;
		for (i in 0...n)
			sum += v[i] * v[i];
		final rms = Math.sqrt(sum / n);
		if (rms > 0)
			for (i in 0...n)
				v[i] /= rms;
	}
}

package dj.dsp;

import haxe.ds.Vector;

/**
	Iterative radix-2 FFT, and the real-input transform built on top of it.

	Why this exists in Haxe when the C++ core already links signalsmith-linear: analysis is
	offline. It never touches the audio callback, so it does not need SIMD, and paying a
	foreign-function boundary for it would cost the one thing that matters here — the ability
	to run the whole DSP under `haxe --interp` and see a result in about a second.

	Two mechanisms carry the speed:

	1. **Precomputed twiddles and a precomputed bit-reversal table.** Both depend only on the
	   transform size, so they are built once per size and cached in `of()`. A transform that
	   recomputes `Math.cos` inside the butterfly loop spends most of its time in libm.

	2. **Real input packed into a half-length complex transform.** A length-`N` real signal
	   carries the same information as a length-`N/2` complex one: pack the even samples into
	   the real part and the odd samples into the imaginary part, transform at `N/2`, then
	   untangle. That halves the butterfly count, and the untangle step is O(N).

	The untangle is the only non-obvious algebra. With `z[i] = x[2i] + j*x[2i+1]` and
	`Z = FFT(z)`, the even- and odd-sample spectra come back as

	    E[k] = (Z[k] + conj(Z[n-k])) / 2
	    O[k] = -j * (Z[k] - conj(Z[n-k])) / 2

	because a real sequence has a conjugate-symmetric spectrum, and the full spectrum is
	`X[k] = E[k] + W^k * O[k]` — the same decimation-in-time recombination the butterfly does,
	applied once by hand at the outermost stage.

	Instances hold scratch buffers and are not thread-safe. That is deliberate: analysis is
	single-threaded by construction, and the alternative — allocating scratch per call —
	is what makes naive DSP slow.
**/
class Fft {
	/** Transform size, always a power of two. **/
	public final n:Int;

	final cosTable:Vector<Float>;
	final sinTable:Vector<Float>;
	final rev:Vector<Int>;

	// Scratch for realMagnitudes: the packed half-length complex signal, and the
	// length-2n twiddles the untangle step needs.
	final packRe:Vector<Float>;
	final packIm:Vector<Float>;
	final untangleRe:Vector<Float>;
	final untangleIm:Vector<Float>;

	static final cache = new Map<Int, Fft>();

	/** Returns the cached transform of size `n`, building it on first use. **/
	public static function of(n:Int):Fft {
		var f = cache.get(n);
		if (f == null) {
			f = new Fft(n);
			cache.set(n, f);
		}
		return f;
	}

	function new(n:Int) {
		if (n < 2 || (n & (n - 1)) != 0)
			throw 'Fft size must be a power of two, got $n';
		this.n = n;

		final half = n >> 1;
		cosTable = new Vector<Float>(half, 0.0);
		sinTable = new Vector<Float>(half, 0.0);
		for (k in 0...half) {
			final a = -2.0 * Math.PI * k / n;
			cosTable[k] = Math.cos(a);
			sinTable[k] = Math.sin(a);
		}

		// Bit reversal reorders the input so the in-place butterflies land in natural order.
		var bits = 0;
		while ((1 << bits) < n)
			bits++;
		rev = new Vector<Int>(n, 0);
		for (i in 0...n) {
			var r = 0;
			for (b in 0...bits)
				if ((i & (1 << b)) != 0)
					r |= 1 << (bits - 1 - b);
			rev[i] = r;
		}

		packRe = new Vector<Float>(n, 0.0);
		packIm = new Vector<Float>(n, 0.0);
		untangleRe = new Vector<Float>(n, 0.0);
		untangleIm = new Vector<Float>(n, 0.0);
		for (k in 0...n) {
			final a = -Math.PI * k / n; // W_{2n}^k
			untangleRe[k] = Math.cos(a);
			untangleIm[k] = Math.sin(a);
		}
	}

	/** In-place forward complex transform. `re` and `im` must both have length `n`. **/
	public function forward(re:Vector<Float>, im:Vector<Float>):Void {
		for (i in 0...n) {
			final j = rev[i];
			if (j > i) {
				var t = re[i];
				re[i] = re[j];
				re[j] = t;
				t = im[i];
				im[i] = im[j];
				im[j] = t;
			}
		}

		var len = 2;
		while (len <= n) {
			final half = len >> 1;
			final step = Std.int(n / len);
			var base = 0;
			while (base < n) {
				var k = 0;
				for (j in 0...half) {
					final a = base + j;
					final b = a + half;
					final wr = cosTable[k];
					final wi = sinTable[k];
					final xr = re[b] * wr - im[b] * wi;
					final xi = re[b] * wi + im[b] * wr;
					re[b] = re[a] - xr;
					im[b] = im[a] - xi;
					re[a] += xr;
					im[a] += xi;
					k += step;
				}
				base += len;
			}
			len <<= 1;
		}
	}

	/**
		In-place inverse complex transform, scaled by 1/n.

		`IDFT(X) = conj(DFT(conj(X)))/n`, and conjugating both ends is the same as swapping the
		real and imaginary arrays — so the inverse is the forward transform with its arguments
		exchanged. No second code path, no second twiddle table.
	**/
	public function inverse(re:Vector<Float>, im:Vector<Float>):Void {
		forward(im, re);
		final s = 1.0 / n;
		for (i in 0...n) {
			re[i] *= s;
			im[i] *= s;
		}
	}

	/**
		Magnitude spectrum of `2n` real samples taken from `src` at `offset`, multiplied by
		`window` (also length `2n`). Writes `n + 1` bins into `out`, from DC to Nyquist.

		Bins are scaled by `2/N` so a unit-amplitude sinusoid reads as its own amplitude times
		the window's coherent gain — that is, the numbers stay in signal units rather than in
		units of transform length, which keeps the log compression downstream meaningful.
	**/
	public function realMagnitudes(src:Vector<Float>, offset:Int, window:Vector<Float>, out:Vector<Float>):Void {
		for (i in 0...n) {
			final e = i << 1;
			packRe[i] = src[offset + e] * window[e];
			packIm[i] = src[offset + e + 1] * window[e + 1];
		}
		forward(packRe, packIm);

		// Z[0] is its own conjugate partner, so DC and Nyquist both fall out of it directly.
		final z0r = packRe[0];
		final z0i = packIm[0];
		final scale = 1.0 / n; // == 2/N

		for (k in 0...n) {
			final kk = (n - k) & (n - 1);
			final zr = packRe[k];
			final zi = packIm[k];
			final cr = packRe[kk];
			final ci = -packIm[kk];

			final er = (zr + cr) * 0.5;
			final ei = (zi + ci) * 0.5;
			final dr = (zr - cr) * 0.5;
			final di = (zi - ci) * 0.5;
			// O = -j * (Z - conj(Z[n-k])) / 2
			final or0 = di;
			final oi = -dr;

			final wr = untangleRe[k];
			final wi = untangleIm[k];
			final xr = er + (or0 * wr - oi * wi);
			final xi = ei + (or0 * wi + oi * wr);
			out[k] = Math.sqrt(xr * xr + xi * xi) * scale;
		}
		out[n] = (z0r - z0i < 0 ? z0i - z0r : z0r - z0i) * scale;
	}

	/** Periodic Hann window of length `n`, the standard choice for overlapped analysis. **/
	public static function hann(n:Int):Vector<Float> {
		final w = new Vector<Float>(n, 0.0);
		for (i in 0...n)
			w[i] = 0.5 - 0.5 * Math.cos(2.0 * Math.PI * i / n);
		return w;
	}

	/** Smallest power of two greater than or equal to `v`. **/
	public static function nextPow2(v:Int):Int {
		var n = 1;
		while (n < v)
			n <<= 1;
		return n;
	}
}

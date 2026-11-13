import dj.analysis.Chroma;
import dj.analysis.Key;
import dj.analysis.Onsets;
import dj.analysis.Tempo;
import dj.dsp.Fft;
import dj.dsp.Signal;
import dj.dsp.Wav;
import haxe.io.Bytes;
import haxe.ds.Vector;

/**
	Measurement harness for the analysis layer.

	    make check                            # or: haxe -cp src --run Test

	Every case reports the number it measured next to the bound it had to beat, because a
	green tick alone cannot show a detector drifting toward its tolerance. The synthetic
	signals are generated from a fixed-seed xorshift, so a regression is a regression and not
	a reseed.

	What the signals are built to break:

	- **Offbeat hats** at every half beat. A tempo estimator that trusts the tallest
	  autocorrelation peak reports double tempo on these.
	- **A quiet kick on beats 2, 3 and 4.** The downbeat is decided by the low band only, so
	  a broadband decision would be a coin flip among four equal candidates.
	- **A phase that is not a whole number of analysis frames.** With a 10.7 ms hop, a phase
	  quantised to the frame grid could not measure better than ±5 ms; the parabolic
	  refinement is what the millisecond bounds below are testing.
	- **A relative pair.** The C major and A minor progressions below share six of their seven
	  pitch classes. A key estimator that only counted which notes occurred would answer them
	  identically; only the profile weighting can separate them, so these two cases are the
	  ones that fail first if the profiles or the rotation are wrong.
	- **A tuning offset of a quarter semitone.** Exactly the worst case for a filterbank that
	  splits each bin between two semitones: uncorrected it puts a quarter of every note into
	  the neighbouring pitch class.
**/
class Test {
	static var failures = 0;
	static var rows:Array<String> = [];

	static function main() {
		final t0 = haxe.Timer.stamp();

		fftAgainstDft();
		fftRoundTrip();
		wavRoundTrip();

		tempoCase("tempo 128", 128.0, 0.137, 0.0);
		tempoCase("tempo 92", 92.0, 0.400, 0.0);
		tempoCase("tempo 174", 174.0, 0.051, 0.0);
		tempoCase("tempo 128 +noise", 128.0, 0.137, 0.06);

		onsetCase();

		chromaCase();
		keyCase("key C major", C_MAJOR, 0, false);
		keyCase("key A minor", A_MINOR, 9, true);
		keyCase("key F# major", transpose(C_MAJOR, 6), 6, false);

		realFile();

		Sys.println("case                    measured        bound       ");
		for (r in rows)
			Sys.println(r);
		Sys.println('${failures == 0 ? "pass" : "FAIL"}    ${rows.length - failures}/${rows.length} '
			+ 'in ${fmt(haxe.Timer.stamp() - t0, 2)} s');
		Sys.exit(failures == 0 ? 0 : 1);
	}

	// --- cases ----------------------------------------------------------------------------

	/** The real-input transform must agree with the definition it is an optimisation of. **/
	static function fftAgainstDft() {
		final n = 64;
		final x = new Vector<Float>(n, 0.0);
		final ones = new Vector<Float>(n, 1.0);
		for (i in 0...n)
			x[i] = noise();

		final got = new Vector<Float>((n >> 1) + 1, 0.0);
		Fft.of(n >> 1).realMagnitudes(x, 0, ones, got);

		var worst = 0.0;
		for (k in 0...(n >> 1) + 1) {
			var re = 0.0;
			var im = 0.0;
			for (i in 0...n) {
				final a = -2.0 * Math.PI * k * i / n;
				re += x[i] * Math.cos(a);
				im += x[i] * Math.sin(a);
			}
			final want = Math.sqrt(re * re + im * im) * 2.0 / n;
			final d = Math.abs(want - got[k]);
			if (d > worst)
				worst = d;
		}
		check("fft vs dft", worst, 1e-12, "max err");
	}

	static function fftRoundTrip() {
		final n = 256;
		final re = new Vector<Float>(n, 0.0);
		final im = new Vector<Float>(n, 0.0);
		final re0 = new Vector<Float>(n, 0.0);
		for (i in 0...n) {
			re[i] = noise();
			re0[i] = re[i];
		}
		final fft = Fft.of(n);
		fft.forward(re, im);
		fft.inverse(re, im);

		var worst = 0.0;
		for (i in 0...n) {
			final d = Math.abs(re[i] - re0[i]);
			if (d > worst)
				worst = d;
		}
		check("fft round trip", worst, 1e-12, "max err");
	}

	/** A 16-bit stereo file must decode to the mean of its channels, to within one LSB. **/
	static function wavRoundTrip() {
		final frames = 4096;
		final rate = 48000;
		final left = new Vector<Float>(frames, 0.0);
		final right = new Vector<Float>(frames, 0.0);
		for (i in 0...frames) {
			left[i] = Math.sin(2.0 * Math.PI * 440.0 * i / rate) * 0.8;
			right[i] = Math.sin(2.0 * Math.PI * 660.0 * i / rate) * 0.5;
		}

		final sig = Wav.decodeMono(wave16(left, right, rate), rate);
		var worst = 0.0;
		for (i in 0...frames) {
			final d = Math.abs(sig.data[i] - (left[i] + right[i]) * 0.5);
			if (d > worst)
				worst = d;
		}
		// 1.5 LSB: half an LSB of rounding, plus the 32767/32768 asymmetry between an encoder
		// that cannot reach +1.0 and a decoder scaled so that -32768 is exactly -1.0.
		check("wav 16-bit stereo", worst, 1.5 / 32768.0, "max err");
		check("wav rate", Math.abs(sig.rate - rate), 0.001, "Hz err");
	}

	static function tempoCase(name:String, bpm:Float, phase:Float, noiseAmp:Float) {
		final sig = clicks(bpm, phase, 16.0, noiseAmp);
		final grid = Tempo.estimate(Onsets.envelope(sig));

		check('$name bpm', Math.abs(grid.bpm - bpm), 0.5, "BPM err");
		check('$name beat', Math.abs(grid.firstBeat - phase) * 1000, 20.0, "ms err");
		check('$name bar', Math.abs(grid.firstDownbeat - phase) * 1000, 20.0, "ms err");
	}

	/**
		Onsets are checked for placement, not for count.

		A count check would pass on a detector that fired at the right rate in the wrong places,
		and it would fail here for an uninteresting reason: the synthetic kick is a pure 55 Hz
		sine, so its broadband flux is genuinely small and some kicks fall under the threshold.
		Placement is the property the surface will draw and the grid will be judged against —
		every peak must land on the half-beat grid, and no offbeat may be missed.
	**/
	static function onsetCase() {
		final bpm = 128.0;
		final seconds = 16.0;
		final phase = 0.137;
		final period = 60.0 / bpm;
		final peaks = Onsets.peaks(Onsets.envelope(clicks(bpm, phase, seconds, 0.0)));

		var worst = 0.0;
		for (t in peaks) {
			final k = Math.round((t - phase) / (period * 0.5));
			final d = Math.abs(t - (phase + k * period * 0.5)) * 1000.0;
			if (d > worst)
				worst = d;
		}
		check("onset placement", worst, 25.0, "ms err");

		var missed = 0;
		var k = 0;
		while (phase + (k + 0.5) * period < seconds - 0.25) {
			final want = phase + (k + 0.5) * period;
			var hit = false;
			for (t in peaks)
				if (Math.abs(t - want) < 0.025)
					hit = true;
			if (!hit)
				missed++;
			k++;
		}
		check("onset offbeat recall", missed, 0, "misses");
	}

	/**
		A sustained tone must land in one pitch class, and its detuning must be measured.

		A pure sine is the only signal whose correct chromagram is known exactly: one class at
		1.0 and eleven at 0.0. Anything the filterbank leaks shows up directly as `1 - c[A]`.
		The second half of the case retunes the same tone a quarter of a semitone sharp, which
		without a tuning correction would leak a quarter of its energy into A# by construction —
		so the bound on the sharp case is a bound on the tuning estimator, not on the filterbank.
	**/
	static function chromaCase() {
		final a4 = Chroma.of(tone(440.0, 4.0));
		check("chroma A440", 1.0 - a4.mean[9], 0.1, "leak");
		check("chroma tuning 0", Math.abs(a4.tuning), 3.0, "cents");

		final sharp = Chroma.of(tone(440.0 * Math.pow(2.0, 0.25 / 12.0), 4.0));
		check("chroma A +25c", 1.0 - sharp.mean[9], 0.1, "leak");
		check("chroma tuning +25c", Math.abs(sharp.tuning - 25.0), 5.0, "cents");
	}

	// I-V-vi-IV in C, and i-iv-V-i in A. Root first in each voicing; the bass doubles it an
	// octave down. The minor progression uses a major V, which is what puts G# in the
	// histogram and is the only pitch class separating it from its relative major.
	static final C_MAJOR = [[60, 64, 67], [67, 71, 74], [69, 72, 76], [65, 69, 72]];
	static final A_MINOR = [[69, 72, 76], [62, 65, 69], [64, 68, 71], [69, 72, 76]];

	static function keyCase(name:String, chords:Array<Array<Int>>, tonic:Int, minor:Bool) {
		final key = Key.estimate(Chroma.of(progression(chords, 1.0, 2)).mean);
		final d = (key.tonic - tonic + 12) % 12;
		check('$name tonic', d < 12 - d ? d : 12 - d, 0, "semitones");
		check('$name mode', key.minor == minor ? 0 : 1, 0, "mismatch");
		atLeast('$name gap', key.confidence, 0.05, "r gap");
	}

	/** The bundled 30 s loop is a 128 BPM synthetic; it is the only end-to-end evidence here. **/
	static function realFile() {
		final path = "testdata/loop.wav";
		if (!sys.FileSystem.exists(path))
			return;
		final t0 = haxe.Timer.stamp();
		final sig = Wav.load(path, Onsets.ANALYSIS_RATE);
		final grid = Tempo.estimate(Onsets.envelope(sig));
		final elapsed = haxe.Timer.stamp() - t0;

		check("loop.wav bpm", Math.abs(grid.bpm - 128.0), 0.5, "BPM err");
		// The loop's first beat is at t=0, which the grid reports as one period minus rounding
		// because `firstBeat` is the first beat at or after zero.
		check("loop.wav beat", Math.abs(grid.firstBeat - grid.period) * 1000.0, 20.0, "ms err");
		atLeast("loop.wav confidence", grid.confidence, 4.0, "x mean");
		check("loop.wav 30 s analysis", elapsed, 4.0, "seconds");
	}

	// --- signal generation ----------------------------------------------------------------

	/**
		Kick on every beat, accented on the downbeat, plus a hat on every offbeat.

		The kick is a 55 Hz sine under a 40 ms exponential decay, so nearly all of its energy is
		inside the 200 Hz low band and almost none of it is spread across the broadband curve.
		The hat is a 4 ms white-noise burst: flat, so it does reach the low band, but with a few
		hundredths of the kick's energy there against many times the kick's broadband flux.
		That asymmetry is the test — it is what makes the broadband phase wrong by half a beat.
	**/
	static function clicks(bpm:Float, phase:Float, seconds:Float, noiseAmp:Float):Signal {
		final rate = Onsets.ANALYSIS_RATE;
		final n = Std.int(seconds * rate);
		final data = new Vector<Float>(n, 0.0);
		final period = 60.0 / bpm;

		var beat = 0;
		while (true) {
			final t = phase + beat * period;
			if (t >= seconds)
				break;
			final amp = beat % 4 == 0 ? 1.0 : 0.55;
			burst(data, Std.int(t * rate), rate, 55.0, 0.04, amp);
			burst(data, Std.int((t + period * 0.5) * rate), rate, 0.0, 0.004, 0.3);
			beat++;
		}

		if (noiseAmp > 0)
			for (i in 0...n)
				data[i] += noise() * noiseAmp;
		return {rate: rate, data: data};
	}

	/** An exponentially decaying tone, or a noise burst when `hz` is zero. **/
	static function burst(data:Vector<Float>, at:Int, rate:Float, hz:Float, decay:Float, amp:Float) {
		final len = Std.int(decay * 6.0 * rate);
		for (i in 0...len) {
			final j = at + i;
			if (j >= data.length)
				return;
			final t = i / rate;
			final e = Math.exp(-t / decay) * amp;
			data[j] += hz > 0 ? e * Math.sin(2.0 * Math.PI * hz * t) : e * noise();
		}
	}

	/** A steady sine. The one signal whose chromagram is known in closed form. **/
	static function tone(hz:Float, seconds:Float):Signal {
		final rate = Onsets.ANALYSIS_RATE;
		final n = Std.int(seconds * rate);
		final data = new Vector<Float>(n, 0.0);
		for (i in 0...n)
			data[i] = Math.sin(2.0 * Math.PI * hz * i / rate);
		return {rate: rate, data: data};
	}

	/**
		A chord progression, one chord per `dur` seconds, played `repeats` times.

		Each note is three harmonics under an exponential decay, and each chord's root is
		doubled an octave below at a higher amplitude. Both details are there because they are
		what real material does and what the estimator has to survive: the harmonics put energy
		on pitch classes nobody played — a note's third harmonic is a fifth above it — and the
		bass doubling is what breaks the tie between a key and its relative, since the two
		differ mainly in which pitch class the bass sits on.
	**/
	static function progression(chords:Array<Array<Int>>, dur:Float, repeats:Int):Signal {
		final rate = Onsets.ANALYSIS_RATE;
		final len = Std.int(dur * rate);
		final data = new Vector<Float>(len * chords.length * repeats, 0.0);
		var at = 0;
		for (_ in 0...repeats)
			for (chord in chords) {
				pluck(data, at, rate, midiHz(chord[0] - 12), len, 1.0);
				for (note in chord)
					pluck(data, at, rate, midiHz(note), len, 0.6);
				at += len;
			}
		return {rate: rate, data: data};
	}

	static function pluck(data:Vector<Float>, at:Int, rate:Float, hz:Float, len:Int, amp:Float) {
		final nyquist = rate * 0.5;
		for (i in 0...len) {
			final j = at + i;
			if (j >= data.length)
				return;
			final t = i / rate;
			// 10 ms attack ramp: an instantaneous start is a step, and a step is broadband.
			var e = Math.exp(-t / 1.2) * amp;
			if (t < 0.01)
				e *= t / 0.01;
			var v = 0.0;
			for (h in 1...4) {
				final f = hz * h;
				if (f >= nyquist)
					break;
				v += Math.sin(2.0 * Math.PI * f * t) / h;
			}
			data[j] += e * v;
		}
	}

	static function transpose(chords:Array<Array<Int>>, semitones:Int):Array<Array<Int>>
		return chords.map(c -> c.map(n -> n + semitones));

	static inline function midiHz(p:Int):Float
		return 440.0 * Math.pow(2.0, (p - 69) / 12.0);

	/** Minimal 16-bit PCM WAVE container, used to prove the reader against known samples. **/
	static function wave16(left:Vector<Float>, right:Vector<Float>, rate:Int):Bytes {
		final frames = left.length;
		final dataLen = frames * 4;
		final b = Bytes.alloc(44 + dataLen);
		b.blit(0, Bytes.ofString("RIFF"), 0, 4);
		b.setInt32(4, 36 + dataLen);
		b.blit(8, Bytes.ofString("WAVEfmt "), 0, 8);
		b.setInt32(16, 16); // fmt chunk size
		b.setUInt16(20, 1); // PCM
		b.setUInt16(22, 2); // channels
		b.setInt32(24, rate);
		b.setInt32(28, rate * 4); // byte rate
		b.setUInt16(32, 4); // block align
		b.setUInt16(34, 16); // bits
		b.blit(36, Bytes.ofString("data"), 0, 4);
		b.setInt32(40, dataLen);
		for (i in 0...frames) {
			b.setUInt16(44 + i * 4, Math.round(left[i] * 32767) & 0xFFFF);
			b.setUInt16(46 + i * 4, Math.round(right[i] * 32767) & 0xFFFF);
		}
		return b;
	}

	// xorshift32: deterministic across targets, unlike Math.random.
	static var seed = 0x2545F491;

	static function noise():Float {
		seed ^= seed << 13;
		seed ^= seed >>> 17;
		seed ^= seed << 5;
		return (seed >>> 8) / 8388608.0 - 1.0;
	}

	// --- reporting --------------------------------------------------------------------------

	static function check(name:String, measured:Float, bound:Float, unit:String)
		row(name, measured, measured <= bound, "<= " + fmt(bound, 6) + " " + unit);

	static function atLeast(name:String, measured:Float, bound:Float, unit:String)
		row(name, measured, measured >= bound, ">= " + fmt(bound, 6) + " " + unit);

	static function row(name:String, measured:Float, ok:Bool, bound:String) {
		if (!ok)
			failures++;
		rows.push(pad(name, 22) + pad(fmt(measured, 6), 14) + pad(bound, 22) + (ok ? "ok" : "FAIL"));
	}

	static function pad(s:String, w:Int):String {
		while (s.length < w)
			s += " ";
		return s + " ";
	}

	static function fmt(v:Float, digits:Int):String {
		final p = Math.pow(10, digits);
		return Std.string(Math.round(v * p) / p);
	}
}

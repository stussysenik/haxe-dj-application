package dj.analysis;

import haxe.ds.Vector;

/**
	A key estimate: a tonic, a mode, and how far ahead of its rivals it finished.

	The method is Krumhansl-Schmuckler. Take the track's pitch-class histogram, correlate it
	against a template of what each of the 24 keys is supposed to look like, and take the
	best fit. The templates are not derived from music theory — they are Krumhansl and
	Kessler's 1982 probe-tone ratings, the average of how well listeners judged each of the
	twelve chromatic pitches to *fit* a preceding key-establishing context. So the estimate
	answers the question a listener answers, from data a listener produced.

	Two properties make the correlation the right comparison rather than a dot product. It is
	invariant to the histogram's scale, so a busy track and a sparse one are judged alike; and
	it is invariant to its mean, so the flat pedestal that every real mix has — every pitch
	class is present a little — cancels instead of dragging all 24 scores up together.

	The known failure is the relative pair. C major and A minor share seven pitch classes, so
	their profiles differ mostly in which of C and A carries the most weight, and a progression
	that leans on the wrong one flips the answer. That is why `confidence` is the gap to the
	runner-up rather than the winning correlation: a track with r=0.9 and a 0.01 gap is a
	coin flip, and the surface should show it as one.
**/
class Key {
	/** 0 = C. **/
	public final tonic:Int;

	public final minor:Bool;

	/** Pearson correlation of the chroma against the winning profile, in [-1, 1]. **/
	public final correlation:Float;

	/** Correlation gap to the best of the other 23 candidates. **/
	public final confidence:Float;

	static final NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];

	// Krumhansl & Kessler (1982), probe-tone ratings by scale degree, tonic first.
	static final MAJOR = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
	static final MINOR = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];

	public var name(get, never):String;

	inline function get_name():String
		return NAMES[tonic] + (minor ? " minor" : " major");

	/**
		Camelot wheel position, the notation a DJ actually mixes on.

		The wheel is the circle of fifths with the relative minor sharing each spoke, so
		neighbouring numbers differ by one accidental and the letter swaps mode without moving.
		8B is C major by convention, and a minor key takes the number of the major a minor
		third above it — which is exactly its relative major.
	**/
	public var camelot(get, never):String;

	function get_camelot():String {
		final relative = minor ? (tonic + 3) % 12 : tonic;
		return (((relative * 7) % 12 + 7) % 12 + 1) + (minor ? "A" : "B");
	}

	public function new(tonic:Int, minor:Bool, correlation:Float, confidence:Float) {
		this.tonic = tonic;
		this.minor = minor;
		this.correlation = correlation;
		this.confidence = confidence;
	}

	/**
		Best-fitting key for a 12-vector of pitch-class weights, C first.

		Takes the histogram rather than a `Chromagram` so the profiles can be tested against a
		hand-written vector with no audio in the loop.
	**/
	public static function estimate(chroma:Vector<Float>):Key {
		var best = -2.0;
		var second = -2.0;
		var bestTonic = 0;
		var bestMinor = false;

		for (m in 0...2) {
			final profile = m == 0 ? MAJOR : MINOR;
			for (r in 0...Chroma.CLASSES) {
				final score = correlate(chroma, profile, r);
				if (score > best) {
					second = best;
					best = score;
					bestTonic = r;
					bestMinor = m == 1;
				} else if (score > second)
					second = score;
			}
		}
		return new Key(bestTonic, bestMinor, best, best - second);
	}

	/** Pearson correlation between `chroma` read from `rot` and a tonic-first profile. **/
	static function correlate(chroma:Vector<Float>, profile:Array<Float>, rot:Int):Float {
		var mc = 0.0;
		var mp = 0.0;
		for (i in 0...Chroma.CLASSES) {
			mc += chroma[i];
			mp += profile[i];
		}
		mc /= Chroma.CLASSES;
		mp /= Chroma.CLASSES;

		var num = 0.0;
		var dc = 0.0;
		var dp = 0.0;
		for (i in 0...Chroma.CLASSES) {
			final x = chroma[(rot + i) % Chroma.CLASSES] - mc;
			final y = profile[i] - mp;
			num += x * y;
			dc += x * x;
			dp += y * y;
		}
		final den = Math.sqrt(dc * dp);
		return den > 0 ? num / den : 0.0;
	}

	public function toString():String
		return '$name ($camelot, r ${Math.round(correlation * 100) / 100}, gap ${Math.round(confidence * 100) / 100})';

	public function toJson():Dynamic
		return {tonic: tonic, minor: minor, correlation: correlation, confidence: confidence};

	public static function fromJson(o:Dynamic):Key
		return new Key(o.tonic, o.minor, o.correlation, o.confidence);
}

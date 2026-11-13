package dj.dsp;

import haxe.ds.Vector;

/**
	Mono audio at a known rate, normalised to roughly [-1, 1].

	The analysis layer's only currency. Everything upstream of it — a WAV file, a synthesised
	click train in a test — produces one of these, and everything downstream consumes one, so
	no analysis code ever needs to know about channel layouts, sample formats, or file paths.

	`Vector` rather than `Array` because hxcpp compiles it to a raw contiguous buffer with no
	bounds check on release builds, which is the difference between the STFT loop being memory
	bound and being dispatch bound.
**/
typedef Signal = {
	/** Samples per second. Fractional because decimation rarely divides evenly. **/
	final rate:Float;

	final data:Vector<Float>;
}

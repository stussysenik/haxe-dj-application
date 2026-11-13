package dj.dsp;

import haxe.io.Bytes;
import haxe.ds.Vector;

/**
	RIFF/WAVE reader that produces a `Signal` directly.

	The C++ core already decodes audio through miniaudio, so why decode again here: the
	analysis layer must run under `haxe --interp`, where no native code is linked at all. A
	reader that only understands WAVE is ~120 lines; routing analysis through the native
	decoder would mean either a second C ABI or a build dependency in every test.

	The limit that buys: compressed formats are not analysable in the interpreter yet. When
	mp3/flac analysis is needed, the fix is one native call that hands back PCM, not a decoder
	written in Haxe.

	Decode, downmix and decimation happen in a single pass. Two reasons, both about size:
	a full-rate intermediate for a 30-second stereo file is 2.9 M samples that nothing reads,
	and onset detection wants roughly 12 kHz anyway — above that the extra bins cost FFT time
	and contribute almost nothing to a transient's rising edge.

	Decimation is a boxcar average over `decim` input frames, not a designed anti-alias filter.
	A boxcar is a sinc lowpass with its first null exactly at the new sample rate, so energy
	that folds back comes from the sidelobes only. For onset detection — which measures how
	fast broadband energy rises, not what frequency it sits at — the folded residue is
	indistinguishable from the transient that produced it.
**/
class Wav {
	// Sample encodings, resolved once from the fmt chunk so the inner loop switches on an Int
	// rather than re-deriving the format from (formatTag, bitsPerSample) per sample.
	static inline var U8 = 0;
	static inline var I16 = 1;
	static inline var I24 = 2;
	static inline var I32 = 3;
	static inline var F32 = 4;
	static inline var F64 = 5;

	static inline var FMT_PCM = 1;
	static inline var FMT_FLOAT = 3;
	static inline var FMT_EXTENSIBLE = 0xFFFE;

	/** Reads `path` and returns mono audio decimated to at most `targetRate`. **/
	#if sys
	public static function load(path:String, targetRate:Float):Signal {
		return decodeMono(sys.io.File.getBytes(path), targetRate);
	}
	#end

	/** Decodes an in-memory WAVE file to mono, decimated to at most `targetRate`. **/
	public static function decodeMono(bytes:Bytes, targetRate:Float):Signal {
		if (bytes.length < 12 || bytes.getString(0, 4) != "RIFF" || bytes.getString(8, 4) != "WAVE")
			throw "not a RIFF/WAVE file";

		var formatTag = -1;
		var channels = 0;
		var rate = 0;
		var bits = 0;
		var dataPos = -1;
		var dataLen = 0;

		// Chunk walk rather than a fixed 44-byte header read: real files carry LIST, fact and
		// cue chunks in front of the audio, and a fixed offset reads those as samples.
		var pos = 12;
		while (pos + 8 <= bytes.length) {
			final id = bytes.getString(pos, 4);
			final size = bytes.getInt32(pos + 4);
			final body = pos + 8;
			if (size < 0)
				break;
			switch (id) {
				case "fmt ":
					formatTag = bytes.getUInt16(body);
					channels = bytes.getUInt16(body + 2);
					rate = bytes.getInt32(body + 4);
					bits = bytes.getUInt16(body + 14);
					// WAVE_FORMAT_EXTENSIBLE hides the real tag in the first two bytes of the
					// SubFormat GUID; every 24-bit file and most multichannel files use it.
					if (formatTag == FMT_EXTENSIBLE && size >= 40)
						formatTag = bytes.getUInt16(body + 24);
				case "data":
					dataPos = body;
					dataLen = size;
				case _:
			}
			pos = body + size + (size & 1); // chunks are word aligned
		}

		if (dataPos < 0 || channels < 1 || rate < 1)
			throw "WAVE file has no usable fmt/data chunk";
		if (dataPos + dataLen > bytes.length)
			dataLen = bytes.length - dataPos; // truncated file: read what is there

		final kind = encoding(formatTag, bits);
		final bytesPerSample = bits >> 3;
		final stride = bytesPerSample * channels;
		final frames = Std.int(dataLen / stride);

		var decim = Std.int(rate / targetRate);
		if (decim < 1)
			decim = 1;
		final outLen = Std.int(frames / decim);
		if (outLen < 1)
			throw "WAVE file is too short to analyse";

		final out = new Vector<Float>(outLen, 0.0);
		final inv = 1.0 / (channels * decim);
		var acc = 0.0;
		var held = 0;
		var w = 0;
		for (f in 0...frames) {
			var p = dataPos + f * stride;
			for (_ in 0...channels) {
				acc += sample(bytes, p, kind);
				p += bytesPerSample;
			}
			if (++held == decim) {
				if (w == outLen)
					break;
				out[w++] = acc * inv;
				acc = 0.0;
				held = 0;
			}
		}

		return {rate: rate / decim, data: out};
	}

	static function encoding(formatTag:Int, bits:Int):Int {
		return switch [formatTag, bits] {
			case [FMT_PCM, 8]: U8;
			case [FMT_PCM, 16]: I16;
			case [FMT_PCM, 24]: I24;
			case [FMT_PCM, 32]: I32;
			case [FMT_FLOAT, 32]: F32;
			case [FMT_FLOAT, 64]: F64;
			case _: throw 'unsupported WAVE encoding: format $formatTag, $bits bits';
		}
	}

	static inline function sample(b:Bytes, p:Int, kind:Int):Float {
		return switch kind {
			case U8: (b.get(p) - 128) / 128.0;
			case I16: (b.getUInt16(p) << 16 >> 16) / 32768.0;
			case I24: (b.get(p) | (b.get(p + 1) << 8) | (b.get(p + 2) << 24 >> 8)) / 8388608.0;
			case I32: b.getInt32(p) / 2147483648.0;
			case F32: b.getFloat(p);
			default: b.getDouble(p);
		}
	}
}

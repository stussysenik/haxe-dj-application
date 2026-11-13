import dj.Core;

/**
	Headless harness for the v0 spine.

	It exists to answer one question with a number rather than an opinion: what fraction of
	the callback budget does a stem-native deck with time-stretching actually consume? Until
	that number is on the record there is no basis for deciding whether stretching stays in
	the audio callback or moves behind a ring buffer, and no basis for adding a surface on
	top of it.

	    ./build/dj                 device opens, decks idle
	    ./build/dj <audio-file>    deck 0 plays it at four tempi, cost reported at each
**/
class Main {
	static inline var SAMPLE_RATE = 48000;
	static inline var BUFFER_FRAMES = 256;

	static function main() {
		final rc = Core.engineStart(SAMPLE_RATE, BUFFER_FRAMES);
		if (rc != 0) {
			Sys.println('engine  failed rc=$rc');
			Sys.exit(1);
		}

		final sr = Core.sampleRate();
		final bf = Core.bufferFrames();
		Sys.println('engine  ${sr} Hz  ${bf} frames  ${fmt(bf / sr * 1000, 2)} ms budget');

		final args = Sys.args();
		if (args.length == 0) {
			Sys.println('idle    no file given');
			Core.engineStop();
			return;
		}

		final path = args[0];
		final t0 = haxe.Timer.stamp();
		final lrc = Core.deckLoad(0, path);
		if (lrc != 0) {
			Sys.println('load    failed rc=$lrc  $path');
			Core.engineStop();
			Sys.exit(1);
		}
		final stems = Core.deckStemCount(0);
		Sys.println('load    ${fmt(haxe.Timer.stamp() - t0, 2)} s  '
			+ '${fmt(Core.deckDuration(0), 1)} s audio  ${stems} bus'
			+ (stems == 1 ? '' : 'es'));

		Core.deckPlay(0, 1);

		// Four tempi rather than one: the stretcher's cost is not flat across playback rate,
		// and the worst case is what the budget has to hold.
		for (ratio in [1.0, 0.92, 1.08, 1.5]) {
			Core.deckSetTempo(0, ratio);
			Core.resetPeak();
			Sys.sleep(1.5);
			Sys.println('tempo   ${fmt(ratio, 2)}x  peak ${fmt(Core.cpuPeak() * 100, 1)}%'
				+ '  pos ${fmt(Core.deckPosition(0), 2)} s  xruns ${Core.xruns()}');
		}

		Core.deckPlay(0, 0);
		Core.deckUnload(0);
		Core.engineStop();
		Core.collect();
		Sys.println('done    xruns ${Core.xruns()}');
	}

	static function fmt(v:Float, digits:Int):String {
		final p = Math.pow(10, digits);
		return Std.string(Math.round(v * p) / p);
	}
}

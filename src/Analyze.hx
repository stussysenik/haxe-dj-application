import dj.analysis.Chroma;
import dj.analysis.Key;
import dj.analysis.Onsets;
import dj.analysis.Sidecar;
import dj.analysis.Tempo;
import dj.dsp.Wav;

/**
	Offline analysis, one file at a time.

	    make grid FILE=testdata/loop.wav      # or: haxe -cp src --run Analyze <file>

	Runs in the interpreter because nothing here touches the native core. That is the point:
	changing a comb weight and seeing the BPM move takes one command and no compile step,
	which is the difference between tuning a detector and guessing at one.

	Writes `<path>.analysis.json` beside the audio unless `--dry` is passed.
**/
class Analyze {
	static function main() {
		final args = Sys.args();
		final files = args.filter(a -> !StringTools.startsWith(a, "-"));
		final dry = args.indexOf("--dry") >= 0;

		if (files.length == 0) {
			Sys.println("usage: Analyze <audio.wav> [--dry]");
			Sys.exit(1);
		}

		for (path in files) {
			final t0 = haxe.Timer.stamp();
			final sig = Wav.load(path, Onsets.ANALYSIS_RATE);
			final tLoad = haxe.Timer.stamp();

			final env = Onsets.envelope(sig);
			final tEnv = haxe.Timer.stamp();

			final grid = Tempo.estimate(env);
			final onsets = Onsets.peaks(env);
			final tGrid = haxe.Timer.stamp();

			final cg = Chroma.of(sig);
			final key = Key.estimate(cg.mean);
			final tEnd = haxe.Timer.stamp();

			final seconds = sig.data.length / sig.rate;
			Sys.println('file    $path');
			Sys.println('signal  ${f(seconds, 1)} s  ${Math.round(sig.rate)} Hz  '
				+ '${env.full.length} frames at ${f(env.fps, 1)} fps');
			Sys.println('onsets  ${onsets.length}  (${f(onsets.length / seconds, 2)} per second)');
			Sys.println('tempo   ${f(grid.bpm, 2)} BPM  confidence ${f(grid.confidence, 2)}');
			Sys.println('phase   beat ${Math.round(grid.firstBeat * 1000)} ms  '
				+ 'bar ${Math.round(grid.firstDownbeat * 1000)} ms  '
				+ 'beat ${Math.round((grid.firstDownbeat - grid.firstBeat) / grid.period) + 1} '
				+ 'of ${grid.beatsPerBar}');
			Sys.println('chroma  ${cg.frames.length} frames at ${f(cg.fps, 1)} fps  '
				+ 'tuning ${f(cg.tuning, 1)} cents');
			Sys.println('key     ${key.name}  ${key.camelot}  r ${f(key.correlation, 2)}  '
				+ 'gap ${f(key.confidence, 2)}');
			Sys.println('time    decode ${f(tLoad - t0, 3)} s  envelope ${f(tEnv - tLoad, 3)} s  '
				+ 'grid ${f(tGrid - tEnv, 3)} s  key ${f(tEnd - tGrid, 3)} s  '
				+ 'total ${f(tEnd - t0, 3)} s');

			if (!dry) {
				Sidecar.save(path, {grid: grid, key: key});
				Sys.println('wrote   ${Sidecar.path(path)}');
			}
		}
	}

	static function f(v:Float, digits:Int):String {
		final p = Math.pow(10, digits);
		return Std.string(Math.round(v * p) / p);
	}
}

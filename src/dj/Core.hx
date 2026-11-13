package dj;

/**
	The Haxe view of `core/include/dj_core.h`.

	Every function here is a direct call into the C++ core — hxcpp emits the call inline, so
	there is no marshalling layer, no wrapper object, and nothing for the garbage collector
	to trace across the boundary. That is the reason the surface is flat: a deck is an `Int`,
	never a pointer, so no Haxe value can ever outlive or alias a realtime buffer.

	`@:buildXml` injects the native build description. hxcpp invokes the compiler with its
	working directory set to the output folder, not the repo root, so every path here is
	anchored to `${DJ_ROOT}` — a define the Makefile fills with an absolute path. Guessing a
	relative prefix instead would silently couple the native build to the value of `-cpp`.
**/
@:keep
@:include("dj_core.h")
@:buildXml('
<files id="djcore">
  <compilerflag value="-std=c++17"/>
  <compilerflag value="-I${DJ_ROOT}/core/include"/>
  <compilerflag value="-I${DJ_ROOT}/core/src"/>
  <compilerflag value="-I${DJ_ROOT}/core/vendor"/>
  <compilerflag value="-I${DJ_ROOT}/core/vendor/signalsmith-stretch"/>
  <compilerflag value="-I${DJ_ROOT}/core/vendor/signalsmith-linear-repo/include"/>
  <compilerflag value="-DMA_NO_ENCODING"/>
  <compilerflag value="-DMA_NO_GENERATION"/>
  <file name="${DJ_ROOT}/core/src/engine.cpp"/>
</files>

<target id="haxe">
  <files id="djcore"/>
  <section if="macos">
    <vflag name="-framework" value="CoreAudio"/>
    <vflag name="-framework" value="AudioToolbox"/>
    <vflag name="-framework" value="CoreFoundation"/>
  </section>
</target>

<files id="haxe">
  <compilerflag value="-I${DJ_ROOT}/core/include"/>
</files>
')
extern class Core {
	// --- engine ---------------------------------------------------------------------------

	@:native("dj_engine_start")
	static function engineStart(sampleRate:Int, bufferFrames:Int):Int;

	@:native("dj_engine_stop")
	static function engineStop():Void;

	@:native("dj_engine_sample_rate")
	static function sampleRate():Int;

	@:native("dj_engine_buffer_frames")
	static function bufferFrames():Int;

	/** Worst callback cost since the last reset, as a fraction of the callback budget. **/
	@:native("dj_engine_cpu_peak")
	static function cpuPeak():Float;

	@:native("dj_engine_reset_peak")
	static function resetPeak():Void;

	@:native("dj_engine_xruns")
	static function xruns():Int;

	// --- tracks ---------------------------------------------------------------------------

	@:native("dj_deck_load")
	static function deckLoad(deck:Int, path:cpp.ConstCharStar):Int;

	@:native("dj_deck_unload")
	static function deckUnload(deck:Int):Void;

	/** Frees retired track buffers. UI thread only, on a slow cadence. **/
	@:native("dj_collect")
	static function collect():Void;

	@:native("dj_deck_duration")
	static function deckDuration(deck:Int):Float;

	@:native("dj_deck_stem_count")
	static function deckStemCount(deck:Int):Int;

	// --- transport ------------------------------------------------------------------------

	@:native("dj_deck_play")
	static function deckPlay(deck:Int, on:Int):Void;

	@:native("dj_deck_is_playing")
	static function deckIsPlaying(deck:Int):Int;

	@:native("dj_deck_seek")
	static function deckSeek(deck:Int, seconds:Float):Void;

	@:native("dj_deck_position")
	static function deckPosition(deck:Int):Float;

	// --- sound ----------------------------------------------------------------------------

	@:native("dj_deck_set_tempo")
	static function deckSetTempo(deck:Int, ratio:Float):Void;

	@:native("dj_deck_tempo")
	static function deckTempo(deck:Int):Float;

	@:native("dj_deck_set_pitch")
	static function deckSetPitch(deck:Int, semitones:Float):Void;

	@:native("dj_deck_set_stem_gain")
	static function deckSetStemGain(deck:Int, stem:Int, gain:cpp.Float32):Void;

	@:native("dj_deck_set_gain")
	static function deckSetGain(deck:Int, gain:cpp.Float32):Void;
}

/** Stem bus indices. Mirrors the DJ_STEM_* defines in dj_core.h. **/
enum abstract Stem(Int) to Int {
	var Drums = 0;
	var Bass = 1;
	var Vocals = 2;
	var Other = 3;
}

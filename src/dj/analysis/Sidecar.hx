package dj.analysis;

/** Everything the offline pass derived about one track. **/
typedef Analysis = {
	final grid:Grid;

	/**
		Null only when the track was too short for a chromagram.

		No confidence threshold is applied, and one would not yet be defensible: the bundled
		percussive loop — which has no key at all — scores a 0.09 gap, against 0.10 for a
		synthetic A minor progression that does. The gap separates a strong estimate from a
		weak one, not a keyed track from an unkeyed one; the measurement that would set that
		second threshold needs real material.
	**/
	final key:Null<Key>;
}

/**
	The analysis cache, stored beside the audio as `<path>.analysis.json`.

	A sibling file rather than a database: the stem sidecar already uses `<path>.stems/`, so
	one convention covers both, and a cache the user can delete in a file manager needs no
	invalidation logic.

	Grid and key share one file because one pass produces both and the deck consumes both. Two
	files would be two things to keep in step, and they would disagree the first time an
	analysis was interrupted between the writes.
**/
class Sidecar {
	public static inline function path(audioPath:String):String
		return audioPath + ".analysis.json";

	#if sys
	public static function save(audioPath:String, a:Analysis):Void {
		sys.io.File.saveContent(path(audioPath), haxe.Json.stringify({
			grid: a.grid.toJson(),
			key: a.key == null ? null : a.key.toJson()
		}));
	}

	/** Returns the cached analysis, or null when there is none or it cannot be parsed. **/
	public static function load(audioPath:String):Null<Analysis> {
		final p = path(audioPath);
		if (!sys.FileSystem.exists(p))
			return null;
		try {
			final o:Dynamic = haxe.Json.parse(sys.io.File.getContent(p));
			final key:Null<Key> = o.key == null ? null : Key.fromJson(o.key);
			return {grid: Grid.fromJson(o.grid), key: key};
		} catch (_:Dynamic)
			return null;
	}
	#end
}

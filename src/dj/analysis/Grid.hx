package dj.analysis;

/**
	A track's beat grid: a tempo, a phase, and a bar length.

	Three numbers describe every beat in the track because the grid is *isochronous* — one
	constant period, no per-beat correction list. That is a deliberate limit, not an
	unfinished feature. A DJ deck synchronises two tracks by matching a phase and a rate; a
	grid that bends locally has no single rate to match, so beat tracking that follows a
	human drummer would make the sync control meaningless. Electronic music, which is what a
	stem-native deck is for, is isochronous by construction.

	The cost of the limit: a live recording drifts away from the grid over minutes. The fix,
	when it is needed, is several grids with anchor points between them — not a per-beat list.

	Time origin is the start of the audio file, in seconds, so a grid stays valid across a
	re-decode and can be compared directly against `dj_deck_position`.
**/
class Grid {
	public final bpm:Float;

	/** Time of the first beat, in seconds. Always in `[0, period)`. **/
	public final firstBeat:Float;

	/** Time of the first bar-start, in seconds. Always one of the first `beatsPerBar` beats. **/
	public final firstDownbeat:Float;

	public final beatsPerBar:Int;

	/**
		Ratio of the winning tempo's comb score to the mean score across the searched range.
		1.0 means the envelope had no periodicity the search could distinguish; values above
		about 2 correspond to grids that survive inspection on the waveform.
	**/
	public final confidence:Float;

	/** Seconds per beat. **/
	public var period(get, never):Float;

	inline function get_period():Float
		return 60.0 / bpm;

	public function new(bpm:Float, firstBeat:Float, firstDownbeat:Float, confidence:Float, beatsPerBar = 4) {
		this.bpm = bpm;
		this.firstBeat = firstBeat;
		this.firstDownbeat = firstDownbeat;
		this.confidence = confidence;
		this.beatsPerBar = beatsPerBar;
	}

	/** Time of beat `i`, counting from the first beat. Negative `i` extrapolates backwards. **/
	public inline function beat(i:Int):Float
		return firstBeat + i * period;

	/** Fractional beat index at time `t`. The integer part counts beats, the fraction is phase. **/
	public inline function beatAt(t:Float):Float
		return (t - firstBeat) / period;

	/** Position within the bar at time `t`, in beats: 0 on a downbeat. **/
	public function barPhase(t:Float):Float {
		final b = (t - firstDownbeat) / period;
		final m = b - Math.ffloor(b / beatsPerBar) * beatsPerBar;
		return m;
	}

	public function toString():String {
		return 'Grid(${Math.round(bpm * 100) / 100} BPM, beat ${Math.round(firstBeat * 1000)} ms, '
			+ 'bar ${Math.round(firstDownbeat * 1000)} ms, conf ${Math.round(confidence * 100) / 100})';
	}

	// --- serialisation ------------------------------------------------------------------
	// Where this lands on disk is `Sidecar`'s business, not the grid's.

	public function toJson():Dynamic {
		return {
			bpm: bpm,
			firstBeat: firstBeat,
			firstDownbeat: firstDownbeat,
			beatsPerBar: beatsPerBar,
			confidence: confidence
		};
	}

	public static function fromJson(o:Dynamic):Grid {
		return new Grid(o.bpm, o.firstBeat, o.firstDownbeat, o.confidence, o.beatsPerBar);
	}
}

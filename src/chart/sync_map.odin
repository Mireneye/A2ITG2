/*
The sync map: how the music sits against a chart's notes stretch by stretch, and the smallest fix that
puts the two together.

	m := sync_map(sm, timing, attacks)
	defer sync_map_destroy(&m)

The song is cut into SYNC_SECTION_MEASURES-measure stretches and each is measured as the whole song is
(audio.match_notes), with laxer rules since a stretch has fewer notes. The stretches' shifts are then read
for a shape:
	- one level: the offset is off, or right;
	- a few steps: the audio jumps (an edited mix, or a section exported with another delay; Clocks (Trance
	  Mix) is the reference), fixed by the offset and a stop at each step;
	- a slope: drift, the BPM a little off, fixed by the BPM (charts with one BPM only).

Stops are only ever positive: ITG2 plays positive stops, and negative ones (warps) are not to be relied on
there. So the steps are fitted as a staircase that only climbs (the music later and later against the
notes), by weighted isotonic regression (pool adjacent violators), and steps under SYNC_STOP_MIN are merged
away as noise. A fall in the music (Clocks' intro against its body) is pooled into the level after it: the
fix leaves that part a little off rather than reach for a negative stop.
*/
package chart

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "../audio"

SYNC_SECTION_MEASURES :: 4
SYNC_SECTION_RULES    :: audio.Match_Rules{min_notes = 12, rival_ratio = 0.95, span = SYNC_SECTION_SPAN}
SYNC_SECTION_SPAN     :: 0.040 // seconds a stretch is looked at either side of the whole song's shift

/*
SYNC_FOLLOW, when the whole song gives no clear reading. A song that drifts has no one shift; in dense
music (a stream over steady double bass) the notes fit the music nearly as well a 16th either way. Both
read Unsure for the whole song. Each stretch alone still reads clearly within half a 16th, so the song is
followed: the first stretch is looked for within half a 16th of the chart as it stands, each next one
within half a 16th of the last stretch read. A drift then shows as the slope it is instead of wrapping
round a 16th. The reference: To Make the End of Battle, charted at 127.52 BPM over music at 127.37, 190 ms
by the end; read whole, Unsure (contrast 2.1, a rival at 97%); followed, every stretch clear.
*/
SYNC_STOP_MIN         :: 0.004 // seconds: a smaller step is noise, not a jump
SYNC_FIT              :: 0.004 // a stretch this close to where the fix puts it fits
SYNC_IN_SYNC          :: 0.006 // one level this close to 0 needs no fix (the app's sync mark agrees)
SYNC_MAX_STOPS        :: 3     // more steps than this is drift, not jumps
SYNC_JUMPS_BETTER     :: 0.5   // the staircase is read as jumps only when it misses by this share of the line's miss or less
SYNC_MIN_SECTIONS     :: 3     // fewer measured stretches than this and the shape is unclear
SYNC_MIN_LEVEL        :: 2     // stretches a level needs; a lone stretch off on its own is noise, left out

Sync_Section :: struct {
	first_measure: int, // from 0
	notes:         int,
	shift:         f64, // seconds the music sits after the notes (+: the notes are early), when measured
	measured:      bool,
	outlier:       bool, // measured, but alone off its neighbours' level: left out of the fix
}

Sync_Shape :: enum u8 {
	Unclear, // too few stretches could be measured
	In_Sync,
	Offset,  // one level, off by it
	Jumps,   // a few levels: the offset and a stop at each step
	Drift,   // a slope
}

Sync_Stop :: struct {
	measure: int, // from 0: the stop is at the measure's first beat
	seconds: f64,
}

Sync_Map :: struct {
	sections: []Sync_Section, // heap
	shape:    Sync_Shape,
	offset:   f64,            // the #OFFSET the fix sets (the chart's own when In_Sync or Unclear)
	stops:    []Sync_Stop,    // heap; Jumps
	bpm:      f64,            // the BPM the fix sets (Drift in a one-BPM chart); 0 when none
	drift:    f64,            // seconds the music moves against the notes over the song (Drift)
	fits:     f64,            // share of the measured notes whose stretch fits within SYNC_FIT after the fix
	followed: bool,           // the whole song gave no clear reading, so the stretches were followed (SYNC_FOLLOW)
}

sync_map_destroy :: proc(m: ^Sync_Map) {
	delete(m.sections)
	delete(m.stops)
	m^ = {}
}

// A level of the staircase: measured stretches first..last (indices into the measured list), pooled.
@(private = "file")
Level :: struct {
	weight, sum: f64,
	first, last: int,
}

@(private = "file")
level_value :: proc(l: Level) -> f64 {
	return l.sum / l.weight
}

sync_map :: proc(sm: string, t: Timing, attacks: audio.Attacks, allocator := context.allocator) -> (m: Sync_Map) {
	m.offset = t.offset
	beats := note_beats(sm, context.temp_allocator)
	if len(beats) == 0 do return
	seconds := make([]f64, len(beats), context.temp_allocator)
	for beat, i in beats do seconds[i] = beat_seconds(t, beat)

	// The stretches, measured. Notes are in order, so each stretch's are one run of them.
	measure_count := int(slice.last(beats) / 4) + 1
	section_count := (measure_count + SYNC_SECTION_MEASURES - 1) / SYNC_SECTION_MEASURES
	m.sections = make([]Sync_Section, section_count, allocator)
	// Stretches are measured around the whole song's shift (see audio.Match_Rules). Without a whole-song
	// reading the song is followed instead (see SYNC_FOLLOW): each stretch is looked for within half a
	// 16th of the stretch before it.
	whole := audio.match_notes(attacks, seconds)
	m.followed = whole.state != .Measured
	section_rules := SYNC_SECTION_RULES
	section_rules.center = whole.shift - audio.MATCH_BIAS
	if m.followed do section_rules.center = 0
	first_note := 0
	for &section, s in m.sections {
		section.first_measure = s * SYNC_SECTION_MEASURES
		end_beat := f64(section.first_measure + SYNC_SECTION_MEASURES) * 4
		last_note := first_note
		for last_note < len(beats) && beats[last_note] < end_beat - 1e-9 do last_note += 1
		section.notes = last_note - first_note
		if m.followed && last_note > first_note {
			section_rules.span = beat_seconds_at(t, beats[first_note]) / 8 // half a 16th here
		}
		match := audio.match_notes(attacks, seconds[first_note:last_note], section_rules)
		section.measured, section.shift = match.state == .Measured, match.shift
		if m.followed && section.measured do section_rules.center = match.shift - audio.MATCH_BIAS
		first_note = last_note
	}
	// The staircase, again without any stretch that makes a level on its own.
	measured := make([dynamic]int, context.temp_allocator)
	levels := make([dynamic]Level, context.temp_allocator)
	for {
		clear(&measured)
		for section, s in m.sections do if section.measured && !section.outlier do append(&measured, s)
		if len(measured) < SYNC_MIN_SECTIONS do return
		staircase(m.sections, measured[:], &levels)
		lone := false
		for l in levels do if l.last - l.first + 1 < SYNC_MIN_LEVEL {
			for i in l.first ..= l.last do m.sections[measured[i]].outlier = true
			lone = true
		}
		if !lone || len(levels) == 1 do break
	}

	// The straight line through the stretches, against time, weighted by notes: the drift reading.
	sw, sx, sy, sxx, sxy: f64
	for s in measured {
		section := m.sections[s]
		w, x := f64(section.notes), section_seconds(m.sections, s, beats, seconds)
		sw += w
		sx += w * x
		sy += w * section.shift
		sxx += w * x * x
		sxy += w * x * section.shift
	}
	slope := (sw * sxy - sx * sy) / (sw * sxx - sx * sx) if sw * sxx - sx * sx != 0 else 0
	intercept := (sy - slope * sx) / sw

	// How each reading fits: the notes whose stretch lands within SYNC_FIT, and the squared misses.
	staircase_fits, line_fits, staircase_miss, line_miss, total: f64
	for s, i in measured {
		section := m.sections[s]
		w := f64(section.notes)
		total += w
		level := 0.0
		for l in levels do if i >= l.first && i <= l.last do level = level_value(l)
		on_line := intercept + slope * section_seconds(m.sections, s, beats, seconds)
		if abs(section.shift - level) <= SYNC_FIT do staircase_fits += w
		if abs(section.shift - on_line) <= SYNC_FIT do line_fits += w
		staircase_miss += w * (section.shift - level) * (section.shift - level)
		line_miss += w * (section.shift - on_line) * (section.shift - on_line)
	}

	switch {
	case len(levels) == 1:
		level := level_value(levels[0])
		m.shape = .In_Sync if abs(level) < SYNC_IN_SYNC else .Offset
		if m.shape == .Offset do m.offset = round_ms(t.offset - level)
		m.fits = staircase_fits / total
	case len(levels) - 1 <= SYNC_MAX_STOPS && staircase_miss <= SYNC_JUMPS_BETTER * line_miss:
		m.shape = .Jumps
		m.offset = round_ms(t.offset - level_value(levels[0]))
		m.stops = make([]Sync_Stop, len(levels) - 1, allocator)
		for &stop, k in m.stops {
			stop.seconds = round_ms(level_value(levels[k + 1]) - level_value(levels[k]))
			stop.measure = step_measure(m.sections, measured[levels[k].last], measured[levels[k + 1].first], level_value(levels[k]), level_value(levels[k + 1]), beats, seconds, attacks)
		}
		m.fits = staircase_fits / total
	case:
		m.shape = .Drift
		song := slice.last(seconds) - seconds[0]
		m.drift = slope * song
		// The music sits at shift(t) = intercept + slope t from a note at t. A note's new time is where
		// its music is: t (1 + slope) + intercept, so the beat runs 1 + slope times as long.
		if len(t.bpms) == 1 {
			m.bpm = math.round(t.bpms[0].value / (1 + slope) * 1000) / 1000
			m.offset = round_ms(t.offset * (1 + slope) - intercept)
		}
		m.fits = line_fits / total
	}
	return
}

// The climbing staircase through the measured stretches: pool adjacent violators (weighted by notes),
// then merge the smallest steps until none is under SYNC_STOP_MIN.
@(private = "file")
staircase :: proc(sections: []Sync_Section, measured: []int, levels: ^[dynamic]Level) {
	clear(levels)
	for s, i in measured {
		section := sections[s]
		append(levels, Level{weight = f64(section.notes), sum = f64(section.notes) * section.shift, first = i, last = i})
		for len(levels) >= 2 && level_value(levels[len(levels) - 2]) >= level_value(levels[len(levels) - 1]) do pool_last_two(levels)
	}
	for len(levels) >= 2 {
		smallest, at := max(f64), -1
		for i in 0 ..< len(levels) - 1 {
			step := level_value(levels[i + 1]) - level_value(levels[i])
			if step < smallest do smallest, at = step, i
		}
		if smallest >= SYNC_STOP_MIN do break
		levels[at].weight += levels[at + 1].weight
		levels[at].sum += levels[at + 1].sum
		levels[at].last = levels[at + 1].last
		ordered_remove(levels, at + 1)
	}
}

@(private = "file")
pool_last_two :: proc(levels: ^[dynamic]Level) {
	n := len(levels)
	levels[n - 2].weight += levels[n - 1].weight
	levels[n - 2].sum += levels[n - 1].sum
	levels[n - 2].last = levels[n - 1].last
	pop(levels)
}

// The middle of a stretch's notes, in seconds.
@(private = "file")
section_seconds :: proc(sections: []Sync_Section, s: int, beats, seconds: []f64) -> f64 {
	start := f64(sections[s].first_measure) * 4
	end := start + SYNC_SECTION_MEASURES * 4
	first, last := -1, -1
	for beat, i in beats {
		if beat < start - 1e-9 do continue
		if beat >= end - 1e-9 do break
		if first < 0 do first = i
		last = i
	}
	if first < 0 do return 0
	return (seconds[first] + seconds[last]) / 2
}

// Where between two stretches the music steps from `before` to `after`: the measure that best splits
// the notes from the left stretch's start to the right stretch's end into the two levels, the music
// attacking hardest under the notes before it at `before` and the notes after it at `after`.
@(private = "file")
step_measure :: proc(sections: []Sync_Section, left, right: int, before, after: f64, beats, seconds: []f64, attacks: audio.Attacks) -> int {
	start_measure := sections[left].first_measure
	end_measure := sections[right].first_measure + SYNC_SECTION_MEASURES
	notes_between :: proc(beats, seconds: []f64, from_measure, to_measure: int) -> []f64 {
		first, last := len(beats), len(beats)
		for beat, i in beats {
			if first == len(beats) && beat >= f64(from_measure) * 4 - 1e-9 do first = i
			if beat >= f64(to_measure) * 4 - 1e-9 {
				last = i
				break
			}
		}
		return seconds[min(first, last):last]
	}
	best, best_strength := sections[right].first_measure, min(f64)
	for split in start_measure + 1 ..< end_measure {
		strength := audio.strength_under(attacks, notes_between(beats, seconds, start_measure, split), before) + audio.strength_under(attacks, notes_between(beats, seconds, split, end_measure), after)
		if strength > best_strength do best, best_strength = split, strength
	}
	return best
}

@(private = "file")
round_ms :: proc(seconds: f64) -> f64 {
	return math.round(seconds * 1000) / 1000
}

// The chart with the map's fix written in: its #OFFSET, a stop at each step (added to any stop already on
// that beat), and with Drift in a one-BPM chart its BPM. Unchanged for In_Sync and Unclear.
apply_sync_fix :: proc(sm: string, m: Sync_Map, t: Timing, allocator := context.allocator) -> string {
	if m.shape == .In_Sync || m.shape == .Unclear do return strings.clone(sm, allocator)
	text := replace_tag_value(sm, "OFFSET", format_offset(m.offset))
	if m.shape == .Drift && m.bpm > 0 do text = replace_tag_value(text, "BPMS", fmt.tprintf("0.000=%.3f", m.bpm))
	if len(m.stops) > 0 {
		Stop_Entry :: struct {
			beat, seconds: f64,
		}
		stops := make([dynamic]Stop_Entry, context.temp_allocator)
		for s in t.stops do append(&stops, Stop_Entry{s.beat, s.value})
		for new in m.stops {
			beat := f64(new.measure) * 4
			found := false
			for &s in stops do if abs(s.beat - beat) < 1e-6 {
				s.seconds += new.seconds
				found = true
			}
			if !found do append(&stops, Stop_Entry{beat, new.seconds})
		}
		slice.sort_by(stops[:], proc(a, b: Stop_Entry) -> bool { return a.beat < b.beat })
		b := strings.builder_make(context.temp_allocator)
		for s, i in stops do fmt.sbprintf(&b, "%s%.3f=%.3f", "," if i > 0 else "", s.beat, s.seconds)
		value := strings.to_string(b)
		if index_of_tag(text, "STOPS") >= 0 {
			text = replace_tag_value(text, "STOPS", value)
		} else {
			// No #STOPS line: one goes after #BPMS's.
			at := index_of_tag(text, "BPMS")
			end := strings.index_byte(text[at:], ';') + at + 1
			text = strings.concatenate({text[:end], "\n#STOPS:", value, ";", text[end:]}, context.temp_allocator)
		}
	}
	return strings.clone(text, allocator)
}

// Seconds a beat lasts at `beat` (the BPM in force there).
@(private = "file")
beat_seconds_at :: proc(t: Timing, beat: f64) -> f64 {
	bpm := t.bpms[0].value
	for change in t.bpms do if change.beat <= beat + 1e-9 && change.value > 0 do bpm = change.value
	return 60 / bpm
}

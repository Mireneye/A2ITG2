/*
A StepMania .sm chart's timing: where each beat falls in the song, and when its notes are.

	timing := read_timing(sm_text)            // #OFFSET, #BPMS, #STOPS
	defer timing_destroy(&timing)
	seconds := beat_seconds(timing, 16)
	notes := note_seconds(sm_text, timing)    // every note of every chart, once per moment (heap)
	ticks := metronome_ticks(sm_text, timing) // every beat up to the last note's, for a metronome (heap)

How StepMania reads it:
	- beat 0 is at -#OFFSET seconds in the song (a negative offset: the music plays first);
	- #BPMS is "beat=bpm" pairs, each tempo holding until the next;
	- #STOPS is "beat=seconds" pairs: at that beat the arrows halt for that long. A note on the stop's
	  own beat comes before the halt.
Measures are split by commas and hold 4 beats, their rows spread evenly over them.
*/
package chart

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

Beat_Value :: struct {
	beat:  f64,
	value: f64, // bpm or seconds
}

Timing :: struct {
	offset: f64,
	bpms:   []Beat_Value, // heap, by beat
	stops:  []Beat_Value, // heap, by beat
}

timing_destroy :: proc(t: ^Timing) {
	delete(t.bpms)
	delete(t.stops)
	t^ = {}
}

read_timing :: proc(sm: string) -> (t: Timing, ok: bool) {
	offset_text, has_offset := tag_value(sm, "OFFSET")
	if has_offset do t.offset, _ = strconv.parse_f64(strings.trim_space(offset_text))
	bpms_text, _ := tag_value(sm, "BPMS")
	stops_text, _ := tag_value(sm, "STOPS")
	t.bpms = beat_values(bpms_text)
	t.stops = beat_values(stops_text)
	if len(t.bpms) == 0 || t.bpms[0].value <= 0 {
		timing_destroy(&t)
		return {}, false
	}
	return t, true
}

beat_seconds :: proc(t: Timing, beat: f64) -> f64 {
	seconds := -t.offset
	for change, i in t.bpms {
		if beat <= change.beat && i > 0 do break
		end := t.bpms[i + 1].beat if i + 1 < len(t.bpms) else max(f64)
		start := change.beat if i > 0 else min(change.beat, 0) // the first tempo also covers beats before it
		seconds += (min(beat, end) - start) * 60 / change.value
	}
	for stop in t.stops {
		if stop.beat < beat - 1e-9 do seconds += stop.value
	}
	return seconds
}

// The moments with a note to step on in any chart (taps, hold and roll heads), in order, each
// moment once. Mines, hold ends and lifts don't count: nothing is stepped on there.
note_seconds :: proc(sm: string, t: Timing, allocator := context.allocator) -> []f64 {
	beats := note_beats(sm, context.temp_allocator)
	seconds := make([]f64, len(beats), allocator)
	for beat, i in beats do seconds[i] = beat_seconds(t, beat)
	return seconds
}

// The beats of every row with a step, all charts together, in order, each once.
note_beats :: proc(sm: string, allocator := context.allocator) -> []f64 {
	beats := make([dynamic]f64, context.temp_allocator)
	rest := sm
	for {
		at := index_of_tag(rest, "NOTES")
		if at < 0 do break
		rest = rest[at + len("#NOTES:"):]
		end := strings.index_byte(rest, ';')
		block := rest if end < 0 else rest[:end]
		// type : description : difficulty : meter : radar : notes
		fields := strings.split_n(block, ":", 6, context.temp_allocator)
		if len(fields) == 6 do add_note_beats(&beats, fields[5])
		if end < 0 do break
		rest = rest[end:]
	}
	slice.sort(beats[:])
	unique := make([dynamic]f64, 0, len(beats), allocator)
	last := min(f64)
	for beat in beats {
		if beat - last < 1e-6 do continue
		last = beat
		append(&unique, beat)
	}
	return unique[:]
}

// A metronome's beat: when it falls with #OFFSET 0 (the time with an offset is `seconds - offset`, so
// a player can follow a changing offset), and whether it starts a measure (every 4th beat).
Tick :: struct {
	seconds:  f64,
	downbeat: bool,
}

// Every beat from 0 to the measure after the last note, in any chart.
metronome_ticks :: proc(sm: string, t: Timing, allocator := context.allocator) -> []Tick {
	last := 0.0
	rest := sm
	for {
		at := index_of_tag(rest, "NOTES")
		if at < 0 do break
		rest = rest[at + len("#NOTES:"):]
		end := strings.index_byte(rest, ';')
		block := rest if end < 0 else rest[:end]
		fields := strings.split_n(block, ":", 6, context.temp_allocator)
		if len(fields) == 6 {
			beats := make([dynamic]f64, context.temp_allocator)
			add_note_beats(&beats, fields[5])
			for beat in beats do last = max(last, beat)
		}
		if end < 0 do break
		rest = rest[end:]
	}
	at_zero := t
	at_zero.offset = 0
	count := int(last) / 4 * 4 + 8 // through the next measure
	ticks := make([]Tick, count + 1, allocator)
	for &tick, beat in ticks do tick = {seconds = beat_seconds(at_zero, f64(beat)), downbeat = beat % 4 == 0}
	return ticks
}

// Every moment with a note to step on, as metronome ticks (at #OFFSET 0, like metronome_ticks): an
// "assist tick", to hear the chart's own timing against the music, whatever its BPM.
note_ticks :: proc(sm: string, t: Timing, allocator := context.allocator) -> []Tick {
	notes := note_seconds(sm, t, context.temp_allocator)
	ticks := make([]Tick, len(notes), allocator)
	for &tick, i in ticks do tick = {seconds = notes[i] + t.offset}
	return ticks
}

@(private = "file")
add_note_beats :: proc(beats: ^[dynamic]f64, notes: string) {
	measure := 0
	rest := notes
	for part in strings.split_iterator(&rest, ",") {
		rows := make([dynamic]string, context.temp_allocator)
		lines := part
		for line in strings.split_lines_iterator(&lines) {
			row := strings.trim_space(strip_comment(line))
			if is_note_row(row) do append(&rows, row)
		}
		for row, i in rows {
			if strings.contains_any(row, "124") do append(beats, 4 * (f64(measure) + f64(i) / f64(len(rows))))
		}
		measure += 1
	}
}

@(private = "file")
is_note_row :: proc(row: string) -> bool {
	if len(row) < 4 do return false
	for c in row do if !strings.contains_rune("01234MLFK", c) do return false
	return true
}

@(private = "package")
strip_comment :: proc(line: string) -> string {
	at := strings.index(line, "//")
	return line if at < 0 else line[:at]
}

// "0.000=140.000,51.500=106.800" (spaces, line breaks and comments allowed), sorted by beat.
@(private = "file")
beat_values :: proc(text: string) -> []Beat_Value {
	out := make([dynamic]Beat_Value)
	rest := text
	for part in strings.split_iterator(&rest, ",") {
		beat_text, _, value_text := strings.partition(strip_comment(part), "=")
		beat, beat_ok := strconv.parse_f64(strings.trim_space(beat_text))
		value, value_ok := strconv.parse_f64(strings.trim_space(value_text))
		if beat_ok && value_ok do append(&out, Beat_Value{beat, value})
	}
	slice.sort_by(out[:], proc(a, b: Beat_Value) -> bool { return a.beat < b.beat })
	return out[:]
}

// A tag's value: the text between "#TAG:" and ";" (tags in any letter case).
tag_value :: proc(sm, tag: string) -> (value: string, found: bool) {
	at := index_of_tag(sm, tag)
	if at < 0 do return "", false
	start := at + len(tag) + 2
	end := strings.index_byte(sm[start:], ';')
	if end < 0 do return sm[start:], true
	return sm[start:][:end], true
}

// The chart with the first `#TAG:value;` given a new value (temp memory); unchanged without the tag.
replace_tag_value :: proc(sm, tag, value: string) -> string {
	at := index_of_tag(sm, tag)
	if at < 0 do return sm
	start := at + len(tag) + 2
	end := strings.index_byte(sm[start:], ';')
	if end < 0 do return sm
	return strings.concatenate({sm[:start], value, sm[start + end:]}, context.temp_allocator)
}

has_tag :: proc(sm, tag: string) -> bool {
	return index_of_tag(sm, tag) >= 0
}

// Where "#TAG:" starts (any letter case), or -1. Compared byte by byte in the chart itself: charts are
// often not valid UTF-8 (Latin-1 "²" is one byte), so searching a case-converted copy would put
// positions off wherever the conversion changed a character's length.
@(private = "package")
index_of_tag :: proc(sm, tag: string) -> int {
	ascii_upper :: proc(c: u8) -> u8 { return c - 32 if c >= 'a' && c <= 'z' else c }
	outer: for i := 0; i + len(tag) + 1 < len(sm); i += 1 {
		if sm[i] != '#' || sm[i + 1 + len(tag)] != ':' do continue
		for k in 0..<len(tag) do if ascii_upper(sm[i + 1 + k]) != ascii_upper(tag[k]) do continue outer
		return i
	}
	return -1
}

// An #OFFSET as StepMania writes it: "0.161", "-4.888"; four decimals when the tenth of a millisecond
// is used ("0.1615"). In temp memory.
format_offset :: proc(offset: f64) -> string {
	text := fmt.tprintf("%.4f", offset)
	if strings.has_suffix(text, "0") do text = text[:len(text) - 1]
	if text == "-0.000" do text = "0.000"
	return text
}

Difficulty :: enum u8 {
	Beginner,
	Easy,
	Medium,
	Hard,
	Challenge,
}

// What a song list shows about a chart file: each difficulty's meter for singles and for doubles (0: none),
// the tempo, and how long the steps last.
Summary :: struct {
	meters:      [Difficulty]int, // dance-single
	doubles:     [Difficulty]int, // dance-double
	bpm_low:     f64,
	bpm_high:    f64,
	bpm_unknown: bool, // #DISPLAYBPM:*; (it hides the tempo on purpose)
	seconds:     f64,  // when the last note comes
	steps:       int,  // the hardest chart's steps (singles if it has any, else doubles), counted as ITG does
}

// dance-single and dance-double, the cabinet's modes; edits aren't listed, as the song wheel shows them apart.
summary :: proc(sm: string, t: Timing) -> (s: Summary) {
	singles_steps, doubles_steps: [Difficulty]int
	rest := sm
	for {
		at := index_of_tag(rest, "NOTES")
		if at < 0 do break
		rest = rest[at + len("#NOTES:"):]
		end := strings.index_byte(rest, ';')
		block := rest if end < 0 else rest[:end]
		fields := strings.split_n(block, ":", 6, context.temp_allocator)
		steps_type := strings.trim_space(strip_comment_lines(fields[0])) if len(fields) == 6 else ""
		if steps_type == "dance-single" || steps_type == "dance-double" {
			name := strings.to_lower(strings.trim_space(strip_comment_lines(fields[2])), context.temp_allocator)
			meter, _ := strconv.parse_int(strings.trim_space(strip_comment_lines(fields[3])))
			if difficulty, known := difficulty_from_name(name); known {
				if steps_type == "dance-single" {
					s.meters[difficulty] = meter
					singles_steps[difficulty] = count_steps(fields[5])
				} else {
					s.doubles[difficulty] = meter
					doubles_steps[difficulty] = count_steps(fields[5])
				}
			}
		}
		if end < 0 do break
		rest = rest[end:]
	}
	if display, found := tag_value(sm, "DISPLAYBPM"); found && strings.trim_space(display) != "" {
		text := strings.trim_space(display)
		if text == "*" {
			s.bpm_unknown = true
		} else {
			low_text, _, high_text := strings.partition(text, ":")
			s.bpm_low, _ = strconv.parse_f64(strings.trim_space(low_text))
			s.bpm_high = s.bpm_low
			if high_text != "" do s.bpm_high, _ = strconv.parse_f64(strings.trim_space(high_text))
		}
	} else {
		s.bpm_low, s.bpm_high = max(f64), 0
		for change in t.bpms {
			if change.value <= 0 do continue // warps and the like
			s.bpm_low, s.bpm_high = min(s.bpm_low, change.value), max(s.bpm_high, change.value)
		}
		if s.bpm_high == 0 do s.bpm_low = 0
	}
	notes := note_seconds(sm, t, context.temp_allocator)
	if len(notes) > 0 do s.seconds = notes[len(notes) - 1]
	// The hardest chart's steps: singles first, as the row lists them first.
	for meter, difficulty in s.meters do if meter > 0 do s.steps = singles_steps[difficulty]
	if s.steps == 0 do for meter, difficulty in s.doubles do if meter > 0 do s.steps = doubles_steps[difficulty]
	return
}

// Steps as ITG's song select counts them: each row with a tap or a hold or roll start counts once (a jump
// is one step); mines, hold ends, lifts and fakes don't count. Keysounds ("[3]") and attacks ("{...}") are
// skipped so their digits aren't read as notes.
count_steps :: proc(notes: string) -> int {
	steps := 0
	rest := notes
	for line in strings.split_lines_iterator(&rest) {
		row := line
		if comment := strings.index(row, "//"); comment >= 0 do row = row[:comment]
		for piece in strings.split(row, ",", context.temp_allocator) {
			if row_has_step(piece) do steps += 1
		}
	}
	return steps
}

@(private = "file")
row_has_step :: proc(row: string) -> bool {
	skip: u8 = 0 // the closing bracket being looked for, while inside a keysound or attack
	for c in transmute([]u8)row {
		switch {
		case skip != 0:                       if c == skip do skip = 0
		case c == '[':                        skip = ']'
		case c == '{':                        skip = '}'
		case c == '1' || c == '2' || c == '4': return true
		}
	}
	return false
}

@(private = "package")
strip_comment_lines :: proc(text: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) do strings.write_string(&out, strip_comment(line))
	return strings.to_string(out)
}

// A chart's difficulty name, the new ones and the older ones StepMania still reads (its
// OldStyleStringToDifficulty, in Difficulty.cpp). Edits and unknown names: not known.
difficulty_from_name :: proc(lower_name: string) -> (difficulty: Difficulty, known: bool) {
	switch lower_name {
	case "beginner":                                              return .Beginner, true
	case "easy", "basic", "light":                                return .Easy, true
	case "medium", "another", "trick", "standard", "difficult":   return .Medium, true
	case "hard", "ssr", "maniac", "heavy":                        return .Hard, true
	case "challenge", "expert", "smaniac", "oni":                 return .Challenge, true
	}
	return
}

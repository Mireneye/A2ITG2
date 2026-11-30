package chart

/*
A chart, analysed for the song info page: its notes, how dense each measure is and what it is made of
(tech, plain steps, jumps and holds), the stream breakdown, peak notes per second, and the counts.

Stream follows the usual player definition: a measure is stream when it has at least STREAM_MIN_STEPS
steps (16th notes all the way). Runs of stream measures are written as players write them, "16 (4) 8": 16
measures of stream, 4 without, 8 more. A run is marked with * when at least TECH_RUN_SHARE of its steps
are tech (parity.odin).
*/

import "core:strings"

STREAM_MIN_STEPS :: 16
BURST_ROWS :: 4      // a burst: this many steps in a row ...
BURST_SPACING :: 1.0 / 6 // ... each at most this many beats after the last: 24ths or faster
FREEZE_WALL_GAP :: 1.0 / 8 // beats between a hold's end and the same arrow's next hold, to count as pressing it again
FREEZE_WALL_HELD :: 3     // holds down at once (the new one included) for a re-press to be a freeze wall
TECH_RUN_SHARE :: 0.25 // from the test charts: tech streams run 25-38% tech rows, plain ones under 15%

Chart_Ref :: struct {
	steps_type: string,
	difficulty: Difficulty,
	meter:      int,
	edit:       bool,
	notes:      string, // the note data, as written
}

// The charts of an .sm, in file order.
chart_list :: proc(sm: string, allocator := context.allocator) -> []Chart_Ref {
	charts := make([dynamic]Chart_Ref, allocator)
	rest := sm
	for {
		at := index_of_tag(rest, "NOTES")
		if at < 0 do break
		rest = rest[at + len("#NOTES:"):]
		end := strings.index_byte(rest, ';')
		block := rest if end < 0 else rest[:end]
		fields := strings.split_n(block, ":", 6, context.temp_allocator)
		if len(fields) == 6 {
			c := Chart_Ref{steps_type = strings.trim_space(strip_comment_lines(fields[0])), notes = fields[5]}
			name := strings.to_lower(strings.trim_space(strip_comment_lines(fields[2])), context.temp_allocator)
			c.difficulty, _ = difficulty_from_name(name)
			c.edit = name == "edit"
			c.meter = parse_leading_int(strings.trim_space(strip_comment_lines(fields[3])))
			append(&charts, c)
		}
		if end < 0 do break
		rest = rest[end:]
	}
	return charts[:]
}

@(private = "file")
parse_leading_int :: proc(text: string) -> int {
	n := 0
	for c in transmute([]u8)text {
		if c < '0' || c > '9' do break
		n = n * 10 + int(c - '0')
	}
	return n
}

// A chart's notes with their beats and times, sorted by beat then column: taps, hold and roll starts (with
// their lengths), mines. Fakes and hold starts that never end are left out; lifts count as taps.
chart_notes :: proc(notes_text: string, columns: int, t: Timing, allocator := context.allocator) -> []Parity_Note {
	out := make([dynamic]Parity_Note, allocator)
	open_hold: [MAX_COLUMNS]int // index in `out` of each column's hold start waiting for its end; -1 none
	for &h in open_hold do h = -1
	unended := make(map[int]bool, context.temp_allocator)
	measure := 0
	rest := notes_text
	for part in strings.split_iterator(&rest, ",") {
		rows := make([dynamic]string, context.temp_allocator)
		lines := part
		for line in strings.split_lines_iterator(&lines) {
			row := strings.trim_space(strip_comment(line))
			if row != "" do append(&rows, row)
		}
		for row, i in rows {
			beat := 4 * (f64(measure) + f64(i) / f64(len(rows)))
			column := 0
			skip: u8 = 0
			for c in transmute([]u8)row {
				if skip != 0 {
					if c == skip do skip = 0
					continue
				}
				if c == '[' || c == '{' {
					skip = ']' if c == '[' else '}'
					continue
				}
				if column >= columns || column >= MAX_COLUMNS do break
				note := Parity_Note{beat = beat, column = column}
				switch c {
				case '1', 'L':
					note.kind = .Tap
					append(&out, note)
				case '2', '4':
					note.kind = .Hold
					note.roll = c == '4'
					if open_hold[column] >= 0 do unended[open_hold[column]] = true // a new start before the old one ended
					open_hold[column] = len(out)
					append(&out, note)
				case '3':
					if open_hold[column] >= 0 {
						out[open_hold[column]].hold = beat - out[open_hold[column]].beat
						open_hold[column] = -1
					}
				case 'M':
					note.kind = .Mine
					append(&out, note)
				}
				column += 1
			}
		}
		measure += 1
	}
	// Hold starts that never ended aren't played as holds (SM5 drops them).
	for h in open_hold do if h >= 0 do unended[h] = true
	kept := 0
	for n, i in out {
		if i in unended do continue
		out[kept] = n
		kept += 1
	}
	resize(&out, kept)
	for &n in out do n.second = beat_seconds(t, n.beat)
	return out[:]
}

Measure :: struct {
	steps:   int, // rows with a step
	tech:    int, // of them, rows with tech
	jumps:   int, // of them, rows with two arrows or more, or a hold or roll start
	seconds: f64, // how long the measure lasts
	burst:   f64, // steps per second of its fastest burst (faster than 16ths, see BURST_SPACING); 0 if none
	walls:   int, // freeze wall re-presses starting in it (see FREEZE_WALL_GAP)
}

Chart_Analysis :: struct {
	steps, jumps, hands, holds, rolls, mines: int,
	tech_counts:                              [Tech]int,
	peak_nps:                                 f64, // the busiest measure's steps per second
	peak_burst:                               f64, // the fastest burst's, for the graph's scale
	freeze_walls:                             int, // holds pressed again inside a freeze wall
	stream_measures, tech_stream_measures:    int,
	breakdown:                                string, // "16 (4) 8*"
	measures:                                 []Measure,
	tech_known:                               bool, // dance-single or dance-double: the feet could be worked out
}

analyse_chart :: proc(chart: Chart_Ref, t: Timing, allocator := context.allocator) -> (a: Chart_Analysis) {
	stage, known := stage_for(chart.steps_type)
	columns := stage.columns if known else (8 if strings.has_suffix(chart.steps_type, "double") else 4)
	notes := chart_notes(chart.notes, columns, t, context.temp_allocator)
	a.tech_known = known
	rows: []Parity_Row
	tech: []Tech_Set
	if known {
		rows = parity_rows(notes, context.temp_allocator)
		tech = parity_tech(stage, rows, context.temp_allocator)
		for set in tech do for kind in set do a.tech_counts[kind] += 1
	}

	// Counts and measures from the notes themselves, row by row.
	last_beat := 0.0
	for n in notes do last_beat = max(last_beat, n.beat)
	measure_count := int(last_beat / 4) + 1
	measures := make([]Measure, measure_count, allocator)
	for m in 0 ..< measure_count do measures[m].seconds = beat_seconds(t, f64(m + 1) * 4) - beat_seconds(t, f64(m) * 4)
	row_index := 0
	for i := 0; i < len(notes); {
		beat := notes[i].beat
		arrows, starts := 0, 0
		j := i
		for ; j < len(notes) && notes[j].beat == beat; j += 1 {
			switch notes[j].kind {
			case .Tap:  arrows += 1
			case .Hold:
				arrows += 1
				starts += 1
				if notes[j].roll do a.rolls += 1
				else do a.holds += 1
			case .Mine, .Fake_Mine: a.mines += 1
			}
		}
		if arrows > 0 {
			m := min(int(beat / 4), measure_count - 1)
			measures[m].steps += 1
			a.steps += 1
			if arrows >= 2 do a.jumps += 1
			if arrows >= 3 do a.hands += 1
			if arrows >= 2 || starts > 0 do measures[m].jumps += 1
			// The parity rows are the same rows of arrows, in order.
			if known && row_index < len(tech) {
				if tech[row_index] != {} do measures[m].tech += 1
				row_index += 1
			}
		}
		i = j
	}
	for m in measures do if m.seconds > 0 do a.peak_nps = max(a.peak_nps, f64(m.steps) / m.seconds)

	// Bursts: BURST_ROWS steps in a row, each 24ths or closer after the last (faster than the 16ths streams
	// are made of), starting in the measure. Counted in beats, so they follow the tempo.
	row_seconds := make([dynamic]f64, context.temp_allocator)
	row_beats := make([dynamic]f64, context.temp_allocator)
	for i := 0; i < len(notes); {
		j := i
		arrows := false
		for ; j < len(notes) && notes[j].beat == notes[i].beat; j += 1 do if notes[j].kind == .Tap || notes[j].kind == .Hold do arrows = true
		if arrows {
			append(&row_seconds, notes[i].second)
			append(&row_beats, notes[i].beat)
		}
		i = j
	}
	for r := 0; r + BURST_ROWS - 1 < len(row_seconds); r += 1 {
		if row_beats[r + BURST_ROWS - 1] - row_beats[r] > f64(BURST_ROWS - 1) * BURST_SPACING + 1e-6 do continue
		span := row_seconds[r + BURST_ROWS - 1] - row_seconds[r]
		if span <= 0 do continue
		rate := f64(BURST_ROWS - 1) / span
		m := min(int(row_beats[r] / 4), measure_count - 1)
		measures[m].burst = max(measures[m].burst, rate)
		a.peak_burst = max(a.peak_burst, rate)
	}

	// Freeze walls: several holds down at once, one let go and pressed again on the same arrow straight away
	// while the others stay held. Counted per re-press: a hold (not a roll) starting on the arrow where the
	// last hold ended at most FREEZE_WALL_GAP beats before, with FREEZE_WALL_HELD or more holds down then
	// (itself included). Two holds handing over to each other is plain hold chaining, not a wall.
	Hold_Span :: struct {
		start, end: f64,
		column:     int,
	}
	hold_spans := make([dynamic]Hold_Span, context.temp_allocator)
	for n in notes do if n.kind == .Hold && !n.roll do append(&hold_spans, Hold_Span{n.beat, n.beat + n.hold, n.column})
	for h, i in hold_spans {
		pressed_again := false
		for k in 0 ..< i {
			p := hold_spans[k]
			if p.column == h.column && h.start - p.end >= -1e-6 && h.start - p.end <= FREEZE_WALL_GAP + 1e-6 do pressed_again = true
		}
		if !pressed_again do continue
		held := 0
		at := h.start + 1e-6
		for o in hold_spans do if o.start <= at && at < o.end do held += 1
		if held < FREEZE_WALL_HELD do continue
		a.freeze_walls += 1
		measures[min(int(h.start / 4), measure_count - 1)].walls += 1
	}
	a.measures = measures

	// The stream breakdown.
	b := strings.builder_make(allocator)
	gap := 0
	for m := 0; m < measure_count; {
		if measures[m].steps < STREAM_MIN_STEPS {
			gap += 1
			m += 1
			continue
		}
		run_start := m
		steps, tech_steps := 0, 0
		for m < measure_count && measures[m].steps >= STREAM_MIN_STEPS {
			steps += measures[m].steps
			tech_steps += measures[m].tech
			m += 1
		}
		run := m - run_start
		a.stream_measures += run
		is_tech := steps > 0 && f64(tech_steps) >= TECH_RUN_SHARE * f64(steps)
		if is_tech do a.tech_stream_measures += run
		if strings.builder_len(b) > 0 {
			strings.write_string(&b, " (")
			strings.write_int(&b, gap)
			strings.write_string(&b, ") ")
		}
		strings.write_int(&b, run)
		if is_tech do strings.write_byte(&b, '*')
		gap = 0
	}
	a.breakdown = strings.to_string(b)
	return
}

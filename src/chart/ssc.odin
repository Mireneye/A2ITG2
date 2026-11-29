package chart

/*
.ssc (StepMania 5) to .sm, done the way StepMania 5 does it when it opens an .ssc and saves the song as
.sm, with one change the cabinet needs (charts with their own timing, below).

Ported from StepMania 5.1 (MIT-style licence, see THIRD_PARTY_NOTICES.md), piece by piece:
  - reading:  MsdFile::ReadBuf (tags, params, // comments, \ escapes, a missing ';') and SSCLoader
              (which tags belong to the song and which to a chart, the format versions);
  - timing:   SSCLoader::ProcessBPMs/Stops/Warps, SMLoader::ProcessDelays and TimingData::AddSegment's
              rules (a BPM equal to the one before it is dropped, a stop on the same row replaces it),
              then TimingData::TidyUpData (60 BPM when there is none, the first BPM moved to beat 0);
  - writing:  NotesWriterSM, field by field, every number as SM5's 32-bit floats print with %.6f:
              warps become negative stops, delays become stops one row (1/48 beat) earlier;
  - notes:    NoteDataUtil's reader and writer: the notes are read into rows (holds matched to
              their ends, unmatched hold starts dropped) and written back measure by measure, each
              measure in the fewest lines that hold its notes, with "  // measure N" comments.

Charts with their own timing: an .sm has one timing for the whole song, and SM5 writes the song's
timing, leaving such charts out of sync. Here the hardest chart's timing becomes the song's
(Challenge first, then Hard, Medium, Easy, Beginner, Edit last; the higher meter first on a tie) and
the charts whose timing differs from it are left out, so what reaches the cabinet plays in sync.

Two fields are not recomputed the way SM5 does, because neither StepMania nor OpenITG uses the
file's values (both recompute them when they load a song): the radar values (copied from the .ssc,
zeros when it has none) and the background changes (copied entry by entry rather than re-formatted).
*/

import "core:fmt"
import "core:strconv"
import "core:strings"

ROWS_PER_BEAT :: 48

// The format versions where SSCLoader's rules change (NotesLoaderSSC.h).
VERSION_SPLIT_TIMING :: f32(0.7)   // charts may carry their own timing
VERSION_CHART_NAME_TAG :: f32(0.74) // before it, #DESCRIPTION held the chart's name
STEPFILE_VERSION_NUMBER :: f32(0.83) // a file without #VERSION counts as the newest

Ssc_Problem :: enum u8 {
	None,
	No_Charts, // no #NOTEDATA with #NOTES
}

Ssc_Result :: struct {
	sm:              string, // the .sm, in the caller's allocator
	charts:          int,    // written
	charts_left_out: int,    // their own timing differed from the hardest chart's
}

ssc_to_sm :: proc(ssc: string, allocator := context.allocator) -> (result: Ssc_Result, problem: Ssc_Problem) {
	context.allocator = context.temp_allocator
	song := ssc_read(ssc)
	if len(song.charts) == 0 do return {}, .No_Charts

	// The timing the .sm carries: the hardest chart's, which is the song's unless it has its own.
	hardest := 0
	for c, i in song.charts do if harder(c, song.charts[hardest]) do hardest = i
	timing := effective_timing(&song, hardest)
	kept := make([dynamic]int)
	for _, i in song.charts {
		if timing_equal(effective_timing(&song, i)^, timing^) do append(&kept, i)
		else do result.charts_left_out += 1
	}
	result.sm = strings.clone(ssc_write(&song, timing^, kept[:]), allocator)
	result.charts = len(kept)
	return result, .None
}

// ---- Timing, as SM5's TimingData keeps it ----------------------------------------------------------

Bpm_Segment :: struct {
	row: int,
	bps: f32, // SM5 keeps beats per second; BPM is bps * 60
}

Pause_Segment :: struct {
	row:     int,
	seconds: f32,
}

Warp_Segment :: struct {
	row:         int,
	length_rows: int,
}

Ssc_Timing :: struct {
	offset: f32, // #OFFSET
	bpms:   [dynamic]Bpm_Segment,
	stops:  [dynamic]Pause_Segment,
	delays: [dynamic]Pause_Segment,
	warps:  [dynamic]Warp_Segment,
}

// TimingData::AddSegment for BPMs (an "indefinite" segment: in effect until the next one).
@(private = "file")
add_bpm :: proc(segs: ^[dynamic]Bpm_Segment, seg: Bpm_Segment) {
	if len(segs) == 0 {
		append(segs, seg)
		return
	}
	index := segment_index_at_row(segs[:], seg.row)
	cur := segs[index]
	same_row := seg.row == cur.row
	prev_index := index - 1 if same_row && index > 0 else index
	prev := segs[prev_index]
	if index < len(segs) - 1 {
		next := segs[index + 1]
		if seg.bps == next.bps {
			if seg.bps == prev.bps {
				// This one is redundant too: erase the next and ignore this one.
				ordered_remove(segs, index + 1)
				if prev_index != index do ordered_remove(segs, index)
			} else {
				segs[index + 1].row = seg.row // the next one moves back to this row
				if prev_index != index do ordered_remove(segs, index)
			}
			return
		}
	}
	if prev.bps == seg.bps {
		if prev_index != index do ordered_remove(segs, index)
		return
	}
	if same_row && cur.bps == seg.bps do return
	if same_row {
		segs[index] = seg
		return
	}
	insert_sorted(segs, seg)
}

// TimingData::AddSegment for stops, delays and warps: a zero one is dropped, the same row is replaced.
@(private = "file")
add_on_row :: proc(segs: ^[dynamic]$T, seg: T, notable: bool) {
	if len(segs) == 0 {
		if notable do append(segs, seg) // SM5 only gets here with a notable one: the loaders drop the rest
		return
	}
	index := segment_index_at_row(segs[:], seg.row)
	same_row := segs[index].row == seg.row
	if !notable {
		if same_row do ordered_remove(segs, index)
		return
	}
	if same_row && segs[index] == seg do return
	if same_row {
		segs[index] = seg
		return
	}
	insert_sorted(segs, seg)
}

// TimingData::GetSegmentIndexAtRow: the last segment at or before `row`, or the first.
@(private = "file")
segment_index_at_row :: proc(segs: []$T, row: int) -> int {
	index := 0
	for s, i in segs do if s.row <= row do index = i
	return index
}

// After every segment on the same row or earlier (std::upper_bound).
@(private = "file")
insert_sorted :: proc(segs: ^[dynamic]$T, seg: T) {
	at := len(segs)
	for s, i in segs {
		if seg.row < s.row {
			at = i
			break
		}
	}
	inject_at(segs, at, seg)
}

// TimingData::TidyUpData: a song needs a BPM, and its first BPM is at beat 0.
@(private = "file")
tidy_timing :: proc(t: ^Ssc_Timing) {
	if len(t.bpms) == 0 do add_bpm(&t.bpms, {row = 0, bps = f32(60) / 60})
	t.bpms[0].row = 0
}

@(private = "file")
bpm_at_row :: proc(t: Ssc_Timing, row: int) -> f32 {
	return t.bpms[segment_index_at_row(t.bpms[:], row)].bps * 60
}

@(private = "file")
timing_equal :: proc(a, b: Ssc_Timing) -> bool {
	if a.offset != b.offset || len(a.bpms) != len(b.bpms) || len(a.stops) != len(b.stops) || len(a.delays) != len(b.delays) || len(a.warps) != len(b.warps) do return false
	for s, i in a.bpms do if s != b.bpms[i] do return false
	for s, i in a.stops do if s != b.stops[i] do return false
	for s, i in a.delays do if s != b.delays[i] do return false
	for s, i in a.warps do if s != b.warps[i] do return false
	return true
}

// SSCLoader::ProcessBPMs: "beat=bpm" pairs; a negative beat or a BPM of 0 or less is skipped.
@(private = "file")
process_bpms :: proc(t: ^Ssc_Timing, text: string) {
	for expression in split_nonempty(text, ",") {
		values := split_nonempty(expression, "=")
		if len(values) != 2 do continue
		beat, bpm := string_to_float(values[0]), string_to_float(values[1])
		if beat >= 0 && bpm > 0 do add_bpm(&t.bpms, {row = beat_to_row(beat), bps = bpm / 60})
	}
}

// SSCLoader::ProcessStops, and SMLoader::ProcessDelays for delays: "beat=seconds", more than 0.
@(private = "file")
process_pauses :: proc(segs: ^[dynamic]Pause_Segment, text: string, beat_at_least_zero: bool) {
	for expression in split_nonempty(text, ",") {
		values := split_nonempty(expression, "=")
		if len(values) != 2 do continue
		beat, seconds := string_to_float(values[0]), string_to_float(values[1])
		if beat_at_least_zero && beat < 0 do continue
		if seconds > 0 do add_on_row(segs, Pause_Segment{row = beat_to_row(beat), seconds = seconds}, true)
	}
}

// SSCLoader::ProcessWarps: "beat=length"; files before 0.7 wrote the beat warped to instead.
@(private = "file")
process_warps :: proc(t: ^Ssc_Timing, text: string, version: f32) {
	for expression in split_nonempty(text, ",") {
		values := split_nonempty(expression, "=")
		if len(values) != 2 do continue
		beat, new_beat := string_to_float(values[0]), string_to_float(values[1])
		length: f32
		switch {
		case version < VERSION_SPLIT_TIMING && new_beat > beat: length = new_beat - beat
		case new_beat > 0:                                      length = new_beat
		case:                                                   continue
		}
		seg := Warp_Segment{row = beat_to_row(beat), length_rows = beat_to_row(length)}
		add_on_row(&t.warps, seg, seg.length_rows > 0)
	}
}

// ---- Reading the .ssc (SSCLoader) ------------------------------------------------------------------

Ssc_Chart :: struct {
	steps_type:  string,
	description: string,
	chart_name:  string,
	difficulty:  string, // as SM5 writes it: "Beginner" .. "Edit"
	meter:       int,
	radar:       [22]f32, // 11 categories for each of the two players, as the .sm takes them
	notes:       string,
	own_timing:  bool,
	timing:      Ssc_Timing,
}

Display_Bpm :: enum u8 {
	Actual,
	Specified,
	Random,
}

Ssc_Song :: struct {
	version:                                     f32,
	title, subtitle, artist:                     string,
	title_translit, subtitle_translit:           string,
	artist_translit, genre, credit:              string,
	banner, background, lyrics, cd_title, music: string,
	sample_start, sample_length:                 f32,
	last_second_hint:                            f32,
	selectable:                                  bool,
	display_bpm:                                 Display_Bpm,
	display_bpm_min, display_bpm_max:            f32,
	bg_changes:                                  [dynamic][dynamic]string, // per layer, entries as written
	fg_changes:                                  [dynamic]string,
	keysounds:                                   []string,
	attacks:                                     string,
	timing:                                      Ssc_Timing,
	charts:                                      [dynamic]Ssc_Chart,
}

DIFFICULTY_NAMES := [?]string{"Beginner", "Easy", "Medium", "Hard", "Challenge", "Edit"}

@(private = "file")
ssc_read :: proc(ssc: string) -> (song: Ssc_Song) {
	song.version = STEPFILE_VERSION_NUMBER
	song.sample_start = -1
	song.sample_length = 12 // DEFAULT_MUSIC_SAMPLE_LENGTH
	song.last_second_hint = -1
	song.selectable = true
	chart: ^Ssc_Chart // between #NOTEDATA and its #NOTES
	for params in msd_parse(ssc) {
		if len(params) == 0 do continue
		name := strings.to_upper(params[0])
		value := params[1] if len(params) > 1 else ""
		if chart == nil {
			switch name {
			case "VERSION":          song.version = string_to_float(value)
			case "TITLE":            song.title = value
			case "SUBTITLE":         song.subtitle = value
			case "ARTIST":           song.artist = value
			case "TITLETRANSLIT":    song.title_translit = value
			case "SUBTITLETRANSLIT": song.subtitle_translit = value
			case "ARTISTTRANSLIT":   song.artist_translit = value
			case "GENRE":            song.genre = value
			case "CREDIT":           song.credit = value
			case "BANNER":           song.banner = value
			case "BACKGROUND":       song.background = value
			case "LYRICSPATH":       song.lyrics = value
			case "CDTITLE":          song.cd_title = value
			case "MUSIC":            song.music = value
			case "OFFSET":           song.timing.offset = string_to_float(value)
			case "BPMS":             process_bpms(&song.timing, value)
			case "STOPS":            process_pauses(&song.timing.stops, value, true)
			case "DELAYS":           process_pauses(&song.timing.delays, value, false)
			case "WARPS":            process_warps(&song.timing, value, song.version)
			case "SAMPLESTART":      song.sample_start = hhmmss_to_seconds(value)
			case "SAMPLELENGTH":     song.sample_length = hhmmss_to_seconds(value)
			case "LASTSECONDHINT":   song.last_second_hint = string_to_float(value)
			case "SELECTABLE":
				switch {
				case strings.equal_fold(value, "YES"), strings.equal_fold(value, "ROULETTE"), strings.equal_fold(value, "ES"), strings.equal_fold(value, "OMES"):
					song.selectable = true
				case strings.equal_fold(value, "NO"):
					song.selectable = false
				case string_to_int(value) > 0:
					song.selectable = true
				}
			case "DISPLAYBPM":
				if value == "*" {
					song.display_bpm = .Random
				} else {
					song.display_bpm = .Specified
					song.display_bpm_min = string_to_float(value)
					second := params[2] if len(params) > 2 else ""
					song.display_bpm_max = song.display_bpm_min if second == "" else string_to_float(second)
				}
			case "FGCHANGES":        song.fg_changes = bg_change_entries(value)
			case "KEYSOUNDS":        song.keysounds = split_nonempty(value, ",")
			case "ATTACKS":
				// SMLoader::ProcessAttackString: each part trimmed, the empty ones dropped.
				parts := make([dynamic]string)
				for part in params[1:] do if trimmed := strings.trim_space(part); trimmed != "" do append(&parts, trimmed)
				song.attacks = strings.join(parts[:], ":")
			case "NOTEDATA":
				append(&song.charts, Ssc_Chart{difficulty = "", timing = {offset = song.timing.offset}})
				chart = &song.charts[len(song.charts) - 1]
			case:
				if strings.has_prefix(name, "BGCHANGES") {
					layer := 0
					if len(name) > len("BGCHANGES") {
						number, ok := strconv.parse_int(name[len("BGCHANGES"):])
						if !ok || number < 1 || number > 2 do break // BACKGROUND_LAYER_1 and _2
						layer = number - 1
					}
					for len(song.bg_changes) <= layer do append(&song.bg_changes, make([dynamic]string))
					song.bg_changes[layer] = bg_change_entries(value)
				}
			}
			continue
		}
		split_timing := song.version >= VERSION_SPLIT_TIMING
		switch name {
		case "VERSION":    song.version = string_to_float(value)
		case "CHARTNAME":  chart.chart_name = strings.trim_space(value)
		case "STEPSTYPE":  chart.steps_type = value
		case "DESCRIPTION":
			if song.version < VERSION_CHART_NAME_TAG do chart.chart_name = strings.trim_space(value)
			else do chart.description = strings.trim_space(value)
		case "DIFFICULTY": chart.difficulty = difficulty_name(value)
		case "METER":      chart.meter = string_to_int(value)
		case "RADARVALUES":
			values := split_nonempty(value, ",")
			per_player := len(values) / 2
			for player in 0 ..< 2 do for i in 0 ..< min(per_player, 11) do chart.radar[player * 11 + i] = string_to_float(values[player * per_player + i])
		case "BPMS":       if split_timing { process_bpms(&chart.timing, value); chart.own_timing = true }
		case "STOPS":      if split_timing { process_pauses(&chart.timing.stops, value, true); chart.own_timing = true }
		case "DELAYS":     if split_timing { process_pauses(&chart.timing.delays, value, false); chart.own_timing = true }
		case "WARPS":      if split_timing { process_warps(&chart.timing, value, song.version); chart.own_timing = true }
		case "OFFSET":     if split_timing { chart.timing.offset = string_to_float(value); chart.own_timing = true }
		case "TIMESIGNATURES", "TICKCOUNTS", "COMBOS", "SPEEDS", "SCROLLS", "FAKES", "LABELS":
			if split_timing do chart.own_timing = true // no effect on when notes play, but SM5 then uses the chart's timing
		case "NOTES", "NOTES2":
			chart.notes = value
			tidy_chart(chart)
			chart = nil
		case "STEPFILENAME":
			// A cache entry naming the chart's file: no notes here. SM5 keeps the chart without them.
			tidy_chart(chart)
			chart = nil
		}
	}
	if chart != nil do pop(&song.charts) // a #NOTEDATA never finished: SM5 doesn't add it
	tidy_timing(&song.timing)
	for &c in song.charts do if c.own_timing do tidy_timing(&c.timing)
	return song
}

// Steps::TidyUpData: a missing difficulty comes from the description, then from the meter.
@(private = "file")
tidy_chart :: proc(c: ^Ssc_Chart) {
	if c.difficulty == "" do c.difficulty = difficulty_name(c.description)
	if c.difficulty == "" {
		switch {
		case c.meter == 1: c.difficulty = "Beginner"
		case c.meter <= 3: c.difficulty = "Easy"
		case c.meter <= 6: c.difficulty = "Medium"
		case:              c.difficulty = "Hard"
		}
	}
}

// StringToDifficulty: one of SM5's six names in any letter case, else none.
@(private = "file")
difficulty_name :: proc(text: string) -> string {
	for name in DIFFICULTY_NAMES do if strings.equal_fold(text, name) do return name
	return ""
}

@(private = "file")
difficulty_rank :: proc(name: string) -> int {
	switch name {
	case "Challenge": return 5
	case "Hard":      return 4
	case "Medium":    return 3
	case "Easy":      return 2
	case "Beginner":  return 1
	}
	return 0 // Edit: made by players, so it doesn't set the song's timing
}

@(private = "file")
harder :: proc(a, b: Ssc_Chart) -> bool {
	ra, rb := difficulty_rank(a.difficulty), difficulty_rank(b.difficulty)
	return ra > rb || (ra == rb && a.meter > b.meter)
}

@(private = "file")
effective_timing :: proc(song: ^Ssc_Song, chart: int) -> ^Ssc_Timing {
	return &song.charts[chart].timing if song.charts[chart].own_timing else &song.timing
}

// ProcessBGChanges reads the entries; here they are kept as written, one per line.
@(private = "file")
bg_change_entries :: proc(value: string) -> [dynamic]string {
	entries := make([dynamic]string)
	for entry in split_nonempty(value, ",") {
		trimmed := strings.trim_space(entry)
		if trimmed != "" do append(&entries, trimmed)
	}
	return entries
}

// ---- Writing the .sm (NotesWriterSM) ----------------------------------------------------------------

NEWLINE :: "\r\n" // SM5 on Windows, where nearly every simfile is saved

@(private = "file")
ssc_write :: proc(song: ^Ssc_Song, timing: Ssc_Timing, charts: []int) -> string {
	b := strings.builder_make()
	put_line :: proc(b: ^strings.Builder, line: string) {
		strings.write_string(b, line)
		strings.write_string(b, NEWLINE)
	}
	put_line(&b, fmt.tprintf("#TITLE:%s;", sm_escape(song.title)))
	put_line(&b, fmt.tprintf("#SUBTITLE:%s;", sm_escape(song.subtitle)))
	put_line(&b, fmt.tprintf("#ARTIST:%s;", sm_escape(song.artist)))
	put_line(&b, fmt.tprintf("#TITLETRANSLIT:%s;", sm_escape(song.title_translit)))
	put_line(&b, fmt.tprintf("#SUBTITLETRANSLIT:%s;", sm_escape(song.subtitle_translit)))
	put_line(&b, fmt.tprintf("#ARTISTTRANSLIT:%s;", sm_escape(song.artist_translit)))
	put_line(&b, fmt.tprintf("#GENRE:%s;", sm_escape(song.genre)))
	put_line(&b, fmt.tprintf("#CREDIT:%s;", sm_escape(song.credit)))
	put_line(&b, fmt.tprintf("#BANNER:%s;", sm_escape(song.banner)))
	put_line(&b, fmt.tprintf("#BACKGROUND:%s;", sm_escape(song.background)))
	put_line(&b, fmt.tprintf("#LYRICSPATH:%s;", sm_escape(song.lyrics)))
	put_line(&b, fmt.tprintf("#CDTITLE:%s;", sm_escape(song.cd_title)))
	put_line(&b, fmt.tprintf("#MUSIC:%s;", sm_escape(song.music)))
	put_line(&b, fmt.tprintf("#OFFSET:%s;", f6(timing.offset)))
	put_line(&b, fmt.tprintf("#SAMPLESTART:%s;", f6(song.sample_start)))
	put_line(&b, fmt.tprintf("#SAMPLELENGTH:%s;", f6(song.sample_length)))
	if last_beat := beat_from_seconds(timing, song.last_second_hint); last_beat > 0 do put_line(&b, fmt.tprintf("#LASTBEATHINT:%s;", f6(last_beat)))
	put_line(&b, fmt.tprintf("#SELECTABLE:%s;", "YES" if song.selectable else "NO"))
	switch song.display_bpm {
	case .Actual:
	case .Specified:
		if song.display_bpm_min == song.display_bpm_max do put_line(&b, fmt.tprintf("#DISPLAYBPM:%s;", f6(song.display_bpm_min)))
		else do put_line(&b, fmt.tprintf("#DISPLAYBPM:%s:%s;", f6(song.display_bpm_min), f6(song.display_bpm_max)))
	case .Random:
		put_line(&b, "#DISPLAYBPM:*;")
	}

	strings.write_string(&b, "#BPMS:")
	for s, i in timing.bpms {
		put_line(&b, fmt.tprintf("%s=%s", f6(row_to_beat(s.row)), f6(s.bps * 60)))
		if i != len(timing.bpms) - 1 do strings.write_string(&b, ",")
	}
	put_line(&b, ";")

	// Warps become negative stops, delays stops one row earlier; on the same beat they add up.
	Pause :: struct {
		beat:    f32,
		seconds: f32,
	}
	pauses := make([dynamic]Pause)
	add_pause :: proc(pauses: ^[dynamic]Pause, beat, seconds: f32) {
		for &p in pauses {
			if p.beat == beat {
				p.seconds += seconds
				return
			}
		}
		at := len(pauses)
		for p, i in pauses {
			if beat < p.beat {
				at = i
				break
			}
		}
		inject_at(pauses, at, Pause{beat, seconds})
	}
	for w in timing.warps {
		seconds_per_beat := 60 / bpm_at_row(timing, w.row)
		add_pause(&pauses, row_to_beat(w.row), -(seconds_per_beat * row_to_beat(w.length_rows)))
	}
	for s in timing.stops do add_pause(&pauses, row_to_beat(s.row), s.seconds)
	for d in timing.delays do add_pause(&pauses, row_to_beat(d.row - 1), d.seconds)
	strings.write_string(&b, "#STOPS:")
	stop_lines := make([dynamic]string)
	for p in pauses do append(&stop_lines, fmt.tprintf("%s=%s", f6(p.beat), f6(p.seconds)))
	put_line(&b, strings.join(stop_lines[:], ",\n"))
	put_line(&b, ";")

	for layer in 0 ..< 2 {
		entries: []string
		if layer < len(song.bg_changes) do entries = song.bg_changes[layer][:]
		if layer > 0 && len(entries) == 0 do continue
		strings.write_string(&b, "#BGCHANGES:" if layer == 0 else fmt.tprintf("#BGCHANGES%d:", layer + 1))
		for e in entries do put_line(&b, fmt.tprintf("%s,", e))
		if layer == 0 && len(entries) > 0 do put_line(&b, "99999=-nosongbg-=1.000=0=0=0 // don't automatically add -songbackground-")
		put_line(&b, ";")
	}
	if len(song.fg_changes) > 0 {
		strings.write_string(&b, "#FGCHANGES:")
		for e in song.fg_changes do put_line(&b, fmt.tprintf("%s,", e))
		put_line(&b, ";")
	}
	strings.write_string(&b, "#KEYSOUNDS:")
	strings.write_string(&b, strings.join(song.keysounds, ","))
	put_line(&b, ";")
	put_line(&b, fmt.tprintf("#ATTACKS:%s;", song.attacks))

	for i in charts {
		c := song.charts[i]
		lines := make([dynamic]string)
		append(&lines, "")
		append(&lines, fmt.tprintf("//---------------%s - %s----------------", c.steps_type, sm_escape(c.description)))
		append(&lines, "#NOTES:" if len(song.keysounds) == 0 else "#NOTES2:")
		append(&lines, fmt.tprintf("     %s:", c.steps_type))
		append(&lines, fmt.tprintf("     %s:", sm_escape(c.chart_name)))
		append(&lines, fmt.tprintf("     %s:", c.difficulty))
		append(&lines, fmt.tprintf("     %d:", c.meter))
		radar := make([dynamic]string)
		for r in c.radar do append(&radar, f6(r))
		append(&lines, fmt.tprintf("     %s:", strings.join(radar[:], ",")))
		for line in strings.split(sm_note_data(c.notes, c.steps_type), "\n") do if line != "" do append(&lines, line)
		append(&lines, ";")
		for &line in lines do line = strings.trim_right_space(line)
		put_line(&b, strings.join(lines[:], "\r\n"))
	}
	return strings.to_string(b)
}

// TimingData::GetBeatFromElapsedTime (with no global offset), for #LASTBEATHINT.
@(private = "file")
beat_from_seconds :: proc(t: Ssc_Timing, seconds: f32) -> f32 {
	last_row := 0
	last_time := -t.offset
	bpm_i, warp_i, stop_i, delay_i := 0, 0, 0, 0
	warping := false
	warp_destination: f32
	bps := bpm_at_row(t, 0) / 60
	Event :: enum {
		None,
		Warp,
		Warp_Destination,
		Bpm,
		Stop,
		Delay,
		Stop_Delay,
	}
	for {
		row, event := max(int), Event.None
		if warping && beat_to_row(warp_destination) < row do row, event = beat_to_row(warp_destination), .Warp_Destination
		if bpm_i < len(t.bpms) && t.bpms[bpm_i].row < row do row, event = t.bpms[bpm_i].row, .Bpm
		if delay_i < len(t.delays) && t.delays[delay_i].row < row do row, event = t.delays[delay_i].row, .Delay
		if stop_i < len(t.stops) && t.stops[stop_i].row < row {
			event = .Stop_Delay if row == t.stops[stop_i].row else .Stop
			row = t.stops[stop_i].row
		}
		if warp_i < len(t.warps) && t.warps[warp_i].row < row do row, event = t.warps[warp_i].row, .Warp
		if event == .None do break
		to_next := f32(0) if warping else row_to_beat(row - last_row) / bps
		next_time := last_time + to_next
		if seconds < next_time do break
		last_time = next_time
		#partial switch event {
		case .Warp_Destination:
			warping = false
		case .Bpm:
			bps = t.bpms[bpm_i].bps
			bpm_i += 1
		case .Delay, .Stop_Delay:
			pause_end := last_time + t.delays[delay_i].seconds
			if seconds < pause_end do return row_to_beat(t.delays[delay_i].row)
			last_time = pause_end
			delay_i += 1
			if event == .Stop_Delay {
				stop_end := last_time + t.stops[stop_i].seconds
				if seconds < stop_end do return row_to_beat(t.stops[stop_i].row)
				last_time = stop_end
				stop_i += 1
			}
		case .Stop:
			stop_end := last_time + t.stops[stop_i].seconds
			if seconds < stop_end do return row_to_beat(t.stops[stop_i].row)
			last_time = stop_end
			stop_i += 1
		case .Warp:
			warping = true
			warp_sum := row_to_beat(t.warps[warp_i].length_rows) + row_to_beat(t.warps[warp_i].row)
			if warp_sum > warp_destination do warp_destination = warp_sum
			warp_i += 1
		}
		last_row = row
	}
	return row_to_beat(last_row) + (seconds - last_time) * bps
}

// ---- SM5's small helpers ---------------------------------------------------------------------------

// MsdFile::ReadBuf with unescaping on: each "#NAME:param:param;" as its params, the name first.
msd_parse :: proc(buf: string, allocator := context.temp_allocator) -> [][]string {
	values := make([dynamic][dynamic]string, allocator)
	processed := make([]u8, len(buf) + 1, context.temp_allocator)
	n := -1 // bytes in the param being read; -1 before the first
	reading := false
	add_param :: proc(values: ^[dynamic][dynamic]string, processed: []u8, n: int) {
		append(&values[len(values) - 1], strings.clone(string(processed[:max(n, 0)]), context.temp_allocator))
	}
	i := 0
	for i < len(buf) {
		if i + 1 < len(buf) && buf[i] == '/' && buf[i + 1] == '/' {
			// A comment, skipped to the end of its line.
			i += 1
			for i < len(buf) && buf[i] != '\n' do i += 1
			continue
		}
		if reading && buf[i] == '#' {
			// A '#' first on a line inside a value: the ';' was left out. End the value there.
			first_on_line := true
			j := n
			for j > 0 && processed[j - 1] != '\r' && processed[j - 1] != '\n' {
				if processed[j - 1] == ' ' || processed[j - 1] == '\t' {
					j -= 1
					continue
				}
				first_on_line = false
				break
			}
			if !first_on_line {
				processed[n] = buf[i]
				n += 1
				i += 1
				continue
			}
			n = j
			for n > 0 && (processed[n - 1] == '\r' || processed[n - 1] == '\n' || processed[n - 1] == ' ' || processed[n - 1] == '\t') do n -= 1
			add_param(&values, processed, n)
			n = 0
			reading = false
		}
		if !reading && buf[i] == '#' {
			append(&values, make([dynamic]string, allocator))
			reading = true
		}
		if !reading {
			i += 2 if buf[i] == '\\' else 1
			continue
		}
		if n != -1 && (buf[i] == ':' || buf[i] == ';') do add_param(&values, processed, n)
		if buf[i] == '#' || buf[i] == ':' {
			i += 1
			n = 0
			continue
		}
		if buf[i] == ';' {
			reading = false
			i += 1
			continue
		}
		if buf[i] == '\\' do i += 1 // an escaped character: keep the next one as it is
		if i < len(buf) {
			processed[n] = buf[i]
			n += 1
			i += 1
		}
	}
	if reading do add_param(&values, processed, n)
	result := make([][]string, len(values), allocator)
	for v, k in values do result[k] = v[:]
	return result
}

// SmEscape: '\', ':' and ';' get a '\' before them, and "//" becomes "\/\/".
sm_escape :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] == '/' && i + 1 < len(text) && text[i + 1] == '/' {
			strings.write_string(&b, "\\/\\/")
			i += 1
			continue
		}
		if text[i] == '\\' || text[i] == ':' || text[i] == ';' do strings.write_byte(&b, '\\')
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

// split() with empty pieces dropped, as SM5 splits lists.
@(private = "file")
split_nonempty :: proc(text, separator: string) -> []string {
	pieces := make([dynamic]string)
	for piece in strings.split(text, separator) do if piece != "" do append(&pieces, piece)
	return pieces[:]
}

// StringToFloat: strtof on the start of the text (leading spaces skipped); 0 when it isn't a finite number.
string_to_float :: proc(text: string) -> f32 {
	t := strings.trim_left(text, " \t\n\v\f\r")
	end := 0
	if end < len(t) && (t[end] == '+' || t[end] == '-') do end += 1
	digits := 0
	for end < len(t) && t[end] >= '0' && t[end] <= '9' {
		end += 1
		digits += 1
	}
	if end < len(t) && t[end] == '.' {
		end += 1
		for end < len(t) && t[end] >= '0' && t[end] <= '9' {
			end += 1
			digits += 1
		}
	}
	if digits == 0 do return 0
	if end < len(t) && (t[end] == 'e' || t[end] == 'E') {
		k := end + 1
		if k < len(t) && (t[k] == '+' || t[k] == '-') do k += 1
		start := k
		for k < len(t) && t[k] >= '0' && t[k] <= '9' do k += 1
		if k > start do end = k
	}
	number := t[:end]
	if strings.has_suffix(number, ".") do number = number[:len(number) - 1] // "5." is 5
	if strings.has_prefix(number, ".") || strings.has_prefix(number, "-.") || strings.has_prefix(number, "+.") {
		number = strings.concatenate({number[:len(number) - len(strings.trim_left(number, "+-"))], "0", strings.trim_left(number, "+-")}, context.temp_allocator)
	}
	value, ok := strconv.parse_f32(number)
	if !ok || value != value || value > max(f32) || value < -max(f32) do return 0
	return value
}

// StringToInt: the leading whole number, 0 when there is none.
@(private = "file")
string_to_int :: proc(text: string) -> int {
	t := strings.trim_left(text, " \t\n\v\f\r")
	end := 0
	if end < len(t) && (t[end] == '+' || t[end] == '-') do end += 1
	for end < len(t) && t[end] >= '0' && t[end] <= '9' do end += 1
	value, _ := strconv.parse_int(t[:end])
	return value
}

// HHMMSSToSeconds: "ss", "mm:ss" or "hh:mm:ss".
@(private = "file")
hhmmss_to_seconds :: proc(text: string) -> f32 {
	bits := strings.split(text, ":")
	for len(bits) < 3 {
		padded := make([]string, len(bits) + 1)
		padded[0] = "0"
		copy(padded[1:], bits)
		bits = padded
	}
	seconds := f32(0)
	seconds += f32(string_to_int(bits[0]) * 60 * 60)
	seconds += f32(string_to_int(bits[1]) * 60)
	seconds += string_to_float(bits[2])
	return seconds
}

// BeatToNoteRow: lrintf(beat * 48), halves to the even row.
beat_to_row :: proc(beat: f32) -> int {
	x := beat * ROWS_PER_BEAT
	whole := f32(int(x))
	if whole > x do whole -= 1 // floor
	rest := x - whole
	row := int(whole)
	if rest > 0.5 || (rest == 0.5 && row % 2 != 0) do row += 1
	return row
}

row_to_beat :: proc(row: int) -> f32 {
	return f32(row) / ROWS_PER_BEAT
}

// %.6f of a 32-bit float, as C prints it: the float's exact value, rounded to six places.
f6 :: proc(x: f32) -> string {
	return fmt.tprintf("%.6f", f64(x))
}

// ---- Notes (NoteDataUtil::LoadFromSMNoteDataString and GetSMNoteDataString) -----------------------

ROWS_PER_MEASURE :: 4 * ROWS_PER_BEAT
HOLD_UNENDED :: 1 << 30 // MAX_NOTE_ROW: a hold start whose end hasn't been read yet

Tap :: struct {
	row:      int,
	kind:     u8,  // as written: '1' tap, '2' hold start, '4' roll start, '3' hold end, 'M', 'K', 'L', 'F'
	duration: int, // rows, for hold and roll starts
	keysound: int, // -1 for none
}

// Panels per chart type (GameManager's StepsTypes).
@(private = "file")
tracks_of :: proc(steps_type: string) -> int {
	switch steps_type {
	case "dance-threepanel":                                                                         return 3
	case "dance-single", "maniax-single", "techno-single4", "kickbox-human", "kickbox-quadarm":       return 4
	case "pump-single", "ez2-single", "para-single", "techno-single5", "pnm-five":                  return 5
	case "dance-solo", "pump-halfdouble", "bm-single5", "bm-versus5", "kickbox-insect":             return 6
	case "kb7-single", "ez2-real":                                                                   return 7
	case "dance-double", "dance-couple", "dance-routine", "ds3ddx-single", "bm-single7", "bm-versus7", "maniax-double", "techno-single8", "techno-double4", "kickbox-arachnid": return 8
	case "pnm-nine":                                                                                 return 9
	case "pump-double", "pump-couple", "pump-routine", "ez2-double", "techno-double5":              return 10
	case "bm-double5":                                                                               return 12
	case "bm-double7", "techno-double8":                                                             return 16
	}
	return 0 // a type SM5 doesn't know: it keeps the notes as they were read
}

// The notes as SM5 writes them back.
sm_note_data :: proc(notes, steps_type: string) -> string {
	track_count := tracks_of(steps_type)
	if track_count == 0 do return notes
	// Routine charts hold one part per player, split by '&'.
	parts_text := strings.split(notes, "&") if steps_type == "dance-routine" || steps_type == "pump-routine" else []string{notes}
	parts := make([dynamic][][dynamic]Tap)
	last_beat := f32(-1)
	for text in parts_text {
		if len(parts) == 2 do break // one part per player
		tracks := read_notes(remove_comments(text), track_count)
		insert_hold_ends(tracks)
		last_row := 0
		for track in tracks do if len(track) > 0 do last_row = max(last_row, track[len(track) - 1].row)
		last_beat = max(last_beat, row_to_beat(last_row))
		append(&parts, tracks)
	}
	last_measure := int(last_beat / 4)
	b := strings.builder_make()
	for tracks, part in parts {
		if part != 0 do strings.write_string(&b, "&\n")
		for m in 0 ..= last_measure {
			if m != 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, "  // measure %d\n", m)
			spacing := smallest_spacing(tracks, m)
			for r := m * ROWS_PER_MEASURE; r < (m + 1) * ROWS_PER_MEASURE; r += spacing {
				for track in tracks {
					tap, found := tap_at(track[:], r)
					if !found {
						strings.write_byte(&b, '0')
						continue
					}
					strings.write_byte(&b, tap.kind)
					if tap.keysound >= 0 do fmt.sbprintf(&b, "[%d]", tap.keysound)
				}
				strings.write_byte(&b, '\n')
			}
		}
	}
	return strings.to_string(b)
}

// LoadFromSMNoteDataString's comment pass: from "//" through the end of its line, newline included.
@(private = "file")
remove_comments :: proc(text: string) -> string {
	b := strings.builder_make()
	rest := text
	for {
		start := strings.index(rest, "//")
		if start < 0 do break
		strings.write_string(&b, rest[:start])
		end := strings.index_byte(rest[start:], '\n')
		rest = rest[start + end + 1:] if end >= 0 else ""
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

@(private = "file")
read_notes :: proc(text: string, track_count: int) -> [][dynamic]Tap {
	tracks := make([][dynamic]Tap, track_count)
	m := 0
	for measure in strings.split(text, ",") {
		if measure == "" do continue // split() drops empty pieces: ",," is one comma
		lines := make([dynamic]string)
		for line in strings.split(measure, "\n") {
			trimmed := strings.trim(line, "\r\n\t ")
			if trimmed != "" do append(&lines, trimmed)
		}
		for line, l in lines {
			percent := f32(l) / f32(len(lines))
			row := beat_to_row((f32(m) + percent) * 4)
			p := 0
			for track := 0; track < track_count && p < len(line); track += 1 {
				ch := line[p]
				tap := Tap{row = row, kind = ch, keysound = -1}
				empty := false
				switch ch {
				case '1', 'M', 'K', 'L', 'F':
				case '2', '4': tap.duration = HOLD_UNENDED
				case '3':
					// A hold's end: back up the track to its start; a tap, mine, lift or fake on the way means none.
					#reverse for &t in tracks[track] {
						if t.row >= row || t.kind == 'K' do continue
						if (t.kind == '2' || t.kind == '4') && t.duration + t.row >= row do t.duration = row - t.row
						break
					}
					empty = true
				case:
					empty = true // '0', and anything SM5 doesn't know
				}
				p += 1
				if p < len(line) && line[p] == '[' {
					// A keysound, "[3]": sscanf("%d]") takes the number even without the ']'.
					p += 1
					if line[p:] != "" && (line[p] == '-' || line[p] == '+' || (line[p] >= '0' && line[p] <= '9')) do tap.keysound = string_to_int(line[p:])
					close := strings.index_byte(line[p:], ']')
					p = p + close + 1 if close >= 0 else len(line)
				}
				if !empty do set_tap(&tracks[track], tap)
			}
		}
		m += 1
	}
	// Hold starts that never found their end are dropped.
	for &track in tracks {
		kept := 0
		for t in track {
			if (t.kind == '2' || t.kind == '4') && t.duration == HOLD_UNENDED do continue
			track[kept] = t
			kept += 1
		}
		resize(&track, kept)
	}
	return tracks
}

// NoteData::SetTapNote: one note per row and track; a later one replaces it.
@(private = "file")
set_tap :: proc(track: ^[dynamic]Tap, tap: Tap) {
	at := len(track)
	for t, i in track {
		if t.row == tap.row {
			track[i] = tap
			return
		}
		if t.row > tap.row {
			at = i
			break
		}
	}
	inject_at(track, at, tap)
}

@(private = "file")
tap_at :: proc(track: []Tap, row: int) -> (Tap, bool) {
	for t in track {
		if t.row == row do return t, true
		if t.row > row do break
	}
	return {}, false
}

// InsertHoldTails: each hold's end written as a '3' (keeping the start's keysound).
@(private = "file")
insert_hold_ends :: proc(tracks: [][dynamic]Tap) {
	for &track in tracks {
		heads := make([dynamic]Tap)
		for t in track do if t.kind == '2' || t.kind == '4' do append(&heads, t)
		for h in heads {
			tail := h
			tail.kind = '3'
			tail.row = h.row + h.duration
			tail.duration = 0
			set_tap(&track, tail)
		}
	}
}

// GetSmallestNoteTypeForMeasure: the widest spacing (4ths, 8ths, 12ths, 16ths, 24ths, 32nds, 48ths,
// 64ths, 192nds) that every note of the measure sits on.
@(private = "file")
smallest_spacing :: proc(tracks: [][dynamic]Tap, measure: int) -> int {
	start, end := measure * ROWS_PER_MEASURE, (measure + 1) * ROWS_PER_MEASURE
	spacing_loop: for spacing in ([?]int{48, 24, 16, 12, 8, 6, 4, 3, 1}) {
		for track in tracks do for t in track do if t.row >= start && t.row < end && t.row % spacing != 0 do continue spacing_loop
		return spacing
	}
	return 1
}

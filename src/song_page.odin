package a2itg2

/*
The song page: one song's charts, analysed (chart/analysis.odin, chart/parity.odin). It opens over the
SONGS or SYNC page from a row's i button and closes with BACK, Android's back gesture or a tab, leaving
the page below as it was. One tab per chart, hardest first: singles, then doubles (D), as the rows list
them.
*/

import "chart"
import "core:fmt"
import "core:slice"
import "core:strings"

Analysed_Chart :: struct {
	label:    string, // "E13", "E14D"; heap
	doubles:  bool,
	analysis: chart.Chart_Analysis, // measures and breakdown on the heap
}

Song_Page :: struct {
	open:    bool,
	loading: bool,
	title:   string, // heap
	charts:  []Analysed_Chart,
	tab:     int,
	scroll:  int,
	stamp:   int, // the analysis asked for last; older answers are dropped
	problem: string, // heap
}

// A song file's own timing numbers, for comparing two files of one song (compare.odin): what each file
// says, not what the music does.
File_Sync :: struct {
	offset:            f64,
	bpm_low, bpm_high: f64, // the positive BPMs (a negative one is a warp)
	bpm_changes:       int, // BPM segments after the first
	stops:             int,
	stop_seconds:      f64, // all the stops together
	warps:             int, // negative stops and BPMs: the file skips ahead
}

file_sync :: proc(timing: chart.Timing) -> (s: File_Sync) {
	s.offset = timing.offset
	s.bpm_changes = max(len(timing.bpms) - 1, 0)
	first := true
	for change in timing.bpms {
		if change.value <= 0 {
			if change.value < 0 do s.warps += 1
			continue
		}
		s.bpm_low = change.value if first else min(s.bpm_low, change.value)
		s.bpm_high = change.value if first else max(s.bpm_high, change.value)
		first = false
	}
	for stop in timing.stops {
		switch {
		case stop.value > 0:
			s.stops += 1
			s.stop_seconds += stop.value
		case stop.value < 0:
			s.warps += 1
		}
	}
	return
}

// The song's singles and doubles charts (edits left out, as the rows leave them out), analysed, hardest
// first, and the file's timing numbers.
analyse_song :: proc(text: string) -> (charts: []Analysed_Chart, sync: File_Sync, problem: string) {
	timing, ok := chart.read_timing(text)
	if !ok do return nil, {}, "COULD NOT READ THE CHART'S TIMING"
	defer chart.timing_destroy(&timing)
	sync = file_sync(timing)
	letters := [chart.Difficulty]u8{.Beginner = 'N', .Easy = 'S', .Medium = 'M', .Hard = 'H', .Challenge = 'E'}
	list := make([dynamic]Analysed_Chart)
	for c in chart.chart_list(text, context.temp_allocator) {
		if c.edit || (c.steps_type != "dance-single" && c.steps_type != "dance-double") do continue
		doubles := c.steps_type == "dance-double"
		append(&list, Analysed_Chart{
			label    = fmt.aprintf("%c%d%s", letters[c.difficulty], c.meter, "D" if doubles else ""),
			doubles  = doubles,
			analysis = chart.analyse_chart(c, timing),
		})
		// difficulty rank for sorting, kept in the label's letter order below
	}
	if len(list) == 0 {
		delete(list)
		return nil, sync, "NO SINGLES OR DOUBLES CHART IN THIS SONG"
	}
	rank :: proc(c: Analysed_Chart) -> int {
		order := "NSMHE"
		return strings.index_byte(order, c.label[0]) + (0 if c.doubles else 10) // singles before doubles
	}
	slice.sort_by(list[:], proc(a, b: Analysed_Chart) -> bool { return rank(a) > rank(b) })
	return list[:], sync, ""
}

analysed_charts_destroy :: proc(charts: []Analysed_Chart) {
	for c in charts {
		delete(c.label)
		delete(c.analysis.measures)
		delete(c.analysis.breakdown)
	}
	delete(charts)
}

open_song_page :: proc(title: string, job: Analyse_Song) {
	close_song_page()
	state.song_page.stamp += 1
	p := &state.song_page
	p.open, p.loading, p.tab, p.scroll = true, true, 0, 0
	p.title = strings.clone(title)
	j := job
	j.stamp = p.stamp
	worker_ask(j)
	request_draw()
}

close_song_page :: proc() {
	p := &state.song_page
	if !p.open do return
	analysed_charts_destroy(p.charts)
	delete(p.title)
	delete(p.problem)
	stamp := p.stamp
	p^ = {stamp = stamp}
	request_draw()
}

song_page_answer :: proc(m: Song_Analysed) {
	p := &state.song_page
	if !p.open || m.stamp != p.stamp {
		analysed_charts_destroy(m.charts)
		delete(m.problem)
		return
	}
	p.loading = false
	p.charts = m.charts
	p.problem = m.problem
	request_draw()
}

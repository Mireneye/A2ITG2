package chart

// The foot-guessing against SMEditor's own code. With PARITY_DUMP set to a folder, every chart of the
// fixture songs is written there twice: its notes (NAME.notes.json, which a Node run of SMEditor's
// TypeScript reads, see tools/parity_reference/) and this port's tech per row (NAME.odin.json), for
// comparing row by row.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

PARITY_FIXTURES :: #directory + "/../../tests/fixtures/"

@(test)
dump_for_reference :: proc(t: ^testing.T) {
	out := os.get_env("PARITY_DUMP", context.temp_allocator)
	if out == "" do return
	for path in ([?]string{"sync/turii.sm", "sync/doki.sm", "sync/arabian.sm", "sync/angels.sm", "ssc/tricky_disco.ssc", "parity/paradial.ssc", "parity/x_den.ssc", "parity/re_generate.ssc", "parity/monolith.sm", "parity/for_a_lifetime.sm"}) {
		bytes, err := os.read_entire_file(strings.concatenate({PARITY_FIXTURES, path}, context.temp_allocator), context.allocator)
		if err != nil do continue
		defer delete(bytes)
		sm := string(bytes)
		if strings.has_suffix(path, ".ssc") {
			result, _ := ssc_to_sm(sm, context.temp_allocator)
			sm = result.sm
		}
		timing, ok := read_timing(sm)
		if !testing.expect(t, ok, path) do continue
		defer timing_destroy(&timing)
		name := path[strings.last_index_byte(path, '/') + 1:strings.last_index_byte(path, '.')]
		for chart, i in chart_list(sm, context.temp_allocator) {
			stage, known := stage_for(chart.steps_type)
			if !known do continue
			notes := chart_notes(chart.notes, stage.columns, timing, context.temp_allocator)
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, `{{"steps_type":%q,"notes":[`, chart.steps_type)
			for n, k in notes {
				if k > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, `{{"beat":%.17g,"second":%.17g,"column":%d,"kind":%q,"hold":%.17g,"roll":%v}}`, n.beat, n.second, n.column, fmt.tprint(n.kind), n.hold, n.roll)
			}
			strings.write_string(&b, "]}")
			stem := fmt.tprintf("%s/%s_%d", out, name, i)
			_ = os.write_entire_file(strings.concatenate({stem, ".notes.json"}, context.temp_allocator), transmute([]u8)strings.to_string(b))
			tech := parity_tech(stage, parity_rows(notes, context.temp_allocator), context.temp_allocator)
			r := strings.builder_make(context.temp_allocator)
			strings.write_byte(&r, '[')
			for set, k in tech {
				if k > 0 do strings.write_byte(&r, ',')
				strings.write_byte(&r, '[')
				first := true
				for kind in Tech {
					if kind not_in set do continue
					if !first do strings.write_byte(&r, ',')
					fmt.sbprintf(&r, "%q", fmt.tprint(kind))
					first = false
				}
				strings.write_byte(&r, ']')
			}
			strings.write_byte(&r, ']')
			_ = os.write_entire_file(strings.concatenate({stem, ".odin.json"}, context.temp_allocator), transmute([]u8)strings.to_string(r))
		}
	}
}

// The song page's numbers for the tech charts the user sent (printed; checked by eye against what players
// know of them). RE_Generate is tagged BR+XO+FS by its makers: those three should lead its tech.
@(test)
analysis_of_known_charts :: proc(t: ^testing.T) {
	for path in ([?]string{"parity/re_generate.ssc", "parity/paradial.ssc", "parity/x_den.ssc", "parity/for_a_lifetime.sm", "parity/determinator.sm", "parity/monolith.sm", "parity/night_of_knights.sm", "parity/anisakis.sm"}) {
		bytes, err := os.read_entire_file(strings.concatenate({PARITY_FIXTURES, path}, context.temp_allocator), context.allocator)
		if err != nil do continue
		defer delete(bytes)
		sm := string(bytes)
		if strings.has_suffix(path, ".ssc") {
			result, _ := ssc_to_sm(sm, context.temp_allocator)
			sm = result.sm
		}
		timing, ok := read_timing(sm)
		if !testing.expect(t, ok) do continue
		defer timing_destroy(&timing)
		for c in chart_list(sm, context.temp_allocator) {
			a := analyse_chart(c, timing, context.temp_allocator)
			tc := a.tech_counts
			fmt.printfln("%s %s %d: %d steps, peak %.1f nps, stream %d (tech %d) | XO %d FS %d SS %d BR %d DS %d JA %d | %s",
				path, c.steps_type, c.meter, a.steps, a.peak_nps, a.stream_measures, a.tech_stream_measures,
				tc[.Crossover], tc[.Footswitch], tc[.Sideswitch], tc[.Bracket], tc[.Doublestep], tc[.Jack], a.breakdown)
			marked := make([dynamic]int, context.temp_allocator)
			for m, i in a.measures do if m.burst > 0 do append(&marked, i)
			fmt.printfln("    burst marks at measures %v", marked[:])
			walls := make([dynamic]int, context.temp_allocator)
			for m, i in a.measures do if m.walls > 0 do append(&walls, i)
			if a.freeze_walls > 0 do fmt.printfln("    freeze walls %d, at measures %v", a.freeze_walls, walls[:])
			// Anisakis: walls of three and four holds, pressed again, in three sections of its Challenge
			// (and its Medium, the same notes); its Hard and Easy only hand holds over two at a time.
			if path == "parity/anisakis.sm" {
				if c.meter == 14 do testing.expect_value(t, a.freeze_walls, 66)
				if c.meter == 13 && a.holds < 150 do testing.expect_value(t, a.freeze_walls, 0)
			}
			if path == "parity/re_generate.ssc" {
				for kind in ([?]Tech{.Bracket, .Crossover, .Footswitch}) do testing.expectf(t, tc[kind] > tc[.Sideswitch] && tc[kind] > tc[.Doublestep], "%v should lead", kind)
			}
		}
	}
}

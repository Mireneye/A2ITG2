package chart

// The .ssc converter against StepMania 5's own output, and its rules one by one.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

SSC_FIXTURES :: #directory + "/../../tests/fixtures/ssc/"

// Each fixture pair: NAME.ssc and the NAME.sm StepMania 5 saved from it (git-ignored: the user's songs).
@(test)
same_file_as_stepmania_saves :: proc(t: ^testing.T) {
	for name in ([?]string{"tricky_disco"}) {
		ssc, ssc_err := os.read_entire_file(fmt.tprintf("%s%s.ssc", SSC_FIXTURES, name), context.allocator)
		if ssc_err != nil {
			fmt.printfln("%s: no fixture, skipped", name)
			continue
		}
		defer delete(ssc)
		expected, sm_err := os.read_entire_file(fmt.tprintf("%s%s.sm", SSC_FIXTURES, name), context.allocator)
		if !testing.expect(t, sm_err == nil, "the .sm StepMania saved is missing") do continue
		defer delete(expected)
		result, problem := ssc_to_sm(string(ssc))
		defer delete(result.sm)
		testing.expect_value(t, problem, Ssc_Problem.None)
		if result.sm == string(expected) {
			fmt.printfln("%s: identical to StepMania's (%d bytes, %d charts)", name, len(expected), result.charts)
			continue
		}
		// Point at the first difference.
		got, want := strings.split_lines(result.sm, context.temp_allocator), strings.split_lines(string(expected), context.temp_allocator)
		for i in 0 ..< max(len(got), len(want)) {
			a := got[i] if i < len(got) else "<end>"
			b := want[i] if i < len(want) else "<end>"
			if a != b {
				testing.expectf(t, false, "%s line %d: got %q, StepMania wrote %q", name, i + 1, a, b)
				break
			}
		}
	}
}

SSC_HEAD :: "#VERSION:0.83;\n#TITLE:Test;\n#MUSIC:song.ogg;\n#OFFSET:-0.009;\n#BPMS:0.000=120.000;\n"

ssc_chart :: proc(difficulty: string, meter: int, timing := "", notes := "1000\n0000\n0000\n0000\n") -> string {
	return fmt.tprintf("#NOTEDATA:;\n#STEPSTYPE:dance-single;\n#DIFFICULTY:%s;\n#METER:%d;\n%s#NOTES:\n%s;\n", difficulty, meter, timing, notes)
}

@(test)
charts_with_their_own_timing_follow_the_hardest :: proc(t: ^testing.T) {
	// Hard has the song's timing; Challenge has its own (another BPM): Challenge's wins, Hard is left out.
	ssc := strings.concatenate({SSC_HEAD, ssc_chart("Hard", 9), ssc_chart("Challenge", 12, "#BPMS:0.000=150.000;\n#OFFSET:-0.020;\n"), ssc_chart("Easy", 3, "#BPMS:0.000=150.000;\n#OFFSET:-0.020;\n")}, context.temp_allocator)
	result, problem := ssc_to_sm(ssc)
	defer delete(result.sm)
	testing.expect_value(t, problem, Ssc_Problem.None)
	testing.expect_value(t, result.charts, 2)
	testing.expect_value(t, result.charts_left_out, 1)
	testing.expect(t, strings.contains(result.sm, "#BPMS:0.000000=150.000000\r\n;"), "the hardest chart's BPM")
	testing.expect(t, strings.contains(result.sm, "#OFFSET:-0.020000;"), "the hardest chart's offset")
	testing.expect(t, !strings.contains(result.sm, "     Hard:"), "Hard left out")
	testing.expect(t, strings.contains(result.sm, "     Easy:"), "Easy kept: same timing as Challenge")
}

@(test)
charts_without_their_own_timing_all_stay :: proc(t: ^testing.T) {
	ssc := strings.concatenate({SSC_HEAD, ssc_chart("Hard", 9), ssc_chart("Challenge", 12)}, context.temp_allocator)
	result, _ := ssc_to_sm(ssc)
	defer delete(result.sm)
	testing.expect_value(t, result.charts, 2)
	testing.expect_value(t, result.charts_left_out, 0)
	testing.expect(t, strings.contains(result.sm, "#OFFSET:-0.009000;"), "the song's offset")
}

@(test)
warps_and_delays_become_stops :: proc(t: ^testing.T) {
	// A warp of 2 beats at 120 BPM skips 1 second: a stop of -1 s. A delay at beat 8 becomes a stop at the
	// row before it; a stop and a warp on one beat add up.
	ssc := strings.concatenate({SSC_HEAD, "#STOPS:4.000=0.500;\n#WARPS:4.000=2.000;\n#DELAYS:8.000=0.250;\n", ssc_chart("Hard", 9)}, context.temp_allocator)
	result, _ := ssc_to_sm(ssc)
	defer delete(result.sm)
	testing.expectf(t, strings.contains(result.sm, "#STOPS:4.000000=-0.500000,\n7.979167=0.250000\r\n;"), "got %s", result.sm[strings.index(result.sm, "#STOPS"):][:60])
}

@(test)
redundant_bpms_are_merged :: proc(t: ^testing.T) {
	ssc := strings.concatenate({"#VERSION:0.83;\n#BPMS:0=120,4=120,8=140,12=140,16=120;\n", ssc_chart("Hard", 9)}, context.temp_allocator)
	result, _ := ssc_to_sm(ssc)
	defer delete(result.sm)
	testing.expectf(t, strings.contains(result.sm, "#BPMS:0.000000=120.000000\r\n,8.000000=140.000000\r\n,16.000000=120.000000\r\n;"), "got %s", result.sm[strings.index(result.sm, "#BPMS"):][:90])
}

@(test)
notes_rewritten_measure_by_measure :: proc(t: ^testing.T) {
	// A measure of 16 lines with notes only on 4ths comes back in 4 lines; a hold keeps its end; a
	// measure with notes on beats 0 and 2 stays in 4 lines.
	notes := "2000\n0000\n0000\n0000\n0000\n0000\n0000\n0000\n3000\n0000\n0000\n0000\n0000\n0000\n0000\n0000\n,\n0100\n0000\n0010\n0000\n"
	result, _ := ssc_to_sm(strings.concatenate({SSC_HEAD, ssc_chart("Hard", 9, notes = notes)}, context.temp_allocator))
	defer delete(result.sm)
	want := "  // measure 0\r\n2000\r\n0000\r\n3000\r\n0000\r\n,  // measure 1\r\n0100\r\n0000\r\n0010\r\n0000\r\n;" // 4ths are the widest SM5 writes
	testing.expectf(t, strings.contains(result.sm, want), "got %s", result.sm[strings.index(result.sm, "  // measure 0"):])
}

@(test)
msd_reading_follows_stepmania :: proc(t: ^testing.T) {
	values := msd_parse("#TITLE:A\\:B // comment\n;\n#ARTIST:C\n#GENRE:D;")
	testing.expect_value(t, len(values), 3)
	testing.expect_value(t, values[0][1], "A:B \n") // escape undone, comment gone, the rest kept
	testing.expect_value(t, values[1][1], "C")      // a missing ';' ends at the next '#' line
	testing.expect_value(t, values[2][1], "D")
	testing.expect_value(t, sm_escape("a:b;c//d"), "a\\:b\\;c\\/\\/d")
	testing.expect_value(t, beat_to_row(0.0104166666), 0)  // 0.5 row: to the even row
	testing.expect_value(t, beat_to_row(0.03125), 2)       // 1.5 rows: to the even row
}

// Doubles charts reach the song rows too: Tricky Disco is doubles only, Expert (Challenge) 10.
@(test)
doubles_in_the_summary :: proc(t: ^testing.T) {
	ssc, err := os.read_entire_file(SSC_FIXTURES + "tricky_disco.ssc", context.allocator)
	if err != nil do return
	defer delete(ssc)
	result, _ := ssc_to_sm(string(ssc))
	defer delete(result.sm)
	timing, ok := read_timing(result.sm)
	if !testing.expect(t, ok) do return
	defer timing_destroy(&timing)
	s := summary(result.sm, timing)
	testing.expect_value(t, s.doubles[.Challenge], 10)
	testing.expect_value(t, s.meters[.Challenge], 0)
}

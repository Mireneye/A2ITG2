/*
Sync measurement tests.

A made-up song with drum hits at known times must measure 0 ms, and +9 ms when its chart is moved
9 ms early. The four cab-perfect songs (tests/fixtures/sync/, git-ignored: the user's own files,
skipped when missing) must measure within MATCH_OK_MS, and a chart measured against another song's
audio must come out Unsure.
*/
package chart

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../audio"

SYNC_FIXTURES :: #directory + "/../../tests/fixtures/sync/"
MATCH_OK_MS   :: 6.0 // what the app shows with no mark
SYNTH_TOLERANCE_MS :: 0.7

// Drum hits (a noise burst and a low thump) on every beat at 140 BPM from 0.5 s, with soft noise under.
@(private = "file")
synthetic_attacks :: proc() -> audio.Attacks {
	RATE :: 44100
	BPM  :: 140.0
	samples := make([]f32, 60 * RATE)
	defer delete(samples)
	generator := rand.create(1)
	random := rand.default_random_generator(&generator)
	for &s in samples do s = 0.05 * rand.float32_normal(0, 1, random)
	for beat in 0..<130 {
		start := int(math.round((0.5 + f64(beat) * 60 / BPM) * RATE))
		for i in 0..<4000 {
			if start + i >= len(samples) do break
			t := f32(i)
			noise := rand.float32_normal(0, 1, random) * math.exp(-t / 600)
			thump := math.sin(2 * math.PI * 60 * t / RATE) * math.exp(-t / 3000)
			samples[start + i] += 0.5 * (noise + thump)
		}
	}
	builder := audio.attack_builder_make(RATE)
	audio.attack_builder_add(&builder, samples, 1)
	return audio.attack_builder_finish(&builder)
}

@(private = "file")
synthetic_chart :: proc(offset: f64, bpm := 140.0) -> string {
	rows := "1000\n0100\n0010\n0001\n"
	measures := ""
	for i in 0..<32 do measures = fmt.tprintf("%s%s%s", measures, "" if i == 0 else ",\n", rows)
	return fmt.tprintf("#OFFSET:%.4f;\n#BPMS:0.000=%.3f;\n#STOPS:;\n#NOTES:\n dance-single:\n x:\n Hard:\n 9:\n 0,0,0,0,0:\n%s;\n", offset, bpm, measures)
}

@(private = "file")
measure_chart :: proc(sm: string, attacks: audio.Attacks) -> audio.Match {
	timing, ok := read_timing(sm)
	if !ok do return {}
	defer timing_destroy(&timing)
	notes := note_seconds(sm, timing)
	defer delete(notes)
	return audio.match_notes(attacks, notes)
}

@(test)
synthetic_on_time :: proc(t: ^testing.T) {
	attacks := synthetic_attacks()
	defer audio.attacks_destroy(&attacks)
	m := measure_chart(synthetic_chart(-0.5), attacks)
	fmt.printfln("synthetic: %.2f ms, contrast %.2f, rival %.2f", m.shift * 1000, m.contrast, m.rival)
	testing.expect_value(t, m.state, audio.Match_State.Measured)
	testing.expect(t, abs(m.shift * 1000) < SYNTH_TOLERANCE_MS, fmt.tprintf("on-time chart measured %.2f ms", m.shift * 1000))
}

@(test)
synthetic_notes_early :: proc(t: ^testing.T) {
	attacks := synthetic_attacks()
	defer audio.attacks_destroy(&attacks)
	// OFFSET 9 ms larger: every note 9 ms earlier than its hit.
	m := measure_chart(synthetic_chart(-0.491), attacks)
	testing.expect_value(t, m.state, audio.Match_State.Measured)
	testing.expect(t, abs(m.shift * 1000 - 9) < SYNTH_TOLERANCE_MS, fmt.tprintf("9 ms early chart measured %.2f ms", m.shift * 1000))
}

@(test)
metronome_ticks_follow_the_timing :: proc(t: ^testing.T) {
	sm := "#OFFSET:0.5;\n#BPMS:0=120,4=60;\n#STOPS:2=0.25;\n#NOTES:\n dance-single:\n x:\n Hard:\n 9:\n 0:\n0000\n1000\n,\n0001\n;\n"
	timing, ok := read_timing(sm)
	testing.expect(t, ok)
	defer timing_destroy(&timing)
	ticks := metronome_ticks(sm, timing)
	defer delete(ticks)
	testing.expect_value(t, len(ticks), 13) // last note on beat 4: through beat 12
	near :: proc(a, b: f64) -> bool { return abs(a - b) < 1e-9 }
	testing.expect(t, ticks[0].downbeat && !ticks[1].downbeat && ticks[4].downbeat)
	testing.expect(t, near(ticks[2].seconds, 1.0))   // without the offset: 0.5 s per beat
	testing.expect(t, near(ticks[3].seconds, 1.75))  // after the stop
	testing.expect(t, near(ticks[5].seconds, 3.25))  // 60 BPM from beat 4
}

@(test)
note_ticks_are_the_notes_at_offset_zero :: proc(t: ^testing.T) {
	sm := "#OFFSET:0.5;\n#BPMS:0=120;\n#NOTES:\n dance-single:\n x:\n Hard:\n 9:\n 0:\n1000\n0000\n0110\n0000\n;\n"
	timing, _ := read_timing(sm)
	defer timing_destroy(&timing)
	ticks := note_ticks(sm, timing)
	defer delete(ticks)
	testing.expect_value(t, len(ticks), 2) // a jump is one tick
	testing.expect(t, abs(ticks[0].seconds) < 1e-9 && abs(ticks[1].seconds - 1.0) < 1e-9)
}

@(test)
offsets_written_like_stepmania :: proc(t: ^testing.T) {
	testing.expect_value(t, format_offset(0.161), "0.161")
	testing.expect_value(t, format_offset(-4.888), "-4.888")
	testing.expect_value(t, format_offset(0.1615), "0.1615")
	testing.expect_value(t, format_offset(0.161 - 0.009), "0.152")
	testing.expect_value(t, format_offset(-0.00004), "0.000")
}

@(test)
timing_with_tempo_changes_and_stops :: proc(t: ^testing.T) {
	sm := "#OFFSET:0.5;\n#BPMS:0=120,4=60;\n#STOPS:2=0.25;\n"
	timing, ok := read_timing(sm)
	testing.expect(t, ok)
	defer timing_destroy(&timing)
	near :: proc(a, b: f64) -> bool { return abs(a - b) < 1e-9 }
	testing.expect(t, near(beat_seconds(timing, 0), -0.5))
	testing.expect(t, near(beat_seconds(timing, 2), 0.5))   // the stop's own beat: before the halt
	testing.expect(t, near(beat_seconds(timing, 3), 1.25))  // 0.5 s per beat, plus the stop
	testing.expect(t, near(beat_seconds(timing, 5), 2.75))  // 4 beats at 120, then 1 at 60
}

@(private = "file")
CAB_SONGS := [?]string{"doki", "arabian", "turii", "angels"}

@(private = "file")
load_song :: proc(name: string) -> (sm: string, attacks: audio.Attacks, ok: bool) {
	sm_bytes, sm_err := os.read_entire_file(fmt.tprintf("%s%s.sm", SYNC_FIXTURES, name), context.allocator)
	if sm_err != nil do return
	ogg, ogg_err := os.read_entire_file(fmt.tprintf("%s%s.ogg", SYNC_FIXTURES, name), context.allocator)
	if ogg_err != nil {
		delete(sm_bytes)
		return
	}
	defer delete(ogg)
	attacks, ok = audio.ogg_attacks(ogg)
	return string(sm_bytes), attacks, ok
}

@(test)
cab_perfect_songs_measure_in_sync :: proc(t: ^testing.T) {
	for name in CAB_SONGS {
		started := time.tick_now()
		sm, attacks, ok := load_song(name)
		if !ok {
			fmt.printfln("%s: not in tests/fixtures/sync, skipped", name)
			continue
		}
		defer delete(sm)
		defer audio.attacks_destroy(&attacks)
		m := measure_chart(sm, attacks)
		fmt.printfln("%s: %+.1f ms (%v, %d notes, contrast %.2f, rival %.2f) in %v", name, m.shift * 1000, m.state, m.notes, m.contrast, m.rival, time.tick_since(started))
		testing.expect_value(t, m.state, audio.Match_State.Measured)
		testing.expect(t, abs(m.shift * 1000) < MATCH_OK_MS, fmt.tprintf("%s measured %.1f ms", name, m.shift * 1000))
	}
}

@(test)
wrong_audio_is_unsure :: proc(t: ^testing.T) {
	for pair in ([?][2]string{{"turii", "doki"}, {"doki", "angels"}, {"angels", "arabian"}, {"arabian", "turii"}}) {
		sm, attacks, ok := load_song(pair[0])
		if !ok do continue
		defer delete(sm)
		audio.attacks_destroy(&attacks)
		other_sm, other, other_ok := load_song(pair[1])
		if !other_ok do continue
		delete(other_sm)
		defer audio.attacks_destroy(&other)
		m := measure_chart(sm, other)
		fmt.printfln("%s chart on %s audio: %+.1f ms (%v, contrast %.2f, rival %.2f)", pair[0], pair[1], m.shift * 1000, m.state, m.contrast, m.rival)
		testing.expect_value(t, m.state, audio.Match_State.Unsure)
	}
}

@(test)
tags_found_in_charts_that_are_not_utf8 :: proc(t: ^testing.T) {
	// Latin-1 "²" (one byte, 0xB2) before the tags, as in a Squaredance chart that got corrupted.
	sm := "#ARTIST:Kitsune\xB2;\n#music:Kitsune^2 Squaredance.ogg;\n#OFFSET:-0.200;\n"
	music, _ := tag_value(sm, "MUSIC")
	testing.expect_value(t, music, "Kitsune^2 Squaredance.ogg")
	changed := sm
	for value in ([?]string{"-0.201", "-0.202"}) do changed = replace_tag_value(changed, "OFFSET", value)
	offset, _ := tag_value(changed, "OFFSET")
	testing.expect_value(t, offset, "-0.202")
	testing.expect_value(t, len(changed), len(sm))
}

@(test)
summaries_of_the_cab_songs :: proc(t: ^testing.T) {
	sm_bytes, err := os.read_entire_file(SYNC_FIXTURES + "arabian.sm", context.allocator)
	if err != nil do return
	defer delete(sm_bytes)
	timing, _ := read_timing(string(sm_bytes))
	defer timing_destroy(&timing)
	s := summary(string(sm_bytes), timing)
	fmt.printfln("arabian: %v, %.0f-%.0f BPM, %.1f s", s.meters, s.bpm_low, s.bpm_high, s.seconds)
	testing.expect_value(t, s.meters[.Challenge], 9)
	testing.expect_value(t, s.bpm_low, 69.0)
	testing.expect_value(t, s.bpm_high, 138.0)

	turii_bytes, turii_err := os.read_entire_file(SYNC_FIXTURES + "turii.sm", context.allocator)
	if turii_err != nil do return
	defer delete(turii_bytes)
	turii_timing, _ := read_timing(string(turii_bytes))
	defer timing_destroy(&turii_timing)
	ts := summary(string(turii_bytes), turii_timing)
	fmt.printfln("turii: %v, %.0f-%.0f BPM, %.1f s", ts.meters, ts.bpm_low, ts.bpm_high, ts.seconds)
	testing.expect(t, ts.meters == {.Beginner = 1, .Easy = 4, .Medium = 8, .Hard = 11, .Challenge = 13}, "turii's meters")
	testing.expect_value(t, ts.bpm_high, 148.0) // #DISPLAYBPM:148
}

@(test)
old_difficulty_names :: proc(t: ^testing.T) {
	for name in ([?]string{"basic", "light"}) { d, ok := difficulty_from_name(name); testing.expect(t, ok && d == .Easy) }
	for name in ([?]string{"another", "trick", "standard", "difficult"}) { d, ok := difficulty_from_name(name); testing.expect(t, ok && d == .Medium) }
	for name in ([?]string{"ssr", "maniac", "heavy"}) { d, ok := difficulty_from_name(name); testing.expect(t, ok && d == .Hard) }
	for name in ([?]string{"expert", "smaniac", "oni"}) { d, ok := difficulty_from_name(name); testing.expect(t, ok && d == .Challenge) }
	_, edit_known := difficulty_from_name("edit")
	testing.expect(t, !edit_known)
}

// Steps as ITG counts them (a jump is one), for the hardest chart only: Turii's Expert 13 has 715.
@(test)
steps_of_the_hardest_chart :: proc(t: ^testing.T) {
	text, err := os.read_entire_file(SYNC_FIXTURES + "turii.sm", context.allocator)
	if err != nil do return
	defer delete(text)
	timing, ok := read_timing(string(text))
	if !testing.expect(t, ok) do return
	defer timing_destroy(&timing)
	testing.expect_value(t, summary(string(text), timing).steps, 715)
	testing.expect_value(t, count_steps("1000\n0110\n0M00\n0300\n,\n0000[12]\n2000{x1}\n"), 3)
}

// The sync map (sync_map.odin). The cab-perfect songs need no fix. Clocks (Trance Mix) (git-ignored like the
// rest, skipped when missing) has audio that jumps: its body sits about 12 ms before its intro and end, back
// at measure 87. The fix is the offset for the body and one stop of about 15 ms where the end starts.
@(test)
sync_map_reads_the_shape :: proc(t: ^testing.T) {
	describe :: proc(name: string, m: Sync_Map) {
		fmt.printf("%s: %v, offset %.3f, fits %.0f%%", name, m.shape, m.offset, m.fits * 100)
		for stop in m.stops do fmt.printf(", stop %.3f s at measure %d", stop.seconds, stop.measure + 1)
		if m.shape == .Drift do fmt.printf(", drift %.1f ms, bpm %.3f", m.drift * 1000, m.bpm)
		fmt.println()
		for section in m.sections do fmt.printf(" %s%s", fmt.tprintf("%+.0f", section.shift * 1000) if section.measured else "?", "!" if section.outlier else "")
		fmt.println()
	}
	for name in CAB_SONGS {
		sm, attacks, ok := load_song(name)
		if !ok do continue
		defer delete(sm)
		defer audio.attacks_destroy(&attacks)
		timing, _ := read_timing(sm)
		defer timing_destroy(&timing)
		m := sync_map(sm, timing, attacks)
		defer sync_map_destroy(&m)
		describe(name, m)
		testing.expect(t, m.shape == .In_Sync || m.shape == .Offset, fmt.tprintf("%s read as %v", name, m.shape))
		testing.expect(t, abs(m.offset - timing.offset) < MATCH_OK_MS / 1000, fmt.tprintf("%s: offset moved %.1f ms", name, (m.offset - timing.offset) * 1000))
	}
	sm, attacks, ok := load_song("clocks")
	if !ok do return
	defer delete(sm)
	defer audio.attacks_destroy(&attacks)
	timing, _ := read_timing(sm)
	defer timing_destroy(&timing)
	m := sync_map(sm, timing, attacks)
	defer sync_map_destroy(&m)
	describe("clocks", m)
	testing.expect_value(t, m.shape, Sync_Shape.Jumps)
	testing.expect_value(t, len(m.stops), 1)
	if len(m.stops) == 1 {
		testing.expect_value(t, m.stops[0].measure + 1, 87)
		testing.expect(t, m.stops[0].seconds > 0.010 && m.stops[0].seconds < 0.020, fmt.tprintf("stop %.3f s", m.stops[0].seconds))
	}
	testing.expect(t, abs(m.offset - 0.007) <= 0.003, fmt.tprintf("offset %.3f", m.offset))
	fixed := apply_sync_fix(sm, m, timing)
	defer delete(fixed)
	stops, _ := tag_value(fixed, "STOPS")
	offset, _ := tag_value(fixed, "OFFSET")
	fmt.printfln("clocks fixed: #OFFSET:%s; #STOPS:%s;", offset, stops)
}

// Drift: the drum hits are at 140 BPM, the chart says 140.05, so its notes run 20 ms ahead by the end.
@(test)
sync_map_reads_drift :: proc(t: ^testing.T) {
	attacks := synthetic_attacks()
	defer audio.attacks_destroy(&attacks)
	sm := synthetic_chart(-0.5, 140.05)
	timing, _ := read_timing(sm)
	defer timing_destroy(&timing)
	m := sync_map(sm, timing, attacks)
	defer sync_map_destroy(&m)
	fmt.printfln("drift: %v, bpm %.3f, offset %.4f, drift %.1f ms, fits %.0f%%", m.shape, m.bpm, m.offset, m.drift * 1000, m.fits * 100)
	testing.expect_value(t, m.shape, Sync_Shape.Drift)
	testing.expect(t, abs(m.bpm - 140) < 0.005, fmt.tprintf("bpm %.3f", m.bpm))
	testing.expect(t, abs(m.offset - -0.5) < 0.002, fmt.tprintf("offset %.4f", m.offset))
}

// Following the song (SYNC_FOLLOW): To Make the End of Battle (git-ignored, skipped when missing) reads
// Unsure whole, but its stretches, followed one from the next, show it drifting: charted at 127.52 BPM over
// music at about 127.37.
@(test)
sync_map_follows_a_drifting_song :: proc(t: ^testing.T) {
	sm, attacks, ok := load_song("tmeob")
	if !ok do return
	defer delete(sm)
	defer audio.attacks_destroy(&attacks)
	timing, _ := read_timing(sm)
	defer timing_destroy(&timing)
	m := sync_map(sm, timing, attacks)
	defer sync_map_destroy(&m)
	fmt.printf("tmeob: %v, followed %v, bpm %.3f, offset %.3f, drift %.1f ms, fits %.0f%%\n ", m.shape, m.followed, m.bpm, m.offset, m.drift * 1000, m.fits * 100)
	for section in m.sections do fmt.printf(" %s", fmt.tprintf("%+.0f", section.shift * 1000) if section.measured else "?")
	fmt.println()
	testing.expect(t, m.followed, "the whole song should read Unsure")
	testing.expect_value(t, m.shape, Sync_Shape.Drift)
	testing.expect(t, abs(m.bpm - 127.37) < 0.03, fmt.tprintf("bpm %.3f", m.bpm))
	// The fix, measured: the whole song now reads clearly.
	fixed := apply_sync_fix(sm, m, timing)
	defer delete(fixed)
	fixed_timing, _ := read_timing(fixed)
	defer timing_destroy(&fixed_timing)
	after := audio.match_notes(attacks, note_seconds(fixed, fixed_timing, context.temp_allocator))
	fmt.printfln("tmeob fixed: %v, shift %+.1f ms, contrast %.2f, rival %.2f", after.state, after.shift * 1000, after.contrast, after.rival)
	testing.expect_value(t, after.state, audio.Match_State.Measured)
	testing.expect(t, abs(after.shift) < MATCH_OK_MS / 1000, fmt.tprintf("left %.1f ms", after.shift * 1000))
}

// Rate mods (speed.odin, audio.ogg_at_speed): every note of the faster chart plays at its old time over
// the speed; and a song encoded 1.2x faster still measures in sync against its 1.2x chart, its shift
// shrunk by the speed.
@(test)
speed_keeps_the_sync :: proc(t: ^testing.T) {
	for name in ([]string{"arabian", "clocks"}) {
		sm, attacks, ok := load_song(name)
		if !ok do continue
		defer delete(sm)
		defer audio.attacks_destroy(&attacks)
		faster := at_speed(sm, 1.2)
		defer delete(faster)
		before, _ := read_timing(sm)
		defer timing_destroy(&before)
		after, _ := read_timing(faster)
		defer timing_destroy(&after)
		old := note_seconds(sm, before, context.temp_allocator)
		new := note_seconds(faster, after, context.temp_allocator)
		testing.expect_value(t, len(new), len(old))
		worst: f64
		for s, i in old do worst = max(worst, abs(new[i] - s / 1.2))
		fmt.printfln("%s at 1.2x: notes within %.6f ms of their time / 1.2", name, worst * 1000)
		testing.expect(t, worst < 0.0001, fmt.tprintf("%s: %.4f ms off", name, worst * 1000))
		title, _ := tag_value(faster, "TITLE")
		testing.expect(t, strings.has_suffix(title, "(1.2X)"), title)
	}
	sm, attacks, ok := load_song("doki")
	if !ok do return
	defer delete(sm)
	defer audio.attacks_destroy(&attacks)
	ogg, read_err := os.read_entire_file(SYNC_FIXTURES + "doki.ogg", context.allocator)
	if read_err != nil do return
	defer delete(ogg)
	result, problem := audio.ogg_at_speed(ogg, 1.2, 8 * 1024 * 1024)
	defer delete(result.ogg)
	testing.expect_value(t, problem, audio.Convert_Problem.None)
	faster_attacks, faster_ok := audio.ogg_attacks(result.ogg)
	defer audio.attacks_destroy(&faster_attacks)
	testing.expect(t, faster_ok)
	timing, _ := read_timing(sm)
	defer timing_destroy(&timing)
	normal := audio.match_notes(attacks, note_seconds(sm, timing, context.temp_allocator))
	faster := at_speed(sm, 1.2)
	defer delete(faster)
	faster_timing, _ := read_timing(faster)
	defer timing_destroy(&faster_timing)
	sped := audio.match_notes(faster_attacks, note_seconds(faster, faster_timing, context.temp_allocator))
	fmt.printfln("doki: %.1f s, %d kbps; at 1x %+.1f ms (contrast %.1f), at 1.2x %+.1f ms (contrast %.1f)", result.seconds, result.bitrate / 1000, normal.shift * 1000, normal.contrast, sped.shift * 1000, sped.contrast)
	testing.expect_value(t, sped.state, audio.Match_State.Measured)
	testing.expect(t, abs(sped.shift - normal.shift / 1.2) < 0.002, fmt.tprintf("%.1f ms against %.1f / 1.2", sped.shift * 1000, normal.shift * 1000))
}

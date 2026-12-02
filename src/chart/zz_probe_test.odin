package chart

import "core:fmt"
import "core:testing"
import "../audio"

@(test)
zz_probe :: proc(t: ^testing.T) {
	sm, attacks, ok := load_song_probe("clocks")
	if !ok do return
	timing, _ := read_timing(sm)
	beats := note_beats(sm, context.temp_allocator)
	for s in 0 ..< 25 {
		secs := make([dynamic]f64, context.temp_allocator)
		for b in beats do if b >= f64(s * 16) && b < f64(s * 16 + 16) do append(&secs, beat_seconds(timing, b))
		m := audio.match_notes(attacks, secs[:], audio.Match_Rules{min_notes = 6, rival_ratio = 2})
		fmt.printfln("measures %2d-%2d: %v %+.1f ms notes %d contrast %.2f rival %.2f", s * 4 + 1, s * 4 + 4, m.state, m.shift * 1000, m.notes, m.contrast, m.rival)
	}
}

import "core:os"
load_song_probe :: proc(name: string) -> (sm: string, attacks: audio.Attacks, ok: bool) {
	b, e := os.read_entire_file(fmt.tprintf("%s%s.sm", SYNC_FIXTURES, name), context.allocator)
	o, e2 := os.read_entire_file(fmt.tprintf("%s%s.ogg", SYNC_FIXTURES, name), context.allocator)
	if e != nil || e2 != nil do return
	attacks, ok = audio.ogg_attacks(o)
	return string(b), attacks, ok
}

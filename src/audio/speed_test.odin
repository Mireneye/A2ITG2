package audio

import "core:fmt"
import "core:math"
import "core:testing"

// A tone through the resampler: at 1.2x a 1 kHz tone comes out at 1.2 kHz, as loud, and the song
// 1/1.2 as long; a 20 kHz tone, which 1.2x would push to 24 kHz (over 22.05 kHz, so it would fold back
// down as a false tone), comes out under -50 dB: at 20.1 kHz, past most hearing and far under the music.
// (A tighter filter would cost twice the taps for nothing audible.)
@(test)
speed_resampler_moves_pitch_and_cuts_aliases :: proc(t: ^testing.T) {
	RATE :: 44100
	run :: proc(hz: f64, speed: f64, seconds := 2.0) -> (out: [dynamic]f32) {
		r := speed_resampler_make(speed, 1)
		defer speed_resampler_destroy(&r)
		frames := int(seconds * RATE)
		block := make([]f32, 1000, context.temp_allocator)
		for start := 0; start < frames; start += len(block) {
			n := min(len(block), frames - start)
			for i in 0 ..< n do block[i] = f32(math.sin(2 * math.PI * hz * f64(start + i) / RATE))
			speed_resampler_feed(&r, block[:n])
			for got := speed_resampler_take(&r); len(got) > 0; got = speed_resampler_take(&r) do append(&out, ..got)
		}
		speed_resampler_feed(&r, nil, ended = true)
		for got := speed_resampler_take(&r); len(got) > 0; got = speed_resampler_take(&r) do append(&out, ..got)
		return
	}
	// How strong the output is at `hz` (amplitude), over its middle half (away from the ends).
	strength :: proc(samples: []f32, hz: f64) -> f64 {
		middle := samples[len(samples) / 4:][:len(samples) / 2]
		re, im: f64
		for s, i in middle {
			angle := 2 * math.PI * hz * f64(i) / RATE
			re += f64(s) * math.cos(angle)
			im += f64(s) * math.sin(angle)
		}
		return 2 * math.sqrt(re * re + im * im) / f64(len(middle))
	}
	tone := run(1000, 1.2)
	defer delete(tone)
	testing.expect(t, abs(len(tone) - int(2 * RATE / 1.2)) <= 1, fmt.tprintf("%d frames", len(tone)))
	at_1200, at_1000 := strength(tone[:], 1200), strength(tone[:], 1000)
	fmt.printfln("1 kHz at 1.2x: %.3f at 1.2 kHz, %.4f at 1 kHz", at_1200, at_1000)
	testing.expect(t, abs(at_1200 - 1) < 0.01, fmt.tprintf("level %.3f", at_1200))
	testing.expect(t, at_1000 < 0.01)
	high := run(20000, 1.2)
	defer delete(high)
	folded := strength(high[:], 44100 - 24000) // where 24 kHz would fold to
	fmt.printfln("20 kHz at 1.2x: %.5f left where it would fold (20.1 kHz)", folded)
	testing.expect(t, folded < 0.003, fmt.tprintf("alias %.4f", folded))
}

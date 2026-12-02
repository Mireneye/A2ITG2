/*
A song played faster: rate mods baked into the audio, pitch going up with the speed (as OpenITG's rate
mods sound), at the same sample rate the cabinet plays.

	result, problem := ogg_at_speed(ogg_bytes, 1.2, target_bytes, on_progress, data)

The decoded song is resampled by `speed` (each output sample is read `speed` source samples on from the
last) through a windowed-sinc filter that also cuts what the speed-up would push over the Nyquist
frequency, then encoded to Ogg Vorbis at the best quality under the limit, as convert.odin does.
The chart's timing is scaled to match by chart.at_speed.

The filter: a sinc at SPEED_CUTOFF of the new Nyquist, SPEED_ZEROS zero crossings either side, under a
Blackman window; tabulated at SPEED_PHASES fractional positions, each row scaled to sum to 1 (no level
change, no ripple from the table). About 2 * 16 * speed taps a sample: a 2:30 song at 1.2x is ~0.5 G
multiply-adds, a second or two on a phone, small next to the encoding.

The song streams through: only the source samples the filter still reaches are held.
*/
package audio

import "core:math"

SPEED_ZEROS  :: 16    // the sinc's zero crossings kept either side
SPEED_PHASES :: 512   // fractional positions tabulated
SPEED_CUTOFF :: 0.95  // of the new Nyquist: room for the filter's slope under it
SPEED_BLOCK  :: 4096  // output frames handed on at a time

Speed_Resampler :: struct {
	speed:    f64,
	channels: int,
	reach:    int,         // source frames the filter reaches either side
	taps:     int,         // 2 * reach
	table:    []f32,       // (SPEED_PHASES + 1) rows of `taps`
	pending:  [dynamic]f32, // source frames from `base` on, interleaved
	base:     int,          // the source frame pending[0] is
	ended:    bool,         // the source has no more
	total:    int,          // source frames in all, once ended
	next:     int,          // the output frame to make next
	out:      [dynamic]f32,
}

speed_resampler_make :: proc(speed: f64, channels: int) -> (r: Speed_Resampler) {
	r.speed, r.channels = speed, channels
	cutoff := SPEED_CUTOFF / max(speed, 1) // of the source's Nyquist
	r.reach = int(math.ceil(SPEED_ZEROS / cutoff))
	r.taps = 2 * r.reach
	r.table = make([]f32, (SPEED_PHASES + 1) * r.taps)
	for phase in 0 ..= SPEED_PHASES {
		frac := f64(phase) / SPEED_PHASES
		row := r.table[phase * r.taps:][:r.taps]
		sum: f64
		for &tap, j in row {
			x := f64(j - r.reach + 1) - frac // distance from the output position, in source frames
			sinc := 1.0 if x == 0 else math.sin(math.PI * cutoff * x) / (math.PI * cutoff * x)
			w := (x + f64(r.reach)) / f64(2 * r.reach) // 0..1 across the window
			blackman := 0.42 - 0.5 * math.cos(2 * math.PI * w) + 0.08 * math.cos(4 * math.PI * w)
			value := cutoff * sinc * max(blackman, 0)
			tap = f32(value)
			sum += value
		}
		for &tap in row do tap = f32(f64(tap) / sum)
	}
	return
}

speed_resampler_destroy :: proc(r: ^Speed_Resampler) {
	delete(r.table)
	delete(r.pending)
	delete(r.out)
	r^ = {}
}

// Source samples in (interleaved); call with `ended` once the source has no more.
speed_resampler_feed :: proc(r: ^Speed_Resampler, samples: []f32, ended := false) {
	append(&r.pending, ..samples)
	if ended {
		r.ended = true
		r.total = r.base + len(r.pending) / r.channels
	}
}

// Output samples ready now (interleaved, valid until the next call); empty when it needs more source
// (or, once ended, when all is out).
speed_resampler_take :: proc(r: ^Speed_Resampler) -> []f32 {
	clear(&r.out)
	have := r.base + len(r.pending) / r.channels // source frames known
	last_output := max(int)
	if r.ended do last_output = int(f64(r.total) / r.speed)
	for produced := 0; produced < SPEED_BLOCK && r.next < last_output; produced += 1 {
		position := f64(r.next) * r.speed
		first := int(position)
		if !r.ended && first + r.reach >= have do break // the filter reaches past what's read
		phase := int(math.round((position - f64(first)) * SPEED_PHASES))
		row := r.table[phase * r.taps:][:r.taps]
		for channel in 0 ..< r.channels {
			sum: f32
			for tap, j in row {
				source := first - r.reach + 1 + j
				if source < 0 || source >= have do continue // silence before the start and after the end
				sum += tap * r.pending[(source - r.base) * r.channels + channel]
			}
			append(&r.out, sum)
		}
		r.next += 1
	}
	// Drop the source frames no later output reaches.
	keep_from := int(f64(r.next) * r.speed) - r.reach + 1
	if drop := keep_from - r.base; drop > 0 && drop * r.channels <= len(r.pending) {
		remove_range(&r.pending, 0, drop * r.channels)
		r.base += drop
	}
	return r.out[:]
}

ogg_at_speed :: proc(ogg: []u8, speed: f64, target_bytes: int, on_progress: Progress_Proc = nil, data: rawptr = nil) -> (result: Conversion, problem: Convert_Problem) {
	return to_ogg(.Ogg, ogg, target_bytes, on_progress, data, speed)
}

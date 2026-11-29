package a2itg2

/*
Flinging a list: let go mid-swipe and the list keeps the swipe's speed, then slows to a stop.

The speed is the finger's over the last FLING_WINDOW_NS before it lifted, so a quick flick goes far and a
slow drag stops where the finger leaves it. The speed then falls off exponentially (it halves every
FLING_TAU * ln 2 seconds), which puts the glide's whole length at speed * FLING_TAU. A touch while the
list glides stops it (and doesn't count as a tap); a new flick in the same direction adds to the speed
that was left, so a long list can be crossed with a few flicks. The glide also stops at either end of the
list, which draw() clamps.

While a list glides the main loop wakes every FLING_FRAME_MS instead of waiting for events.
*/

import "core:math"
import "core:sys/android"
import "core:time"

FLING_WINDOW_NS :: 100 * 1_000_000 // the finger's speed over its last 100 ms
FLING_TAU       :: f32(0.35)       // seconds; the glide covers speed * FLING_TAU pixels
FLING_START     :: f32(0.6)        // screen heights per second: slower releases don't glide
FLING_STOP      :: f32(0.03)       // screen heights per second: the glide ends below this
FLING_FRAME_MS  :: 16
FLING_SAMPLES   :: 8

Touch_Sample :: struct {
	y:  f32,
	ns: i64,
}

Fling :: struct {
	active:      bool,
	page:        Page,
	velocity:    f32, // pixels per second the list scrolls (+: further down the list)
	position:    f32, // the scroll with its fraction
	set:         int, // the scroll as the glide last set it: anything else means it was clamped or moved
	last:        time.Tick,
	carry:       f32,  // the speed a touch stopped, for a flick in the same direction
	interrupted: bool, // this touch stopped a glide: lifting it is no tap
	samples:     [FLING_SAMPLES]Touch_Sample,
	count:       int,
}

page_scroll :: proc(page: Page) -> ^int {
	if state.song_page.open do return &state.song_page.scroll // the song page scrolls over the page below
	if state.compare.open do return &state.compare.scroll
	scrolls := [Page]^int{.Packs = &state.results_scroll, .Songs = &state.scroll, .Sync = &state.sync_scroll}
	return scrolls[page]
}

// A finger came down: a gliding list stops where it is.
fling_touch_down :: proc(y: f32, ns: i64) {
	f := &state.fling
	f.interrupted = f.active
	f.carry = f.velocity if f.active else 0
	f.active, f.velocity, f.count = false, 0, 0
	fling_sample(y, ns)
}

fling_sample :: proc(y: f32, ns: i64) {
	f := &state.fling
	if f.count == FLING_SAMPLES {
		copy(f.samples[:], f.samples[1:])
		f.count -= 1
	}
	f.samples[f.count] = {y, ns}
	f.count += 1
}

// The finger lifted after dragging: glide on if it was moving fast enough.
fling_release :: proc(y: f32, ns: i64, screen_height: int) {
	f := &state.fling
	fling_sample(y, ns)
	first := f.count - 1
	for first > 0 && ns - f.samples[first - 1].ns <= FLING_WINDOW_NS do first -= 1
	seconds := f32(ns - f.samples[first].ns) / 1e9
	if seconds <= 0 do return
	velocity := -(y - f.samples[first].y) / seconds // the finger going up scrolls down the list
	if abs(velocity) < FLING_START * f32(screen_height) do return
	if f.carry != 0 && math.sign(f.carry) == math.sign(velocity) do velocity += f.carry
	scroll := page_scroll(state.page)
	f^ = {active = true, page = state.page, velocity = velocity, position = f32(scroll^), set = scroll^, last = time.tick_now()}
	request_draw()
}

// One step of the glide, before a frame is drawn.
fling_step :: proc(screen_height: int) {
	f := &state.fling
	if !f.active do return
	scroll := page_scroll(f.page)
	if state.page != f.page || scroll^ != f.set {
		f.active = false // another page, or the list's end (draw clamped it)
		return
	}
	now := time.tick_now()
	seconds := f32(time.duration_seconds(time.tick_diff(f.last, now)))
	f.last = now
	f.position += f.velocity * seconds
	f.velocity *= math.exp(-seconds / FLING_TAU)
	scroll^ = int(f.position)
	f.set = scroll^
	if abs(f.velocity) < FLING_STOP * f32(screen_height) do f.active = false
	request_draw()
}

// How long the main loop may sleep waiting for events: forever, or a frame while a list glides.
fling_wait_ms :: proc() -> i32 {
	return FLING_FRAME_MS if state.fling.active else -1
}

event_ns :: proc(event: ^android.AInputEvent) -> i64 {
	return android.AMotionEvent_getEventTime(event)
}

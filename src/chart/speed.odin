/*
A chart's timing for its song played `speed` times as fast (audio.ogg_at_speed): every note at its time
divided by the speed. A note at beat b plays at b * 60 / bpm - offset (plus the stops before it), so
	- each BPM is multiplied by the speed,
	- #OFFSET and each stop are divided by it,
	- the preview (#SAMPLESTART, #SAMPLELENGTH) and #LASTSECONDHINT, being seconds, are divided too,
	- #DISPLAYBPM's numbers are multiplied ("*" stays),
and the title says the speed, so the copy stands apart from the original in the song wheel. Steps,
beats and everything else stay as they are.
*/
package chart

import "core:fmt"
import "core:strconv"
import "core:strings"

// The speed as a song title shows it: 1.2 -> "1.2X", 1.25 -> "1.25X".
speed_label :: proc(speed: f64, allocator := context.temp_allocator) -> string {
	text := fmt.tprintf("%.2f", speed)
	text = strings.trim_right(text, "0")
	text = strings.trim_right(text, ".")
	return fmt.aprintf("%sX", text, allocator = allocator)
}

at_speed :: proc(sm: string, speed: f64, allocator := context.allocator) -> string {
	text := sm
	scale_list :: proc(value: string, by: f64) -> string {
		b := strings.builder_make(context.temp_allocator)
		first := true
		for entry in strings.split(value, ",", context.temp_allocator) {
			pair := strings.split(strings.trim_space(entry), "=", context.temp_allocator)
			if len(pair) != 2 do continue
			beat, beat_ok := strconv.parse_f64(strings.trim_space(pair[0]))
			amount, amount_ok := strconv.parse_f64(strings.trim_space(pair[1]))
			if !beat_ok || !amount_ok do continue
			fmt.sbprintf(&b, "%s%.3f=%.6f", "" if first else ",", beat, amount * by)
			first = false
		}
		return strings.to_string(b)
	}
	scale_seconds :: proc(text, tag: string, by: f64) -> string {
		value, found := tag_value(text, tag)
		if !found do return ""
		seconds, ok := strconv.parse_f64(strings.trim_space(value))
		if !ok do return ""
		return replace_tag_value(text, tag, fmt.tprintf("%.6f", seconds * by))
	}
	if value, ok := tag_value(text, "BPMS"); ok do text = replace_tag_value(text, "BPMS", scale_list(value, speed))
	if value, ok := tag_value(text, "STOPS"); ok do text = replace_tag_value(text, "STOPS", scale_list(value, 1 / speed))
	for tag in ([]string{"OFFSET", "SAMPLESTART", "SAMPLELENGTH", "LASTSECONDHINT"}) {
		if scaled := scale_seconds(text, tag, 1 / speed); scaled != "" do text = scaled
	}
	if value, ok := tag_value(text, "DISPLAYBPM"); ok && strings.trim_space(value) != "*" {
		b := strings.builder_make(context.temp_allocator)
		for part, i in strings.split(strings.trim_space(value), ":", context.temp_allocator) {
			bpm, bpm_ok := strconv.parse_f64(strings.trim_space(part))
			if !bpm_ok do continue
			fmt.sbprintf(&b, "%s%.3f", ":" if i > 0 else "", bpm * speed)
		}
		if strings.builder_len(b) > 0 do text = replace_tag_value(text, "DISPLAYBPM", strings.to_string(b))
	}
	label := speed_label(speed)
	for tag in ([]string{"TITLE", "TITLETRANSLIT"}) {
		if value, ok := tag_value(text, tag); ok && strings.trim_space(value) != "" {
			text = replace_tag_value(text, tag, fmt.tprintf("%s (%s)", strings.trim_space(value), label))
		}
	}
	return strings.clone(text, allocator)
}

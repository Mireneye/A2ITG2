/*
Drawing the screen (layout in main.odin's header) and remembering where the tap targets are.
Every area has a fixed size from the top: nothing grows or shrinks with its content. List rows are
two lines (a name on top, its details under it), so names get the whole width; header rows keep
their words short or are buttons, so nothing has to be cut. A song's sync foldout adds SYNC_FOLD_LINES
under its row, only while the user has it open. The phone's bars are kept clear: the coloured strip
reaches under the status bar, and nothing is drawn or tappable under the navigation bar. Fixed texts are kept to 26 letters, what
a 1080-pixel-wide screen fits on one line.
ZZ-Replace: a functional stand-in UI drawn straight into the window's pixels.
*/
package a2itg2

import "core:fmt"
import "core:math"
import "core:net"
import "core:strings"
import "core:sys/android"
import glue "core:sys/android/native_app_glue"
import "chart"

// RGBA in memory: red in the low byte, alpha in the high byte. Navy theme.
COLOR_BACKGROUND :: 0xff_3a_1e_10 // #101e3a
COLOR_ROW_ALT    :: 0xff_50_26_14 // #142650
COLOR_HEADER     :: 0xff_64_32_1c // #1c3264
COLOR_ACTIVE     :: 0xff_8a_4a_2a // #2a4a8a
COLOR_HIGHLIGHT  :: 0xff_6a_5a_1e // #1e5a6a, a song picked in the search results
COLOR_KEY        :: 0xff_78_40_24 // #244078
COLOR_TEXT       :: 0xff_f4_e6_d8 // #d8e6f4
COLOR_DIM        :: 0xff_c0_a0_8a // #8aa0c0
COLOR_WAITING    :: 0xff_b0_6a_2a // #2a6ab0
COLOR_GOOD       :: 0xff_6a_b8_3c // #3cb86a
COLOR_BAD        :: 0xff_3c_44_d0 // #d0443c
COLOR_TECH       :: 0xff_30_7a_e0 // #e07a30, the song page: steps that are tech
COLOR_PLAIN      :: 0xff_90_a8_2a // #2aa890, plain steps
COLOR_JUMPS      :: 0xff_e0_7a_8a // #8a7ae0, jumps and holds
COLOR_WALL       :: 0xff_e0_d0_60 // #60d0e0, the strip under measures with freeze walls

// Freeze walls' short name on the song and compare pages (chart/analysis.odin finds them). One place, so
// it follows whatever players call them.
WALL_LABEL :: "FW"

@(rodata)
SEARCH_BUTTON_LABEL := [Search_Kind]string{
	.Pack_Name    = "PACK",
	.Song_Title   = "TITLE",
	.Artist       = "ARTIST",
	.Chart_Author = "AUTHOR",
	.Starred      = GLYPH_STAR_TEXT,
}

text_scale :: proc(app: ^glue.android_app) -> int {
	if app == nil || app.window == nil do return 2
	return max(int(android.ANativeWindow_getWidth(app.window)) / 180, 2)
}

// A one-line row (headers, buttons).
row_height :: proc(app: ^glue.android_app) -> int {
	scale := text_scale(app)
	return CELL_HEIGHT * scale + 6 * scale
}

// A two-line list row.
song_row_height :: proc(app: ^glue.android_app) -> int {
	scale := text_scale(app)
	return 2 * CELL_HEIGHT * scale + 6 * scale
}

// What every page shares, and the measurements its rows use.
Layout :: struct {
	canvas:   Canvas,
	scale:    int,
	row:      int, // one-line rows
	list_row: int, // two-line rows
	columns:  int, // text cells across a row
	top:      int, // where the page's own area starts
	bottom:   int, // where it ends: the navigation bar's top
}

SYNC_FOLD_LINES :: 3

// Setting rows' buttons, as parts of the screen's width: - and + slim, switches wide enough for "NOTES".
STEP_BUTTON_PARTS   :: 15
SWITCH_BUTTON_PARTS :: 5

@(private = "file") geometry_window: ^android.ANativeWindow // the window the buffer format was set for

draw :: proc(app: ^glue.android_app) {
	if app == nil || app.window == nil do return
	if geometry_window != app.window {
		android.ANativeWindow_setBuffersGeometry(app.window, 0, 0, .R8G8B8A8_UNORM)
		geometry_window = app.window
	}
	if !state.bars_known do state.bars, state.bars_known = read_bar_insets(app)
	buffer: android.ANativeWindow_Buffer
	if android.ANativeWindow_lock(app.window, &buffer, nil) != 0 do return
	defer android.ANativeWindow_unlockAndPost(app.window)

	l: Layout
	l.canvas = Canvas{pixels = ([^]u32)(buffer.bits), width = int(buffer.width), height = int(buffer.height), stride = int(buffer.stride)}
	l.scale = text_scale(app)
	l.row = row_height(app)
	l.list_row = song_row_height(app)
	l.columns = l.canvas.width / (CELL_WIDTH * l.scale) - 2 * MARGIN_CELLS
	l.bottom = l.canvas.height - clamp(state.bars.bottom, 0, l.canvas.height / 4)
	clear(&state.hits)
	fill(l.canvas, COLOR_BACKGROUND)

	strip_height := max(l.canvas.height / 14, state.bars.top + 4 * l.scale)
	status_top := strip_height + 2 * l.scale
	tabs_top := status_top + STATUS_ROWS * CELL_HEIGHT * l.scale + 2 * l.scale
	l.top = tabs_top + l.row

	// The page first: the shared rows above are drawn after, over anything scrolled under them.
	if state.song_page.open {
		draw_song_page(l)
	} else if state.compare.open {
		draw_compare_page(l)
	} else {
		switch state.page {
		case .Packs: draw_packs_page(l)
		case .Songs: draw_songs_page(l)
		case .Sync:  draw_sync_page(l)
		}
	}
	fill_rect(l.canvas, 0, l.bottom, l.canvas.width, l.canvas.height - l.bottom, COLOR_BACKGROUND) // under the navigation bar

	fill_rect(l.canvas, 0, 0, l.canvas.width, l.top, COLOR_BACKGROUND)
	strip_color := [Screen_Mood]u32{.Waiting = COLOR_WAITING, .Good = COLOR_GOOD, .Bad = COLOR_BAD}
	fill_rect(l.canvas, 0, 0, l.canvas.width, strip_height, strip_color[state.mood])
	draw_lines(l.canvas, state.lines[:], l.scale, status_top, STATUS_ROWS)

	tab_labels := [len(Page)]string{"PACKS", "SONGS", "SYNC"}
	draw_buttons(l, tabs_top, tab_labels[:], int(state.page), proc(i: int) -> Tap_Target { return Show_Page{page = Page(i)} })
}

@(private = "file")
draw_packs_page :: proc(l: Layout) {
	canvas, scale := l.canvas, l.scale
	kind_top := l.top
	query_top := kind_top + l.row
	list_top := query_top + l.row + scale

	// The results: for song searches one row per song (its pack above it), else one per pack.
	list_height := len(state.results) * l.list_row
	state.results_scroll = clamp(state.results_scroll, 0, max(list_height - (l.bottom - list_top), 0))
	for result, i in state.results {
		top := list_top + i * l.list_row - state.results_scroll
		if top + l.list_row <= list_top || top >= l.bottom do continue
		fill_rect(canvas, 0, top, canvas.width, l.list_row, u32(COLOR_ROW_ALT) if i % 2 == 1 else u32(COLOR_BACKGROUND))
		name := strings.to_upper(result.name, context.temp_allocator)
		draw_star_button(l, top, list_top, i, is_starred(result.id))
		columns := name_columns(canvas.width, scale, buttons = 1)
		if result.matched != "" {
			// PACK NAME
			// -- SONG TITLE
			draw_two_lines(l, top, name, fmt.tprintf("-- %s", strings.to_upper(result.matched, context.temp_allocator)), COLOR_DIM, COLOR_TEXT, columns, columns)
		} else {
			details := fmt.tprintf("%s  %d SONGS%s", size_text(result.bytes), result.songs, "  SM5" if result.needs_sm5 else "")
			draw_two_lines(l, top, name, details, COLOR_TEXT, COLOR_DIM, columns, columns)
		}
		append(&state.hits, Hit{top = max(top, list_top), bottom = min(top + l.list_row, l.bottom), target = Pack_Tap{index = i}})
	}
	if len(state.results) == 0 {
		message := "NO STARRED PACKS YET." if state.search_kind == .Starred else "NO PACKS FOUND YET."
		draw_text(canvas, message, MARGIN_CELLS * CELL_WIDTH * scale, list_top + 3 * scale, scale, COLOR_DIM)
	}
	fill_rect(canvas, 0, kind_top, canvas.width, list_top - kind_top, COLOR_BACKGROUND)

	// What to search by: four buttons, the chosen one lit, and the starred packs' square at the right.
	star_width := l.list_row // as wide as the stars on the rows below it
	labels: [len(Search_Kind) - 1]string
	for kind in Search_Kind do if kind != .Starred do labels[int(kind)] = SEARCH_BUTTON_LABEL[kind]
	draw_buttons(l, kind_top, labels[:], int(state.search_kind), proc(i: int) -> Tap_Target { return Pick_Search_Kind{kind = Search_Kind(i)} }, canvas.width - star_width)
	starred := state.search_kind == .Starred
	fill_rect(canvas, canvas.width - star_width + scale, kind_top, star_width - 2 * scale, l.row - scale, COLOR_ACTIVE if starred else COLOR_HEADER)
	star := GLYPH_STAR_TEXT
	draw_text(canvas, star, canvas.width - star_width + (star_width - CELL_WIDTH * scale) / 2, kind_top + (l.row - scale - GLYPH_HEIGHT * scale) / 2, scale, COLOR_TEXT if starred else COLOR_DIM)
	append(&state.hits, Hit{top = kind_top, bottom = kind_top + l.row, left = canvas.width - star_width, right = canvas.width, target = Pick_Search_Kind{kind = .Starred}})

	// The search text: tap to type (Android's keyboard, in a dialog). The starred list has nothing to search.
	fill_rect(canvas, 0, query_top, canvas.width, l.row - scale, COLOR_HEADER if starred else COLOR_KEY)
	if starred {
		draw_line(l, query_top, l.row - scale, fmt.tprintf("%d STARRED PACKS", len(state.starred)), COLOR_DIM)
	} else {
		typed := strings.to_upper(state.query, context.temp_allocator)
		shown := fmt.tprintf("> %s", typed) if typed != "" else "> TAP HERE TO SEARCH"
		draw_line(l, query_top, l.row - scale, shown, COLOR_TEXT if typed != "" else COLOR_DIM)
		append(&state.hits, Hit{top = query_top, bottom = query_top + l.row, target = Edit_Query{}})
	}
}

@(private = "file")
draw_songs_page :: proc(l: Layout) {
	canvas, row, scale := l.canvas, l.row, l.scale
	folder_top := l.top
	limit_top := folder_top + row
	patch_top := limit_top + row
	pack_top := patch_top + row
	filter_top := pack_top + l.list_row
	list_top := filter_top + row + scale

	// The song list first, so the rows above cover any part scrolled under them.
	fold_height := SYNC_FOLD_LINES * CELL_HEIGHT * scale + 3 * scale
	columns_for_name := name_columns(canvas.width, scale)
	list_height := 0
	shown := 0
	for _, i in state.songs {
		if !song_shown(i) do continue
		shown += 1
		list_height += l.list_row + song_row_extra(len(wrap_name(songs_row_name(i), columns_for_name)), scale)
	}
	if state.fold_open >= 0 && state.fold_open < len(state.songs) do list_height += fold_height
	state.scroll = clamp(state.scroll, 0, max(list_height - (l.bottom - list_top), 0))
	row_top := list_top - state.scroll
	for song, i in state.songs {
		if !song_shown(i) do continue
		top := row_top
		name_lines := wrap_name(songs_row_name(i), columns_for_name)
		base := l.list_row + song_row_extra(len(name_lines), scale) // the row without its foldout
		height := base + (fold_height if i == state.fold_open else 0)
		row_top += height
		if top + height <= list_top || top >= l.bottom do continue
		background := u32(COLOR_ROW_ALT) if i % 2 == 1 else u32(COLOR_BACKGROUND)
		if i == state.highlight do background = COLOR_HIGHLIGHT
		fill_rect(canvas, 0, top, canvas.width, height, background)

		details := fmt.tprintf("%s  %d FILES", megabytes(song.bytes), song.files)
		on_stick := song_on_stick(i)
		if i == state.copying {
			// The row fills as the copy goes: by files, and while converting by the encoding's percent.
			status := state.progress.status
			fraction := f32(status.done) / f32(max(status.total, 1))
			details = fmt.tprintf("COPYING: %d OF %d FILES", status.done, status.total)
			if status.step == .Converting || status.step == .Shrinking {
				fraction = f32(status.percent) / 100
				details = fmt.tprintf("%s %d%%", "CONVERTING TO OGG" if status.step == .Converting else "SHRINKING THE OGG", status.percent)
				if status.pass > 1 do details = fmt.tprintf("SMALLER %d%% (TRY %d)", status.percent, status.pass)
			}
			if status.step == .Measuring do details = "CHECKING THE SYNC ..."
			// Full is where the row's buttons begin: the bar doesn't run on behind them.
			buttons_left := canvas.width - l.list_row - int(f64(l.list_row) * SIDE_COLUMN_SHARE)
			fill_rect(canvas, 0, top, int(f32(buttons_left) * clamp(fraction, 0, 1)), base, COLOR_ACTIVE)
		}
		if i == state.preview_song && state.preview_page == .Songs {
			#partial switch state.preview {
			case .Fetching: details = "GETTING THE AUDIO ..."
			case .Playing:  details = fmt.tprintf("PLAYING FROM %s", minutes(state.preview_start))
			case .Paused:   details = "PAUSED"
			}
		}

		draw_play_button(l, top, list_top, i, .Songs)
		button_left := draw_tag_and_info(l, top, list_top, i, .Songs, compare_tagged(compare_key_song(state.pack_name, song.name)))

		mark := sync_mark(song.sync) if i != state.copying else ""
		mark_width := (len(mark) + 2) * CELL_WIDTH * scale if mark != "" else 0
		details_columns := columns_for_name - (len(mark) + 2 if mark != "" else 0)
		if (song.info.state == .Read || song.info.state == .No_Sm) && !(i == state.copying || (i == state.preview_song && state.preview_page == .Songs && state.preview != .Idle)) {
			details = info_text(song.info, details_columns)
		}
		draw_wrapped_row(l, top, name_lines, details, COLOR_GOOD if on_stick else COLOR_TEXT, COLOR_DIM, details_columns)
		row_bottom := min(top + base, l.bottom)
		if mark != "" {
			// The mark at the second line's right end, by the play button; tapping it opens or closes the foldout.
			mark_left := button_left - mark_width - CELL_WIDTH * scale
			mark_y := top + 3 * scale + len(name_lines) * CELL_HEIGHT * scale
			loud := song.sync.state == .Measured && abs(song.sync.shift_ms) > SYNC_STRONG_MS
			fill_rect(canvas, mark_left, mark_y - scale, mark_width, CELL_HEIGHT * scale, COLOR_BAD if loud else COLOR_KEY)
			draw_text(canvas, mark, mark_left + CELL_WIDTH * scale, mark_y, scale, COLOR_TEXT if loud || song.sync.state == .Measured else COLOR_DIM)
			append(&state.hits, Hit{top = max(top, list_top), bottom = row_bottom, left = mark_left - CELL_WIDTH * scale, right = button_left, target = Sync_Fold{index = i}})
		}
		if i == state.fold_open do draw_sync_fold(l, top + base, song.sync)
		append(&state.hits, Hit{top = max(top, list_top), bottom = row_bottom, target = Song_Tap{index = i}})
	}
	if shown == 0 {
		message := "FIND A PACK ON PACKS." if state.pack_id == 0 else "READING THE PACK ..."
		if len(state.songs) > 0 do message = "NO SONG HERE MATCHES."
		draw_text(canvas, message, MARGIN_CELLS * CELL_WIDTH * scale, list_top + 3 * scale, scale, COLOR_DIM)
	}
	fill_rect(canvas, 0, l.top, canvas.width, list_top - l.top, COLOR_BACKGROUND)

	// The stick folder: tap to pick another.
	fill_rect(canvas, 0, folder_top, canvas.width, row - scale, COLOR_HEADER)
	draw_line(l, folder_top, row - scale, fmt.tprintf("STICK: %s", folder_label(state.folder) if state.folder_ok else "TAP TO PICK"), COLOR_TEXT)
	append(&state.hits, Hit{top = folder_top, bottom = folder_top + row, target = Change_Folder{}})

	// The audio limit, with - and + buttons at the right.
	fill_rect(canvas, 0, limit_top, canvas.width, row - scale, COLOR_HEADER)
	// Slim - and + (a fifteenth of the width each) and ON/OFF switches a sixth wide, as on SYNC.
	step_width := canvas.width / STEP_BUTTON_PARTS
	switch_width := canvas.width / SWITCH_BUTTON_PARTS
	minus_left, plus_left := canvas.width - 2 * step_width, canvas.width - step_width
	draw_line(l, limit_top, row - scale, fmt.tprintf("MAX AUDIO %s", megabytes_decimal(state.audio_limit)), COLOR_TEXT)
	draw_small_button(l, minus_left, limit_top, step_width, "-", true, Audio_Limit_Down{})
	draw_small_button(l, plus_left, limit_top, step_width, "+", true, Audio_Limit_Up{})

	// The length patch, with an ON/OFF button at the right.
	fill_rect(canvas, 0, patch_top, canvas.width, row - scale, COLOR_HEADER)
	draw_line(l, patch_top, row - scale, "LENGTH PATCH", COLOR_TEXT)
	draw_small_button(l, canvas.width - switch_width, patch_top, switch_width, "ON" if state.length_patch == 1 else "OFF", state.length_patch == 1, Toggle_Length_Patch{})

	// Search in the pack: tap to type; X clears it.
	fill_rect(canvas, 0, filter_top, canvas.width, row - scale, COLOR_KEY)
	if state.song_filter == "" {
		draw_line(l, filter_top, row - scale, "> SEARCH THIS PACK", COLOR_DIM)
	} else {
		clear_width := canvas.width / SWITCH_BUTTON_PARTS
		draw_small_button(l, canvas.width - clear_width, filter_top, clear_width, "X", true, Clear_Song_Filter{})
		draw_line(l, filter_top, row - scale, fit(fmt.tprintf("> %s  %d OF %d", strings.to_upper(state.song_filter, context.temp_allocator), shown, len(state.songs)), l.columns - (clear_width / (CELL_WIDTH * scale))), COLOR_TEXT)
	}
	append(&state.hits, Hit{top = filter_top, bottom = filter_top + row, target = Edit_Song_Filter{}})

	// The open pack: its name in full, and what tapping does.
	fill_rect(canvas, 0, pack_top, canvas.width, l.list_row - scale, COLOR_HEADER)
	if state.pack_id == 0 {
		draw_two_lines(l, pack_top, "NO PACK OPEN", "FIND ONE ON PACKS", COLOR_TEXT, COLOR_DIM)
	} else {
		draw_two_lines(l, pack_top, strings.to_upper(state.pack_name, context.temp_allocator), fmt.tprintf("#%d  TAP TO RELOAD", state.pack_id), COLOR_TEXT, COLOR_DIM)
		append(&state.hits, Hit{top = pack_top, bottom = pack_top + l.list_row, target = Reload_Pack{}})
	}
}

// The SYNC page: the stick's songs; the open one shows its #OFFSET and the controls under it.
@(private = "file")
draw_sync_page :: proc(l: Layout) {
	canvas, row, scale := l.canvas, l.row, l.scale
	header_top := l.top
	clicks_top := header_top + row
	list_top := clicks_top + row + scale
	text_height := CELL_HEIGHT * scale
	panel_height := SYNC_PANEL_LINES * text_height + SYNC_PANEL_ROWS * row + 2 * scale
	no_chart_height := text_height + row + 2 * scale // a folder without a readable chart: a line and DELETE
	open_height :: proc(song: Stick_Row, panel_height, no_chart_height: int) -> int {
		return no_chart_height if song.no_chart else panel_height
	}

	columns_for_name := name_columns(canvas.width, scale)
	list_height := 0
	for row in state.stick_rows do list_height += l.list_row + song_row_extra(len(wrap_name(strings.to_upper(row.song.name, context.temp_allocator), columns_for_name)), scale)
	if state.sync_open >= 0 && state.sync_open < len(state.stick_rows) do list_height += open_height(state.stick_rows[state.sync_open], panel_height, no_chart_height)
	state.sync_scroll = clamp(state.sync_scroll, 0, max(list_height - (l.bottom - list_top), 0))
	row_top := list_top - state.sync_scroll
	for &song, i in state.stick_rows {
		top := row_top
		open := i == state.sync_open
		name_lines := wrap_name(strings.to_upper(song.song.name, context.temp_allocator), columns_for_name)
		base := l.list_row + song_row_extra(len(name_lines), scale)
		height := base + (open_height(song, panel_height, no_chart_height) if open else 0)
		row_top += height
		if top + height <= list_top || top >= l.bottom do continue
		fill_rect(canvas, 0, top, canvas.width, height, u32(COLOR_ROW_ALT) if i % 2 == 1 else u32(COLOR_BACKGROUND))
		if open do fill_rect(canvas, 0, top, canvas.width, base, COLOR_HIGHLIGHT)

		details: string
		switch {
		case song.opening:   details = "READING THE CHART ..."
		case song.no_chart:  details = "NO READABLE CHART"
		case !song.opened:   details = "TAP TO OPEN"
		case:                details = fmt.tprintf("%s  %s", format_offset(song.wanted), moved_text(&song))
		}
		if song.song.edited && !song.opening do details = fmt.tprintf("EDITED  %s", details if song.opened else "TAP TO OPEN")
		if i == state.preview_song && state.preview_page == .Sync && state.preview == .Fetching do details = "READING THE SONG ..."
		draw_play_button(l, top, list_top, i, .Sync)
		draw_tag_and_info(l, top, list_top, i, .Sync, compare_tagged(compare_key_stick(song.song.folder_id)))
		draw_wrapped_row(l, top, name_lines, details, COLOR_TEXT, COLOR_DIM, columns_for_name)
		append(&state.hits, Hit{top = max(top, list_top), bottom = min(top + base, l.bottom), target = Stick_Song_Tap{index = i}})
		if open && song.opened do draw_sync_panel(l, top + base + scale, list_top, &song)
		if open && song.no_chart {
			// Nothing to sync, but the folder itself can go.
			panel_top := top + base + scale
			draw_text(canvas, fit("NO READABLE .SM CHART IN THIS FOLDER", l.columns - 2), (MARGIN_CELLS + 2) * CELL_WIDTH * scale, panel_top, scale, COLOR_DIM)
			labels := [1]string{"DELETE FOLDER"}
			panel_buttons(l, panel_top + text_height, list_top, labels[:], -1, proc(i: int) -> Tap_Target { return Delete_Stick{} })
		}
	}
	if len(state.stick_rows) == 0 {
		message := "READING THE STICK ..." if state.stick_listing else "NO SONG FOLDERS HERE." if state.folder_ok else "PICK THE STICK ON SONGS."
		draw_text(canvas, message, MARGIN_CELLS * CELL_WIDTH * scale, list_top + 3 * scale, scale, COLOR_DIM)
	}
	fill_rect(canvas, 0, l.top, canvas.width, list_top - l.top, COLOR_BACKGROUND)

	fill_rect(canvas, 0, header_top, canvas.width, row - scale, COLOR_HEADER)
	free := fmt.tprintf("  %s FREE", megabytes(state.stick_free)) if state.stick_free >= 0 else ""
	draw_line(l, header_top, row - scale, fmt.tprintf("%d SONGS%s", len(state.stick_rows), free), COLOR_TEXT)
	append(&state.hits, Hit{top = header_top, bottom = header_top + row, target = Reload_Stick{}})

	// The metronome: its volume with - and +, and OFF / BEATS / NOTES.
	step_width := canvas.width / STEP_BUTTON_PARTS
	switch_width := canvas.width / SWITCH_BUTTON_PARTS
	switch_left := canvas.width - switch_width
	fill_rect(canvas, 0, clicks_top, canvas.width, row - scale, COLOR_HEADER)
	draw_line(l, clicks_top, row - scale, fmt.tprintf("CLICKS %d%%", state.click_volume), COLOR_TEXT)
	draw_small_button(l, switch_left - 2 * step_width, clicks_top, step_width, "-", true, Click_Volume{up = false})
	draw_small_button(l, switch_left - step_width, clicks_top, step_width, "+", true, Click_Volume{up = true})
	CLICK_LABELS := [Click_Mode]string{.Off = "OFF", .Beats = "BEATS", .Notes = "NOTES"}
	mode := Click_Mode(state.metronome)
	draw_small_button(l, switch_left, clicks_top, switch_width, CLICK_LABELS[mode], mode != .Off, Toggle_Clicks{})
}

// A song row's play button, a square at its right end; returns its left edge.
@(private = "file")
draw_play_button :: proc(l: Layout, top, list_top, index: int, page: Page) -> (left: int) {
	scale := l.scale
	width := l.list_row
	left = l.canvas.width - width
	this := index == state.preview_song && page == state.preview_page
	playing := this && state.preview == .Playing
	fill_rect(l.canvas, left + 2 * scale, top + 2 * scale, width - 4 * scale, l.list_row - 4 * scale, COLOR_ACTIVE if this else COLOR_KEY)
	symbol := "..." if this && state.preview == .Fetching else string([]u8{GLYPH_PAUSE if playing else GLYPH_PLAY})
	symbol_scale := scale * 2 if len(symbol) == 1 else scale
	draw_text(l.canvas, symbol, left + (width - len(symbol) * CELL_WIDTH * symbol_scale) / 2, top + (l.list_row - GLYPH_HEIGHT * symbol_scale) / 2, symbol_scale, COLOR_TEXT)
	append(&state.hits, Hit{top = max(top, list_top), bottom = min(top + l.list_row, l.bottom), left = left, right = l.canvas.width, target = Preview_Tap{index = index, page = page}})
	return left
}

// The column left of a song row's play button: the tag button on top (lit while the song is tagged for the
// compare page), the I button (the song page) under it, each half the row's height and narrower than the
// play square. Unlit, their symbols are dim so the play button leads. Returns the column's left edge.
SIDE_COLUMN_SHARE :: 0.7 // the column's width, as a share of the play square's

@(private = "file")
draw_tag_and_info :: proc(l: Layout, top, list_top, index: int, page: Page, tagged: bool) -> (left: int) {
	scale := l.scale
	width := int(f64(l.list_row) * SIDE_COLUMN_SHARE)
	left = l.canvas.width - l.list_row - width
	half := l.list_row / 2
	gap := scale
	// The tag.
	fill_rect(l.canvas, left + gap, top + 2 * scale, width - 2 * gap, half - 2 * scale - gap / 2, COLOR_ACTIVE if tagged else COLOR_KEY)
	icon_height := len(TAG_ICON) * scale
	draw_icon(l.canvas, TAG_ICON[:], left + (width - GLYPH_WIDTH * scale) / 2, top + 2 * scale + (half - 2 * scale - icon_height) / 2, scale, COLOR_TEXT if tagged else COLOR_DIM)
	append(&state.hits, Hit{top = max(top, list_top), bottom = min(top + half, l.bottom), left = left, right = left + width, target = Tag_Tap{index = index, page = page}})
	// The I.
	fill_rect(l.canvas, left + gap, top + half + gap / 2, width - 2 * gap, l.list_row - half - 2 * scale - gap / 2, COLOR_KEY)
	draw_text(l.canvas, "I", left + (width - GLYPH_WIDTH * scale) / 2, top + half + (l.list_row - half - 2 * scale - GLYPH_HEIGHT * scale) / 2, scale, COLOR_DIM)
	append(&state.hits, Hit{top = max(top + half, list_top), bottom = min(top + l.list_row, l.bottom), left = left, right = left + width, target = Info_Tap{index = index, page = page}})
	return left
}

// A pack row's star, a square at its right end: lit when the pack is starred. Tapping stars or unstars it.
@(private = "file")
draw_star_button :: proc(l: Layout, top, list_top, index: int, starred: bool) {
	scale := l.scale
	width := l.list_row
	left := l.canvas.width - width
	fill_rect(l.canvas, left + 2 * scale, top + 2 * scale, width - 4 * scale, l.list_row - 4 * scale, COLOR_ACTIVE if starred else COLOR_KEY)
	star_scale := scale * 2
	draw_text(l.canvas, GLYPH_STAR_TEXT, left + (width - CELL_WIDTH * star_scale) / 2, top + (l.list_row - GLYPH_HEIGHT * star_scale) / 2, star_scale, COLOR_TEXT if starred else COLOR_DIM)
	append(&state.hits, Hit{top = max(top, list_top), bottom = min(top + l.list_row, l.bottom), left = left, right = l.canvas.width, target = Star_Tap{index = index}})
}

// "AS ORIGINAL", or how far the notes have moved from the original chart.
@(private = "file")
moved_text :: proc(song: ^Stick_Row) -> string {
	moved_ms := (song.wanted - song.chart.original) * 1000
	if abs(moved_ms) < 0.05 do return "AS ORIGINAL"
	return fmt.tprintf("%.1f MS %s", abs(moved_ms), "EARLIER" if moved_ms > 0 else "LATER")
}

@(private = "file")
draw_sync_panel :: proc(l: Layout, top, list_top: int, song: ^Stick_Row) {
	canvas, row, scale := l.canvas, l.row, l.scale
	text_height := CELL_HEIGHT * scale
	margin := (MARGIN_CELLS + 2) * CELL_WIDTH * scale

	draw_text(canvas, fit(fmt.tprintf("ORIGINAL %s", format_offset(song.chart.original)), l.columns - 2), margin, top, scale, COLOR_DIM)
	measured: string
	color := u32(COLOR_DIM)
	switch {
	case song.measuring:                        measured = "MEASURING ..."
	case song.sync.state == .Unsure:            measured = "MEASURED: UNSURE"
	case song.sync.state == .Measured:
		// What's left of the measured shift after the nudges since.
		left := song.sync.shift_ms + (song.wanted - song.sync.offset) * 1000
		measured = "MEASURED: ON THE MUSIC" if abs(left) < 0.5 else fmt.tprintf("MEASURED: %.1f MS %s", abs(left), "EARLY" if left > 0 else "LATE")
		color = COLOR_TEXT
	case:                                       measured = "NOT MEASURED YET"
	}
	draw_text(canvas, fit(measured, l.columns - 2), margin, top + text_height, scale, color)

	// The sync map: one block per stretch, coloured by how it sits, a white tick at each step the fix
	// puts a stop on; then what the map reads and the fix.
	strip_top := top + 2 * text_height + scale
	strip_left, strip_width := margin, canvas.width - 2 * margin
	sections := song.sync_map.sections
	if len(sections) > 0 {
		for section, i in sections {
			x0 := strip_left + i * strip_width / len(sections)
			x1 := strip_left + (i + 1) * strip_width / len(sections)
			block := u32(COLOR_KEY) // not measured
			switch {
			case section.outlier:                                   block = COLOR_DIM
			case !section.measured:
			case abs(section.shift) < chart.SYNC_IN_SYNC:            block = COLOR_PLAIN
			case section.shift > 0:                                 block = COLOR_TECH  // notes early
			case:                                                   block = COLOR_JUMPS // notes late
			}
			fill_rect(canvas, x0, strip_top, max(x1 - x0 - (1 if x1 - x0 > 2 else 0), 1), text_height - 2 * scale, block)
		}
		measures := len(sections) * chart.SYNC_SECTION_MEASURES
		for stop in song.sync_map.stops {
			x := strip_left + stop.measure * strip_width / measures
			fill_rect(canvas, x, strip_top - scale, max(scale, 2), text_height, COLOR_TEXT)
		}
	} else {
		fill_rect(canvas, strip_left, strip_top, strip_width, text_height - 2 * scale, COLOR_KEY)
	}
	reading, fix := sync_map_text(song)
	draw_text(canvas, fit(reading, l.columns - 2), margin, top + 3 * text_height, scale, COLOR_TEXT if len(sections) > 0 else COLOR_DIM)
	draw_text(canvas, fit(fix, l.columns - 2), margin, top + 4 * text_height, scale, COLOR_TEXT if fix_ready(song) else COLOR_DIM)

	buttons_top := top + SYNC_PANEL_LINES * text_height
	step_labels: [len(SYNC_STEPS)]string
	for label, i in SYNC_STEP_LABELS do step_labels[i] = label
	panel_buttons(l, buttons_top, list_top, step_labels[:], state.sync_step, proc(i: int) -> Tap_Target { return Pick_Sync_Step{step = i} })
	nudge_labels := [2]string{"NOTES EARLIER", "NOTES LATER"}
	panel_buttons(l, buttons_top + row, list_top, nudge_labels[:], -1, proc(i: int) -> Tap_Target { return Nudge_Notes{earlier = i == 0} })
	// APPLY is dim with no fix to write, RESET with nothing to undo. DELETE asks first (an Android dialog).
	tool_labels := [4]string{"MEASURE", "APPLY", "RESET", "DELETE"}
	dims: bit_set[0 ..< 8]
	if !fix_ready(song) do dims += {1}
	if !song.chart.has_backup do dims += {2}
	panel_buttons(l, buttons_top + 2 * row, list_top, tool_labels[:], -1, dims = dims, target_of = proc(i: int) -> Tap_Target {
		switch i {
		case 0: return Measure_Stick{}
		case 1: return Apply_Fix{}
		case 2: return Reset_Stick{}
		}
		return Delete_Stick{}
	})
	// Rate mod copies (stick_speed_copy): a new song folder beside this one, played faster. The left
	// button shows the speed and cycles through SPEEDS on each tap; COPY makes it. Both dim while a copy
	// is being made.
	speed_labels := [2]string{chart.speed_label(SPEEDS[state.speed]), "COPY"}
	speed_dims: bit_set[0 ..< 8]
	if state.making_speed do speed_dims = {0, 1}
	panel_buttons(l, buttons_top + 3 * row, list_top, speed_labels[:], -1, dims = speed_dims, target_of = proc(i: int) -> Tap_Target {
		if i == 0 do return Cycle_Speed{}
		return Make_Speed{}
	})
}

// Text lines a SYNC panel has above its buttons: ORIGINAL, MEASURED, the map strip, its reading, its fix,
// and one blank.
SYNC_PANEL_LINES :: 6
SYNC_PANEL_ROWS  :: 4 // steps, nudges, tools, rate mod copies

// What a stick song's sync map reads, and its fix, for the SYNC panel.
@(private = "file")
sync_map_text :: proc(song: ^Stick_Row) -> (reading, fix: string) {
	m := song.sync_map
	if song.measuring do return "MAP: MEASURING ...", ""
	if len(m.sections) == 0 do return "MAP: MEASURE TO SEE IT", ""
	late_or_early :: proc(ms: f64) -> string { return fmt.tprintf("%.0f MS %s", abs(ms), "EARLY" if ms > 0 else "LATE") }
	switch m.shape {
	case .Unclear:
		return "MAP: TOO FEW CLEAR STRETCHES", "NO FIX: THE MUSIC IS HARD TO READ"
	case .In_Sync:
		return "MAP: STEADY, IN SYNC", "NO FIX NEEDED"
	case .Offset:
		reading = fmt.tprintf("MAP: STEADY, NOTES %s", late_or_early((song.sync.offset - m.offset) * 1000))
		fix = fmt.tprintf("FIX: OFFSET %s", format_offset(m.offset))
	case .Jumps:
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "MAP: JUMPS AT M")
		for stop, i in m.stops do fmt.sbprintf(&b, "%s%d", ", M" if i > 0 else "", stop.measure + 1)
		fmt.sbprintf(&b, ", FIX FITS %.0f%%", m.fits * 100)
		reading = strings.to_string(b)
		if len(m.stops) == 1 {
			fix = fmt.tprintf("FIX: OFFSET %s + %.0f MS STOP", format_offset(m.offset), m.stops[0].seconds * 1000)
		} else {
			fix = fmt.tprintf("FIX: OFFSET %s + %d STOPS", format_offset(m.offset), len(m.stops))
		}
	case .Drift:
		reading = fmt.tprintf("MAP: DRIFTS %.0f MS OVER THE SONG", abs(m.drift) * 1000)
		fix = fmt.tprintf("FIX: BPM %.3f, OFFSET %s", m.bpm, format_offset(m.offset)) if m.bpm > 0 else "NO FIX: THE CHART HAS SEVERAL BPMS"
	}
	if song.wanted != song.sync.offset do fix = "NUDGED SINCE: MEASURE AGAIN FOR A FIX"
	return
}

// Buttons inside the scrolling list: tappable only while wholly in view.
@(private = "file")
panel_buttons :: proc(l: Layout, top, list_top: int, labels: []string, chosen: int, target_of: proc(i: int) -> Tap_Target, dims: bit_set[0 ..< 8] = {}) {
	width := l.canvas.width / len(labels)
	visible := top >= list_top && top + l.row <= l.bottom
	for label, i in labels {
		left := i * width
		lit := i == chosen
		fill_rect(l.canvas, left + 2 * l.scale, top + l.scale, width - 4 * l.scale, l.row - 3 * l.scale, COLOR_ACTIVE if lit else COLOR_KEY)
		label_y := top + (l.row - l.scale - GLYPH_HEIGHT * l.scale) / 2
		draw_text(l.canvas, label, left + (width - len(label) * CELL_WIDTH * l.scale) / 2, label_y, l.scale, COLOR_DIM if i in dims else COLOR_TEXT)
		if visible do append(&state.hits, Hit{top = top, bottom = top + l.row, left = left, right = left + width, target = target_of(i)})
	}
}

// A row of equal buttons across the width; `chosen` is lit.
@(private = "file")
draw_buttons :: proc(l: Layout, top: int, labels: []string, chosen: int, target_of: proc(i: int) -> Tap_Target, total_width := -1) {
	width := (total_width if total_width >= 0 else l.canvas.width) / len(labels)
	for label, i in labels {
		left := i * width
		lit := i == chosen
		fill_rect(l.canvas, left + l.scale, top, width - 2 * l.scale, l.row - l.scale, COLOR_ACTIVE if lit else COLOR_HEADER)
		label_y := top + (l.row - l.scale - GLYPH_HEIGHT * l.scale) / 2
		draw_text(l.canvas, label, left + (width - len(label) * CELL_WIDTH * l.scale) / 2, label_y, l.scale, COLOR_TEXT if lit else COLOR_DIM)
		append(&state.hits, Hit{top = top, bottom = top + l.row, left = left, right = left + width, target = target_of(i)})
	}
}

@(private = "file")
draw_small_button :: proc(l: Layout, left, top, width: int, label: string, lit: bool, target: Tap_Target) {
	fill_rect(l.canvas, left + l.scale, top + l.scale, width - 2 * l.scale, l.row - 3 * l.scale, COLOR_ACTIVE if lit else COLOR_KEY)
	label_y := top + (l.row - l.scale - GLYPH_HEIGHT * l.scale) / 2
	draw_text(l.canvas, label, left + (width - len(label) * CELL_WIDTH * l.scale) / 2, label_y, l.scale, COLOR_TEXT if lit else COLOR_DIM)
	append(&state.hits, Hit{top = top, bottom = top + l.row, left = left, right = left + width, target = target})
}

// Two lines of text in a list row, each cut to the width only if it truly doesn't fit (to
// `first_columns` / `second_columns` when something sits at their right).
@(private = "file")
draw_two_lines :: proc(l: Layout, top: int, first, second: string, first_color, second_color: u32, second_columns := -1, first_columns := -1) {
	margin := MARGIN_CELLS * CELL_WIDTH * l.scale
	y := top + 3 * l.scale
	draw_text(l.canvas, fit(first, first_columns if first_columns >= 0 else l.columns), margin, y, l.scale, first_color)
	draw_text(l.canvas, fit(second, second_columns if second_columns >= 0 else l.columns), margin, y + CELL_HEIGHT * l.scale, l.scale, second_color)
}

// Text columns left for a name: the row's width less its buttons, counted in play squares (on song rows the
// play square and the tag and I column, 1 + SIDE_COLUMN_SHARE; the star on pack rows, 1).
name_columns :: proc(canvas_width, scale: int, buttons := 1 + SIDE_COLUMN_SHARE) -> int {
	columns := canvas_width / (CELL_WIDTH * scale) - 2 * MARGIN_CELLS
	list_row := 2 * CELL_HEIGHT * scale + 6 * scale // the play square is as tall as a two-line row
	return columns + MARGIN_CELLS - int(buttons * f64(list_row)) / (CELL_WIDTH * scale) - 1
}

// A long name split over lines of at most `columns`, at spaces where it can; a word longer than a line is cut.
wrap_name :: proc(text: string, columns: int) -> []string {
	lines := make([dynamic]string, context.temp_allocator)
	rest := strings.trim_space(text)
	if columns < 4 || len(rest) <= columns {
		append(&lines, rest)
		return lines[:]
	}
	for len(rest) > columns {
		cut := strings.last_index_byte(rest[:columns + 1], ' ')
		if cut <= 0 do cut = columns
		append(&lines, strings.trim_space(rest[:cut]))
		rest = strings.trim_left_space(rest[cut:])
	}
	if rest != "" do append(&lines, rest)
	return lines[:]
}

// A song row: its name over as many lines as it needs, then the details line, all in the row's colour.
song_row_extra :: proc(name_lines, scale: int) -> int {
	return (max(name_lines, 1) - 1) * CELL_HEIGHT * scale
}

@(private = "file")
draw_wrapped_row :: proc(l: Layout, top: int, name: []string, details: string, name_color, details_color: u32, details_columns: int) {
	margin := MARGIN_CELLS * CELL_WIDTH * l.scale
	y := top + 3 * l.scale
	for line in name {
		draw_text(l.canvas, line, margin, y, l.scale, name_color)
		y += CELL_HEIGHT * l.scale
	}
	draw_text(l.canvas, fit(details, details_columns), margin, y, l.scale, details_color)
}

// The SONGS page's name for a row: with the stick glyph when the song is already on the stick.
songs_row_name :: proc(index: int) -> string {
	name := strings.to_upper(state.songs[index].name, context.temp_allocator)
	if song_on_stick(index) do name = fmt.tprintf("%c %s", rune(GLYPH_STICK), name)
	return name
}

// A song row's details from its chart, "E13 H11 M8 S4 N1  E14D H12D  715ST  2:05  148": the singles
// charts, hardest first, then the doubles charts (each ending in D, so it reads apart from the grade), the
// hardest chart's steps, the length and the tempo. Made to fit `columns`: first the steps go, then the
// novice charts, then the wide gaps, then the tempo, then the doubles but the hardest, then the doubles.
// Letters after the cabinet's names, Novice (the file's Beginner), Easy, Medium, Hard, Expert (the file's
// Challenge), except Easy: S (for simple), so it doesn't clash with Expert's E. D (doubles) clashes with none.
@(private = "file")
info_text :: proc(info: Song_Info_Text, columns: int) -> string {
	if info.state == .No_Sm do return "NO .SM OR .SSC: ITG2 CAN'T USE IT"
	s := info.summary
	bpm := ""
	switch {
	case s.bpm_unknown:           bpm = "?BPM"
	case s.bpm_high <= 0:
	case s.bpm_low == s.bpm_high: bpm = fmt.tprintf("%.0f", s.bpm_high)
	case:                         bpm = fmt.tprintf("%.0f-%.0f", s.bpm_low, s.bpm_high)
	}
	length := minutes(s.seconds) if s.seconds > 0 else ""
	steps := fmt.tprintf("%dST", s.steps) if s.steps > 0 else ""
	Doubles_Shown :: enum {
		All,
		Hardest,
		None,
	}
	attempt :: proc(s: chart.Summary, beginner: bool, doubles: Doubles_Shown, gap, steps, length, bpm: string) -> string {
		letters := [chart.Difficulty]u8{.Beginner = 'N', .Easy = 'S', .Medium = 'M', .Hard = 'H', .Challenge = 'E'}
		b := strings.builder_make(context.temp_allocator)
		// Hardest first, so the top chart is always at the start of its group.
		write_group :: proc(b: ^strings.Builder, meters: [chart.Difficulty]int, letters: [chart.Difficulty]u8, beginner, hardest_only: bool, suffix: string) {
			first := true
			#reverse for meter, difficulty in meters {
				if meter <= 0 || (difficulty == .Beginner && !beginner) do continue
				if !first do strings.write_byte(b, ' ')
				fmt.sbprintf(b, "%c%d%s", letters[difficulty], meter, suffix)
				first = false
				if hardest_only do break
			}
		}
		write_group(&b, s.meters, letters, beginner, false, "")
		has_doubles := false
		for meter, difficulty in s.doubles do if meter > 0 && (difficulty != .Beginner || beginner) do has_doubles = true
		if doubles != .None && has_doubles {
			if strings.builder_len(b) > 0 do strings.write_string(&b, gap)
			write_group(&b, s.doubles, letters, beginner, doubles == .Hardest, "D")
		}
		for part in ([3]string{steps, length, bpm}) do if part != "" do fmt.sbprintf(&b, "%s%s", gap, part)
		return strings.to_string(b)
	}
	tries := [?]string{
		attempt(s, true, .All, "  ", steps, length, bpm),
		attempt(s, true, .All, "  ", "", length, bpm),
		attempt(s, false, .All, "  ", "", length, bpm),
		attempt(s, false, .All, " ", "", length, bpm),
		attempt(s, false, .All, " ", "", length, ""),
		attempt(s, false, .Hardest, " ", "", length, ""),
		attempt(s, false, .None, " ", "", length, ""),
	}
	for text in tries do if len(text) <= columns do return text
	return tries[len(tries) - 1]
}

// "SYNC +9 MS", "SYNC ?", or "" when there's nothing to flag (in sync, or not measured).
@(private = "file")
sync_mark :: proc(sync: Song_Sync) -> string {
	switch sync.state {
	case .Unmeasured: return ""
	case .Unsure:     return "SYNC ?"
	case .Measured:
		if abs(sync.shift_ms) <= SYNC_MILD_MS do return ""
		return fmt.tprintf("SYNC %+d MS", int(math.round(sync.shift_ms)))
	}
	return ""
}

// What was measured, and the #OFFSET that would put the notes on the music. Only shown.
@(private = "file")
draw_sync_fold :: proc(l: Layout, top: int, sync: Song_Sync) {
	lines: [SYNC_FOLD_LINES]string
	if sync.state == .Measured {
		lines = {
			fmt.tprintf("NOTES %.1f MS %s", abs(sync.shift_ms), "EARLY" if sync.shift_ms > 0 else "LATE"),
			fmt.tprintf("NOW  #OFFSET:%.3f;", sync.offset),
			fmt.tprintf("TRY  #OFFSET:%.3f;", sync.suggested),
		}
	} else {
		lines = {"SYNC COULD NOT BE MEASURED", "TOO FEW CLEAR BEATS.", "CHECK IT ON THE CAB."}
	}
	margin := (MARGIN_CELLS + 2) * CELL_WIDTH * l.scale
	for line, i in lines {
		draw_text(l.canvas, fit(line, l.columns - 2), margin, top + i * CELL_HEIGHT * l.scale, l.scale, COLOR_TEXT if i == 2 else COLOR_DIM)
	}
}

// One line, centred in a row of `height`.
@(private = "file")
draw_line :: proc(l: Layout, top, height: int, text: string, color: u32) {
	y := top + (height - GLYPH_HEIGHT * l.scale) / 2
	draw_text(l.canvas, fit(text, l.columns), MARGIN_CELLS * CELL_WIDTH * l.scale, y, l.scale, color)
}

@(private = "file")
fit :: proc(text: string, columns: int) -> string {
	if len(text) <= columns || columns < 3 do return text
	return fmt.tprintf("%s..", text[:columns - 2])
}

// "57.7 MB", "1.1 GB"; "?" when unknown.
@(private = "file")
size_text :: proc(bytes: i64) -> string {
	if bytes < 0 do return "?"
	if bytes >= 1000 * BYTES_PER_MB do return fmt.tprintf("%.1f GB", f64(bytes) / (1000 * BYTES_PER_MB))
	return megabytes(bytes)
}

// A readable name for a picked folder: its path on the stick, from the address's end
// ("content://.../tree/1234-ABCD%3AITG%202%2FSongs" reads "ITG 2/SONGS").
@(private = "file")
folder_label :: proc(address: string) -> string {
	TREE :: "/tree/"
	at := strings.last_index(address, TREE)
	if at < 0 do return "?"
	decoded, ok := net.percent_decode(address[at + len(TREE):], context.temp_allocator)
	if !ok do return "?"
	volume, _, path := strings.partition(decoded, ":")
	if path == "" do return fmt.tprintf("%s (TOP)", volume)
	return strings.to_upper(path, context.temp_allocator)
}

// A chart's density graph at `y`: one bar per measure, as tall as its average steps per second on a scale
// up to `scale_nps`, split into tech, jumps and holds, and plain steps, with a white mark at its fastest
// burst. With `span_seconds` 0 the measures share the width evenly; otherwise each is as wide as it lasts,
// the width being `span_seconds` (the compare page puts two charts on one time scale so).
@(private = "file")
draw_density_graph :: proc(l: Layout, y, graph_height: int, a: chart.Chart_Analysis, scale_nps, span_seconds: f64) {
	canvas, scale := l.canvas, l.scale
	margin := MARGIN_CELLS * CELL_WIDTH * scale
	graph_left, graph_width := margin, canvas.width - 2 * margin
	fill_rect(canvas, graph_left, y, graph_width, graph_height, COLOR_ROW_ALT)
	if len(a.measures) == 0 || scale_nps <= 0 do return
	start := 0.0
	for m, i in a.measures {
		x0, x1: int
		if span_seconds > 0 {
			x0 = graph_left + int(f64(graph_width) * start / span_seconds)
			x1 = graph_left + int(f64(graph_width) * (start + m.seconds) / span_seconds)
		} else {
			x0 = graph_left + i * graph_width / len(a.measures)
			x1 = graph_left + (i + 1) * graph_width / len(a.measures)
		}
		start += max(m.seconds, 0)
		if m.steps == 0 || m.seconds <= 0 do continue
		w := max(x1 - x0 - (1 if x1 - x0 > 2 else 0), 1)
		average := f64(m.steps) / m.seconds
		height := int(f64(graph_height) * min(average / scale_nps, 1))
		tech_h := height * m.tech / m.steps
		jump_h := height * min(m.jumps, m.steps - m.tech) / m.steps
		bottom := y + graph_height
		fill_rect(canvas, x0, bottom - height, w, height - tech_h - jump_h, COLOR_PLAIN)
		fill_rect(canvas, x0, bottom - height + (height - tech_h - jump_h), w, jump_h, COLOR_JUMPS)
		fill_rect(canvas, x0, bottom - tech_h, w, tech_h, COLOR_TECH)
		if m.burst > 0 {
			mark_y := bottom - int(f64(graph_height) * min(m.burst / scale_nps, 1))
			fill_rect(canvas, x0, mark_y, w, max(scale, 2), COLOR_TEXT)
		}
		// Freeze walls: a strip under the measure, below the graph (graph_wall_strip leaves room for it).
		if m.walls > 0 do fill_rect(canvas, x0, bottom + scale, w, 2 * scale, COLOR_WALL)
	}
}

// The room under a density graph for its freeze wall strip.
graph_wall_strip :: proc(scale: int) -> int {
	return 3 * scale
}

// The graph's legend, in its colours, wrapping onto a second line on narrow screens.
@(private = "file")
draw_graph_legend :: proc(l: Layout, y: ^int, content_top: int) {
	canvas, scale := l.canvas, l.scale
	margin := MARGIN_CELLS * CELL_WIDTH * scale
	line := CELL_HEIGHT * scale + 2 * scale
	Legend :: struct {
		color: u32,
		label: string,
	}
	x := margin
	for item in ([5]Legend{{COLOR_TECH, "TECH"}, {COLOR_JUMPS, "JUMP"}, {COLOR_PLAIN, "STEP"}, {COLOR_TEXT, "BURST"}, {COLOR_WALL, WALL_LABEL}}) {
		width := (len(item.label) + 4) * CELL_WIDTH * scale
		if x > margin && x + width > canvas.width - margin {
			x = margin
			y^ += line
		}
		if y^ + line > content_top && y^ < l.bottom {
			fill_rect(canvas, x, y^ + scale, CELL_WIDTH * scale, GLYPH_HEIGHT * scale - scale, item.color)
			draw_text(canvas, item.label, x + 2 * CELL_WIDTH * scale, y^, scale, COLOR_DIM)
		}
		x += width
	}
	y^ += line + scale * 2
}

// The song page (song_page.odin): BACK, the name, a tab per chart, then the chosen chart's numbers, its
// density graph (one bar per measure, as tall as its steps per second, split into tech, jumps and holds,
// and plain steps), the stream breakdown and the counts. Scrolls when it's taller than the screen.
@(private = "file")
draw_song_page :: proc(l: Layout) {
	canvas, scale := l.canvas, l.scale
	p := &state.song_page
	back_top := l.top
	content_top := back_top + l.row
	y := content_top - p.scroll

	text_line :: proc(l: Layout, y: ^int, text: string, color: u32, top: int) {
		line := CELL_HEIGHT * l.scale + 2 * l.scale
		if y^ + line > top && y^ < l.bottom do draw_text(l.canvas, text, MARGIN_CELLS * CELL_WIDTH * l.scale, y^, l.scale, color)
		y^ += line
	}
	wrapped :: proc(l: Layout, y: ^int, text: string, color: u32, top: int) {
		for part in wrap_name(text, l.columns) do text_line(l, y, part, color, top)
	}

	for part in wrap_name(strings.to_upper(p.title, context.temp_allocator), l.columns) do text_line(l, &y, part, COLOR_TEXT, content_top)
	y += scale * 2
	switch {
	case p.loading:
		text_line(l, &y, "READING THE CHART ...", COLOR_DIM, content_top)
	case p.problem != "":
		wrapped(l, &y, p.problem, COLOR_BAD, content_top)
	case len(p.charts) > 0:
		// A tab per chart, up to TABS_PER_ROW on a row.
		TABS_PER_ROW :: 5
		tab_width := canvas.width / TABS_PER_ROW
		for c, i in p.charts {
			if i > 0 && i % TABS_PER_ROW == 0 do y += l.row
			left := (i % TABS_PER_ROW) * tab_width
			if y + l.row > content_top && y < l.bottom {
				lit := i == p.tab
				fill_rect(canvas, left + scale, y, tab_width - 2 * scale, l.row - scale, COLOR_ACTIVE if lit else COLOR_HEADER)
				draw_text(canvas, c.label, left + (tab_width - len(c.label) * CELL_WIDTH * scale) / 2, y + (l.row - scale - GLYPH_HEIGHT * scale) / 2, scale, COLOR_TEXT if lit else COLOR_DIM)
				append(&state.hits, Hit{top = max(y, content_top), bottom = min(y + l.row, l.bottom), left = left, right = left + tab_width, target = Pick_Chart{index = i}})
			}
		}
		y += l.row + scale * 2
		a := p.charts[clamp(p.tab, 0, len(p.charts) - 1)].analysis

		wrapped(l, &y, fmt.tprintf("%dST  PEAK %.1f NPS", a.steps, a.peak_nps), COLOR_TEXT, content_top)
		stream := fmt.tprintf("STREAM %d M", a.stream_measures) if a.stream_measures > 0 else "NO STREAM"
		if a.tech_stream_measures > 0 do stream = fmt.tprintf("%s, %d TECH", stream, a.tech_stream_measures)
		wrapped(l, &y, stream, COLOR_TEXT, content_top)
		if a.tech_known {
			t := a.tech_counts
			wrapped(l, &y, fmt.tprintf("XO %d  FS %d  SS %d  BR %d  DS %d  JA %d%s%s", t[.Crossover], t[.Footswitch], t[.Sideswitch], t[.Bracket], t[.Doublestep], t[.Jack], fmt.tprintf("  HS %d", t[.Holdswitch]) if t[.Holdswitch] > 0 else "", fmt.tprintf("  %s %d", WALL_LABEL, a.freeze_walls) if a.freeze_walls > 0 else ""), COLOR_TEXT, content_top)
		}
		y += scale * 3

		// The density graph: bars are each measure's average steps per second, marks how fast its bursts
		// (faster than 16ths) go, both on one scale up to the fastest burst in the chart.
		graph_height := canvas.height / 6
		if y + graph_height > content_top && y < l.bottom do draw_density_graph(l, y, graph_height, a, max(a.peak_nps, a.peak_burst), 0)
		y += graph_height + graph_wall_strip(scale) + scale
		draw_graph_legend(l, &y, content_top)

		if a.breakdown != "" {
			text_line(l, &y, "STREAM BREAKDOWN (* TECH)", COLOR_DIM, content_top)
			wrapped(l, &y, a.breakdown, COLOR_TEXT, content_top)
		}
		y += scale * 2
		wrapped(l, &y, fmt.tprintf("JUMPS %d  HANDS %d  HOLDS %d  ROLLS %d  MINES %d", a.jumps, a.hands, a.holds, a.rolls, a.mines), COLOR_DIM, content_top)
	}

	// Scrolling stops at the end of the page.
	content_height := y + p.scroll - content_top
	p.scroll = clamp(p.scroll, 0, max(0, content_height - (l.bottom - content_top)))

	// BACK, over anything scrolled under it.
	fill_rect(canvas, 0, back_top, canvas.width, content_top - back_top, COLOR_BACKGROUND)
	draw_small_button(l, 0, back_top, canvas.width / 3, "< BACK", true, Close_Song_Page{})
}

// The compare page (compare.odin): BACK and CLEAR, then each tagged song with its chart tabs and density
// graph, both graphs on one time and speed scale, then their numbers side by side: the bigger of each pair
// bright, and in the files' timing numbers, the ones that differ bright.
@(private = "file")
draw_compare_page :: proc(l: Layout) {
	canvas, scale := l.canvas, l.scale
	c := &state.compare
	line := CELL_HEIGHT * scale + 2 * scale
	buttons_top := l.top
	content_top := buttons_top + l.row
	y := content_top - c.scroll

	text_at :: proc(l: Layout, y: int, column: int, text: string, color: u32, top: int) {
		line := CELL_HEIGHT * l.scale + 2 * l.scale
		if y + line > top && y < l.bottom do draw_text(l.canvas, text, (MARGIN_CELLS + column) * CELL_WIDTH * l.scale, y, l.scale, color)
	}
	chosen :: proc(t: ^Compare_Tag) -> ^Analysed_Chart {
		if t.loading || len(t.charts) == 0 do return nil
		return &t.charts[clamp(t.tab, 0, len(t.charts) - 1)]
	}

	// One scale for both graphs: the fastest moment and the longest chart of the two.
	scale_nps, span := 0.0, 0.0
	for i in 0 ..< c.count {
		ch := chosen(&c.tags[i])
		if ch == nil do continue
		scale_nps = max(scale_nps, ch.analysis.peak_nps, ch.analysis.peak_burst)
		seconds := 0.0
		for m in ch.analysis.measures do seconds += max(m.seconds, 0)
		span = max(span, seconds)
	}

	SIDE_NAMES := [2]string{"A", "B"}
	graph_height := canvas.height / 8
	for i in 0 ..< c.count {
		t := &c.tags[i]
		for part in wrap_name(strings.to_upper(fmt.tprintf("%s  %s", SIDE_NAMES[i], t.title), context.temp_allocator), l.columns) {
			text_at(l, y, 0, part, COLOR_TEXT, content_top)
			y += line
		}
		for part in wrap_name(strings.to_upper(fmt.tprintf("   %s", t.source), context.temp_allocator), l.columns) {
			text_at(l, y, 0, part, COLOR_DIM, content_top)
			y += line
		}
		switch {
		case t.loading:
			text_at(l, y, 0, "READING THE CHART ...", COLOR_DIM, content_top)
			y += line
		case t.problem != "":
			for part in wrap_name(t.problem, l.columns) {
				text_at(l, y, 0, part, COLOR_BAD, content_top)
				y += line
			}
		case:
			TABS_PER_ROW :: 5
			tab_width := canvas.width / TABS_PER_ROW
			for ch, k in t.charts {
				if k > 0 && k % TABS_PER_ROW == 0 do y += l.row
				left := (k % TABS_PER_ROW) * tab_width
				if y + l.row > content_top && y < l.bottom {
					lit := k == clamp(t.tab, 0, len(t.charts) - 1)
					fill_rect(canvas, left + scale, y, tab_width - 2 * scale, l.row - scale, COLOR_ACTIVE if lit else COLOR_HEADER)
					draw_text(canvas, ch.label, left + (tab_width - len(ch.label) * CELL_WIDTH * scale) / 2, y + (l.row - scale - GLYPH_HEIGHT * scale) / 2, scale, COLOR_TEXT if lit else COLOR_DIM)
					append(&state.hits, Hit{top = max(y, content_top), bottom = min(y + l.row, l.bottom), left = left, right = left + tab_width, target = Pick_Compare_Chart{side = i, index = k}})
				}
			}
			y += l.row + scale * 2
			if y + graph_height > content_top && y < l.bottom do draw_density_graph(l, y, graph_height, chosen(t).analysis, scale_nps, span)
			y += graph_height + graph_wall_strip(scale) + scale * 3
		}
	}
	draw_graph_legend(l, &y, content_top)

	// The table: a label, then A's and B's values.
	value_width := max((l.columns - 12) / 2, 6)
	a_column, b_column := min(12, l.columns - 2 * value_width), 0
	b_column = a_column + value_width
	Pick :: enum { Bigger, Differs }
	table_row :: proc(l: Layout, y: ^int, columns: [2]int, top: int, label: string, values: [2]string, numbers: [2]f64, pick: Pick) {
		colors := [2]u32{COLOR_TEXT, COLOR_TEXT}
		if values[0] == "-" || values[1] == "-" {
			colors = {COLOR_DIM, COLOR_DIM}
		} else if pick == .Bigger {
			if numbers[0] > numbers[1] do colors[1] = COLOR_DIM
			if numbers[1] > numbers[0] do colors[0] = COLOR_DIM
		} else if values[0] == values[1] {
			colors = {COLOR_DIM, COLOR_DIM}
		}
		text_at(l, y^, 0, label, COLOR_DIM, top)
		for v, i in values do text_at(l, y^, columns[i], v, colors[i], top)
		y^ += CELL_HEIGHT * l.scale + 2 * l.scale
	}
	columns := [2]int{a_column, b_column}
	charts: [2]^Analysed_Chart
	for i in 0 ..< c.count do charts[i] = chosen(&c.tags[i])
	syncs: [2]^File_Sync
	for i in 0 ..< c.count do if !c.tags[i].loading && c.tags[i].problem == "" do syncs[i] = &c.tags[i].sync

	y += scale * 2
	header: [2]string
	for i in 0 ..< 2 do header[i] = fmt.tprintf("%s %s", SIDE_NAMES[i], charts[i].label) if charts[i] != nil else SIDE_NAMES[i]
	for h, i in header do text_at(l, y, columns[i], h, COLOR_TEXT, content_top)
	y += line

	Number :: struct {
		label: string,
		get:   proc(a: chart.Chart_Analysis) -> f64,
		tech:  bool, // only known when the parity found a path
		tenth: bool, // shown with one decimal
	}
	NUMBERS := [?]Number{
		{"STEPS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.steps) }, false, false},
		{"PEAK NPS", proc(a: chart.Chart_Analysis) -> f64 { return a.peak_nps }, false, true},
		{"BURST NPS", proc(a: chart.Chart_Analysis) -> f64 { return a.peak_burst }, false, true},
		{"STREAM M", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.stream_measures) }, false, false},
		{"TECH STREAM", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_stream_measures) }, true, false},
		{"CROSSOVERS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Crossover]) }, true, false},
		{"FOOTSWITCH", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Footswitch]) }, true, false},
		{"SIDESWITCH", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Sideswitch]) }, true, false},
		{"BRACKETS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Bracket]) }, true, false},
		{"DOUBLESTEPS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Doublestep]) }, true, false},
		{"JACKS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Jack]) }, true, false},
		{"HOLDSWITCH", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.tech_counts[.Holdswitch]) }, true, false},
		{"FREEZE WALL", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.freeze_walls) }, false, false},
		{"JUMPS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.jumps) }, false, false},
		{"HANDS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.hands) }, false, false},
		{"HOLDS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.holds) }, false, false},
		{"ROLLS", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.rolls) }, false, false},
		{"MINES", proc(a: chart.Chart_Analysis) -> f64 { return f64(a.mines) }, false, false},
	}
	for n in NUMBERS {
		values := [2]string{"-", "-"}
		numbers: [2]f64
		for i in 0 ..< 2 {
			ch := charts[i]
			if ch == nil || (n.tech && !ch.analysis.tech_known) do continue
			numbers[i] = n.get(ch.analysis)
			values[i] = fmt.tprintf("%.1f", numbers[i]) if n.tenth else fmt.tprintf("%d", int(numbers[i]))
		}
		table_row(l, &y, columns, content_top, n.label, values, numbers, .Bigger)
	}

	// The files' own timing: the same song synced the same way shows the same numbers.
	y += scale * 2
	text_at(l, y, 0, "FILE SYNC (BRIGHT: DIFFERS)", COLOR_DIM, content_top)
	y += line
	Sync_Row :: struct {
		label: string,
		show:  proc(s: File_Sync) -> string,
	}
	SYNC_ROWS := [?]Sync_Row{
		{"OFFSET", proc(s: File_Sync) -> string { return format_offset(s.offset) }},
		{"BPM", proc(s: File_Sync) -> string { return fmt.tprintf("%.0f", s.bpm_low) if s.bpm_low == s.bpm_high else fmt.tprintf("%.0f-%.0f", s.bpm_low, s.bpm_high) }},
		{"BPM CHANGES", proc(s: File_Sync) -> string { return fmt.tprintf("%d", s.bpm_changes) }},
		{"STOPS", proc(s: File_Sync) -> string { return fmt.tprintf("%d", s.stops) if s.stops == 0 else fmt.tprintf("%d %.2fS", s.stops, s.stop_seconds) }},
		{"WARPS", proc(s: File_Sync) -> string { return fmt.tprintf("%d", s.warps) }},
	}
	for r in SYNC_ROWS {
		values := [2]string{"-", "-"}
		for i in 0 ..< 2 do if syncs[i] != nil do values[i] = r.show(syncs[i]^)
		table_row(l, &y, columns, content_top, r.label, values, {}, .Differs)
	}

	content_height := y + c.scroll - content_top
	c.scroll = clamp(c.scroll, 0, max(0, content_height - (l.bottom - content_top)))

	// BACK keeps the tags; CLEAR drops both. Drawn over anything scrolled under them.
	fill_rect(canvas, 0, buttons_top, canvas.width, content_top - buttons_top, COLOR_BACKGROUND)
	draw_small_button(l, 0, buttons_top, canvas.width / 3, "< BACK", true, Close_Compare{})
	draw_small_button(l, canvas.width - canvas.width / 3, buttons_top, canvas.width / 3, "CLEAR", true, Clear_Compare{})
}

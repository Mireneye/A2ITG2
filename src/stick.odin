/*
The songs already on the stick, for the SYNC page: listing them, reading a song's #OFFSET, changing
it, putting the original back, and measuring the song's sync. Runs on the worker thread.

Before a song's chart is first changed, the whole original .sm goes into the app's private folder
(SYNC_BACKUP_FOLDER, one file per chart). RESET writes it back and drops the backup; the backup also
says what the original #OFFSET was. A chart that already has a backup keeps the first one, so the
original is never overwritten by a changed version. Every change goes this way: an offset nudged by
hand and a fix from the sync map (chart/sync_map.odin) alike.

EDITED_INDEX, beside the backups, lists the song folders with a backup, so the SYNC list can mark them
before they're opened (the backups themselves are named by chart, which the list doesn't read).
*/
package a2itg2

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "audio"
import "chart"

SYNC_BACKUP_FOLDER :: "sync_backups"

Sync_Map :: chart.Sync_Map // named here: a Stick_Row field called chart hides the package
EDITED_INDEX       :: "edited.txt" // one line per edited song folder: edited_key

Stick_Song :: struct {
	name:      string, // heap
	folder_id: string, // heap
	edited:    bool,   // changed here: a backup of its original chart is kept
}

stick_songs_destroy :: proc(songs: []Stick_Song) {
	for song in songs {
		delete(song.name)
		delete(song.folder_id)
	}
	delete(songs)
}

// The song folders in the picked folder, by name, and the stick's free space (-1 when unknown).
stick_list :: proc(tree: string) -> (songs: []Stick_Song, free: i64, problem: string) {
	root, root_problem := root_folder(tree, context.temp_allocator)
	if root_problem != "" do return nil, -1, root_problem
	children, list_problem := list_children(root)
	if list_problem != "" do return nil, -1, list_problem
	defer children_destroy(children)
	out := make([dynamic]Stick_Song)
	for child in children {
		if child.is_folder do append(&out, Stick_Song{name = strings.clone(child.name), folder_id = strings.clone(child.id)})
	}
	free = stick_free(tree, out[:])
	edited := edited_keys()
	for &song in out do song.edited = slice.contains(edited, edited_key(tree, song.folder_id))
	slice.sort_by(out[:], proc(a, b: Stick_Song) -> bool {
		return strings.compare(strings.to_lower(a.name, context.temp_allocator), strings.to_lower(b.name, context.temp_allocator)) < 0
	})
	return out[:], free, ""
}

// The free space, read through the first file found in a song folder (Android hands out files, not
// the drive itself).
@(private = "file")
stick_free :: proc(tree: string, songs: []Stick_Song) -> i64 {
	for song in songs {
		children, problem := list_children(Folder_Ref{tree = tree, document_id = song.folder_id})
		if problem != "" do continue
		defer children_destroy(children)
		for child in children {
			if child.is_folder do continue
			if bytes, ok := free_bytes(tree, child.id); ok do return bytes
		}
	}
	return -1
}

// A song folder's name as the stick shows it, for matching a pack's song with it: lower case, and the
// characters FAT can't hold as Android replaces them.
stick_name_key :: proc(name: string, allocator := context.temp_allocator) -> string {
	key := strings.to_lower(strings.trim_space(name), allocator)
	bytes := transmute([]u8)key
	for &c in bytes do if strings.contains_rune("\"*/:<>?\\|", rune(c)) do c = '_'
	return key
}

// The stick's song folders' names, as stick_name_key makes them (heap).
stick_names :: proc(tree: string) -> (names: []string, problem: string) {
	songs, _, list_problem := stick_list_quick(tree)
	if list_problem != "" do return nil, list_problem
	defer stick_songs_destroy(songs)
	out := make([]string, len(songs))
	for song, i in songs do out[i] = stick_name_key(song.name, context.allocator)
	return out, ""
}

// The song folders only (no free space: that costs a listing more).
@(private = "file")
stick_list_quick :: proc(tree: string) -> (songs: []Stick_Song, free: i64, problem: string) {
	root, root_problem := root_folder(tree, context.temp_allocator)
	if root_problem != "" do return nil, -1, root_problem
	children, list_problem := list_children(root)
	if list_problem != "" do return nil, -1, list_problem
	defer children_destroy(children)
	out := make([dynamic]Stick_Song)
	for child in children do if child.is_folder do append(&out, Stick_Song{name = strings.clone(child.name), folder_id = strings.clone(child.id)})
	return out[:], -1, ""
}

// Deletes a song folder from the stick with everything in it, and the app's backups of its charts.
stick_delete :: proc(tree, folder_id: string) -> string {
	if children, problem := list_children(Folder_Ref{tree = tree, document_id = folder_id}); problem == "" {
		for child in children do if !child.is_folder do os.remove(backup_path(tree, child.id))
		children_destroy(children)
	}
	return delete_document(tree, folder_id)
}

// The song folder named like `name` in the stick folder ("" if none), for replacing it.
stick_find :: proc(tree, name: string, allocator := context.allocator) -> string {
	songs, _, problem := stick_list_quick(tree)
	if problem != "" do return ""
	defer stick_songs_destroy(songs)
	key := stick_name_key(name)
	for song in songs do if stick_name_key(song.name) == key do return strings.clone(song.folder_id, allocator)
	return ""
}

// A song's chart as found on the stick.
Stick_Chart :: struct {
	sm_id:      string, // heap
	music_id:   string, // heap; "" when the chart's #MUSIC isn't in the folder
	music_ogg:  bool,
	offset:     f64,    // as the chart on the stick has it
	original:   f64,    // before the app first changed it (= offset without a backup)
	has_backup: bool,
}

stick_chart_destroy :: proc(c: ^Stick_Chart) {
	delete(c.sm_id)
	delete(c.music_id)
	c^ = {}
}

stick_open :: proc(tree, folder_id: string) -> (result: Stick_Chart, problem: string) {
	children, list_problem := list_children(Folder_Ref{tree = tree, document_id = folder_id})
	if list_problem != "" do return {}, list_problem
	defer children_destroy(children)
	sm_index := -1
	for child, i in children {
		if !child.is_folder && strings.has_suffix(strings.to_lower(child.name, context.temp_allocator), ".sm") {
			sm_index = i
			break
		}
	}
	if sm_index < 0 do return {}, "NO .SM CHART IN THIS FOLDER"
	text, read_problem := read_document(tree, children[sm_index].id)
	if read_problem != "" do return {}, read_problem
	defer delete(text)
	offset, has_offset := chart_offset(string(text))
	if !has_offset do return {}, "THE CHART HAS NO #OFFSET"

	result.sm_id = strings.clone(children[sm_index].id)
	result.offset, result.original = offset, offset
	named, _ := chart.tag_value(string(text), "MUSIC")
	if music := stick_music(children, named); music >= 0 {
		result.music_id = strings.clone(children[music].id)
		result.music_ogg = strings.has_suffix(strings.to_lower(children[music].name, context.temp_allocator), ".ogg")
	}
	if backup, ok := read_backup(tree, result.sm_id); ok {
		defer delete(backup)
		if original, found := chart_offset(string(backup)); found {
			result.original, result.has_backup = original, true
		}
		mark_edited(tree, folder_id, true) // a backup from before the index: listed from now on
	}
	return result, ""
}

// A stick song's audio among its folder's files: the one #MUSIC names, else the folder's audio
// file, as the cabinet falls back to (like find_music for packs). -1 when it has none.
@(private = "file")
stick_music :: proc(children: []Child, named: string) -> int {
	wanted := strings.to_lower(strings.trim_space(named), context.temp_allocator)
	for child, i in children {
		if wanted != "" && !child.is_folder && strings.to_lower(child.name, context.temp_allocator) == wanted do return i
	}
	candidates := make([dynamic]int, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for extension in AUDIO_EXTENSIONS {
		for child, i in children {
			if !child.is_folder && strings.has_suffix(strings.to_lower(child.name, context.temp_allocator), extension) {
				append(&candidates, i)
				append(&names, child.name)
			}
		}
	}
	pick := fallback_pick(names[:])
	return candidates[pick] if pick >= 0 else -1
}

// Writes `offset` into the chart on the stick, backing the original up first.
stick_set_offset :: proc(tree, folder_id, sm_id: string, offset: f64) -> (problem: string) {
	text, read_problem := read_document(tree, sm_id)
	if read_problem != "" do return read_problem
	defer delete(text)
	if _, has_offset := chart_offset(string(text)); !has_offset {
		return fmt.tprintf("THE CHART HAS NO #OFFSET (READ %d BYTES: \"%s\")", len(text), printable_start(text))
	}
	return write_changed(tree, folder_id, sm_id, text, transmute([]u8)replace_tag_value(string(text), "OFFSET", format_offset(offset)))
}

// Writes a sync map's fix (its offset, stops, or BPM) into the chart on the stick, backing the original
// up first. The fix is worked out against the chart as the stick has it now.
stick_apply_fix :: proc(tree, folder_id, sm_id: string, fix: chart.Sync_Map) -> (problem: string) {
	text, read_problem := read_document(tree, sm_id)
	if read_problem != "" do return read_problem
	defer delete(text)
	timing, ok := chart.read_timing(string(text))
	if !ok do return "COULD NOT READ THE CHART'S TIMING"
	defer chart.timing_destroy(&timing)
	fixed := chart.apply_sync_fix(string(text), fix, timing, context.temp_allocator)
	return write_changed(tree, folder_id, sm_id, text, transmute([]u8)fixed)
}

// The one way a chart on the stick changes: the original backed up (once, the first time), then the new
// text written and read back.
@(private = "file")
write_changed :: proc(tree, folder_id, sm_id: string, original, changed: []u8) -> (problem: string) {
	if !has_backup(tree, sm_id) {
		if write_problem := write_backup(tree, sm_id, original); write_problem != "" do return write_problem
	}
	mark_edited(tree, folder_id, true)
	if write_problem := overwrite_document(tree, sm_id, changed); write_problem != "" do return fmt.tprintf("%s. RESET PUTS THE ORIGINAL BACK", write_problem)
	if read_problem := verify_written(tree, sm_id, changed); read_problem != "" do return fmt.tprintf("%s. RESET PUTS THE ORIGINAL BACK", read_problem)
	return ""
}

// Reads a file back and says how it differs from what was written ("" when it is the same), so a stick
// that keeps something else is caught when it happens, not at the next change.
@(private = "file")
verify_written :: proc(tree, document_id: string, wrote: []u8) -> string {
	back, problem := read_document(tree, document_id)
	if problem != "" do return fmt.tprintf("COULD NOT READ IT BACK: %s", problem)
	defer delete(back)
	if string(back) == string(wrote) do return ""
	first := 0
	for first < min(len(back), len(wrote)) && back[first] == wrote[first] do first += 1
	return fmt.tprintf("THE STICK HAS %d BYTES, NOT THE %d WRITTEN, DIFFERENT FROM BYTE %d (\"%s\")", len(back), len(wrote), first, printable_start(back[first:]))
}

// Up to 24 characters of `bytes`, unprintable ones as '?'.
@(private = "file")
printable_start :: proc(bytes: []u8) -> string {
	out := make([]u8, min(len(bytes), 24), context.temp_allocator)
	for &c, i in out do c = bytes[i] if bytes[i] >= 0x20 && bytes[i] < 0x7f else '?'
	return string(out)
}

// Puts the original chart back and forgets the backup.
stick_reset :: proc(tree, folder_id, sm_id: string) -> (original: f64, problem: string) {
	backup, ok := read_backup(tree, sm_id)
	if !ok do return 0, "NO BACKUP: THIS CHART WAS NOT CHANGED HERE"
	defer delete(backup)
	if write_problem := overwrite_document(tree, sm_id, backup); write_problem != "" do return 0, write_problem
	os.remove(backup_path(tree, sm_id))
	mark_edited(tree, folder_id, false)
	original, _ = chart_offset(string(backup))
	return original, ""
}

// A stick song's chart and audio, to play.
// A song folder's .sm, read whole (heap), for the song page.
stick_chart_text :: proc(tree, folder_id: string) -> (text: []u8, problem: string) {
	children, list_problem := list_children(Folder_Ref{tree = tree, document_id = folder_id})
	if list_problem != "" do return nil, list_problem
	defer children_destroy(children)
	for child in children {
		if !child.is_folder && strings.has_suffix(strings.to_lower(child.name, context.temp_allocator), ".sm") do return read_document(tree, child.id)
	}
	return nil, "NO .SM CHART IN THIS FOLDER"
}

stick_preview :: proc(tree, folder_id: string) -> (preview: Preview, problem: string) {
	children, list_problem := list_children(Folder_Ref{tree = tree, document_id = folder_id})
	if list_problem != "" do return {}, list_problem
	defer children_destroy(children)
	sm_id := ""
	for child in children {
		if sm_id == "" && !child.is_folder && strings.has_suffix(strings.to_lower(child.name, context.temp_allocator), ".sm") do sm_id = child.id
	}
	if sm_id == "" do return {}, "NO .SM CHART IN THIS FOLDER"
	text, read_problem := read_document(tree, sm_id)
	if read_problem != "" do return {}, read_problem
	defer delete(text)
	named, _ := chart.tag_value(string(text), "MUSIC")
	music := stick_music(children, named)
	if music < 0 do return {}, "THE SONG HAS NO OGG OR MP3 AUDIO"
	sound, sound_problem := read_document(tree, children[music].id)
	if sound_problem != "" do return {}, sound_problem
	built, build_problem := preview_from_chart(string(text), children[music].name, sound)
	return built, build_problem.what
}

// The song's sync, and its sync map (heap; chart.sync_map_destroy).
stick_measure :: proc(tree, sm_id, music_id: string) -> (sync: Song_Sync, sync_map: chart.Sync_Map, problem: string) {
	text, read_problem := read_document(tree, sm_id)
	if read_problem != "" do return {}, {}, read_problem
	defer delete(text)
	ogg, ogg_problem := read_document(tree, music_id)
	if ogg_problem != "" do return {}, {}, ogg_problem
	defer delete(ogg)
	timing, timing_ok := chart.read_timing(string(text))
	if !timing_ok do return {}, {}, "COULD NOT READ THE CHART'S TIMING"
	defer chart.timing_destroy(&timing)
	attacks, attacks_ok := audio.ogg_attacks(ogg)
	if !attacks_ok do return {}, {}, "COULD NOT READ THE OGG"
	defer audio.attacks_destroy(&attacks)
	return sync_from_attacks(string(text), timing, attacks), chart.sync_map(string(text), timing, attacks), ""
}

format_offset :: chart.format_offset

@(private = "file")
chart_offset :: proc(sm: string) -> (offset: f64, found: bool) {
	text := chart.tag_value(sm, "OFFSET") or_return
	return strconv.parse_f64(strings.trim_space(text))
}

// One backup file per chart, named by a hash of the stick folder and the chart's document id.
@(private = "file")
backup_path :: proc(tree, sm_id: string) -> string {
	key := hash.fnv64a(transmute([]u8)fmt.tprintf("%s\n%s", tree, sm_id))
	return fmt.tprintf("%s/%s/%016x.sm", state.private_dir, SYNC_BACKUP_FOLDER, key)
}

@(private = "file")
has_backup :: proc(tree, sm_id: string) -> bool {
	return os.exists(backup_path(tree, sm_id))
}

@(private = "file")
read_backup :: proc(tree, sm_id: string) -> (bytes: []u8, ok: bool) {
	data, err := os.read_entire_file(backup_path(tree, sm_id), context.allocator)
	return data, err == nil
}

@(private = "file")
write_backup :: proc(tree, sm_id: string, bytes: []u8) -> string {
	folder := fmt.tprintf("%s/%s", state.private_dir, SYNC_BACKUP_FOLDER)
	if !os.exists(folder) do os.make_directory(folder)
	if err := os.write_entire_file(backup_path(tree, sm_id), bytes); err != nil do return "COULD NOT BACK THE CHART UP: NOTHING CHANGED"
	return ""
}

// A song folder's line in EDITED_INDEX.
@(private = "file")
edited_key :: proc(tree, folder_id: string) -> string {
	return fmt.tprintf("%016x", hash.fnv64a(transmute([]u8)fmt.tprintf("%s\n%s", tree, folder_id)))
}

@(private = "file")
edited_keys :: proc() -> []string {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s/%s", state.private_dir, SYNC_BACKUP_FOLDER, EDITED_INDEX), context.temp_allocator)
	if err != nil do return nil
	return strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
}

// Adds a song folder to EDITED_INDEX, or takes it off. A failure only loses the mark, never a backup.
@(private = "file")
mark_edited :: proc(tree, folder_id: string, edited: bool) {
	key := edited_key(tree, folder_id)
	keys := make([dynamic]string, context.temp_allocator)
	for k in edited_keys() do if k != "" && k != key do append(&keys, k)
	if edited do append(&keys, key)
	folder := fmt.tprintf("%s/%s", state.private_dir, SYNC_BACKUP_FOLDER)
	if !os.exists(folder) do os.make_directory(folder)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", folder, EDITED_INDEX), transmute([]u8)strings.join(keys[:], "\n", context.temp_allocator))
}

/*
A rate mod copy: a new song folder beside the original, "<name> (1.2X)", with the song's audio played
`speed` times as fast (audio.ogg_at_speed: pitch goes up with it) and its chart's timing scaled to match
(chart.at_speed: the title says the speed too). The original is left as it is, so both are in the song
wheel and nothing needs a backup. The other files (banner, background, ...) come along unchanged; other
chart formats (.ssc, .dwi) stay behind, their timing being for the original speed. A copy that fails part
way is taken off the stick again, so no half song is left in the wheel.
*/
SPEEDS        := [4]f64{1.1, 1.2, 1.3, 1.5} // the SYNC panel's speed row
OTHER_CHARTS  :: [4]string{".ssc", ".dwi", ".ksf", ".bms"}

stick_speed_copy :: proc(tree, folder_id, song_name: string, speed: f64, options: Copy_Options, on_progress: audio.Progress_Proc, data: rawptr) -> (made: string, problem: string) {
	children, list_problem := list_children(Folder_Ref{tree = tree, document_id = folder_id})
	if list_problem != "" do return "", list_problem
	defer children_destroy(children)
	sm_index := -1
	for child, i in children {
		if !child.is_folder && strings.has_suffix(strings.to_lower(child.name, context.temp_allocator), ".sm") {
			sm_index = i
			break
		}
	}
	if sm_index < 0 do return "", "NO .SM CHART IN THIS FOLDER"
	text, read_problem := read_document(tree, children[sm_index].id)
	if read_problem != "" do return "", read_problem
	defer delete(text)
	named, _ := chart.tag_value(string(text), "MUSIC")
	music := stick_music(children, named)
	if music < 0 do return "", "THE SONG HAS NO AUDIO IN ITS FOLDER"
	if !strings.has_suffix(strings.to_lower(children[music].name, context.temp_allocator), ".ogg") do return "", "THE SONG'S AUDIO ISN'T AN OGG"

	made = fmt.tprintf("%s (%s)", song_name, chart.speed_label(speed))
	if existing := stick_find(tree, made, context.temp_allocator); existing != "" do return "", fmt.tprintf("THERE IS ALREADY A %s COPY", chart.speed_label(speed))

	ogg, ogg_problem := read_document(tree, children[music].id)
	if ogg_problem != "" do return "", ogg_problem
	defer delete(ogg)
	faster, convert_problem := audio.ogg_at_speed(ogg, speed, options.audio_limit, on_progress, data)
	#partial switch convert_problem {
	case .None:
	case .Not_Mp3:      return "", "THE OGG COULDN'T BE READ"
	case .Decode_Error: return "", "THE OGG IS DAMAGED PART-WAY"
	case:               return "", convert_problem_text(convert_problem, options.audio_limit).what
	}
	defer delete(faster.ogg)
	if options.length_patch do audio.ogg_length_patch(faster.ogg)
	faster_chart := chart.at_speed(string(text), speed, context.temp_allocator)

	root, root_problem := root_folder(tree, context.temp_allocator)
	if root_problem != "" do return "", root_problem
	folder, folder_problem := create_folder(root, made, context.temp_allocator)
	if folder_problem != "" do return "", folder_problem
	failed :: proc(tree: string, folder: Folder_Ref, what: string) -> (string, string) {
		_ = delete_document(tree, folder.document_id) // no half song left in the wheel
		return "", what
	}
	if write_problem := write_file(folder, children[music].name, faster.ogg, "audio/ogg"); write_problem != "" do return failed(tree, folder, write_problem)
	if write_problem := write_file(folder, children[sm_index].name, transmute([]u8)faster_chart); write_problem != "" do return failed(tree, folder, write_problem)
	for child, i in children {
		if child.is_folder || i == music || i == sm_index do continue
		lower := strings.to_lower(child.name, context.temp_allocator)
		other_chart := false
		for extension in OTHER_CHARTS do if strings.has_suffix(lower, extension) do other_chart = true
		if other_chart do continue
		bytes, copy_problem := read_document(tree, child.id)
		if copy_problem != "" do return failed(tree, folder, copy_problem)
		write_problem := write_file(folder, child.name, bytes)
		delete(bytes)
		if write_problem != "" do return failed(tree, folder, write_problem)
	}
	return made, ""
}

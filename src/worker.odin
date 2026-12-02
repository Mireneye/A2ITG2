/*
The worker thread: everything that waits on the network or the stick runs here, so the app's own
loop keeps answering touches (Android closes apps that leave input unanswered for ~5 s).

	worker_start()               once
	worker_ask(Job)              from the app's loop
	take_messages()              from the app's loop, after the worker woke it

The worker owns the open pack; the screen gets copies of what it shows (Song_Row).

Song_Info jobs (a song's difficulties, tempo and length for its row) wait in a lane of their own and run
only when nothing else is waiting: a pack's worth of them takes a while and must never hold up a copy
or a preview.
*/
package a2itg2

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:sys/android"
import glue "core:sys/android/native_app_glue"
import "chart"
import "tls"

Open_Pack :: struct {
	id: int,
}

Copy_Song :: struct {
	index:   int,
	tree:    string, // the picked folder's address (heap; the worker frees it)
	options: Copy_Options,
	replace: bool,   // the song is on the stick already: delete that copy first (the user said yes)
}

Load_Catalog :: struct {
	private_dir: string, // heap; the worker frees it
}

Search_Packs :: struct {
	kind:  Search_Kind,
	query: string, // heap; the worker frees it
	stamp: int,    // the screen keeps only the answer to its latest search
}

// SYNC page jobs (stick.odin). Strings are heap; the worker frees them. `stamp` is the stick list the
// screen had when asking: answers for an older list are dropped.
List_Stick :: struct {
	tree:  string,
	stamp: int,
}

Open_Stick_Song :: struct {
	index:     int,
	stamp:     int,
	tree:      string,
	folder_id: string,
}

Set_Stick_Offset :: struct {
	index:     int,
	stamp:     int,
	tree:      string,
	folder_id: string,
	sm_id:     string,
	offset:    f64,
}

Reset_Stick_Song :: struct {
	index:     int,
	stamp:     int,
	tree:      string,
	folder_id: string,
	sm_id:     string,
}

// A rate mod copy of a stick song (stick_speed_copy): a new folder beside it.
Make_Speed_Copy :: struct {
	tree:      string,
	folder_id: string,
	name:      string,
	speed:     f64,
	options:   Copy_Options,
}

// The sync map's fix, written into the chart on the stick (behind the same backup as the offset).
Apply_Stick_Fix :: struct {
	index:     int,
	stamp:     int,
	tree:      string,
	folder_id: string,
	sm_id:     string,
	fix:       chart.Sync_Map, // its stops heap (its sections empty); the job frees it
}

Measure_Stick_Song :: struct {
	index:    int,
	stamp:    int,
	tree:     string,
	sm_id:    string,
	music_id: string,
}

// The audio of song `index` of the open pack, for playing (kept in the preview cache).
Preview_Song :: struct {
	index:   int,
	pack_id: int, // the pack the screen had: dropped if another is open by now
}

// A stick song's chart and audio, for playing on the SYNC page (read from the stick, kept nowhere).
// A song's charts analysed for the song page: from the open pack (index), or from the stick (tree set).
Analyse_Song :: struct {
	stamp:     int,
	pack_id:   int,
	index:     int,
	tree:      string, // heap; "" for a pack song
	folder_id: string, // heap
	compare:   bool,   // for a tag on the compare page (compare.odin), not the song page
}

Song_Analysed :: struct {
	stamp:   int,
	compare: bool,
	charts:  []Analysed_Chart, // heap (analysed_charts_destroy)
	sync:    File_Sync,
	problem: string,           // heap; "" when read
}

Preview_Stick :: struct {
	index:     int,
	stamp:     int,
	tree:      string, // heap
	folder_id: string, // heap
}

// The stick's song folder names (answered with Stick_Names).
Name_Stick :: struct {
	tree: string, // heap
}

Delete_Stick_Song :: struct {
	stamp:     int,
	tree:      string, // heap
	folder_id: string, // heap
	name:      string, // heap; for the status line
}

// A song's chart, read for its row (low priority, see above).
Song_Info :: struct {
	index:   int,
	pack_id: int,
}

Job :: union {
	Song_Info,
	Analyse_Song,
	Name_Stick,
	Delete_Stick_Song,
	Preview_Song,
	Preview_Stick,
	Open_Pack,
	Copy_Song,
	Load_Catalog,
	Search_Packs,
	List_Stick,
	Open_Stick_Song,
	Set_Stick_Offset,
	Reset_Stick_Song,
	Measure_Stick_Song,
	Apply_Stick_Fix,
	Make_Speed_Copy,
}

Song_Row :: struct {
	name:  string, // heap
	bytes: i64,
	files: int,
	sync:  Song_Sync, // after a copy: how its notes sit on the music
	info:  Song_Info_Text, // difficulties, tempo, length, once read (Song_Info)
}

// What the worker tells the screen.
Say :: struct {
	mood:  Screen_Mood,
	lines: [2]string, // heap; "" for none
}

Pack_Ready :: struct {
	id:   int,
	name: string,     // heap
	rows: []Song_Row, // heap
}

Copy_Progress :: struct {
	song:     int,
	status:   Copy_Status,
	finished: bool,
	sync:     Song_Sync, // when finished
}

Search_Results :: struct {
	stamp: int,
	rows:  []Pack_Row, // heap
}

Stick_Listed :: struct {
	stamp: int,
	songs: []Stick_Song, // heap
	free:  i64,          // bytes free on the stick, -1 unknown
	ok:    bool,
}

// The names of the stick's song folders (stick_name_key), for marking a pack's songs ON STICK.
Stick_Names :: struct {
	names: []string, // heap
}

Stick_Deleted :: struct {
	stamp: int,
	ok:    bool,
}

Stick_Opened :: struct {
	index: int,
	stamp: int,
	chart: Stick_Chart, // heap ids; empty sm_id when it couldn't be read
}

Stick_Offset_Written :: struct {
	index:  int,
	stamp:  int,
	offset: f64,
	ok:     bool,
}

Stick_Reset_Done :: struct {
	index:    int,
	stamp:    int,
	original: f64,
	ok:       bool,
}

Stick_Measured :: struct {
	index:    int,
	stamp:    int,
	sync:     Song_Sync,
	sync_map: chart.Sync_Map, // heap (chart.sync_map_destroy)
}

Speed_Copy_Made :: struct {
	ok: bool,
}

Stick_Fix_Applied :: struct {
	index:  int,
	stamp:  int,
	offset: f64, // the #OFFSET the stick now has
	ok:     bool,
}

Preview_Ready :: struct {
	page:    Page, // .Songs: `index` of pack `pack_id`; .Sync: `index` of stick list `pack_id`
	index:   int,
	pack_id: int,
	preview: Preview, // empty sound when it failed
}

Song_Info_Ready :: struct {
	index:   int,
	pack_id: int,
	info:    Song_Info_Text, // .None when the song has no readable .sm
}

Message :: union {
	Song_Info_Ready,
	Song_Analysed,
	Stick_Names,
	Stick_Deleted,
	Preview_Ready,
	Say,
	Pack_Ready,
	Copy_Progress,
	Search_Results,
	Stick_Listed,
	Stick_Opened,
	Stick_Offset_Written,
	Stick_Reset_Done,
	Stick_Measured,
	Stick_Fix_Applied,
	Speed_Copy_Made,
}

@(private = "file") jobs_lock:     sync.Mutex
@(private = "file") jobs:          [dynamic]Job
@(private = "file") info_jobs:     [dynamic]Song_Info // the low-priority lane
@(private = "file") jobs_waiting:  sync.Sema
@(private = "file") messages_lock: sync.Mutex
@(private = "file") messages:      [dynamic]Message

// Worker-side state.
@(private = "file") anchors:      tls.Trust_Anchors
@(private = "file") pack:         Pack
@(private = "file") catalog:      Catalog
@(private = "file") copying_song: int

worker_start :: proc() {
	thread.create_and_start(worker_main)
}

worker_ask :: proc(job: Job) {
	sync.mutex_lock(&jobs_lock)
	if info, is_info := job.(Song_Info); is_info {
		append(&info_jobs, info)
	} else {
		append(&jobs, job)
	}
	sync.mutex_unlock(&jobs_lock)
	sync.sema_post(&jobs_waiting)
}

take_messages :: proc(allocator := context.allocator) -> []Message {
	sync.mutex_lock(&messages_lock)
	defer sync.mutex_unlock(&messages_lock)
	taken := make([]Message, len(messages), allocator)
	copy(taken, messages[:])
	clear(&messages)
	return taken
}

@(private = "file")
tell :: proc(message: Message) {
	sync.mutex_lock(&messages_lock)
	append(&messages, message)
	sync.mutex_unlock(&messages_lock)
	android.ALooper_wake(glue.app().looper)
}

@(private = "file")
say_from_worker :: proc(mood: Screen_Mood, first: string, second := "") {
	tell(Say{mood = mood, lines = {strings.clone(first), strings.clone(second)}})
}

@(private = "file")
worker_main :: proc() {
	roots := tls.trust_anchors_add_os(&anchors)
	tls.trust_anchors_seal(&anchors)
	if roots == 0 do say_from_worker(.Bad, "NO TRUSTED CERTIFICATES FOUND ON THIS PHONE", "SECURE DOWNLOADS WILL FAIL")

	for {
		sync.sema_wait(&jobs_waiting)
		sync.mutex_lock(&jobs_lock)
		job: Job = pop_front(&jobs) if len(jobs) > 0 else Job(pop_front(&info_jobs))
		sync.mutex_unlock(&jobs_lock)

		switch j in job {
		case Preview_Song:
			preview: Preview
			if j.pack_id == pack.id && j.index >= 0 && j.index < len(pack.songs) {
				problem: Pack_Problem
				preview, problem = preview_song(&anchors, &pack, j.index)
				if problem.what != "" do say_from_worker(.Bad, problem.what, problem.why)
			}
			tell(Preview_Ready{page = .Songs, index = j.index, pack_id = j.pack_id, preview = preview})
		case Preview_Stick:
			defer delete(j.tree)
			defer delete(j.folder_id)
			preview, problem := stick_preview(j.tree, j.folder_id)
			if problem != "" do say_from_worker(.Bad, "COULD NOT READ THE SONG FROM THE STICK", problem)
			tell(Preview_Ready{page = .Sync, index = j.index, pack_id = j.stamp, preview = preview})
		case Open_Pack:    do_open_pack(j)
		case Copy_Song:    do_copy_song(j)
		case Load_Catalog: do_load_catalog(j)
		case Search_Packs: do_search(j)
		case List_Stick:
			defer delete(j.tree)
			songs, free, problem := stick_list(j.tree)
			if problem != "" do say_from_worker(.Bad, "COULD NOT LIST THE STICK'S SONGS", problem)
			tell(Stick_Listed{stamp = j.stamp, songs = songs, free = free, ok = problem == ""})
		case Open_Stick_Song:
			defer delete(j.tree)
			defer delete(j.folder_id)
			chart, problem := stick_open(j.tree, j.folder_id)
			if problem != "" do say_from_worker(.Bad, "COULD NOT READ THIS SONG'S CHART", problem)
			tell(Stick_Opened{index = j.index, stamp = j.stamp, chart = chart})
		case Set_Stick_Offset: do_set_stick_offset(j)
		case Analyse_Song:
			defer delete(j.tree)
			defer delete(j.folder_id)
			text: string
			problem: string
			if j.tree != "" {
				bytes, read_problem := stick_chart_text(j.tree, j.folder_id)
				text, problem = string(bytes), read_problem
			} else if j.pack_id != pack.id || j.index < 0 || j.index >= len(pack.songs) {
				problem = "ANOTHER PACK IS OPEN NOW"
			} else {
				found, read_problem := read_song_chart(&anchors, &pack, pack.songs[j.index], keep = true)
				text, problem = found.text, read_problem.what
			}
			defer delete(text)
			charts: []Analysed_Chart
			sync: File_Sync
			if problem == "" do charts, sync, problem = analyse_song(text)
			tell(Song_Analysed{stamp = j.stamp, compare = j.compare, charts = charts, sync = sync, problem = strings.clone(problem) if problem != "" else ""})
		case Song_Info:
			if j.pack_id != pack.id || j.index < 0 || j.index >= len(pack.songs) do break // another pack is open by now
			info := song_info(&anchors, &pack, j.index)
			tell(Song_Info_Ready{index = j.index, pack_id = j.pack_id, info = info})
		case Name_Stick:
			defer delete(j.tree)
			names, problem := stick_names(j.tree)
			if problem == "" do tell(Stick_Names{names = names})
		case Delete_Stick_Song:
			defer delete(j.tree)
			defer delete(j.folder_id)
			defer delete(j.name)
			problem := stick_delete(j.tree, j.folder_id)
			if problem != "" {
				say_from_worker(.Bad, fmt.tprintf("COULD NOT DELETE %s", strings.to_upper(j.name, context.temp_allocator)), problem)
			} else {
				say_from_worker(.Good, fmt.tprintf("DELETED %s FROM THE STICK.", strings.to_upper(j.name, context.temp_allocator)), "SAFE TO UNPLUG THE STICK.")
			}
			tell(Stick_Deleted{stamp = j.stamp, ok = problem == ""})
		case Reset_Stick_Song:
			defer delete(j.tree)
			defer delete(j.folder_id)
			defer delete(j.sm_id)
			original, problem := stick_reset(j.tree, j.folder_id, j.sm_id)
			if problem != "" {
				say_from_worker(.Bad, "COULD NOT PUT THE ORIGINAL BACK", problem)
			} else {
				say_from_worker(.Good, fmt.tprintf("ORIGINAL CHART BACK: #OFFSET %s.", format_offset(original)), "SAFE TO UNPLUG THE STICK.")
			}
			tell(Stick_Reset_Done{index = j.index, stamp = j.stamp, original = original, ok = problem == ""})
		case Measure_Stick_Song:
			defer delete(j.tree)
			defer delete(j.sm_id)
			defer delete(j.music_id)
			sync, sync_map, problem := stick_measure(j.tree, j.sm_id, j.music_id)
			if problem != "" do say_from_worker(.Bad, "COULD NOT READ THE SONG FROM THE STICK", problem)
			tell(Stick_Measured{index = j.index, stamp = j.stamp, sync = sync, sync_map = sync_map})
		case Make_Speed_Copy:
			defer delete(j.tree)
			defer delete(j.folder_id)
			defer delete(j.name)
			label := chart.speed_label(j.speed)
			Speed_Progress :: struct {
				label: string,
			}
			progress := Speed_Progress{label = label}
			made, problem := stick_speed_copy(j.tree, j.folder_id, j.name, j.speed, j.options, proc(data: rawptr, percent, pass: int) {
				p := (^Speed_Progress)(data)
				say_from_worker(.Waiting, fmt.tprintf("MAKING THE %s COPY ... %d%%", p.label, percent), "THE ORIGINAL STAYS AS IT IS." if pass == 1 else fmt.tprintf("PASS %d: THE FIRST CAME OUT OVER THE AUDIO LIMIT", pass))
			}, &progress)
			if problem != "" {
				say_from_worker(.Bad, fmt.tprintf("COULD NOT MAKE THE %s COPY", label), problem)
			} else {
				say_from_worker(.Good, fmt.tprintf("MADE %s", strings.to_upper(made, context.temp_allocator)), "IT'S ON THE STICK BESIDE THE ORIGINAL.")
			}
			tell(Speed_Copy_Made{ok = problem == ""})
		case Apply_Stick_Fix:
			defer delete(j.tree)
			defer delete(j.folder_id)
			defer delete(j.sm_id)
			fix := j.fix
			defer chart.sync_map_destroy(&fix)
			problem := stick_apply_fix(j.tree, j.folder_id, j.sm_id, j.fix)
			if problem != "" {
				say_from_worker(.Bad, "COULD NOT WRITE THE FIX", problem)
			} else {
				say_from_worker(.Good, "FIX WRITTEN. MEASURE AGAIN TO CHECK IT.", "RESET PUTS THE ORIGINAL BACK.")
			}
			tell(Stick_Fix_Applied{index = j.index, stamp = j.stamp, offset = j.fix.offset, ok = problem == ""})
		}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
do_open_pack :: proc(job: Open_Pack) {
	say_from_worker(.Waiting, fmt.tprintf("READING PACK #%d ...", job.id))
	pack_destroy(&pack)
	problem: Pack_Problem
	pack, problem = open_pack(&anchors, job.id)
	if problem.what != "" {
		say_from_worker(.Bad, problem.what, problem.why)
		return
	}
	rows := make([]Song_Row, len(pack.songs))
	for song, i in pack.songs do rows[i] = {name = strings.clone(song.name), bytes = song.bytes, files = len(song.files)}
	tell(Pack_Ready{id = pack.id, name = strings.clone(pack.name), rows = rows})
	say_from_worker(.Good, fmt.tprintf("PACK READ: %d SONGS, %s TO DOWNLOAD IN ALL", len(rows), megabytes(pack.size)), "TAP A SONG TO COPY IT TO THE STICK.")
}

@(private = "file")
do_load_catalog :: proc(job: Load_Catalog) {
	defer delete(job.private_dir)
	say_from_worker(.Waiting, "GETTING THE SITE'S PACK LIST ...")
	from_site, problem := load_catalog(&anchors, &catalog, job.private_dir)
	if problem.what != "" {
		say_from_worker(.Bad, problem.what, problem.why)
		return
	}
	say_from_worker(.Good, fmt.tprintf("%d PACKS ON THE SITE%s. TYPE TO SEARCH.", len(catalog.packs), "" if from_site else " (LIST FROM TODAY)"))
}

@(private = "file")
do_search :: proc(job: Search_Packs) {
	defer delete(job.query)
	// Typing sends a search per letter: skip to the newest one waiting, if any.
	sync.mutex_lock(&jobs_lock)
	for queued in jobs {
		if _, is_search := queued.(Search_Packs); is_search {
			sync.mutex_unlock(&jobs_lock)
			return
		}
	}
	sync.mutex_unlock(&jobs_lock)

	if job.kind != .Pack_Name && strings.trim_space(job.query) != "" do say_from_worker(.Waiting, fmt.tprintf("SEARCHING %sS FOR \"%s\" ...", SEARCH_KIND_LABEL[job.kind], strings.to_upper(job.query, context.temp_allocator)))
	rows, problem := search_packs(&anchors, &catalog, job.kind, job.query)
	tell(Search_Results{stamp = job.stamp, rows = rows})
	if problem.what != "" {
		say_from_worker(.Bad, problem.what, problem.why)
		return
	}
	if job.kind != .Pack_Name && strings.trim_space(job.query) != "" do say_from_worker(.Good, fmt.tprintf("%d SONGS FOUND%s. TAP ONE TO OPEN ITS PACK.", len(rows), " (THE FIRST 200)" if len(rows) == MAX_RESULTS else ""))
}

// Taps queue a write each; only the newest for a chart is written (the stick is slow).
@(private = "file")
do_set_stick_offset :: proc(job: Set_Stick_Offset) {
	defer delete(job.tree)
	defer delete(job.folder_id)
	defer delete(job.sm_id)
	sync.mutex_lock(&jobs_lock)
	for queued in jobs {
		if later, is_set := queued.(Set_Stick_Offset); is_set && later.sm_id == job.sm_id {
			sync.mutex_unlock(&jobs_lock)
			return
		}
	}
	sync.mutex_unlock(&jobs_lock)
	problem := stick_set_offset(job.tree, job.folder_id, job.sm_id, job.offset)
	if problem != "" do say_from_worker(.Bad, "COULD NOT CHANGE THE CHART", problem)
	tell(Stick_Offset_Written{index = job.index, stamp = job.stamp, offset = job.offset, ok = problem == ""})
}

@(private = "file")
do_copy_song :: proc(job: Copy_Song) {
	defer delete(job.tree)
	if job.index < 0 || job.index >= len(pack.songs) do return
	song := pack.songs[job.index]
	say_from_worker(.Waiting, fmt.tprintf("COPYING %s ...", song.name), "DON'T UNPLUG THE STICK.")

	destination, problem := root_folder(job.tree)
	if problem != "" {
		say_from_worker(.Bad, "COULD NOT OPEN THE STICK'S FOLDER", problem)
		tell(Copy_Progress{song = job.index, finished = true})
		return
	}
	defer delete(destination.document_id)

	if job.replace {
		if existing := stick_find(job.tree, song.name); existing != "" {
			defer delete(existing)
			if delete_problem := stick_delete(job.tree, existing); delete_problem != "" {
				say_from_worker(.Bad, "COULD NOT DELETE THE OLD COPY", delete_problem)
				tell(Copy_Progress{song = job.index, finished = true})
				return
			}
		}
	}

	copying_song = job.index
	notes, copy_problem := copy_song(&anchors, &pack, job.index, destination, job.options, proc(status: Copy_Status) {
		tell(Copy_Progress{song = copying_song, status = status})
	})
	tell(Copy_Progress{song = job.index, finished = true, sync = notes.sync})
	if copy_problem.what != "" {
		say_from_worker(.Bad, copy_problem.what, copy_problem.why)
		return
	}
	done_line := fmt.tprintf("COPIED %s (%d FILES). SAFE TO UNPLUG THE STICK.", song.name, notes.files)
	if notes.music_found != "" do done_line = fmt.tprintf("%s ITS CHART NAMED AUDIO THAT ISN'T THERE: IT NOW USES %s.", done_line, notes.music_found)
	if notes.videos_left_out > 0 do done_line = fmt.tprintf("%s %d VIDEO(S) LEFT OUT.", done_line, notes.videos_left_out)
	if notes.from_ssc do done_line = fmt.tprintf("%s ITS .SM WAS MADE FROM ITS .SSC.", done_line)
	if notes.charts_left_out > 0 do done_line = fmt.tprintf("%s %d CHART(S) LEFT OUT: THEIR OWN TIMING DIFFERED FROM THE HARDEST CHART'S.", done_line, notes.charts_left_out)
	if notes.length_patched do done_line = fmt.tprintf("%s LENGTH PATCHED: %s NOW READS AS 1:45.", done_line, minutes(notes.real_seconds))
	if notes.patch_failed do done_line = fmt.tprintf("%s ITS OGG COULDN'T BE LENGTH PATCHED.", done_line)
	switch {
	case notes.converted:
		say_from_worker(.Good, done_line, fmt.tprintf("MP3 CONVERTED TO OGG: %s AT %d KBPS.", megabytes(i64(notes.ogg_bytes)), notes.ogg_bitrate / 1000))
	case notes.shrunk:
		say_from_worker(.Good, done_line, fmt.tprintf("ITS OGG WAS OVER THE LIMIT: SHRUNK FROM %s TO %s AT %d KBPS.", megabytes(i64(notes.original_bytes)), megabytes(i64(notes.ogg_bytes)), notes.ogg_bitrate / 1000))
	case notes.missing > 0:
		say_from_worker(.Good, done_line, fmt.tprintf("%d PICTURE(S) THE CHART NAMES WERE NOT IN THE PACK.", notes.missing))
	case:
		say_from_worker(.Good, done_line)
	}
}

// Sizes are shown in decimal megabytes (1 MB = 1,000,000 bytes) everywhere, the audio limit included.
BYTES_PER_MB :: 1_000_000

megabytes :: proc(bytes: i64) -> string {
	return fmt.tprintf("%.1f MB", f64(bytes) / BYTES_PER_MB)
}

// 151.4 -> "2:31"
minutes :: proc(seconds: f64) -> string {
	whole := int(seconds)
	return fmt.tprintf("%d:%02d", whole / 60, whole % 60)
}

megabytes_decimal :: proc(bytes: int) -> string {
	return megabytes(i64(bytes))
}

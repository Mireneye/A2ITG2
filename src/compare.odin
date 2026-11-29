package a2itg2

/*
Comparing two charts: a song row's tag button tags it (SONGS or SYNC), and once two songs are tagged the
compare page opens over the page below: both songs' density graphs stacked on one time and speed scale,
then a table of their numbers side by side, the files' own timing numbers last. A third tag replaces the
older one. Tapping a lit tag with one song tagged untags it; with two tagged it opens the page again. The
page's CLEAR drops both tags, BACK only closes it.

Each song is analysed when it's tagged and the answer kept with the tag, so the two can come from different
packs or one from the stick: the worker can only read the pack that's open at the time.
*/

import "core:fmt"
import "core:strings"

Compare_Tag :: struct {
	key:     string, // heap: which row this is (compare_key_*)
	title:   string, // heap
	source:  string, // heap: the pack's name, or STICK
	stamp:   int,    // the analysis this tag waits for
	loading: bool,
	charts:  []Analysed_Chart,
	sync:    File_Sync,
	problem: string, // heap
	tab:     int,
}

Compare :: struct {
	tags:   [2]Compare_Tag, // the older first
	count:  int,
	open:   bool,
	scroll: int,
	stamp:  int,
}

// A pack song's key: the pack and the song's name (the pack's id changes when it's opened again).
compare_key_song :: proc(pack_name, song_name: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"P|", pack_name, "|", song_name}, allocator)
}

compare_key_stick :: proc(folder_id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"S|", folder_id}, allocator)
}

compare_tagged :: proc(key: string) -> bool {
	c := &state.compare
	for i in 0 ..< c.count do if c.tags[i].key == key do return true
	return false
}

@(private = "file")
tag_destroy :: proc(t: ^Compare_Tag) {
	delete(t.key)
	delete(t.title)
	delete(t.source)
	delete(t.problem)
	analysed_charts_destroy(t.charts)
	t^ = {}
}

// A tag button's tap. `job` names the song for the worker (its strings are the caller's clones, freed here
// when no job is sent).
compare_tag_tap :: proc(key, title, source: string, job: Analyse_Song) {
	c := &state.compare
	if compare_tagged(key) {
		delete(job.tree)
		delete(job.folder_id)
		if c.count == 2 {
			c.open, c.scroll = true, 0
		} else {
			compare_clear()
			say(.Good, "TAG TAKEN OFF")
		}
		request_draw()
		return
	}
	if c.count == 2 {
		tag_destroy(&c.tags[0])
		c.tags[0] = c.tags[1]
		c.tags[1] = {}
		c.count = 1
	}
	c.stamp += 1
	c.tags[c.count] = Compare_Tag{
		key     = strings.clone(key),
		title   = strings.clone(title),
		source  = strings.clone(source),
		stamp   = c.stamp,
		loading = true,
	}
	c.count += 1
	j := job
	j.stamp, j.compare = c.stamp, true
	worker_ask(j)
	if c.count == 2 {
		c.open, c.scroll = true, 0
	} else {
		say(.Good, fmt.tprintf("TAGGED %s.", strings.to_upper(title, context.temp_allocator)), "TAG ONE MORE TO COMPARE THEM.")
	}
	request_draw()
}

compare_answer :: proc(m: Song_Analysed) {
	c := &state.compare
	for i in 0 ..< c.count {
		t := &c.tags[i]
		if t.stamp != m.stamp || !t.loading do continue
		t.loading, t.charts, t.sync, t.problem = false, m.charts, m.sync, m.problem
		request_draw()
		return
	}
	analysed_charts_destroy(m.charts) // the tag was dropped meanwhile
	delete(m.problem)
}

// CLEAR: both tags off, the page closed.
compare_clear :: proc() {
	c := &state.compare
	for i in 0 ..< c.count do tag_destroy(&c.tags[i])
	stamp := c.stamp
	c^ = {stamp = stamp}
	request_draw()
}

close_compare_page :: proc() {
	state.compare.open = false
	request_draw()
}

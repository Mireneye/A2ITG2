# Design

## Goal

Browse StepMania packs, pick single songs, make them fit an ITG2 cabinet, and write them to the
cabinet's USB stick from the phone. Planned features beyond a plain copy:

1. Re-sync a song by an offset.
2. Optionally apply an .ogg patch so the cabinet plays songs longer than its stock limit.
3. Convert audio to fit the cabinet's file-size limit, with one slider for the target size in MB;
   the encoder finds the best quality that fits.

## Stack

- **Odin** for all app code, built with Odin's Android target (`-subtarget:android`, `odin bundle android`).
- **dr_mp3** (MP3 decoding, its frame decoder) and **libvorbis** (Ogg Vorbis encoding), C libraries called with
  `foreign import`. No GPL code: the licenses allow selling the app (notices in `THIRD_PARTY_NOTICES.md`).
- **TLS** copied from Weaving Mirage (`src/tls`, see `docs/VENDORED.md`); on Android the trusted roots come from
  `/apex/com.android.conscrypt/cacerts` or `/system/etc/security/cacerts`.
- **Deflate** copied from Folding Mirage (`src/inflate`), for unpacking songs from the zips.
- **Android's folder picker** for the USB stick, through `vendor:android/java`.

## Findings

**Single-song downloads work.** stepmaniaonline.net serves packs at `/download/pack/{id}/` and answers
HTTP range requests (206). Reading the zip's table of contents from the end and then only the bytes of
the wanted files works: one chart file from a 57.7 MB pack cost 73 KB of downloads. No Drive or
full-pack download needed.

**ZIP64 is required from the start.** Packs of 4 GB are common and the largest reach 12-15 GB. All sizes
and offsets are 64-bit; packs around 4 GB, where tools mix classic and ZIP64 records, are the case to test.

**Packs carry things to skip.** Background videos can dwarf the audio (21.9 MB `.avi` beside a 1.6 MB `.mp3`);
fetching single files means skipping them.

**MP3 to OGG must keep sync exactly as StepMania plays it.** StepMania 5 decodes MP3 with libmad
(`src/RageSoundReader_MP3.cpp`) and:

- trims nothing at the start: the decoder's 529-sample delay and the encoder's delay are all played;
- skips a "Xing" (VBR) info frame, but deliberately plays an "Info" (CBR) frame as 1152 samples of
  silence, to match DWI's decoder (BASS);
- plays frames it cannot decode at the start (e.g. after an MP3 was cut) as silence.

So the converter decodes the frames (dr_mp3, see below), follows those three rules, and encodes every sample
it outputs.
The OGG then lines up with the MP3 sample for sample and the chart's offset stays right without knowing
the encoder's delay. Vorbis adds no delay of its own. What remains is the known ~9 ms difference between
charts synced for PC and for ITG machines, which the offset feature covers.

**A song is its .sm chart and the files the chart names.** A song folder holds the chart (`.sm`;
StepMania 5 packs may also or only have `.ssc`, old ones `.dwi`), the audio (`.ogg`, or `.mp3` that the
cabinet can't play), and optionally a banner, background and CD title picture, a lyrics file (`.lrc`),
background or banner videos, and leftovers like `.old` backups. File names need not match the folder or
each other: the chart's `#MUSIC`, `#BANNER`, `#BACKGROUND`, `#CDTITLE` and `#LYRICSPATH` tags name them.
So copying a song means: read its `.sm`, copy it and the files it names that sit in the song folder,
leave out videos. ITG2 reads `.sm` only, so a song with only an `.ssc` gets an `.sm` made from it.

**The song page.** A song row's I button opens a page over SONGS or SYNC (BACK, the back gesture or a tab
closes it) with a tab per chart, hardest first. For the chosen chart: steps, peak notes per second, how much
is stream and how much of that is tech, the tech counts in the community's short names (XO crossovers, FS
footswitches, SS side switches, BR brackets, DS double steps, JA jacks, HS hold switches), a graph with a
bar per measure (height: steps per second; split into tech, jumps and holds, and plain steps), the stream
breakdown as players write it ("16 (4) 8", * marking a run where at least 25% of the steps are tech), and
the counts of jumps, hands, holds, rolls and mines.

Tech needs to know which foot hits which arrow, which a chart doesn't say. `src/chart/parity.odin` ports
SMEditor's answer (MIT; GPL ports elsewhere were not used): every placement of heels and toes on every row
is tried, each move costs (moving far fast, double stepping, facing backwards, spinning, ...), and the
cheapest path through the chart is the one a player would take. Where SMEditor gives up on a whole chart
(a row two feet can't cover in its model), we don't: such a row may take a pad's down and up as one foot's
bracket across the centre plate (how doubles players hit P1 DU + P2 DU), and a row still unplayable after
that (hands) is stepped over with the feet where they were. Charts SMEditor solves come out the same.

**Freeze walls.** Several holds down at once, one let go and pressed again on the same arrow straight away
while the others stay held (Anisakis's Challenge is the reference chart). `analysis.odin` counts each such
re-press: a hold, not a roll, starting on the arrow where the last hold ended at most 1/8 beat before, with
three or more holds down then, the new one included. Two holds handing over to each other is plain chaining
and doesn't count. The song page shows the count as FW in the tech line (`WALL_LABEL` in `screen.odin`, one
place to rename it) and a cyan strip under the graph's measures that have them; the compare table has a row.

**Comparing two songs.** For the same song found in several packs (or a pack's version against the stick's):
a song row's tag button (above I, left of play, on SONGS and SYNC) tags it, and the second tag opens the compare page
over the page below. Both songs' graphs are stacked on one time and speed scale (each measure as wide as it
lasts, so the two line up even when their BPMs are written differently), each with its own chart tabs, then
a table of A's and B's numbers with the bigger of each pair bright, then the files' own timing: offset, BPM,
BPM changes, stops, warps, bright where the two differ. Each song is analysed when it's tagged and the result
kept with the tag, because the worker can only read the pack open at the time: tags survive moving between
packs. A third tag replaces the older one; a lit tag untags (one tagged) or opens the page again (two
tagged); the page's CLEAR drops both, BACK keeps them (`src/compare.odin`). Tag and I share one column, each half the row's height
and 0.7 of the play square's width, their symbols dim until lit, so play leads and names keep most of the
width.

**A broken folder can still go.** A stick folder whose chart can't be read (no .sm, no #OFFSET, unreadable)
opens to "NO READABLE .SM CHART IN THIS FOLDER" and DELETE FOLDER: deleting works on the folder, not the
chart, so it doesn't wait for one.

**Lists glide.** A swipe that lets go while moving keeps the finger's speed (over its last 100 ms) and slows
to a stop, exponentially, covering speed x 0.35 s: a flick goes far, a slow drag stops under the finger. A
touch stops a glide (and opens nothing); a flick the same way adds to the speed left. All three lists do it
(`src/fling.odin`); the main loop wakes every frame only while one glides.

**Search in a pack.** The row above the song list narrows it as you type: a song stays when every typed word
is in its name or matches its details as the row writes them: `e7` (a singles Expert 7), `e7d` (doubles),
`7` (any chart rated 7; numbers above 30 are tempos); rows also show the hardest chart's steps as ITG counts them, `715ST`, `150bpm`, `doubles`, `singles`, `stick` (already on
it). X clears it, and opening another pack starts unfiltered, except a pack found by a song title search on
PACKS: that search carries over (and is dropped again if no song folder matches it). Artist and chart
author searches don't carry over, since SONGS doesn't search those. On PACKS, `sm5` finds the StepMania 5 packs.

**Starred packs.** Each pack row has a star at its right; tapping it stars or unstars the pack. The star
square beside the search buttons lists the starred packs by name, straight from the phone (no search, no
waiting on the site's pack list): each is kept with its name, size and song count in the private folder's
`starred.txt`. Starred packs show a lit star wherever they appear in search results too.

**An .ssc becomes the .sm StepMania 5 would save** (`src/chart/ssc.odin`). Opening an `.ssc` in SM5 and
saving it as `.sm` is the reference: the converter is a port of SM5's reader (MsdFile, SSCLoader), its rules
for timing segments (TimingData::AddSegment, TidyUpData), its note reader and writer (NoteDataUtil) and its
`.sm` writer (NotesWriterSM), numbers in 32-bit floats as SM5 prints them. Warps become negative stops,
delays become stops one row earlier, and the notes are rewritten measure by measure in the fewest lines. A
real pair (an `.ssc` and the `.sm` SM5 saved from it, in the git-ignored `tests/fixtures/ssc/`) must come out
byte for byte the same. One rule differs from SM5, at the user's call: an `.sm` has one timing for the
whole song, and SM5 writes the song's, leaving charts with their own timing out of sync. Here the hardest
chart's timing becomes the song's (Challenge, Hard, Medium, Easy, Beginner, Edit last; the higher meter on a
tie) and charts whose timing differs from it are left out, which the copy message reports. Radar values and
background changes are copied, not recomputed: StepMania and OpenITG both recompute them when they load a
song.

**Where songs go on the stick.** The cabinet makes an "In The Groove 2" folder on a stick the first time
it reads it; song folders go into its Songs folder. The app copies into whatever folder is picked, so
picking that Songs folder puts songs where the cabinet looks.

**Revisions matter for long songs.** Custom songs from the stick came with the r21 update; r23 cuts
every custom song at 120 seconds whether or not the .ogg is patched, so the .ogg length patch only helps
on r21 cabinets.

**Conversion as built.** MP3 frames are decoded by dr_mp3's frame decoder (minimp3's; public domain or MIT-0),
handed one frame at a time; finding the frames and StepMania's rules above stay in Odin (`mp3_decode.odin`),
following libmad's framing exactly (a frame expected at the start and after each frame, ID3 tags skipped on lost
sync, a frame found by searching kept only if another sync word follows), so dr_mp3's own frame search never
decides anything. A frame whose bit reservoir is missing gives no samples in dr_mp3 and silence in libmad: the
silence is added here. Until 2026-11-26 the app used libmad 0.15.1b itself (GPL); before it went, both decoded 15
files (the click tracks; LAME CBR 320 with an Info frame, VBR with a Xing frame, no tag, mono, MPEG-2 22 kHz,
MPEG-2.5 11 kHz, CRC, ID3v1, ID3v2, a file cut mid-stream, a 10 s dense file, a real 1:30 song) to the same
sample rate, channels and number of samples, every sample within 0.000002 at the same position (libmad is
fixed-point, dr_mp3 floating-point), in 0.35 s for dr_mp3 against 0.75 s for libmad on a PC. Not reproduced, as
dr_mp3 doesn't check them: a frame with a bad CRC (libmad silences it) or damaged Huffman data (libmad drops
it), both rare. Every decoded sample goes to libvorbis (StepMania's pinned commit) at an
average bitrate worked out from the limit and the song's length; if the file comes out over, the bitrate drops by
the overshoot and it is encoded again. Tests on click tracks (CBR with an Info frame, VBR with a Xing frame, no
frame) check the clicks land 1105 or 2257 samples late as StepMania plays them, and on the same sample in the Ogg,
with the same sample count. Below about 45 kbps libvorbis can't go: at the 4.8 MB default that is a 14-minute song.

**Shrinking Oggs, as built.** An Ogg over the audio limit is decoded with libvorbisfile (StepMania's own Ogg
decoder, from the same Vorbis source) through a port of StepMania's read loop (gaps filled with silence so later
audio stays in sync), then encoded again like a converted MP3. Only Oggs over the limit are touched, since
re-encoding lossy audio costs a little quality. Tests: clicks on the same samples and the same length after
shrinking (also read back by stb_vorbis), size limits met, and a length-patched Ogg keeps its whole song (the
sample count comes from decoding, not from the length the file states). For speed, libogg and libvorbis are built
with Xiph's own flags (-O3 -ffast-math), and an Ogg's stated length is trusted unless the file was length patched
(its last page states fewer samples than the page before), which saves decoding it once just to count.

**The length patch, as built.** ITG2 reads a song's length from the Ogg's last page: its granule position, a
sample count. The patch (as github.com/LHCGreg/itgoggpatch does it) sets that to 105 s worth of samples and
recomputes the page's checksum; nothing else in the file changes (12 bytes at most, same file size), and the
start of the song, so its sync, is untouched. Patched: every Ogg longer than 1:45 (itgoggpatch only takes songs
over 2:00, which would leave 1:45-2:00 songs reading their real length on the cabinet). Tests check the new
length with an independent reader (stb_vorbis), every page's checksum with an independent CRC, and that every
decoded sample up to the stated length is unchanged. Found along the way: a player that trusts the last page's
granule may drop that final block of audio (stb_vorbis: 576 samples, 13 ms) at the very end; the cabinet's
behaviour there is to be seen.

**Finding packs.** The site (github.com/concubidated/simfile-pack-search) has a small JSON API: `/api/packs`
lists every pack (id, name, song count, size, type, minimum StepMania version; 10,100 packs, 0.8 MB) and
`/api/search/?type=title|artist|credit&query=...` returns packs with matching songs (about 3 s). The app keeps the
pack list for a day and searches pack names on the phone; song, artist and author searches go to the site, since
there is no list of all songs to keep (and one would be far over a few MB).

**Stock cabinet limits** (from players, to be confirmed on the cabinet): about 50 songs per stick,
audio under 5 MB and in OGG, songs fading out around 105 s. A modded cabinet (Simply Love theme) may lift
the length limit.

**The cabinet wants charts on the music itself (cab offset 0).** Four songs the user finds perfect on their
cabinet (Doki Doki, 1001 Arabian Nights, Turii -Panta Rhei-, Angels Crying) were measured: their notes sit
-3.3, +2.9, +5.4 and +3.0 ms from the music's attacks, 2.0 ms on average, far inside the tightest judgement
window (about 21 ms). So no correction is added for this cabinet; a chart carrying the ~9 ms PC-to-ITG
difference will feel about 9 ms off on it.

**Measuring a chart's sync** (`src/audio/attacks.odin`, `src/audio/sync_match.odin`, `src/chart/`). The Ogg
that goes onto the stick is decoded as StepMania plays it, mixed to mono, and cut into 512-sample windows
every 64 samples (1.45 ms); the attack strength is each window's rise in log spectrum (spectral flux), less
its 220 ms average. Every shift of the notes within +-100 ms is scored by the average strength under the
notes; the best shift, refined between steps, is the measurement. The method reads attacks 2.9 ms early on a
known click track, which is added back. It is Unsure when the best shift barely stands out (best / average
under 2.5: the four songs score 6-23, a chart against another song's audio 1.4 at most) or a rival shift
20+ ms away comes within 85% of it. Every chart's notes in the .sm are used (taps, hold and roll heads).
On a PC it takes 0.6 s per song, decoding included; spacing windows half as far apart measured within
0.2 ms of this at twice the cost. The app only shows the result (a mark on the song, and the #OFFSET that
would fit): the sync is the user's to change. Tests: the click track measures 0 and +9 ms when moved; the
four songs (the user's own files in the git-ignored `tests/fixtures/sync/`, skipped when missing) measure
under 6 ms, and each chart against another song's audio comes out Unsure.

**Changing a song's sync (SYNC page).** Only the chart's `#OFFSET` changes; the audio is never touched, so
tempo changes and stops in the chart stay where they are. The page lists the song folders in the stick
folder; an opened song shows its `#OFFSET` and how far the notes have moved from the original. NOTES
EARLIER raises `#OFFSET` by the chosen step (0.1, 1, 10 or 100 ms), NOTES LATER lowers it; each change is
written to the stick at once (only the newest of quick taps, since the stick is slow) and fsynced. Four
decimals are written only when a tenth of a millisecond is used. Before a chart is first changed the whole
original `.sm` is kept in the app's private folder (`sync_backups/`, named by a hash of the stick folder and
the chart's document id); RESET writes it back and drops it. MEASURE reads the song's Ogg from the stick (a
few seconds over USB 1.1) and measures it as on copying; after nudges, the page shows what is left of the
measured difference. No cabinet-wide offset setting: the cab-perfect songs say this cabinet wants 0.

**The sync map (SYNC page).** MEASURE also measures the song in 4-measure stretches (`chart/sync_map.odin`)
and reads their shape: steady (in sync, or off by one amount), jumps (the audio itself steps, as in Clocks
(Trance Mix), whose body sits 12 ms before its intro and end), or drift (the BPM a little off). The panel
shows a strip, one block per stretch (green within 6 ms, orange where the notes are early, purple where
they're late, grey where it couldn't be read, a white tick where the fix puts a stop), what it reads, and
the fix: an `#OFFSET`; an `#OFFSET` and a stop at each jump; or a BPM and `#OFFSET` (one-BPM charts only).
APPLY writes it, behind the same backup as the nudges, so RESET undoes it. Choices, with why:
- Stretches are measured only 40 ms either side of the whole song's reading: a stream of 16ths fits the
  music one 16th off (107 ms at 140 BPM) nearly as well as on it, and a few measures can't tell the two
  apart. Real jumps are a few ms.
- Stops only ever positive: ITG2 plays those; negative stops (warps) aren't to be relied on there. So the
  steps are fitted as a staircase that only climbs (isotonic regression, weighted by notes); a fall in the
  music is pooled into the level next to it, left a little off rather than fixed with a warp. Steps under
  4 ms are noise; a stretch off on its own is noise too (Turii's last stretch reads +23 ms) and is left out.
- A jump's measure is found by trying each split between the two stretches and keeping the one where the
  music attacks hardest under the notes, each side at its level.
- Jumps only when the staircase misses by half the straight line's miss or less, else drift: a steady
  drift fits small steps nearly as well as a line.
- Measuring again after a nudge is needed before APPLY: the map is of the chart as it was measured.
- When the whole song reads Unsure, the stretches are followed instead (`SYNC_FOLLOW`): each looked for
  within half a 16th of the stretch before, the first within half a 16th of the chart. A drifting song has
  no single shift, and over steady 16ths (double bass, streams) the notes fit a 16th either way nearly as
  well, so a whole-song reading can't settle; stretch by stretch it can, and a drift shows as a slope
  instead of wrapping round a 16th. Reference: To Make the End of Battle, charted 127.52 BPM over music at
  127.37 (190 ms by the end, "occasionally falls into sync" in play); followed, the fix is BPM 127.364 and
  OFFSET 0.011, after which the whole song measures -3 ms (contrast 4.0). Tried first and dropped: the kick
  band alone (reads in-sync songs +27 to +48 ms, differently per song) and lining up the beat's accent
  pattern (a chart of even 16ths over even 16ths has none).
Backups stay on the phone (asked: the stick was offered and declined). The new `.sm` isn't written beside
the old and swapped in: a renamed file on the stick gets a new document id, and backups are keyed by it.
Instead the backup is written first, and a failed write says RESET puts the original back. Songs changed
here are listed in `sync_backups/edited.txt` and their rows say EDITED, before they're opened too.

**Rate mod copies (SYNC page).** The panel's bottom row has two buttons: the speed (tap to cycle 1.1X, 1.2X, 1.3X, 1.5X;
remembered as a setting) and COPY, which makes a new song
folder beside the open one, "<name> (1.2X)", with the audio played that much faster and pitch going up with
it (as OpenITG's rate mods sound), and the chart's timing scaled to match: BPMs times the speed; #OFFSET,
stops, the preview and #LASTSECONDHINT over it; the title says the speed (`chart/speed.odin`). A copy
rather than a change, so nothing needs a backup and both versions are in the song wheel. The audio
(`audio/speed.odin`): resampled through a windowed sinc (16 zero crossings, Blackman, cut at 95% of the new
Nyquist), streamed between the decoder and the encoder, then encoded to the audio limit as an MP3
conversion is; the length patch as on copying. Pitch-kept time stretching was weighed and left: it smears
attacks, which a rhythm game needs sharp. Checked: a 1 kHz tone at 1.2x comes out at 1.2 kHz at full
level; a 20 kHz tone, which 1.2x would fold to 20.1 kHz, is under -50 dB; every note of a 1.2x chart lands
within 0.003 ms of its old time over 1.2; Doki at 1.2x measures -2.6 ms against its -3.3 at 1x. Other chart
formats (.ssc, .dwi) stay behind; a copy that fails part way is taken off the stick again.

**Previews.** The button at a song's right on SONGS downloads its chart and audio and plays the audio from
the chart's `#SAMPLESTART`, the point the song wheel plays, until paused or the song ends. Decoding is the
app's own (as the cabinet plays it), reaching the preview point by decoding and dropping, so it starts on the
exact sample; a thread fills a 0.74 s ring that AAudio's callback plays from. The downloaded files stay in the
app's `preview_cache/` (60 MB at most, oldest dropped first), and copying a song takes them from there: the
preview is the download, the copy is the commit. The song pauses when the app leaves the screen.
SYNC rows have the same button: the song is read straight from the stick into memory and played; nothing is
copied anywhere.

**Metronome.** While a song plays on SYNC (SONGS previews are for listening), the app can click on every beat of its chart: the beats'
times come from `#BPMS` and `#STOPS` at `#OFFSET` 0 (`chart.metronome_ticks`, through the measure after the
last note), and the player subtracts the offset as it mixes, so on SYNC the clicks move with each nudge as it
is made, before the stick has it. Clicks are short tones (1 kHz, 1.5 kHz on each measure's first beat,
fading to 1/e in 12 ms, loudness set by SYNC's CLICKS row, 10-200%; the first version, 4 ms at half level, was lost under a loud mix), with the music
dipping to 35% under each click and back within its tail, placed by the song's own sample count in AAudio's
callback (`src/metronome`); music and clicks share one
stream, so the phone's output delay can't pull them apart. Clicks on the drums mean the chart is on the music.

**When #MUSIC names a file that isn't there.** StepMania and OpenITG (the open rebuild of the ITG2 engine,
`Song::TidyUpData`) then use the folder's audio: they list `.mp3`, `.ogg` and `.wav` files and take the first,
or the second when there are several and the first's name starts with "intro" (a KSF intro). So a song whose
chart names its audio wrongly still plays on the cabinet. The app does the same for copying, previews and the
SYNC page, with `.ogg` before `.mp3` (the cabinet plays only Ogg), and the copied chart's `#MUSIC` names the
file chosen, so the cabinet never has to guess.

**Zip file names.** A name is UTF-8 when its entry's UTF-8 flag (bit 11) is set, or when Info-ZIP's Unicode
path field (0x7075) carries a UTF-8 copy matching the stored name's CRC. Otherwise the zip format says CP437,
which old Windows zippers wrote (`²` is the byte 0xFD); such names are decoded to UTF-8, unless they already
read as valid UTF-8 (many tools write UTF-8 without the flag). Raw CP437 bytes would otherwise reach Android as
broken names, failing folder and file creation and comparisons with the chart's tags.

**Finding tags in a chart.** Charts are often not valid UTF-8 (a Latin-1 `²` is the single byte 0xB2).
Tags are found byte by byte in the chart itself, comparing only the ASCII tag letters without regard to case
(`chart.tag_value`, `chart.replace_tag_value`). An earlier version searched an upper-cased copy and used that
position in the original; upper-casing turns an invalid byte into the 3-byte U+FFFD, so every tag after such a
byte landed 2 bytes off: `#MUSIC` names were misread (songs reported as missing their audio) and rewritten
values were put in the wrong place (`#OFFSET:-0-0.201;`). Every chart change on the stick is now also read back
and compared with what was written.

**Assist tick (CLICKS: NOTES).** Besides BEATS, the metronome can click on every note (every chart's,
a jump once), StepMania's "assist tick". It tells a chart's own timing against the music even when the
chart's BPM is wrong, as in hand-placed charts (a made-up high BPM with notes on a 64th grid, like the
Chobits chart: 50% 64ths, 24% 32nds, just as notes dropped at random would fall), where beat clicks can
never sit on the music. Row text fits the 30-letter-wide screen: CLICKS label at most 11 letters, slim
- and +, a switch a fifth of the width for "NOTES".

**Managing the stick.** SYNC's top row shows how many song folders the stick folder has and the space left
(Android hands out files, not drives, so the free space is read with fstatvfs through any file on the stick).
DELETE sits inside an opened song's panel, never on a list row, and Android's own dialog asks first, naming
the song: open, DELETE, confirm, three deliberate taps. Deleting takes the folder with everything in it
(DocumentsContract.deleteDocument) and the app's backups of its charts. On SONGS, songs whose folder name is
on the stick (compared in lower case, with the characters FAT can't hold as Android replaces them) say
ON STICK; copying one again asks, then deletes the old copy before copying, where before it silently made
a second folder ("Song (1)").

**Song details on SONGS.** Each row's second line shows its chart's single difficulties (N S M H E: the cabinet's Novice, Easy, Medium, Hard,
Expert, with Easy as S so it doesn't clash with Expert, and their meters), how long the steps last and the tempo (`#DISPLAYBPM` when set, else the range of `#BPMS`), shortened
to fit: the novice chart goes first, then the wide gaps, then the tempo. Reading them means fetching each
song's `.sm`, a small range request each (a 50-song pack takes some 30 s in all), so these jobs wait in a lane
of their own and run only when no copy, preview or other job is waiting; the charts land in the preview cache,
so reopening a pack is instant. A song with only an `.ssc` shows what its converted `.sm` holds; one with
neither (`.dwi` and other formats) says so before anyone tries to copy it. Songs
already on the stick carry a small USB stick symbol before their name.

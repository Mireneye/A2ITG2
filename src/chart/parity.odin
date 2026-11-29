package chart

/*
Which foot hits which arrow, and the tech that follows from it (crossovers, footswitches, side switches,
brackets, jacks, double steps, hold switches).

A chart doesn't say which foot to use, so this guesses the way a player would: every way of placing the
feet on each row is tried, each step from one placement to the next gets a cost (moving far fast, double
stepping, facing backwards, spinning, ...), and the cheapest path through the whole chart is taken. The
tech is then read off that path, row by row.

Ported from SMEditor (MIT licence, see THIRD_PARTY_NOTICES.md): app/src/chart/stats/parity/ —
StageLayouts.ts, ParityCost.ts, ParityInternals.ts (rows, placements, the cheapest path) and
RowStatCalculator.ts (the tech), with SMEditor's weights. SMEditor works out a chart incrementally as it is
edited; here the whole chart is worked out at once, which gives the same path. Its sums are added in the
same order and its JavaScript quirks kept where they change a result (an empty starting placement counts as
no foot and as no arrow at once), so the counts agree with SMEditor's. Its error checks (unmarked double
steps, ambiguous steps) are left out: the app shows only the tech.
*/

import "core:math"

MAX_COLUMNS :: 8 // dance-double

Foot :: i8
FOOT_NONE :: Foot(0)
LEFT_HEEL :: Foot(1)
LEFT_TOE :: Foot(2)
RIGHT_HEEL :: Foot(3)
RIGHT_TOE :: Foot(4)
FOOT_UNSET :: Foot(-1) // the starting placement's columns: no foot, yet not equal to "no foot" either
FEET := [4]Foot{LEFT_HEEL, LEFT_TOE, RIGHT_HEEL, RIGHT_TOE}
OTHER_PART_OF_FOOT := [5]Foot{FOOT_NONE, LEFT_TOE, LEFT_HEEL, RIGHT_TOE, RIGHT_HEEL}

Tech :: enum u8 {
	Crossover,
	Footswitch,
	Sideswitch,
	Jack,
	Bracket,
	Doublestep,
	Holdswitch,
}
Tech_Set :: bit_set[Tech; u8]

// SMEditor's DEFAULT_WEIGHTS.
WEIGHT_DOUBLESTEP :: 750.0
WEIGHT_BRACKETJACK :: 60.0
WEIGHT_JACK :: 40.0
WEIGHT_JUMP :: 0.0
WEIGHT_SLOW_BRACKET :: 300.0
WEIGHT_TWISTED_FOOT :: 100000.0
WEIGHT_BRACKETTAP :: 400.0
WEIGHT_XO_BR :: 200.0
WEIGHT_HOLDSWITCH :: 55.0
WEIGHT_MINE :: 10000.0
WEIGHT_FOOTSWITCH :: 325.0
WEIGHT_MISSED_FOOTSWITCH :: 500.0
WEIGHT_FACING :: 3.0
WEIGHT_DISTANCE :: 6.0
WEIGHT_SPIN :: 3000.0
WEIGHT_SIDESWITCH :: 130.0
WEIGHT_CROWDED_BRACKET :: 0.0
WEIGHT_START_XO :: 10000.0

SLOW_BRACKET_THRESHOLD :: 0.15
SLOW_BRACKET_CAP :: 0.5
SLOW_FOOTSWITCH_THRESHOLD :: 0.2 // 8th notes at 150 BPM
SLOW_FOOTSWITCH_IGNORE :: 0.4
JACK_MAX_ELAPSED :: 0.125 // 16th notes at 120 BPM
SECOND_EPSILON :: 0.0005

Point :: struct {
	x, y: f64,
}

Stage :: struct {
	points:  [MAX_COLUMNS]Point,
	columns: int,
	side:    u16, // the left and right arrows, by column
}

// StageLayouts.ts: arrow positions (left -1, right +1; down -1, up +1).
stage_for :: proc(steps_type: string) -> (stage: Stage, ok: bool) {
	switch steps_type {
	case "dance-single":
		return {points = {{-1, 0}, {0, -1}, {0, 1}, {1, 0}, {}, {}, {}, {}}, columns = 4, side = 0b1001}, true
	case "dance-double":
		return {points = {{-2.5, 0}, {-1.5, -1}, {-1.5, 1}, {-0.5, 0}, {0.5, 0}, {1.5, -1}, {1.5, 1}, {2.5, 0}}, columns = 8, side = 0b1001_1001}, true
	}
	return {}, false
}

// One row of the chart: the moment one or more arrows are to be hit.
Parity_Row :: struct {
	notes:      u16, // columns with a note (taps, hold and roll starts, lifts)
	holds:      u16, // columns with a hold that started on an earlier row and still goes on
	hold_tails: u16, // columns whose hold ends on this row
	mines:      u16, // mines since the row before, up to this one
	fake_mines: u16,
	hold_start: [MAX_COLUMNS]f64, // the beat each of `holds` started on
	second:     f64,
	beat:       f64,
}

// What a chart's notes are, for the rows: column, beat, second, kind.
Parity_Note :: struct {
	beat, second: f64,
	hold:         f64, // length in beats for holds and rolls
	column:       int,
	roll:         bool,
	kind:         Note_Kind,
}

Note_Kind :: enum u8 {
	Tap,
	Hold, // and rolls
	Mine,
	Fake_Mine,
}

// ParityInternals.recalculateRows over the whole chart: notes into rows, with the holds going on and the
// mines before each. Notes sorted by beat, then column.
parity_rows :: proc(notes: []Parity_Note, allocator := context.allocator) -> []Parity_Row {
	rows := make([dynamic]Parity_Row, allocator)
	Hold :: struct {
		active:       bool,
		beat, second: f64,
		length:       f64,
	}
	active: [MAX_COLUMNS]Hold
	mines, fake_mines, next_mines, next_fake_mines: u16
	row_notes: u16
	have_row := false
	row_second, row_beat: f64

	push :: proc(rows: ^[dynamic]Parity_Row, active: [MAX_COLUMNS]Hold, row_notes, mines, fake_mines: u16, second, beat: f64) {
		row := Parity_Row{notes = row_notes, mines = mines, fake_mines = fake_mines, second = second, beat = beat}
		for h, c in active {
			if !h.active do continue
			if !(abs(h.second - second) < SECOND_EPSILON) && !(h.second > second) {
				row.holds |= 1 << uint(c)
				row.hold_start[c] = h.beat
			}
			if !(abs(h.beat + h.length - beat) > 0.0005) do row.hold_tails |= 1 << uint(c)
		}
		append(rows, row)
	}

	for note in notes {
		mask := u16(1) << uint(note.column)
		if note.kind == .Mine || note.kind == .Fake_Mine {
			same := have_row && abs(note.second - row_second) < SECOND_EPSILON
			switch {
			case same && note.kind == .Fake_Mine: next_fake_mines |= mask
			case same:                            next_mines |= mask
			case note.kind == .Fake_Mine:         fake_mines |= mask
			case:                                 mines |= mask
			}
			continue
		}
		if !have_row || !(abs(row_second - note.second) < SECOND_EPSILON) {
			if have_row do push(&rows, active, row_notes, next_mines, next_fake_mines, row_second, row_beat)
			have_row, row_second, row_beat = true, note.second, note.beat
			row_notes = 0
			next_mines, next_fake_mines = mines, fake_mines
			mines, fake_mines = 0, 0
			for &h in active {
				if h.active && math.round(note.beat * 48) > math.round((h.beat + h.length) * 48) do h = {}
			}
		}
		row_notes |= mask
		if note.kind == .Hold do active[note.column] = {active = true, beat = note.beat, second = note.second, length = note.hold}
	}
	if row_notes != 0 do push(&rows, active, row_notes, next_mines, next_fake_mines, row_second, row_beat)
	return rows[:]
}

// A placement of the feet after a row (ParityState).
Parity_State :: struct {
	action:       [MAX_COLUMNS]Foot, // the foot on each column hit on this row
	combined:     [MAX_COLUMNS]Foot, // where every foot part stands
	foot_columns: [5]i8,             // each foot part's column, -1 for none (index 0 unused)
	moved, held:  u8,                // bit per foot part
	front:        Foot,              // the foot further up the pad; -1 before any
}

@(private = "file")
has_foot :: proc(set: u8, foot: Foot) -> bool {
	return set & (1 << uint(foot)) != 0
}

@(private = "file")
start_state :: proc() -> Parity_State {
	s: Parity_State
	for &c in s.combined do c = FOOT_UNSET
	for &c in s.action do c = FOOT_UNSET
	for &c in s.foot_columns do c = -1
	s.front = -1
	return s
}

@(private = "file")
combined_at :: proc(s: Parity_State, column: i8) -> Foot {
	return FOOT_UNSET if column < 0 else s.combined[column] // reading past an array is JavaScript's undefined
}

// ParityInternals.initResultState.
@(private = "file")
result_state :: proc(stage: Stage, initial: Parity_State, row: Parity_Row, action: [MAX_COLUMNS]Foot) -> Parity_State {
	r: Parity_State
	r.action = action
	for &c in r.foot_columns do c = -1
	for i in 0 ..< MAX_COLUMNS do r.combined[i] = FOOT_UNSET if i >= stage.columns else FOOT_NONE
	for i in 0 ..< stage.columns {
		foot := action[i]
		if foot == FOOT_NONE do continue
		r.foot_columns[foot] = i8(i)
		r.combined[i] = foot
		held := row.holds & (1 << uint(i)) != 0
		if !held || initial.combined[i] != foot do r.moved |= 1 << uint(foot)
		if held do r.held |= 1 << uint(foot)
	}
	keep_foot :: proc(r: ^Parity_State, initial: Parity_State, heel, toe: Foot) {
		if r.foot_columns[heel] != -1 do return
		r.foot_columns[heel] = initial.foot_columns[heel]
		r.foot_columns[toe] = initial.foot_columns[toe]
		if c := r.foot_columns[heel]; c >= 0 && r.combined[c] == FOOT_NONE do r.combined[c] = heel
		if c := r.foot_columns[toe]; c >= 0 && r.combined[c] == FOOT_NONE do r.combined[c] = toe
	}
	keep_foot(&r, initial, LEFT_HEEL, LEFT_TOE)
	keep_foot(&r, initial, RIGHT_HEEL, RIGHT_TOE)
	left := average_point(stage, r.foot_columns[LEFT_HEEL], r.foot_columns[LEFT_TOE])
	right := average_point(stage, r.foot_columns[RIGHT_HEEL], r.foot_columns[RIGHT_TOE])
	switch {
	case left.y > right.y: r.front = LEFT_HEEL
	case right.y > left.y: r.front = RIGHT_HEEL
	case:                  r.front = initial.front
	}
	return r
}

@(private = "file")
average_point :: proc(stage: Stage, a, b: i8) -> Point {
	if a == -1 && b == -1 do return {}
	if a == -1 do return stage.points[b]
	if b == -1 do return stage.points[a]
	return {(stage.points[a].x + stage.points[b].x) / 2, (stage.points[a].y + stage.points[b].y) / 2}
}

@(private = "file")
distance_sq :: proc(p, q: Point) -> f64 {
	return (p.y - q.y) * (p.y - q.y) + (p.x - q.x) * (p.x - q.x)
}

// ParityInternals.generateActions: every way to put feet on the row's notes and holds, a foot part at most
// once, a toe only with its heel, a heel and toe only on neighbouring arrows. In SMEditor's order.
// With `stretch` (our addition, only for a row nothing else can play) a heel and toe may also take a pad's
// down and up, across the centre plate: how doubles players hit such rows.
@(private = "file")
row_actions :: proc(stage: Stage, row: Parity_Row, actions: ^[dynamic][MAX_COLUMNS]Foot, stretch := false) {
	clear(actions)
	columns: [MAX_COLUMNS]Foot
	generate :: proc(stage: Stage, row: Parity_Row, columns: [MAX_COLUMNS]Foot, column: int, actions: ^[dynamic][MAX_COLUMNS]Foot, stretch: bool) {
		if column >= stage.columns {
			at := [5]int{-1, -1, -1, -1, -1}
			for f, i in columns do if f != FOOT_NONE do at[f] = i
			if (at[LEFT_HEEL] == -1 && at[LEFT_TOE] != -1) || (at[RIGHT_HEEL] == -1 && at[RIGHT_TOE] != -1) do return
			if at[LEFT_HEEL] != -1 && at[LEFT_TOE] != -1 && !reachable(stage, at[LEFT_HEEL], at[LEFT_TOE], stretch) do return
			if at[RIGHT_HEEL] != -1 && at[RIGHT_TOE] != -1 && !reachable(stage, at[RIGHT_HEEL], at[RIGHT_TOE], stretch) do return
			append(actions, columns)
			return
		}
		if (row.notes | row.holds) & (1 << uint(column)) != 0 {
			for foot in FEET {
				used := false
				for f in columns do if f == foot do used = true
				if used do continue
				next := columns
				next[column] = foot
				generate(stage, row, next, column + 1, actions, stretch)
			}
			return
		}
		generate(stage, row, columns, column + 1, actions, stretch)
	}
	generate(stage, row, columns, 0, actions, stretch)
}

// Whether one foot's heel and toe can take these two arrows: neighbours always (SMEditor's rule); a pad's
// down and up (same x, two panels apart) only when stretching.
@(private = "file")
reachable :: proc(stage: Stage, heel, toe: int, stretch: bool) -> bool {
	STRETCH_REACH_SQ :: 4.0
	p, q := stage.points[heel], stage.points[toe]
	d := distance_sq(p, q)
	return d <= 2 || (stretch && p.x == q.x && d <= STRETCH_REACH_SQ)
}

// StageLayout.getPlacementData.
Placement :: struct {
	previous_left, previous_right, left, right: Point,
	moved_left, moved_right:                    bool,
	left_bracket, right_bracket:                bool,
	previous_jumped, jumped:                    bool,
	left_jack, right_jack:                      bool,
	left_doublestep, right_doublestep:          bool,
}

@(private = "file")
placement :: proc(stage: Stage, initial, result: Parity_State, last_row: Maybe(Parity_Row), row: Parity_Row) -> (p: Placement) {
	previous_non_held, non_held: [5]bool
	for i in 0 ..< stage.columns {
		if last, has_last := last_row.?; has_last && last.holds & (1 << uint(i)) == 0 && initial.action[i] != FOOT_NONE {
			if initial.action[i] > 0 do previous_non_held[initial.action[i]] = true
		}
		if row.holds & (1 << uint(i)) == 0 && result.action[i] != FOOT_NONE do non_held[result.action[i]] = true
	}
	previous_moved_left := previous_non_held[LEFT_HEEL] || previous_non_held[LEFT_TOE]
	previous_moved_right := previous_non_held[RIGHT_HEEL] || previous_non_held[RIGHT_TOE]
	p.moved_left = non_held[LEFT_HEEL] || non_held[LEFT_TOE]
	p.moved_right = non_held[RIGHT_HEEL] || non_held[RIGHT_TOE]
	p.left_bracket = non_held[LEFT_HEEL] && non_held[LEFT_TOE]
	p.right_bracket = non_held[RIGHT_HEEL] && non_held[RIGHT_TOE]
	p.previous_jumped = previous_non_held[LEFT_HEEL] && previous_non_held[RIGHT_HEEL]
	p.jumped = non_held[LEFT_HEEL] && non_held[RIGHT_HEEL]
	overlap :: proc(old_heel, old_toe, new_heel, new_toe: i8) -> bool {
		if old_heel != -1 && (old_heel == new_heel || old_heel == new_toe) do return true
		if old_toe != -1 && (old_toe == new_heel || old_toe == new_toe) do return true
		return false
	}
	ic, rc := initial.foot_columns, result.foot_columns
	p.left_jack = !p.jumped && overlap(ic[LEFT_HEEL], ic[LEFT_TOE], rc[LEFT_HEEL], rc[LEFT_TOE]) && previous_moved_left && p.moved_left
	p.right_jack = !p.jumped && overlap(ic[RIGHT_HEEL], ic[RIGHT_TOE], rc[RIGHT_HEEL], rc[RIGHT_TOE]) && previous_moved_right && p.moved_right
	p.left_doublestep = previous_moved_left && p.moved_left && !p.jumped && !p.left_jack && !p.previous_jumped
	p.right_doublestep = previous_moved_right && p.moved_right && !p.jumped && !p.right_jack && !p.previous_jumped
	p.previous_left = average_point(stage, ic[LEFT_HEEL], ic[LEFT_TOE])
	p.previous_right = average_point(stage, ic[RIGHT_HEEL], ic[RIGHT_TOE])
	p.left = average_point(stage, rc[LEFT_HEEL], rc[LEFT_TOE])
	p.right = average_point(stage, rc[RIGHT_HEEL], rc[RIGHT_TOE])
	return
}

@(private = "file")
player_angle :: proc(left, right: Point) -> f64 {
	x1, y1 := right.x - left.x, right.y - left.y
	return math.atan2(x1 * 0 - y1 * 1, x1 * 1 + y1 * 0)
}

@(private = "file")
bit :: proc(mask: u16, column: i8) -> bool {
	return column >= 0 && mask & (1 << uint(column)) != 0
}

// ParityCostCalculator.getActionCost: the cost of going from `initial` to `result` on rows[index], summed in
// SMEditor's order.
@(private = "file")
action_cost :: proc(stage: Stage, initial, result: Parity_State, rows: []Parity_Row, index: int, initial_second: f64) -> f64 {
	row := rows[index]
	last_row: Maybe(Parity_Row) = rows[index - 1] if index > 0 else nil
	elapsed := row.second - initial_second
	if index == 0 do elapsed = 0.1
	d := placement(stage, initial, result, last_row, row)
	total := 0.0

	// MINE
	mine := 0.0
	for i in 0 ..< stage.columns do if result.combined[i] != FOOT_NONE && bit(row.mines, i8(i)) {
		mine = WEIGHT_MINE
		break
	}
	total += mine

	// HOLDSWITCH
	hold_switch := 0.0
	for c in 0 ..< stage.columns {
		if row.holds & (1 << uint(c)) == 0 do continue
		if row.hold_start[c] < row_beat_of(rows, index - 1) do continue
		initial_foot, result_foot := initial.combined[c], result.combined[c]
		if initial_foot != result_foot && initial_foot != OTHER_PART_OF_FOOT[result_foot] {
			if initial_foot < 0 do continue // past the array in SMEditor too; never with a hold on the first row
			column := result.foot_columns[initial_foot]
			hold_switch += WEIGHT_HOLDSWITCH * (1 if column == -1 else math.sqrt(distance_sq(stage.points[c], stage.points[column])))
		}
	}
	total += hold_switch

	// BRACKETTAP
	bracket_tap := 0.0
	bracket_hold :: proc(initial, result: Parity_State, heel, toe: Foot, elapsed: f64) -> f64 {
		if result.foot_columns[heel] == -1 || result.foot_columns[toe] == -1 do return 0
		jack_penalty := 1.0
		if has_foot(initial.moved, heel) || has_foot(initial.moved, toe) do jack_penalty = 1 / elapsed
		if has_foot(result.held, heel) != has_foot(result.held, toe) do return WEIGHT_BRACKETTAP * jack_penalty
		return 0
	}
	bracket_tap += bracket_hold(initial, result, LEFT_HEEL, LEFT_TOE, elapsed)
	bracket_tap += bracket_hold(initial, result, RIGHT_HEEL, RIGHT_TOE, elapsed)
	total += bracket_tap

	// OTHER: don't start crossed over
	total += WEIGHT_START_XO if d.right.x < d.left.x && index == 0 else 0

	// BRACKETJACK
	total += WEIGHT_BRACKETJACK if !d.jumped && ((d.left_jack && d.left_bracket) || (d.right_jack && d.right_bracket)) else 0

	// XO_BR
	crossed := d.right.x < d.left.x
	xo_br := 0.0
	if d.left_bracket && crossed do xo_br += WEIGHT_XO_BR
	if d.right_bracket && crossed do xo_br += WEIGHT_XO_BR
	total += xo_br

	// DOUBLESTEP
	total += doublestep_cost(stage, d, initial, rows, index, elapsed)

	// JUMP
	total += WEIGHT_JUMP / elapsed if d.jumped else 0

	// SLOW_BRACKET
	if elapsed > SLOW_BRACKET_THRESHOLD && (d.left_bracket || d.right_bracket) && !d.jumped {
		total += min(SLOW_BRACKET_CAP, elapsed - SLOW_BRACKET_THRESHOLD) * WEIGHT_SLOW_BRACKET
	}

	// TWISTED_FOOT
	rc := result.foot_columns
	right_backwards := rc[RIGHT_HEEL] != -1 && rc[RIGHT_TOE] != -1 && stage.points[rc[RIGHT_TOE]].y < stage.points[rc[RIGHT_HEEL]].y
	left_backwards := rc[LEFT_HEEL] != -1 && rc[LEFT_TOE] != -1 && stage.points[rc[LEFT_TOE]].y < stage.points[rc[LEFT_HEEL]].y
	total += WEIGHT_TWISTED_FOOT if right_backwards || left_backwards else 0

	// FACING: facing backwards costs, more the further back
	facing := 0.0
	{
		dx := d.right.x - d.left.x
		dy := d.right.y - d.left.y
		distance := math.sqrt(dx * dx + dy * dy)
		if distance != 0 { // 0/0 is NaN in SMEditor, and a NaN penalty adds nothing
			dx /= distance
			penalty := math.pow(-min(dx, 0), 7.2) * 200
			if penalty > 0 do facing += penalty * WEIGHT_FACING
		}
	}
	total += facing

	// SPIN
	spin := 0.0
	{
		previous_angle := player_angle(d.previous_left, d.previous_right)
		angle := player_angle(d.left, d.right)
		if !(abs(angle) < math.PI / 2 || abs(previous_angle) < math.PI / 2) {
			if angle < 0 do angle += math.PI * 2
			if previous_angle < 0 do previous_angle += math.PI * 2
			if angle != previous_angle {
				if ((previous_angle <= math.PI && angle >= math.PI) || (previous_angle >= math.PI && angle <= math.PI)) && initial.front != result.front {
					spin += WEIGHT_SPIN
				}
			}
		}
	}
	total += spin

	// FOOTSWITCH: slow footswitches cost, unless a mine is near
	footswitch := 0.0
	if !(elapsed < SLOW_FOOTSWITCH_THRESHOLD || elapsed >= SLOW_FOOTSWITCH_IGNORE) && !d.jumped && row.mines == 0 && row.fake_mines == 0 {
		for foot in FEET {
			if !has_foot(result.moved, foot) do continue
			column := result.foot_columns[foot]
			before := combined_at(initial, column)
			if before == FOOT_NONE do continue
			if before == foot || before == OTHER_PART_OF_FOOT[foot] do continue
			footswitch += ((elapsed - SLOW_FOOTSWITCH_THRESHOLD) / elapsed) * WEIGHT_FOOTSWITCH
		}
	}
	total += footswitch

	// SIDESWITCH
	sideswitch := 0.0
	if !d.jumped {
		for c in 0 ..< stage.columns {
			if stage.side & (1 << uint(c)) == 0 do continue
			if result.action[c] == FOOT_NONE do continue
			if initial.combined[c] == FOOT_NONE do continue
			if initial.combined[c] == result.action[c] || initial.combined[c] == OTHER_PART_OF_FOOT[result.action[c]] do continue
			sideswitch += WEIGHT_SIDESWITCH
		}
	}
	total += sideswitch

	// MISSED_FOOTSWITCH
	total += WEIGHT_MISSED_FOOTSWITCH if (d.left_jack || d.right_jack) && (row.mines != 0 || row.fake_mines != 0) else 0

	// JACK: fast jacks cost
	total += (1 / elapsed - 1 / JACK_MAX_ELAPSED) * WEIGHT_JACK if elapsed < JACK_MAX_ELAPSED && (d.left_jack || d.right_jack) && !d.previous_jumped else 0

	// DISTANCE: moving a foot far in little time
	distance := 0.0
	{
		time := elapsed // SMEditor changes it for the left foot and keeps the change for the right
		for foot in ([2]Foot{LEFT_HEEL, RIGHT_HEEL}) {
			if !has_foot(result.moved, foot) do continue
			from := d.previous_left if foot == LEFT_HEEL else d.previous_right
			to := d.left if foot == LEFT_HEEL else d.right
			bracketing := d.left_bracket if foot == LEFT_HEEL else d.right_bracket
			if bracketing {
				initial_heel, initial_toe := initial.foot_columns[foot], initial.foot_columns[OTHER_PART_OF_FOOT[foot]]
				result_heel := result.foot_columns[foot]
				result_toe := result.foot_columns[OTHER_PART_OF_FOOT[foot]]
				if result_toe == -1 do result_toe = result_heel
				if initial_heel != -1 && (initial_heel == result_heel || initial_heel == result_toe) do continue
				if initial_toe != -1 && (initial_toe == result_heel || initial_toe == result_toe) do continue
			}
			if d.previous_jumped && !d.jumped && time < 0.25 do time = math.pow(time, 1.5)
			distance += (math.sqrt(distance_sq(from, to)) * WEIGHT_DISTANCE) / time
		}
	}
	total += distance

	// CROWDED_BRACKET (weight 0)
	total += 0
	return total
}

@(private = "file")
row_beat_of :: proc(rows: []Parity_Row, index: int) -> f64 {
	return -1 if index < 0 else rows[index].beat
}

@(private = "file")
doublestep_cost :: proc(stage: Stage, d: Placement, initial: Parity_State, rows: []Parity_Row, index: int, elapsed: f64) -> f64 {
	if !(d.left_doublestep || d.right_doublestep) do return 0
	last, row := rows[index - 1], rows[index]
	for i in 0 ..< stage.columns {
		b := u16(1) << uint(i)
		if (last.holds & b != 0 && last.hold_tails & b == 0) || row.holds & b != 0 do return 0
	}
	hits_mine :: proc(row: Parity_Row, initial: Parity_State, heel, toe: Foot) -> bool {
		c1, c2 := initial.foot_columns[heel], initial.foot_columns[toe]
		return bit(row.mines, c1) || bit(row.fake_mines, c1) || bit(row.mines, c2) || bit(row.fake_mines, c2)
	}
	if d.left_doublestep && hits_mine(row, initial, LEFT_HEEL, LEFT_TOE) do return 0
	if d.right_doublestep && hits_mine(row, initial, RIGHT_HEEL, RIGHT_TOE) do return 0
	return WEIGHT_DOUBLESTEP / clamp(elapsed * 4, 0.3, 1)
}

// The cheapest placements through the chart (computeBestPath), then each row's tech (calculateRowStats).
// One entry per row; the first row has none, as in SMEditor.
parity_tech :: proc(stage: Stage, rows: []Parity_Row, allocator := context.allocator) -> []Tech_Set {
	tech := make([]Tech_Set, len(rows), allocator)
	if len(rows) == 0 do return tech
	context.allocator = context.temp_allocator

	Node :: struct {
		state:  Parity_State,
		cost:   f64,
		parent: int, // index in the previous row's nodes
	}
	layers := make([][dynamic]Node, len(rows))
	actions := make([dynamic][MAX_COLUMNS]Foot)
	start := Node{state = start_state(), parent = -1}
	for r in 0 ..< len(rows) {
		row_actions(stage, rows[r], &actions)
		// A row no neighbouring placement can play: try the down-up stretch bracket (our addition).
		if len(actions) == 0 do row_actions(stage, rows[r], &actions, stretch = true)
		index := make(map[Parity_State]int)
		parents := layers[r - 1][:] if r > 0 else []Node{start}
		parent_second := rows[r - 1].second if r > 0 else -1
		for parent, p in parents {
			for action in actions {
				state := result_state(stage, parent.state, rows[r], action)
				cost := parent.cost + action_cost(stage, parent.state, state, rows, r, parent_second)
				if at, seen := index[state]; seen {
					if cost < layers[r][at].cost do layers[r][at].cost, layers[r][at].parent = cost, p
				} else {
					index[state] = len(layers[r])
					append(&layers[r], Node{state = state, cost = cost, parent = p})
				}
			}
		}
		// Still nothing (more arrows and holds than heels and toes: hands). SMEditor gives up on the chart
		// here; we step over the row instead, feet staying where they were, so the rest still gets its tech.
		// The analysis counts the row under hands.
		if len(layers[r]) == 0 {
			for parent, p in parents do append(&layers[r], Node{state = parent.state, cost = parent.cost, parent = p})
		}
	}
	// The end: the first cheapest node of the last row.
	best := 0
	for n, i in layers[len(rows) - 1] do if n.cost < layers[len(rows) - 1][best].cost do best = i
	path := make([]Parity_State, len(rows))
	for r := len(rows) - 1; r >= 0; r -= 1 {
		path[r] = layers[r][best].state
		best = layers[r][best].parent
	}

	for i in 0 ..< len(rows) - 1 {
		initial, current := path[i], path[i + 1]
		initial_row, current_row := rows[i], rows[i + 1]
		d := placement(stage, initial, current, initial_row, current_row)
		techs: Tech_Set
		for c in 0 ..< stage.columns {
			if current_row.holds & (1 << uint(c)) == 0 do continue
			if current_row.hold_start[c] < initial_row.beat do continue
			a, b := initial.combined[c], current.combined[c]
			if a != b && a != OTHER_PART_OF_FOOT[b] {
				techs += {.Holdswitch}
				break
			}
		}
		if .Holdswitch not_in techs && !d.jumped {
			if d.left_doublestep || d.right_doublestep do techs += {.Doublestep}
			for foot in FEET {
				if !has_foot(current.moved, foot) do continue
				column := current.foot_columns[foot]
				before := combined_at(initial, column)
				if before == FOOT_NONE do continue
				if before == foot || before == OTHER_PART_OF_FOOT[foot] do continue
				techs += Tech_Set{.Sideswitch} if bit(stage.side, column) else Tech_Set{.Footswitch}
				break
			}
		}
		if d.left_bracket || d.right_bracket do techs += {.Bracket}
		if (d.left_jack || d.right_jack) && !d.previous_jumped && .Bracket not_in techs do techs += {.Jack}
		if d.right.x < d.left.x do techs += {.Crossover}
		tech[i + 1] = techs
	}
	return tech
}

extends RefCounted

## Compact sender-index table lifecycle (issue #600). The rules come from
## signal-fish-server `docs/protocol.md` "Compact game data" and the C# and
## Rust SDK tables.

const Table = preload("res://addons/signal_fish/protocol/sf_sender_index_table.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const PLAYER_A := "10000000-0000-0000-0000-000000000001"
const PLAYER_B := "10000000-0000-0000-0000-000000000002"
const PLAYER_C := "10000000-0000-0000-0000-000000000003"

var _failures: Array[String] = []
var _test_done := false


func _done() -> void:
	_test_done = true


static func run() -> Array[String]:
	var tests := new()
	tests.run_all()
	return tests._failures


func run_all() -> void:
	var cases: Array[Callable] = [
		_test_snapshot_replaces_the_table,
		_test_snapshot_validation,
		_test_joins_add_and_never_reuse_an_index,
		_test_reconnect_validation,
		_test_reconnect_supersedes_until_the_new_index_speaks,
		_test_departed_index_stays_until_frames_cover_final_seq,
		_test_final_seq_zero_and_missing_watermarks_retire_at_once,
		_test_gaps_cover_the_departed_tail,
		_test_a_frame_never_covers_the_hole_before_it,
		_test_frames_past_a_hole_merge_into_one_range,
		_test_a_bridging_range_merges_both_neighbors,
		_test_a_retirement_that_drops_siblings_keeps_the_report_going,
		_test_coverage_keeps_64_bit_ranges,
		_test_pending_ranges_are_kept_up_to_the_bound,
		_test_a_report_past_the_range_bound_is_refused,
		_test_a_seq_of_two_to_the_63_or_more_is_refused,
		_test_frame_past_final_seq_is_refused,
		_test_superseded_entries_leave_with_their_player,
		_test_addressed_frames_do_not_advance_coverage,
		_test_table_is_bounded_at_512,
		_test_unknown_index_is_a_violation,
		_test_clear_empties_the_table,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_snapshot_replaces_the_table() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3), _player(PLAYER_B, 1, 0, 4)]))
	_assert_sender(table, 3, PLAYER_A, "first snapshot index 3")
	table.replace(_players([_player(PLAYER_B, 2, 0, 5)]))
	_assert_unknown(table, 3, "replaced index 3")
	_assert_unknown(table, 4, "replaced index 4")
	_assert_sender(table, 5, PLAYER_B, "second snapshot index 5")
	_assert_equal(1, table.size(), "snapshot table size")
	_done()


func _test_snapshot_validation() -> void:
	var valid := _players([_player(PLAYER_A, 1, 0, 0), _player(PLAYER_B, 1, 0, 4294967295.0)])
	_assert_equal("", Table.snapshot_error("RoomJoined", valid), "valid snapshot")
	var missing := _players([_player(PLAYER_A, 1, 0, null)])
	_assert_contains(
		Table.snapshot_error("RoomJoined", missing),
		"lifecycle violation: compact RoomJoined player %s omitted its sender_index" % PLAYER_A,
		"missing index"
	)
	for bad: Variant in [-1, 4294967296.0, 1.5, "3", true]:
		var players := _players([_player(PLAYER_A, 1, 0, bad)])
		_assert_contains(
			Table.snapshot_error("Reconnected", players), "not u32", "index %s" % str(bad)
		)
	var duplicate := _players([_player(PLAYER_A, 1, 0, 3), _player(PLAYER_B, 1, 0, 3.0)])
	_assert_equal(
		"lifecycle violation: compact SpectatorJoined assigns sender_index 3 to more than one player",
		Table.snapshot_error("SpectatorJoined", duplicate),
		"duplicate index"
	)
	_done()


func _test_joins_add_and_never_reuse_an_index() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 0)]))
	var joined := _joined(PLAYER_B, 1, 0, 1)
	_assert_equal("", table.join_error(joined), "fresh index joins")
	table.join(joined)
	_assert_sender(table, 1, PLAYER_B, "joined index")
	_assert_equal("", table.join_error(joined), "a repeated announcement is valid")
	table.join(joined)
	_assert_equal(2, table.size(), "a repeated announcement adds nothing")
	_assert_equal(
		"lifecycle violation: compact sender_index 1 already names another incarnation",
		table.join_error(_joined(PLAYER_C, 1, 0, 1)),
		"another player on a used index"
	)
	_assert_contains(
		table.join_error(_joined(PLAYER_B, 2, 0, 1)),
		"already names another incarnation",
		"a newer epoch on a used index"
	)
	_assert_contains(
		table.join_error(_joined(PLAYER_C, 1, 0, null)),
		"compact PlayerJoined player %s omitted its sender_index" % PLAYER_C,
		"join without an index"
	)
	_done()


func _test_reconnect_validation() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3), _player(PLAYER_B, 1, 0, 4)]))
	_assert_contains(
		table.reconnect_error({"player_id": PLAYER_A, "epoch": 2}),
		"compact PlayerReconnected player %s omitted its sender_index" % PLAYER_A,
		"reconnect without an index"
	)
	var mismatch := _reconnect(PLAYER_A, 2, 7)
	mismatch["player"] = _player(PLAYER_A, 2, 0, 8)
	_assert_equal(
		(
			(
				"lifecycle violation: compact PlayerReconnected for %s carries sender_index 7"
				+ " but its player snapshot carries 8"
			)
			% PLAYER_A
		),
		table.reconnect_error(mismatch),
		"snapshot index mismatch"
	)
	var absent := _reconnect(PLAYER_A, 2, 7)
	absent["player"] = _player(PLAYER_A, 2, 0, null)
	_assert_contains(table.reconnect_error(absent), "snapshot carries None", "snapshot without")
	var matching := _reconnect(PLAYER_A, 2, 7)
	matching["player"] = _player(PLAYER_A, 2, 0, 7.0)
	_assert_equal("", table.reconnect_error(matching), "matching snapshot index")
	_assert_contains(
		table.reconnect_error(_reconnect(PLAYER_A, 2, 4)),
		"already names another incarnation",
		"reconnect onto another player's index"
	)
	_done()


func _test_reconnect_supersedes_until_the_new_index_speaks() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 4, 3), _player(PLAYER_B, 1, 0, 4)]))
	table.reconnect(_reconnect(PLAYER_A, 2, 7))
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(3), "old index superseded")
	_assert_equal(Table.Status.LIVE, table.status_of(7), "new index live")
	_assert_equal(7, table.live_index_of(PLAYER_A), "addressed sends use the new index")
	# The old incarnation's queued data keeps its old index.
	_assert_sender(table, 3, PLAYER_A, "old index drains old data", 5)
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(3), "draining keeps the old index")
	_assert_sender(table, 7, PLAYER_A, "first frame from the new index", 1)
	_assert_equal(-1, table.status_of(3), "the new index retires the old one")
	_assert_unknown(table, 3, "retired old index")
	_assert_sender(table, 4, PLAYER_B, "other players keep their index")
	_done()


func _test_departed_index_stays_until_frames_cover_final_seq() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 10, 3)]))
	table.leave(_left(PLAYER_A, 1, 12.0))
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "departed index kept")
	_assert_sender(table, 3, PLAYER_A, "seq 11 still drains", 11)
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "seq 11 leaves the tail open")
	_assert_sender(table, 3, PLAYER_A, "the final_seq frame is delivered", 12)
	_assert_equal(-1, table.status_of(3), "the final_seq frame retires the index")
	_assert_unknown(table, 3, "retired departed index")
	_done()


func _test_final_seq_zero_and_missing_watermarks_retire_at_once() -> void:
	var table := Table.new()
	(
		table
		. replace(
			_players(
				[
					_player(PLAYER_A, 1, 0, 3),
					_player(PLAYER_B, 1, 0, 4),
					_player(PLAYER_C, 1, 9, 5),
				]
			)
		)
	)
	table.leave(_left(PLAYER_A, 1, 0))
	_assert_equal(-1, table.status_of(3), "final_seq 0 retires at once")
	table.leave({"player_id": PLAYER_B, "final_seq": 4})
	_assert_equal(Table.Status.LIVE, table.status_of(4), "no epoch names no incarnation")
	table.leave(_left(PLAYER_C, 1, 9))
	_assert_equal(-1, table.status_of(5), "a covered final_seq retires at once")
	table.leave(_left(PLAYER_B, 1, null))
	_assert_equal(-1, table.status_of(4), "a missing final_seq retires at once")
	_assert_equal(0, table.size(), "every watermark case emptied the table")
	_done()


func _test_gaps_cover_the_departed_tail() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 3, 3), _player(PLAYER_B, 1, 0, 4)]))
	table.leave(_left(PLAYER_A, 1, 10))
	_assert_sender(table, 3, PLAYER_A, "seq 4 delivered", 4)
	table.record_gaps(_gaps([[PLAYER_A, 1, 7, 10], [PLAYER_A, 2, 5, 6], [PLAYER_B, 1, 5, 6]]))
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "a hole at 5..6 keeps the index")
	table.record_gaps(_gaps([[PLAYER_A, 1, 5, 6]]))
	_assert_equal(-1, table.status_of(3), "gaps close the tail and retire the index")
	_assert_equal(Table.Status.LIVE, table.status_of(4), "other gaps leave B alone")
	_done()


## The server sends a gap report before the data that exposes the gap, so
## a frame never stands for the sequences before it.
func _test_a_frame_never_covers_the_hole_before_it() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.leave(_left(PLAYER_A, 1, 10))
	_assert_sender(table, 3, PLAYER_A, "seq 10 ahead of a hole", 10)
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "seq 10 does not cover 1..9")
	table.record_gaps(_gaps([[PLAYER_A, 1, 1, 9]]))
	_assert_equal(-1, table.status_of(3), "the gap fills the hole and retires the index")
	_done()


## Frames past one hole merge into one range, so they never fill the bound
## on pending ranges.
func _test_frames_past_a_hole_merge_into_one_range() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.leave(_left(PLAYER_A, 1, 400))
	for seq: int in range(101, 401):
		table.resolve(3, seq, true)
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "the hole at 1..100 stays open")
	table.record_gaps(_gaps([[PLAYER_A, 1, 1, 100]]))
	_assert_equal(-1, table.status_of(3), "300 frames past the hole kept their coverage")
	_done()


## Gap reports travel ahead of queued data, so many ranges can wait for the
## frames between them. Every range up to the bound counts.
func _test_pending_ranges_are_kept_up_to_the_bound() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	var last := 2 * Table.MAX_PENDING_RANGES
	table.leave(_left(PLAYER_A, 1, last))
	for start: int in range(0, Table.MAX_PENDING_RANGES, 256):
		var rows: Array = []
		for offset: int in 256:
			var seq := 2 * (start + offset + 1)
			rows.append([PLAYER_A, 1, seq, seq])
		var gaps := _gaps(rows)
		_assert_equal("", table.report_error(gaps), "report at %d fits the bound" % start)
		table.record_gaps(gaps)
	_assert_equal(Table.MAX_PENDING_RANGES, table.pending_ranges(), "every gap range waits")
	for seq: int in range(1, last, 2):
		var sender := table.resolve(3, seq, true)
		if not sender["ok"]:
			_assert_equal(true, sender["ok"], "frame %d resolves" % seq)
			break
	_assert_equal(-1, table.status_of(3), "the frames and all 1024 ranges retire the index")
	_done()


func _test_a_report_past_the_range_bound_is_refused() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	var rows: Array = []
	for offset: int in Table.MAX_PENDING_RANGES:
		var seq := 2 * (offset + 1)
		rows.append([PLAYER_A, 1, seq, seq])
	table.record_gaps(_gaps(rows))
	var extra := _gaps([[PLAYER_A, 1, 5000, 5000]])
	_assert_equal(
		(
			"lifecycle violation: DeliveryReport would leave 1025 pending ranges, above"
			+ " the bound of 1024"
		),
		table.report_error(extra),
		"report past the bound"
	)
	var merging := _gaps([[PLAYER_A, 1, 2049, 2049]])
	_assert_equal("", table.report_error(merging), "a gap that extends a range adds none")
	var filling := _gaps([[PLAYER_A, 1, 1, 1], [PLAYER_A, 1, 5000, 5000]])
	_assert_equal(
		"", table.report_error(filling), "a report that fills the hole shrinks the ranges"
	)
	_assert_equal(Table.MAX_PENDING_RANGES, table.pending_ranges(), "the check changes nothing")
	var far := table.resolve(3, 6000, true)
	_assert_equal(false, far["ok"], "a frame that needs a new range is refused when full")
	_assert_contains(str(far.get("error")), "pending-range bound is full", "frame refusal text")
	_assert_equal(Table.MAX_PENDING_RANGES, table.pending_ranges(), "the refusal keeps state")
	var next := table.resolve(3, 1, true)
	_assert_equal(true, next["ok"], "a frame at the cursor still resolves")
	_assert_equal(Table.MAX_PENDING_RANGES - 1, table.pending_ranges(), "seq 1 absorbs a range")
	_done()


func _test_a_bridging_range_merges_both_neighbors() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.record_gaps(_gaps([[PLAYER_A, 1, 2, 2], [PLAYER_A, 1, 4, 4], [PLAYER_A, 1, 8, 9]]))
	_assert_equal(3, table.pending_ranges(), "three disjoint ranges")
	table.record_gaps(_gaps([[PLAYER_A, 1, 3, 3]]))
	_assert_equal(2, table.pending_ranges(), "3 bridges 2 and 4 into one range")
	table.resolve(3, 7, true)
	_assert_equal(2, table.pending_ranges(), "frame 7 joins the range at 8..9")
	table.record_gaps(_gaps([[PLAYER_A, 1, 5, 6]]))
	_assert_equal(1, table.pending_ranges(), "5..6 bridges 2..4 and 7..9")
	table.resolve(3, 1, true)
	_assert_equal(0, table.pending_ranges(), "seq 1 absorbs the single range")
	_done()


## A departed index can be first in its player's list, with only
## superseded siblings behind it. Its retirement drops them while
## record_gaps still walks the old list.
func _test_a_retirement_that_drops_siblings_keeps_the_report_going() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 3, 0, 9), _player(PLAYER_B, 1, 0, 4)]))
	table.join(_joined(PLAYER_A, 1, 0, 3))
	table.leave(_left(PLAYER_A, 3, 5))
	table.join(_joined(PLAYER_A, 4, 0, 11))
	table.leave(_left(PLAYER_A, 4, 0))
	_assert_equal(Table.Status.DEPARTED, table.status_of(9), "index 9 departed")
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(3), "index 3 superseded")
	table.leave(_left(PLAYER_B, 1, 6))
	table.record_gaps(_gaps([[PLAYER_A, 3, 1, 5], [PLAYER_B, 1, 1, 6]]))
	_assert_equal(-1, table.status_of(9), "the gap retires index 9")
	_assert_equal(-1, table.status_of(3), "its superseded sibling goes with it")
	_assert_equal(-1, table.status_of(4), "the next gap in the report still applies")
	_done()


func _test_coverage_keeps_64_bit_ranges() -> void:
	var base := 1 << 32
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, base, 3)]))
	table.leave(_left(PLAYER_A, 1, base + 20))
	table.record_gaps(_gaps([[PLAYER_A, 1, base + 11, base + 20]]))
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "a hole above 2^32 stays open")
	table.record_gaps(_gaps([[PLAYER_A, 1, base + 1, base + 10]]))
	_assert_equal(-1, table.status_of(3), "the pending range above 2^32 kept its ends")
	_done()


## Seqs are u64 on the wire. One at 2^63 or more is negative as an int.
func _test_a_seq_of_two_to_the_63_or_more_is_refused() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.leave(_left(PLAYER_A, 1, 5))
	var result := table.resolve(3, -1, true)
	_assert_equal(
		{
			"ok": false,
			"error": "lifecycle violation: compact frame seq of sender_index 3 is 2^63 - 1 or more",
		},
		result,
		"u64 max seq"
	)
	var top := table.resolve(3, Table.MAX_COVERED_SEQ + 1, true)
	_assert_equal(false, top["ok"], "seq 2^63 - 1 would wrap seq + 1")
	_assert_equal(
		"lifecycle violation: DeliveryReport gap of %s ends at 2^63 - 1 or more" % PLAYER_A,
		table.report_error(_gaps([[PLAYER_A, 1, 4, Table.MAX_COVERED_SEQ + 1]])),
		"a gap that ends at 2^63 - 1 is refused"
	)
	_assert_equal(
		"", table.report_error(_gaps([[PLAYER_A, 1, 4, 5]])), "a gap within the range passes"
	)
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "the refused seq covers nothing")
	var addressed := table.resolve(3, -1, false)
	_assert_equal(true, addressed["ok"], "an addressed receipt is not a broadcast seq")
	_done()


func _test_frame_past_final_seq_is_refused() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.leave(_left(PLAYER_A, 1, 5))
	var result := table.resolve(3, 6, true)
	_assert_equal(false, result["ok"], "a frame past final_seq is refused")
	_assert_equal(
		"lifecycle violation: compact frame seq 6 passes final_seq 5 of sender_index 3",
		result.get("error"),
		"past final_seq text"
	)
	_done()


func _test_superseded_entries_leave_with_their_player() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.reconnect(_reconnect(PLAYER_A, 2, 7))
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(3), "old index superseded")
	table.leave(_left(PLAYER_A, 2, 0))
	_assert_equal(-1, table.status_of(7), "the new incarnation left")
	_assert_equal(-1, table.status_of(3), "its superseded index left with it")
	_assert_equal(0, table.size(), "nothing of the player remains")
	_done()


func _test_addressed_frames_do_not_advance_coverage() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.leave(_left(PLAYER_A, 1, 2))
	var addressed := table.resolve(3, 9, false)
	_assert_equal(true, addressed["ok"], "a receipt is not a broadcast seq")
	_assert_equal(Table.Status.DEPARTED, table.status_of(3), "a receipt covers nothing")
	_done()


func _test_table_is_bounded_at_512() -> void:
	var table := Table.new()
	table.replace(_players([]))
	for index: int in 511:
		table.join(_joined(_uuid(index), 1, 0, index))
	table.reconnect(_reconnect(_uuid(200), 2, 511))
	table.leave(_left(_uuid(100), 1, 50))
	_assert_equal(512, table.size(), "the table is full")
	_assert_equal(Table.Status.DEPARTED, table.status_of(100), "index 100 departed")
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(200), "index 200 superseded")
	table.join(_joined(_uuid(1000), 1, 0, 512))
	_assert_equal(-1, table.status_of(100), "a departed entry is evicted first")
	_assert_equal(Table.Status.SUPERSEDED, table.status_of(200), "superseded survives")
	_assert_equal(Table.Status.LIVE, table.status_of(0), "lowest live survives")
	table.join(_joined(_uuid(1001), 1, 0, 513))
	_assert_equal(-1, table.status_of(200), "a superseded entry is evicted next")
	_assert_equal(Table.Status.LIVE, table.status_of(0), "lowest live still survives")
	table.join(_joined(_uuid(1002), 1, 0, 514))
	_assert_equal(-1, table.status_of(0), "then the lowest index is evicted")
	_assert_equal(Table.Status.LIVE, table.status_of(1), "the next index stays")
	_assert_equal(512, table.size(), "the table stays at its bound")
	_assert_equal(512, Table.MAX_ENTRIES, "bound constant")
	_done()


func _test_unknown_index_is_a_violation() -> void:
	var table := Table.new()
	var result := table.resolve(9, 1, true)
	_assert_equal(
		{
			"ok": false,
			"error": "lifecycle violation: compact frame names unknown sender_index 9",
		},
		result,
		"unknown index"
	)
	_done()


func _test_clear_empties_the_table() -> void:
	var table := Table.new()
	table.replace(_players([_player(PLAYER_A, 1, 0, 3)]))
	table.clear()
	_assert_equal(0, table.size(), "cleared")
	_assert_unknown(table, 3, "cleared index")
	_assert_equal(-1, table.live_index_of(PLAYER_A), "cleared live index")
	_done()


func _assert_sender(table: Table, index: int, player_id: String, label: String, seq := 1) -> void:
	var result := table.resolve(index, seq, true)
	_assert_equal([true, player_id], [result.get("ok"), result.get("player_id")], label)


func _assert_unknown(table: Table, index: int, label: String) -> void:
	var result := table.resolve(index, 1, true)
	_assert_contains(str(result.get("error")), "unknown sender_index %d" % index, label)


func _player(id: String, epoch: Variant, seq: Variant, sender_index: Variant) -> Dictionary:
	var data := {"id": id, "name": "P", "is_authority": false, "is_ready": false}
	data["epoch"] = epoch
	data["seq"] = seq
	if sender_index != null:
		data["sender_index"] = sender_index
	return data


func _joined(
	id: String, epoch: Variant, seq: Variant, sender_index: Variant
) -> SFTypesScript.PlayerInfo:
	return SFTypesScript.PlayerInfo.new(_player(id, epoch, seq, sender_index))


func _players(entries: Array) -> Array[SFTypesScript.PlayerInfo]:
	var players: Array[SFTypesScript.PlayerInfo] = []
	for entry: Dictionary in entries:
		players.append(SFTypesScript.PlayerInfo.new(entry))
	return players


func _reconnect(player_id: String, epoch: int, sender_index: int) -> Dictionary:
	return {"player_id": player_id, "epoch": epoch, "sender_index": sender_index}


func _left(player_id: String, epoch: int, final_seq: Variant) -> Dictionary:
	var data := {"player_id": player_id, "epoch": epoch}
	if final_seq != null:
		data["final_seq"] = final_seq
	return data


func _gaps(rows: Array) -> Array[SFSessionTypesScript.DeliveryGapInfo]:
	var gaps: Array[SFSessionTypesScript.DeliveryGapInfo] = []
	for row: Array in rows:
		var gap := {
			"from_player": row[0],
			"epoch": row[1],
			"from_seq": row[2],
			"to_seq": row[3],
			"reason": "volatile_dropped",
		}
		gaps.append(SFSessionTypesScript.DeliveryGapInfo.new(gap))
	return gaps


func _uuid(value: int) -> String:
	return "30000000-0000-0000-0000-%012d" % value


func _assert_contains(actual: String, expected: String, label: String) -> void:
	if actual.find(expected) == -1:
		_failures.append("%s: expected %s to contain %s" % [label, actual, expected])


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true

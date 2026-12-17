class_name SFSenderIndexTable
extends RefCounted

## The room-scoped map from compact `sender_index` to player incarnation
## (signal-fish-server #2049, `docs/protocol.md` "Compact game data"). The
## server gives each new incarnation (a join, a seat-fill join or a
## reconnect) the next value of a per-room counter. It never reuses an index
## while the room lives. The table applies the server's client rules:
##
## - A snapshot (`RoomJoined`, `Reconnected`, `SpectatorJoined`) replaces the
##   whole table. `PlayerJoined` and `PlayerReconnected` add to it.
## - `PlayerLeft` marks the incarnation departed. Its index stays valid until
##   delivered frames and `DeliveryReport` gaps cover `final_seq`. A
##   `final_seq` of 0 retires it at once.
## - After a reconnect, the old index stays valid for the old incarnation's
##   data. The first frame from a newer incarnation retires every
##   older-epoch entry of that player.
## - The owner clears the table on a room or spectator change, on a new
##   `ProtocolInfo` and at the end of the connection.
## - An unknown index is a protocol violation.
##
## The table holds at most [constant MAX_ENTRIES] indexes. A full table
## evicts the lowest departed index, then the lowest superseded index, then
## the lowest index. The C# and Rust SDKs apply the same rules.

enum Status { LIVE, SUPERSEDED, DEPARTED }

const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")

## Two entries per seat of the largest legal roster (256). Live entries never
## exceed the roster. The rest are departed or superseded incarnations whose
## last frames can still arrive.
const MAX_ENTRIES := 512
## Covered ranges (gaps, and frames past a hole) kept across the table
## ahead of the coverage cursors. Gap reports travel ahead of queued data,
## so ranges can wait for the frames between them. Adjacent ranges merge.
## The C# and Rust SDKs keep the same total bound and refuse a report that
## would pass it, so no range is lost in silence.
const MAX_PENDING_RANGES := 1024
## The largest sequence the table covers: 2^63 - 2, so the coverage
## arithmetic (seq + 1) never wraps. The server counts up from 1.
const MAX_COVERED_SEQ := 9223372036854775806
const U32_MAX := 4294967295

var _entries: Dictionary = {}
var _by_player: Dictionary = {}


func size() -> int:
	return _entries.size()


## The [enum Status] of [param index], or -1 when the table does not hold it.
func status_of(index: int) -> int:
	var entry: _Entry = _entries.get(index)
	return -1 if entry == null else entry.status


## The newest live index of [param player_id], or -1 when it has none.
func live_index_of(player_id: String) -> int:
	var found := -1
	for index: int in _by_player.get(player_id, []):
		var entry: _Entry = _entries[index]
		if entry.status == Status.LIVE and index > found:
			found = index
	return found


func clear() -> void:
	_entries.clear()
	_by_player.clear()


## Checks a compact room snapshot before it applies: every player carries a
## u32 index, and no two players share one. Returns "" when valid.
static func snapshot_error(source: String, players: Array[SFTypesScript.PlayerInfo]) -> String:
	var seen := {}
	for player: SFTypesScript.PlayerInfo in players:
		var index := _wire_u32(player.raw.get("sender_index"))
		if index < 0:
			return _index_error(source, player.id, player.raw.get("sender_index"))
		if seen.has(index):
			return (
				"lifecycle violation: compact %s assigns sender_index %d to more than one player"
				% [source, index]
			)
		seen[index] = true
	return ""


## Replaces the table with a validated snapshot. Each [code]seq[/code] is
## the incarnation's coverage baseline.
func replace(players: Array[SFTypesScript.PlayerInfo]) -> void:
	clear()
	for player: SFTypesScript.PlayerInfo in players:
		if _entries.size() >= MAX_ENTRIES:
			return
		var index := _wire_u32(player.raw.get("sender_index"))
		if index >= 0:
			_put(index, player.id, _wire_u32(player.raw.get("epoch")), _wire_seq(player.raw))


## Checks a compact [code]PlayerJoined[/code] before it applies.
func join_error(player: SFTypesScript.PlayerInfo) -> String:
	var index := _wire_u32(player.raw.get("sender_index"))
	if index < 0:
		return _index_error("PlayerJoined", player.id, player.raw.get("sender_index"))
	return _unused_error(index, player.id, _wire_u32(player.raw.get("epoch")))


## Adds a joined incarnation. An older live index of the same player becomes
## superseded.
func join(player: SFTypesScript.PlayerInfo) -> void:
	var index := _wire_u32(player.raw.get("sender_index"))
	if index >= 0:
		_announce(index, player.id, _wire_u32(player.raw.get("epoch")), _wire_seq(player.raw))


## Checks a compact [code]PlayerReconnected[/code] before it applies: the
## message names the new index, and its optional player snapshot names the
## same one.
func reconnect_error(data: Dictionary) -> String:
	var player_id := SFTypeUtils.string_or_empty(data.get("player_id"))
	var index := _wire_u32(data.get("sender_index"))
	if index < 0:
		return _index_error("PlayerReconnected", player_id, data.get("sender_index"))
	var snapshot: Variant = data.get("player")
	if snapshot is Dictionary:
		var player: Dictionary = snapshot
		var snapshot_index: Variant = player.get("sender_index")
		if _wire_u32(snapshot_index) != index:
			return (
				(
					"lifecycle violation: compact PlayerReconnected for %s carries sender_index %d"
					+ " but its player snapshot carries %s"
				)
				% [player_id, index, "None" if snapshot_index == null else str(snapshot_index)]
			)
	return _unused_error(index, player_id, _wire_u32(data.get("epoch")))


## Adds a reconnected incarnation and supersedes the old one.
func reconnect(data: Dictionary) -> void:
	var index := _wire_u32(data.get("sender_index"))
	if index >= 0:
		var player_id := SFTypeUtils.string_or_empty(data.get("player_id"))
		_announce(index, player_id, _wire_u32(data.get("epoch")), 0)


## Marks the departed incarnation named by a [code]PlayerLeft[/code]. It
## stays resolvable until frames and gaps cover [code]final_seq[/code]. A
## missing watermark retires it at once.
func leave(data: Dictionary) -> void:
	var player_id := SFTypeUtils.string_or_empty(data.get("player_id"))
	var epoch := _wire_u32(data.get("epoch"))
	var final_value: Variant = data.get("final_seq")
	var final_seq := 0
	if epoch >= 0 and SFSessionTypesScript.is_u64_wire_integer(final_value):
		final_seq = SFTypeUtils.int_or_zero(final_value)
	var indexes: Array[int] = _player_indexes(player_id)
	for index: int in indexes.duplicate():
		# A retirement can drop siblings that the copy still lists.
		var entry: _Entry = _entries.get(index)
		if entry != null and entry.epoch == epoch:
			entry.status = Status.DEPARTED
			entry.final_seq = final_seq
			_retire_if_covered(index, entry)


## Checks one [code]DeliveryReport[/code] before it applies: the ranges
## still pending after it must fit [constant MAX_PENDING_RANGES]. The check
## applies the gaps to copies, so a report that fills a hole and absorbs
## ranges passes even at the bound. Returns "" when valid.
func report_error(gaps: Array[SFSessionTypesScript.DeliveryGapInfo]) -> String:
	for gap: SFSessionTypesScript.DeliveryGapInfo in gaps:
		if gap.to_seq > MAX_COVERED_SEQ:
			return (
				"lifecycle violation: DeliveryReport gap of %s ends at 2^63 - 1 or more"
				% gap.from_player
			)
	var pending := pending_ranges()
	var copies := {}
	for gap: SFSessionTypesScript.DeliveryGapInfo in gaps:
		for index: int in _player_indexes(gap.from_player):
			var entry: _Entry = _entries[index]
			if entry.epoch != gap.epoch or gap.from_seq > gap.to_seq:
				continue
			if not copies.has(index):
				copies[index] = entry.copy()
			var copy: _Entry = copies[index]
			copy.cover(gap.from_seq, gap.to_seq)
	var projected := pending
	for index: int in copies:
		var entry: _Entry = _entries[index]
		var copy: _Entry = copies[index]
		projected += copy.pending_ranges() - entry.pending_ranges()
	if projected > MAX_PENDING_RANGES:
		return (
			(
				"lifecycle violation: DeliveryReport would leave %d pending ranges, above"
				+ " the bound of %d"
			)
			% [projected, MAX_PENDING_RANGES]
		)
	return ""


## The covered ranges that wait ahead of a coverage cursor.
func pending_ranges() -> int:
	var total := 0
	for index: int in _entries:
		var entry: _Entry = _entries[index]
		total += entry.pending_ranges()
	return total


## Applies the exact gap ranges of one checked [code]DeliveryReport[/code]
## (see [method report_error]). A gap can cover the tail of a departed
## incarnation and retire its index.
func record_gaps(gaps: Array[SFSessionTypesScript.DeliveryGapInfo]) -> void:
	for gap: SFSessionTypesScript.DeliveryGapInfo in gaps:
		var indexes: Array[int] = _player_indexes(gap.from_player)
		for index: int in indexes.duplicate():
			# A retirement can drop siblings that the copy still lists.
			var entry: _Entry = _entries.get(index)
			if entry == null or gap.to_seq > MAX_COVERED_SEQ:
				continue
			if entry.epoch == gap.epoch and gap.from_seq <= gap.to_seq:
				entry.cover(gap.from_seq, gap.to_seq)
				_retire_if_covered(index, entry)


## Resolves the sender of one compact frame. [param seq] is the broadcast
## [code]seq[/code]; an addressed frame passes [param broadcast] false. A
## known index retires every older-epoch entry of the same player: in
## data-lane order, a frame from the new incarnation proves that the old one
## is done. A broadcast frame advances the coverage of its incarnation.
## Returns [code]{ok, player_id, epoch}[/code] or [code]{ok: false,
## error}[/code].
func resolve(index: int, seq: int, broadcast: bool) -> Dictionary:
	var entry: _Entry = _entries.get(index)
	if entry == null:
		return {
			"ok": false,
			"error": "lifecycle violation: compact frame names unknown sender_index %d" % index,
		}
	if broadcast and entry.status == Status.DEPARTED and seq > entry.final_seq:
		return {
			"ok": false,
			"error":
			(
				"lifecycle violation: compact frame seq %d passes final_seq %d of sender_index %d"
				% [seq, entry.final_seq, index]
			),
		}
	if broadcast and (seq < 0 or seq > MAX_COVERED_SEQ):
		# A u64 seq at or above 2^63 has no int form here: hostile, as for
		# JSON integers (issue #73). 2^63 - 1 would wrap seq + 1.
		return {
			"ok": false,
			"error":
			"lifecycle violation: compact frame seq of sender_index %d is 2^63 - 1 or more" % index,
		}
	if broadcast and entry.needs_range(seq) and pending_ranges() >= MAX_PENDING_RANGES:
		return {
			"ok": false,
			"error":
			(
				(
					"lifecycle violation: compact frame seq %d of sender_index %d passes a hole"
					% [seq, index]
				)
				+ " that no gap report covers, and the pending-range bound is full"
			),
		}
	if entry.epoch >= 0 and _player_indexes(entry.player_id).size() > 1:
		_retire_older(index, entry)
	if broadcast:
		entry.cover(seq, seq)
		_retire_if_covered(index, entry)
	return {"ok": true, "player_id": entry.player_id, "epoch": entry.epoch}


## Whether frames or gaps already cover the broadcast [param seq] of
## [param index]: a frame with it is a replay.
func covers(index: int, seq: int) -> bool:
	var entry: _Entry = _entries.get(index)
	return entry != null and entry.covers(seq)


## The index of the incarnation [param epoch] of [param player_id], or -1.
## Without a u32 epoch it is the newest live index.
func index_of(player_id: String, epoch: Variant) -> int:
	var wanted := _wire_u32(epoch)
	if wanted < 0:
		return live_index_of(player_id)
	for index: int in _player_indexes(player_id):
		var entry: _Entry = _entries[index]
		if entry.epoch == wanted:
			return index
	return -1


static func _wire_u32(value: Variant) -> int:
	if not SFTypeUtils.is_integral_number(value):
		return -1
	var number: float = value
	if number < 0.0 or number > U32_MAX:
		return -1
	return int(number)


static func _wire_seq(raw: Dictionary) -> int:
	var value: Variant = raw.get("seq")
	if SFSessionTypesScript.is_u64_wire_integer(value):
		return SFTypeUtils.int_or_zero(value)
	return 0


static func _index_error(source: String, player_id: String, value: Variant) -> String:
	if value == null:
		return (
			"lifecycle violation: compact %s player %s omitted its sender_index"
			% [source, player_id]
		)
	return (
		"lifecycle violation: compact %s player %s carries a sender_index that is not u32"
		% [source, player_id]
	)


## An index is never reused while the room lives: a second announcement may
## only repeat the same incarnation.
func _unused_error(index: int, player_id: String, epoch: int) -> String:
	var entry: _Entry = _entries.get(index)
	if entry != null and (entry.player_id != player_id or entry.epoch != epoch):
		return (
			"lifecycle violation: compact sender_index %d already names another incarnation" % index
		)
	return ""


func _announce(index: int, player_id: String, epoch: int, baseline: int) -> void:
	var existing: _Entry = _entries.get(index)
	if existing != null and existing.player_id == player_id and existing.epoch == epoch:
		return
	for other: int in _player_indexes(player_id):
		var entry: _Entry = _entries[other]
		if other != index and entry.status == Status.LIVE:
			entry.status = Status.SUPERSEDED
	_make_room(index)
	_put(index, player_id, epoch, baseline)


func _put(index: int, player_id: String, epoch: int, baseline: int) -> void:
	if _entries.has(index):
		_drop(index)
	var entry := _Entry.new()
	entry.player_id = player_id
	entry.epoch = epoch
	entry.cursor = baseline
	_entries[index] = entry
	if not _by_player.has(player_id):
		var fresh: Array[int] = []
		_by_player[player_id] = fresh
	var indexes: Array[int] = _by_player[player_id]
	indexes.append(index)


func _player_indexes(player_id: String) -> Array[int]:
	if not _by_player.has(player_id):
		return []
	var indexes: Array[int] = _by_player[player_id]
	return indexes


func _retire_older(index: int, current: _Entry) -> void:
	for other: int in _player_indexes(current.player_id).duplicate():
		var entry: _Entry = _entries[other]
		if other != index and entry.epoch >= 0 and entry.epoch < current.epoch:
			_remove(other)


func _retire_if_covered(index: int, entry: _Entry) -> void:
	if entry.status == Status.DEPARTED and entry.cursor >= entry.final_seq:
		_remove(index)


## Removes an index. A superseded index stays only while its player still
## has a live or departed incarnation.
func _remove(index: int) -> void:
	var entry: _Entry = _entries.get(index)
	if entry == null:
		return
	_drop(index)
	if entry.status == Status.SUPERSEDED:
		return
	var rest: Array[int] = _player_indexes(entry.player_id)
	for other: int in rest:
		var sibling: _Entry = _entries[other]
		if sibling.status != Status.SUPERSEDED:
			return
	for other: int in rest.duplicate():
		_drop(other)


func _drop(index: int) -> void:
	var entry: _Entry = _entries[index]
	_entries.erase(index)
	var indexes: Array[int] = _player_indexes(entry.player_id)
	indexes.erase(index)
	if indexes.is_empty():
		_by_player.erase(entry.player_id)


## Frees one slot for a new index when the table is full.
func _make_room(index: int) -> void:
	if _entries.has(index) or _entries.size() < MAX_ENTRIES:
		return
	var victim := _lowest_with(Status.DEPARTED)
	if victim < 0:
		victim = _lowest_with(Status.SUPERSEDED)
	if victim < 0:
		victim = _lowest_with(-1)
	if victim >= 0:
		_remove(victim)


## The lowest index with [param status]; -1 matches every status.
func _lowest_with(status: int) -> int:
	var lowest := -1
	for index: int in _entries:
		var entry: _Entry = _entries[index]
		if (status < 0 or entry.status == status) and (lowest < 0 or index < lowest):
			lowest = index
	return lowest


## One indexed incarnation. [code]cursor[/code] is the highest sequence that
## delivered frames and gap ranges cover without a hole. Coverage past a
## hole waits in 64-bit ranges until the hole fills: a frame never covers
## the sequences before it.
class _Entry:
	extends RefCounted

	var player_id := ""
	var epoch := -1
	var status := 0
	var cursor := 0
	var final_seq := 0
	var _from := PackedInt64Array()
	var _to := PackedInt64Array()

	func pending_ranges() -> int:
		return _from.size()

	## A copy of the coverage state, for a check that must not change it.
	func copy() -> _Entry:
		var twin := _Entry.new()
		twin.cursor = cursor
		twin._from = _from.duplicate()
		twin._to = _to.duplicate()
		return twin

	## Whether covering [param seq] adds a pending range.
	func needs_range(seq: int) -> bool:
		if seq <= cursor + 1:
			return false
		for position: int in _from.size():
			if seq <= _to[position] + 1 and seq + 1 >= _from[position]:
				return false
		return true

	## Whether the cursor or a pending range holds [param seq].
	func covers(seq: int) -> bool:
		if seq <= cursor:
			return true
		for position: int in _from.size():
			if seq >= _from[position] and seq <= _to[position]:
				return true
		return false

	## Covers the nonnegative range [param from_seq] to [param to_seq]. The
	## owner checks the pending-range bound first.
	func cover(from_seq: int, to_seq: int) -> void:
		if to_seq <= cursor:
			return
		if from_seq <= cursor + 1:
			cursor = to_seq
			_absorb()
			return
		# Merge every range that the new span touches. A merge can widen
		# the span to reach a range that an earlier pass skipped.
		var low := from_seq
		var high := to_seq
		var merged := true
		while merged:
			merged = false
			for position: int in range(_from.size() - 1, -1, -1):
				if low <= _to[position] + 1 and high + 1 >= _from[position]:
					low = mini(low, _from[position])
					high = maxi(high, _to[position])
					_from.remove_at(position)
					_to.remove_at(position)
					merged = true
		_from.append(low)
		_to.append(high)

	func _absorb() -> void:
		var absorbed := true
		while absorbed and not _from.is_empty():
			absorbed = false
			for position: int in range(_from.size() - 1, -1, -1):
				if _from[position] <= cursor + 1:
					cursor = maxi(cursor, _to[position])
					_from.remove_at(position)
					_to.remove_at(position)
					absorbed = true

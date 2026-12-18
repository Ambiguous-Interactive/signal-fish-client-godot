extends SceneTree
# gdlint: disable=max-returns

## Live interop of compact game-data frames (#600) and game-data codecs
## (#601) with a server that has protocol.enable_compact_game_data and
## protocol.enable_game_data_codecs on. scripts/check-server-interop.py runs
## it against a pinned server release; see docs/testing.md. With the native
## extension, the codec phases use zstd_stream. SF_EXPECT_NATIVE=1 fails the
## drill when the extension does not load.

const ClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")
const ConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const TypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SessionScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const MsgpackScript = preload("res://addons/signal_fish/protocol/sf_msgpack.gd")
const FramesScript = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const CodecsScript = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")

const COMPACT := "compact_game_data"
const CODECS := "game_data_codecs"
const ADDRESSED := "addressed_binary_game_data"
const RELIABLE := SessionScript.DeliveryClass.RELIABLE
const LATEST := SessionScript.DeliveryClass.LATEST
const VOLATILE := SessionScript.DeliveryClass.VOLATILE
const OFF := ConfigScript.GameDataBatching.OFF
const PER_TICK := ConfigScript.GameDataBatching.PER_TICK
const WINDOW := ConfigScript.GameDataBatching.WINDOW
const TICKS := 60
const LATEST_REFUSAL := "send_game_data_binary: latest and volatile need compact_game_data"

var _base_url := "ws://127.0.0.1:3536"
var _app_id := "godot-interop"
var _seats: Array[Seat] = []
var _failures: Array[String] = []
var _started := 0
var _native := CodecsScript.has_native_stream()


## Records each outbound binary frame.
class RecordingTransport:
	extends "res://addons/signal_fish/transport/sf_websocket_transport.gd"

	var sent: Array[PackedByteArray] = []

	func send_binary(bytes: PackedByteArray) -> Error:
		sent.append(bytes)
		return super(bytes)


class Seat:
	extends RefCounted
	var name := ""
	var client: ClientScript = ClientScript.new()
	var protocol: TypesScript.ProtocolInfo = null
	var room: TypesScript.RoomJoinedInfo = null
	var reconnected := 0
	var player_reconnects: Array[String] = []
	var received: Array[PackedByteArray] = []
	## One [sender, tag] row for each delivery, JSON and binary.
	var tagged: Array[Array] = []
	var senders: Array[String] = []
	var inbound: Array[PackedByteArray] = []
	var errors: Array[String] = []

	func sent() -> Array[PackedByteArray]:
		var recording := client.transport as RecordingTransport
		return recording.sent


func _initialize() -> void:
	_started = Time.get_ticks_msec()
	# A 60 fps game loop, so PER_TICK and WINDOW batch like a game.
	Engine.max_fps = 60
	var args := OS.get_cmdline_user_args()
	if not args.is_empty():
		_base_url = args[0].trim_suffix("/")
	# check-server-interop.py registers a random app ID for each run.
	if args.size() > 1:
		_app_id = args[1]
	_run()


func _process(_delta: float) -> bool:
	if Time.get_ticks_msec() - _started > 180000:
		push_error("interop watchdog expired")
		quit(1)
	return false


func _run() -> void:
	print("NOTE native zstd_stream %s, local codecs %s" % [_native, CodecsScript.local_codec_ids()])
	if OS.get_environment("SF_EXPECT_NATIVE") == "1":
		_expect(_native, "SF_EXPECT_NATIVE=1 needs SignalFishZstdStream")
	if await _phase("compact", _compact_phase) and await _codec_phases():
		await _phase("late joiner", _late_joiner_phase)
	_finish()


func _codec_phases() -> bool:
	var rows: Array[Dictionary] = [
		await _bytes_phase("plain", false, OFF),
		await _bytes_phase("codecs", true, OFF),
		await _bytes_phase("codecs+per_tick", true, PER_TICK),
		await _bytes_phase("codecs+window", true, WINDOW),
	]
	for row: Dictionary in rows:
		if row.is_empty():
			return false
	_report_bytes(rows)
	return await _phase("fallback", _fallback_phase)


func _phase(label: String, body: Callable) -> bool:
	var before := _failures.size()
	var completed: bool = await body.call()
	_close_seats()
	await _frames(5)
	var passed := completed and _failures.size() == before
	print("PHASE %s %s" % [label, "PASS" if passed else "FAIL"])
	return completed


## A and B use compact frames; C stays on v3 frames. All three request
## addressed data. Every class goes both ways, then addressed data, then B
## reconnects with a new sender index.
func _compact_phase() -> bool:
	var a := _seat("A", true, true, OFF)
	var b := _seat("B", true, true, OFF)
	var c := _seat("C", false, false, OFF)
	if not await _enter([a, b, c], _code("C")):
		return false
	_expect(a.client.has_compact_game_data(), "A negotiated compact")
	_expect(b.client.has_compact_game_data(), "B negotiated compact")
	_expect(not c.client.has_compact_game_data(), "C stays on v3 frames")
	_expect(a.protocol.capabilities.has(CODECS), "A negotiated codecs")
	_expect(not c.protocol.capabilities.has(COMPACT), "C has no compact echo")
	for seat: Seat in [a, b, c]:
		_expect(seat.client.has_addressed_binary_game_data(), seat.name + " addressed")
		print(
			(
				"NOTE %s ProtocolInfo v%d capabilities %s codecs %s"
				% [
					seat.name,
					seat.protocol.protocol_version,
					seat.protocol.capabilities,
					seat.protocol.game_data_codecs
				]
			)
		)

	for sender: Seat in [a, b]:
		_send_tag(sender, "%s-reliable" % sender.name, RELIABLE, 0)
		_send_tag(sender, "%s-latest" % sender.name, LATEST, 7)
		_send_tag(sender, "%s-volatile" % sender.name, VOLATILE, 0)
		_expect(sender.client.send_game_data({"tag": "%s-json" % sender.name}) == OK, "json send")
	_send_tag(c, "C-reliable", RELIABLE, 0)
	_expect(c.client.send_game_data_binary(_tag("C-x"), LATEST, 1) == ERR_UNAVAILABLE, "C latest")
	var refusal := "C protocol_error: " + LATEST_REFUSAL
	_expect(_failures.has(refusal), "C latest refusal is reported")
	_failures.erase(refusal)
	_send_text_class(c, "C-text-reliable", "", -1)
	_send_text_class(c, "C-text-latest", "latest", 7)
	_send_text_class(c, "C-text-volatile", "volatile", -1)
	var from_c := ["C-reliable", "C-text-reliable", "C-text-latest", "C-text-volatile"]
	var from_a := ["A-reliable", "A-latest", "A-volatile", "A-json"]
	var from_b := ["B-reliable", "B-latest", "B-volatile", "B-json"]
	if not await _wait_tags(a, from_b + from_c, "A phase 1 deliveries"):
		return false
	if not await _wait_tags(b, from_a + from_c, "B phase 1 deliveries"):
		return false
	if not await _wait_tags(c, from_a + from_b, "C phase 1 deliveries"):
		return false

	var player_a := a.client.get_player_id()
	var player_b := b.client.get_player_id()
	var player_c := c.client.get_player_id()
	_expect(a.client.send_game_data_binary_to(player_b, _tag("A-to-B")) == OK, "A to B")
	_expect(a.client.send_game_data_binary_to(player_c, _tag("A-to-C")) == OK, "A to C")
	_expect(c.client.send_game_data_binary_to(player_a, _tag("C-to-A")) == OK, "C to A")
	_expect(b.client.send_game_data_binary_to(player_c, _tag("B-to-C")) == OK, "B to C")
	if not await _wait_tags(b, ["A-to-B"], "B addressed from A"):
		return false
	if not await _wait_tags(c, ["A-to-C", "B-to-C"], "C addressed"):
		return false
	if not await _wait_tags(a, ["C-to-A"], "A addressed from C"):
		return false
	await _frames(10)
	_expect(not _tags(c).has("A-to-B"), "addressed data stays private")
	for tag: String in ["A-to-C", "C-to-A", "B-to-C"]:
		_expect(not _tags(b).has(tag), "B sees only its own addressed data")
	return await _reconnect_case(a, b, c)


## B drops its link and reconnects. The first frame on its new index
## retires the old one at A.
func _reconnect_case(a: Seat, b: Seat, c: Seat) -> bool:
	var player_b := b.client.get_player_id()
	var token := b.room.reconnection_token
	var room_id := b.room.room_id
	var old_index := _index(a, b)
	b.client.close(4000, "interop drop")
	if not await _wait(func() -> bool: return _closed(b), "B closed"):
		return false
	await _frames(30)
	b.protocol = null
	b.client.transport = RecordingTransport.new()
	_hook(b)
	_expect(b.client.reconnect(player_b, room_id, token) == OK, "B reconnect dial")
	if not await _wait(func() -> bool: return b.reconnected == 1, "B Reconnected"):
		return false
	if not await _wait(
		func() -> bool:
			return a.player_reconnects.has(player_b) and c.player_reconnects.has(player_b),
		"PlayerReconnected at A and C"
	):
		return false
	_expect(b.client.has_compact_game_data(), "B compact after reconnect")
	var new_index := _index(a, b)
	print("NOTE B index at A: %d before, %d after the reconnect" % [old_index, new_index])
	_expect(new_index > old_index, "the reconnect gives B a new index")
	_send_tag(b, "B2-reliable", RELIABLE, 0)
	_send_tag(b, "B2-latest", LATEST, 9)
	_send_tag(b, "B2-volatile", VOLATILE, 0)
	_send_tag(a, "A2-latest", LATEST, 3)
	_send_text_class(c, "C2-text-volatile", "volatile", -1)
	var player_a := a.client.get_player_id()
	_expect(a.client.send_game_data_binary_to(player_b, _tag("A2-to-B")) == OK, "A2 to B")
	_expect(c.client.send_game_data_binary_to(player_b, _tag("C2-to-B")) == OK, "C2 to B")
	_expect(b.client.send_game_data_binary_to(player_a, _tag("B2-to-A")) == OK, "B2 to A")
	var from_b2 := ["B2-reliable", "B2-latest", "B2-volatile"]
	if not await _wait_tags(a, from_b2 + ["B2-to-A"], "A gets B after the reconnect"):
		return false
	if not await _wait_tags(c, from_b2, "C gets B after the reconnect"):
		return false
	var to_b := ["A2-latest", "C2-text-volatile", "A2-to-B", "C2-to-B"]
	if not await _wait_tags(b, to_b, "B gets data after the reconnect"):
		return false
	var status := a.client._compact.table.status_of(old_index)
	_expect(status == -1, "B's first new frame retires its old index at A")
	_check_senders(a, {"B": b, "C": c})
	_check_senders(b, {"A": a, "C": c})
	_check_senders(c, {"A": a, "B": b})
	return true


## A sends the same 190 messages to B over 60 frames. Returns byte counts,
## or an empty dictionary when the phase did not complete.
func _bytes_phase(label: String, codecs: bool, batching: int) -> Dictionary:
	var before := _failures.size()
	var a := _seat("A-" + label, true, codecs, batching)
	var b := _seat("B-" + label, true, codecs, OFF)
	if not await _enter([a, b], _code("Z")):
		print("PHASE %s FAIL" % label)
		return {}
	_expect(a.client._compact.codecs.negotiated() == codecs, label + " codec negotiation")
	var payloads: Array[PackedByteArray] = []
	var per_frame: Array[int] = []
	for frame: int in TICKS:
		for count: int in 3:
			payloads.append(_input(payloads.size(), frame))
		if frame % 6 == 0:
			payloads.append(_snapshot(payloads.size(), frame))
		per_frame.append(4 if frame % 6 == 0 else 3)
	var cursor := 0
	for count: int in per_frame:
		for _message: int in count:
			var result := a.client.send_game_data_binary(payloads[cursor])
			_expect(result == OK, "%s send %d" % [label, cursor])
			cursor += 1
		await process_frame
	var delivered := await _wait(
		func() -> bool: return b.received.size() >= payloads.size(), label + " delivery"
	)
	await _frames(10)
	_expect(b.received == payloads, label + " payloads arrive in order and intact")
	_expect_sender(b, a, label)
	var counts := _codec_counts(a.sent())
	var stream := 0
	var stateless := 0
	for key: String in counts:
		if key.begins_with("codec1"):
			stream += counts[key]
		elif key.begins_with("codec0"):
			stateless += counts[key]
	if codecs and _native:
		_expect(stream > 0 and stateless == 0, label + " uses zstd_stream")
	elif codecs:
		_expect(stateless > 0 and stream == 0, label + " uses zstd")
	else:
		_expect(stream + stateless == 0, label + " sends plain compact frames")
	if batching != OFF:
		_expect(a.sent().size() < payloads.size(), label + " batches messages")
	var row := {
		"name": label,
		"messages": payloads.size(),
		"delivered": b.received.size(),
		"up_frames": a.sent().size(),
		"up": _bytes(a.sent()),
		"down_frames": b.inbound.size(),
		"down": _bytes(b.inbound),
		"codecs": counts,
	}
	_close_seats()
	await _frames(5)
	var passed := delivered and _failures.size() == before
	print("PHASE %s %s" % [label, "PASS" if passed else "FAIL"])
	return row if delivered else {}


func _report_bytes(rows: Array[Dictionary]) -> void:
	var plain: Dictionary = rows[0]
	for row: Dictionary in rows:
		print(
			(
				"BYTES %-15s messages %d delivered %d | up %d frames %d B | down %d frames %d B | %s"
				% [
					row["name"],
					row["messages"],
					row["delivered"],
					row["up_frames"],
					row["up"],
					row["down_frames"],
					row["down"],
					row["codecs"],
				]
			)
		)
	for row: Dictionary in rows.slice(1):
		var up: int = row["up"]
		var down: int = row["down"]
		var plain_up: int = plain["up"]
		var plain_down: int = plain["down"]
		print(
			(
				"RATIO %-15s up %.3f, down %.3f of plain compact"
				% [row["name"], float(up) / plain_up, float(down) / plain_down]
			)
		)
		_expect(up < plain_up and down < plain_down, "%s sends fewer bytes" % row["name"])


## A codec room: C without codecs joins, so A sends a plain frame. C
## leaves, so A uses its codec again.
func _fallback_phase() -> bool:
	var a := _seat("A-fallback", true, true, OFF)
	var b := _seat("B-fallback", true, true, OFF)
	var code := _code("F")
	if not await _enter([a, b], code):
		return false
	var payload := _snapshot(1, 1)
	_expect(a.client.send_game_data_binary(payload) == OK, "fallback send 1")
	var c := _seat("C-fallback", true, false, OFF)
	if not await _enter([c], code):
		return false
	if not await _wait(func() -> bool: return a.client.get_players().size() == 3, "A sees C"):
		return false
	_expect(a.client.send_game_data_binary(payload) == OK, "fallback send 2")
	if not await _wait(func() -> bool: return c.received.size() >= 1, "C gets the plain frame"):
		return false
	_expect(c.client.leave_room() == OK, "C leaves")
	if not await _wait(func() -> bool: return a.client.get_players().size() == 2, "C left"):
		return false
	_expect(a.client.send_game_data_binary(payload) == OK, "fallback send 3")
	if not await _wait(func() -> bool: return b.received.size() >= 3, "B gets three"):
		return false
	var sent_codecs: Array[int] = []
	for frame_bytes: PackedByteArray in a.sent():
		var sent_codec: int = FramesScript.decode_client(frame_bytes, true).get("codec", -2)
		sent_codecs.append(sent_codec)
	print("NOTE fallback codecs (B only, with C, after C left): %s" % [sent_codecs])
	var codec := 1 if _native else 0
	_expect(sent_codecs == [codec, -1, codec], "fallback codec sequence")
	_expect(b.received == [payload, payload, payload], "B gets every payload")
	_expect(c.received == [payload], "C gets the plain payload")
	return true


## D joins a codec room late. A's first frame after the join decodes at D;
## with zstd_stream it is a reset frame whose basis covers D.
func _late_joiner_phase() -> bool:
	var a := _seat("A-late", true, true, OFF)
	var b := _seat("B-late", true, true, OFF)
	var code := _code("L")
	if not await _enter([a, b], code):
		return false
	var early: Array[PackedByteArray] = []
	for n: int in 5:
		early.append(_snapshot(n, n))
		_expect(a.client.send_game_data_binary(early[n]) == OK, "early send %d" % n)
		await process_frame
	if not await _wait(func() -> bool: return b.received.size() >= 5, "B gets the early frames"):
		return false
	var d := _seat("D-late", true, true, OFF)
	if not await _enter([d], code):
		return false
	if not await _wait(func() -> bool: return a.client.get_players().size() == 3, "A sees D"):
		return false
	var d_index := _index(a, d)
	var mark := a.sent().size()
	var late: Array[PackedByteArray] = []
	for n: int in 5:
		late.append(_snapshot(10 + n, n))
		_expect(a.client.send_game_data_binary(late[n]) == OK, "late send %d" % n)
		await process_frame
	if not await _wait(
		func() -> bool: return d.received.size() >= 5 and b.received.size() >= 10,
		"D and B get the late frames"
	):
		return false
	await _frames(10)
	_expect(d.received == late, "D gets every frame sent after it joined")
	_expect(b.received == early + late, "B gets all ten in order")
	_expect_sender(d, a, "late joiner")
	var first := FramesScript.decode_client(a.sent()[mark], true)
	print("NOTE first frame after D (index %d) joined: %s" % [d_index, _key(first)])
	if _native:
		var basis: int = first.get("basis", -1)
		var resets: bool = first.get("reset", false)
		var stream: bool = first.get("codec", -1) == 1
		_expect(stream and resets, "the stream resets for D")
		_expect(basis >= d_index, "the reset basis covers D")
	else:
		var stateless: bool = first.get("codec", -1) == 0
		_expect(stateless, "zstd after the join")
	return true


func _seat(name: String, compact: bool, codecs: bool, batching: int) -> Seat:
	var seat := Seat.new()
	seat.name = name
	var config := ConfigScript.new()
	config.app_id = _app_id
	config.endpoint_url = "%s/v3/ws" % _base_url
	config.protocol_version = 3
	config.game_data_format = "message_pack"
	_request(config, compact)
	config.game_data_codecs = codecs
	config.game_data_batching = batching as ConfigScript.GameDataBatching
	config.batch_max_delay_sec = 0.05
	_expect(seat.client.configure(config) == OK, name + " configure")
	seat.client.transport = RecordingTransport.new()
	# Batching and auto_poll need the engine loop.
	root.add_child(seat.client)
	seat.client.protocol_info.connect(
		func(info: TypesScript.ProtocolInfo) -> void: seat.protocol = info
	)
	seat.client.room_joined.connect(
		func(info: TypesScript.RoomJoinedInfo) -> void: seat.room = info
	)
	seat.client.reconnected.connect(
		func(info: TypesScript.RoomJoinedInfo, _missed: Array[TypesScript.DecodedEvent]) -> void:
			seat.room = info
			seat.reconnected += 1
	)
	seat.client.player_reconnected.connect(
		func(player_id: String) -> void: seat.player_reconnects.append(player_id)
	)
	seat.client.game_data_received.connect(
		func(sender: String, data: Variant) -> void: seat.tagged.append([sender, _tag_of(data)])
	)
	seat.client.game_data_binary_received.connect(
		func(sender: String, _encoding: int, payload: PackedByteArray) -> void:
			seat.received.append(payload)
			seat.senders.append(sender)
			var decoded := MsgpackScript.decode(payload)
			seat.tagged.append([sender, _tag_of(decoded.get("value"))])
	)
	seat.client.protocol_error.connect(
		func(message: String) -> void:
			seat.errors.append(message)
			_failures.append("%s protocol_error: %s" % [name, message])
	)
	seat.client.server_error.connect(
		func(message: String, code: int) -> void:
			_failures.append("%s server_error %d: %s" % [name, code, message])
	)
	_hook(seat)
	_expect(seat.client.connect_to_server() == OK, name + " connect")
	_seats.append(seat)
	return seat


## Issue #607 moves the compact request into SignalFishConfig.compact_game_data
## and refuses the listed token; before it, the drill lists the token.
func _request(config: ConfigScript, compact: bool) -> void:
	var listed := PackedStringArray([ADDRESSED])
	if "compact_game_data" in config:
		config.set("compact_game_data", compact)
	elif compact:
		listed.append(COMPACT)
	config.requested_capabilities = listed


func _hook(seat: Seat) -> void:
	seat.client.transport.packet_received.connect(
		func(payload: PackedByteArray, is_text: bool) -> void:
			if not is_text:
				seat.inbound.append(payload)
	)


func _enter(seats: Array, code: String) -> bool:
	for seat: Seat in seats:
		if not await _wait(func() -> bool: return seat.protocol != null, seat.name + " protocol"):
			return false
	for seat: Seat in seats:
		var params := ClientScript.JoinRoomParams.new()
		params.game_name = "godot-interop"
		params.player_name = "P" + seat.name.get_slice("-", 0)
		params.room_code = code
		params.max_players = 4
		params.supports_authority = false
		_expect(seat.client.join_room(params) == OK, seat.name + " join")
		if not await _wait(func() -> bool: return seat.room != null, seat.name + " room"):
			return false
	if seats.size() == 1:
		return true
	var first: Seat = seats[0]
	var want := seats.size()
	return await _wait(func() -> bool: return first.client.get_players().size() >= want, "roster")


func _close_seats() -> void:
	for seat: Seat in _seats:
		if seat.client.get_connection_state() == ClientScript.ConnectionState.CONNECTED:
			seat.client.close()
	_seats.clear()


func _closed(seat: Seat) -> bool:
	return (
		seat.client.get_connection_state()
		in [
			ClientScript.ConnectionState.CLOSED,
			ClientScript.ConnectionState.DISCONNECTED,
			ClientScript.ConnectionState.FAILED,
		]
	)


func _send_tag(seat: Seat, tag: String, delivery_class: int, key: int) -> void:
	var result := seat.client.send_game_data_binary(_tag(tag), delivery_class, key)
	_expect(result == OK, "%s send %s" % [seat.name, tag])


## A v3 text GameData with a class, sent past the client API.
func _send_text_class(seat: Seat, tag: String, delivery_class: String, key: int) -> void:
	var data := {"data": {"tag": tag}}
	if not delivery_class.is_empty():
		data["class"] = delivery_class
	if key >= 0:
		data["key"] = key
	var text := JSON.stringify({"type": "GameData", "data": data})
	_expect(seat.client.transport.send_text(text) == OK, "%s text %s" % [seat.name, tag])


func _tag(tag: String) -> PackedByteArray:
	var encoded := MsgpackScript.encode({"tag": tag})
	return encoded["bytes"]


static func _tag_of(value: Variant) -> String:
	if value is Dictionary:
		var dict: Dictionary = value
		return str(dict.get("tag", ""))
	return ""


func _tags(seat: Seat) -> Array[String]:
	var tags: Array[String] = []
	for row: Array in seat.tagged:
		tags.append(row[1])
	return tags


func _wait_tags(seat: Seat, tags: Array, label: String) -> bool:
	return await _wait(
		func() -> bool:
			var seen := _tags(seat)
			for tag: String in tags:
				if not seen.has(tag):
					return false
			return true,
		label
	)


## Every tag names its sender seat first ("B-latest", "C2-to-B").
func _check_senders(receiver: Seat, senders: Dictionary) -> void:
	for row: Array in receiver.tagged:
		var tag: String = row[1]
		var sender: Seat = senders.get(tag.left(1))
		if sender == null:
			_failures.append("%s got unexpected tag %s" % [receiver.name, tag])
		elif row[0] != sender.client.get_player_id():
			_failures.append("%s: %s came from %s" % [receiver.name, tag, row[0]])


func _expect_sender(receiver: Seat, sender: Seat, label: String) -> void:
	for id: String in receiver.senders:
		if id != sender.client.get_player_id():
			_failures.append("%s: wrong sender %s" % [label, id])
			return


func _index(holder: Seat, of: Seat) -> int:
	return holder.client._compact.table.live_index_of(of.client.get_player_id())


func _codec_counts(frames: Array[PackedByteArray]) -> Dictionary:
	var counts := {}
	for frame_bytes: PackedByteArray in frames:
		var key := _key(FramesScript.decode_client(frame_bytes, true))
		counts[key] = counts.get(key, 0) + 1
	return counts


## The frame kind: plain, or the codec id with its reset and batch flags.
static func _key(decoded: Dictionary) -> String:
	if decoded.get("codec", -1) == -1:
		return "plain"
	return (
		"codec%d%s%s"
		% [
			decoded["codec"],
			"+reset" if decoded.get("reset", false) else "",
			"+batch" if decoded.get("batch", false) else "",
		]
	)


static func _bytes(frames: Array[PackedByteArray]) -> int:
	var total := 0
	for frame_bytes: PackedByteArray in frames:
		total += frame_bytes.size()
	return total


func _input(index: int, tick: int) -> PackedByteArray:
	var value := {
		"n": index,
		"t": tick,
		"b": 0x0011 if tick % 30 < 15 else 0x0101,
		"x": snappedf(sin(tick * 0.05), 0.001),
		"y": snappedf(cos(tick * 0.05), 0.001),
	}
	var encoded := MsgpackScript.encode(value)
	return encoded["bytes"]


func _snapshot(index: int, tick: int) -> PackedByteArray:
	var entities := []
	for id: int in 12:
		var base := id * 1.5 + tick * 0.25
		entities.append(
			[id, "player" if id % 3 == 0 else "bullet", base, 0.0, 10.0, 0.25, 100 - id % 4 * 5]
		)
	var encoded := MsgpackScript.encode({"n": index, "t": tick, "e": entities})
	return encoded["bytes"]


func _code(prefix: String) -> String:
	return "%s%05d" % [prefix, Time.get_ticks_usec() % 100000]


func _wait(condition: Callable, label: String, timeout_ms := 10000) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await process_frame
	_failures.append("timed out: " + label)
	return false


func _frames(count: int) -> void:
	for _frame: int in count:
		await process_frame


func _expect(passed: bool, label: String) -> void:
	if not passed:
		_failures.append(label)


func _finish() -> void:
	_close_seats()
	await _frames(5)
	for failure: String in _failures:
		push_error(failure)
	print("INTEROP_PASS" if _failures.is_empty() else "INTEROP_FAIL %d" % _failures.size())
	quit(0 if _failures.is_empty() else 1)

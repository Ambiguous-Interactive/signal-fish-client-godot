extends RefCounted

## Compact game data through the client (issue #600): the capability
## request and echo checks, the sender-index lifecycle, the map from compact
## frames to the game-data signals, and compact sends. Frames are byte-pinned
## hex in the server's `docs/protocol.md` "Compact game data" layout.

const ClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")
const ConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const SFGameDataCodecsScript = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const SFMsgpackScript = preload("res://addons/signal_fish/protocol/sf_msgpack.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const FakeTransport = preload("res://tests/transport/sf_fake_transport.gd")
const Fixtures = preload("res://tests/client/client_fixtures.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const COMPACT := "compact_game_data"
const ADDRESSED := "addressed_binary_game_data"
const PLAYER_A := Fixtures.PLAYER_A
const PLAYER_B := Fixtures.PLAYER_B
const PLAYER_C := "10000000-0000-0000-0000-000000000003"
const MSGPACK := "81a17801"
const MSGPACK_ENC := SFTypesScript.GameDataEncoding.MESSAGE_PACK
const LATEST := SFSessionTypesScript.DeliveryClass.LATEST
const VOLATILE := SFSessionTypesScript.DeliveryClass.VOLATILE
const SECRET_JSON := '{"secret":"PAYLOAD-MARKER","secret":1}'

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
		_test_request_is_recorded_only_after_authenticate_is_sent,
		_test_a_stale_authenticate_keeps_the_redial_request,
		_test_echo_negotiates_compact_frames,
		_test_unrequested_or_pre_v3_echo_is_a_violation,
		_test_every_protocol_info_has_its_echo_checked,
		_test_compact_frames_map_to_game_data_signals,
		_test_json_connection_reads_json_frames,
		_test_violations_never_surface_the_payload,
		_test_binary_sends_become_compact_frames,
		_test_classified_sends_need_compact,
		_test_addressed_compact_frames,
		_test_lifecycle_messages_drive_the_table,
		_test_snapshots_must_name_every_index,
		_test_the_table_follows_the_kept_roster,
		_test_a_report_past_the_range_bound_is_dropped,
		_test_table_clears_on_room_exit_and_connection_end,
		_test_reconnected_snapshot_replaces_the_table,
		_test_binary_before_protocol_info_is_dropped,
		_test_v3_requests_compact_by_default,
		_test_an_unechoed_request_keeps_v3_frames,
		_test_the_app_can_turn_compact_off,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_request_is_recorded_only_after_authenticate_is_sent() -> void:
	var client := _client(_config("message_pack", [COMPACT]))
	var fake: FakeTransport = client.transport
	fake.busy_on_send = true
	fake.inject_open()
	_assert_equal(false, client._compact.requested, "a refused Authenticate records no request")
	client.free()
	var sent := _client(_config("message_pack", [COMPACT]))
	var sent_fake: FakeTransport = sent.transport
	sent_fake.inject_open()
	_assert_equal(true, sent._compact.requested, "a sent Authenticate records the request")
	var authenticate: Dictionary = JSON.parse_string(sent_fake.sent_text[0])
	var data: Dictionary = authenticate["data"]
	var tokens: Array = data["requested_capabilities"]
	_assert_equal([COMPACT, "game_data_codecs"], tokens, "Authenticate carries the tokens")
	var local_ids := []
	for id: int in SFGameDataCodecsScript.local_codec_ids():
		local_ids.append(float(id))
	_assert_equal(local_ids, data["game_data_codecs"], "Authenticate lists the local codecs")
	sent.free()
	_done()


## A handler can redial while the first Authenticate send fails. The failed
## send must not clear the request of the new connection.
func _test_a_stale_authenticate_keeps_the_redial_request() -> void:
	var client := _client(_config("message_pack", [COMPACT]))
	var first: FakeTransport = client.transport
	first.fail_on_send = true
	var redials: Array[FakeTransport] = []
	client.connection_failed.connect(
		func(_error: String) -> void:
			if not redials.is_empty():
				return
			var second := FakeTransport.new()
			redials.append(second)
			client.transport = second
			_assert_equal(OK, client.connect_to_server("ws://example.test/socket"), "redial")
			second.inject_open()
	)
	first.inject_open()
	_assert_equal(1, redials.size(), "the failed send redialed once")
	_assert_equal(1, redials[0].sent_text.size(), "the redial sent its Authenticate")
	_assert_equal(true, client._compact.requested, "the redial keeps its request")
	var errors := _errors(client)
	redials[0].inject_server_message(
		{"type": "Authenticated", "data": Fixtures.authenticated_data()}
	)
	_inject_protocol_info(client, 3, [COMPACT])
	_assert_equal([], errors, "the echo on the redial is not unrequested")
	_assert_equal(true, client.has_compact_game_data(), "the redial negotiates compact")
	client.free()
	_done()


func _test_echo_negotiates_compact_frames() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	_assert_equal(true, client.has_compact_game_data(), "echo negotiates compact frames")
	_assert_equal(false, client.has_addressed_binary_game_data(), "addressed stays off")
	client.free()
	var unechoed := _authenticated(_config("message_pack", [COMPACT]))
	var errors := _errors(unechoed)
	_inject_protocol_info(unechoed, 3, [])
	_assert_equal(false, unechoed.has_compact_game_data(), "no echo, no compact frames")
	_assert_equal([], errors, "a missing echo is not a violation")
	unechoed.free()
	_done()


func _test_unrequested_or_pre_v3_echo_is_a_violation() -> void:
	var rows := [
		[[], 3, "lifecycle violation: ProtocolInfo enabled unrequested compact_game_data"],
		[[COMPACT], 2, "lifecycle violation: ProtocolInfo advertised compact_game_data below"],
		[[COMPACT], 0, "lifecycle violation: ProtocolInfo advertised compact_game_data below"],
	]
	for row: Array in rows:
		var requested: Array = row[0]
		var version: int = row[1]
		var expected: String = row[2]
		var client := _authenticated(_config("message_pack", requested))
		var errors := _errors(client)
		var infos: Array[int] = [0]
		client.protocol_info.connect(func(_info: SFTypesScript.ProtocolInfo) -> void: infos[0] += 1)
		_inject_protocol_info(client, version, [COMPACT])
		var label := "requested %s v%d" % [requested, version]
		_assert_equal(1, errors.size(), label + " reports one violation")
		_assert_contains(errors, expected, label)
		_assert_equal(0, infos[0], label + " drops the ProtocolInfo")
		_assert_equal(false, client.has_compact_game_data(), label + " stays off")
		client.free()
	_done()


func _test_every_protocol_info_has_its_echo_checked() -> void:
	# An unrequested echo on a repeat is still unrequested.
	var plain := _authenticated(_config("message_pack", []))
	var plain_errors := _errors(plain)
	_inject_protocol_info(plain, 3, [])
	_inject_protocol_info(plain, 3, [COMPACT])
	_assert_contains(plain_errors, "enabled unrequested compact_game_data", "repeat echo checked")
	_assert_equal(false, plain.has_compact_game_data(), "repeat cannot switch compact on")
	plain.free()
	# A repeat may not switch compact frames off.
	var compact := _compact_room("message_pack", [COMPACT])
	var errors := _errors(compact)
	_inject_protocol_info(compact, 3, [])
	_assert_contains(errors, "a repeated ProtocolInfo changed compact_game_data", "repeat off")
	_assert_equal(true, compact.has_compact_game_data(), "repeat keeps compact frames")
	# A repeat that matches is absorbed: the table survives it.
	errors.clear()
	_inject_protocol_info(compact, 3, [COMPACT])
	_assert_equal([], errors, "matching repeat is absorbed")
	var events := _events(compact)
	_inject(compact, "04 01 01 " + MSGPACK)
	_assert_equal([["binary", PLAYER_B, MSGPACK_ENC, _hex(MSGPACK)]], events, "table survives")
	compact.free()
	# A requested repeat may not switch compact frames on either.
	var late := _authenticated(_config("message_pack", [COMPACT]))
	var late_errors := _errors(late)
	_inject_protocol_info(late, 3, [])
	_inject_protocol_info(late, 3, [COMPACT])
	_assert_contains(late_errors, "a repeated ProtocolInfo changed compact_game_data", "late on")
	_assert_equal(false, late.has_compact_game_data(), "late echo stays off")
	late.free()
	_done()


func _test_compact_frames_map_to_game_data_signals() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var events := _events(client)
	_inject(client, "04 01 01 " + MSGPACK)
	_inject(client, "05 01 02 07 " + MSGPACK)
	_inject(client, "06 01 03 " + MSGPACK)
	_inject(client, "00 01 04 " + _text_hex('{"x":1}'))
	_inject(client, "01 01 05 07 " + _text_hex("[1,2]"))
	_inject(client, "02 01 06 " + _text_hex("null"))
	var payload := _hex(MSGPACK)
	var expected := [
		["binary", PLAYER_B, MSGPACK_ENC, payload],
		["binary", PLAYER_B, MSGPACK_ENC, payload],
		["binary", PLAYER_B, MSGPACK_ENC, payload],
		["data", PLAYER_B, {"x": 1.0}],
		["data", PLAYER_B, [1.0, 2.0]],
		["data", PLAYER_B, null],
	]
	_assert_equal(expected, events, "every class maps to the game-data signals")
	_assert_equal([], errors, "valid frames report nothing")
	client.free()
	var decoding_config := _config("message_pack", [COMPACT])
	decoding_config.decode_msgpack_payloads = true
	var decoding := _compact_room_with(decoding_config)
	var decoded := _events(decoding)
	_inject(decoding, "05 01 01 07 " + MSGPACK)
	_assert_equal([["data", PLAYER_B, {"x": 1}]], decoded, "msgpack decode applies")
	decoding.free()
	_done()


func _test_json_connection_reads_json_frames() -> void:
	var client := _compact_room("json", [COMPACT])
	var errors := _errors(client)
	var events := _events(client)
	_inject(client, "01 01 01 07 " + _text_hex('{"x":1}'))
	_assert_equal([["data", PLAYER_B, {"x": 1.0}]], events, "json frame on a json connection")
	_inject(client, "04 01 02 " + MSGPACK)
	_assert_equal(1, events.size(), "message_pack frame is refused on a json connection")
	_assert_contains(errors, "enc message_pack, which is neither json nor the negotiated json", "")
	client.free()
	_done()


func _test_violations_never_surface_the_payload() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var events := _events(client)
	var secret := _text_hex(SECRET_JSON)
	var rows := [
		["00 09 01 " + secret, "compact frame names unknown sender_index 9"],
		["84 01 01 " + secret, "compact frame header has the reserved bit set; dropped"],
		["03 01 01 " + secret, "compact frame class 11 is refused; dropped"],
		["00 01 00 " + secret, "compact frame seq must be at least 1; dropped"],
		["00 81 00 01 " + secret, "sender_index varint is not in its shortest form"],
		["08 01 01 " + secret, "enc rkyv, which is neither json nor the negotiated message_pack"],
		["10 01 01 " + secret, "an addressed frame, but this session takes no addressed data"],
		["00 01 01 " + secret, "compact JSON game-data payload repeats an object key; dropped"],
		["00 01 02 " + _text_hex('{"x":'), "payload is not one JSON value; dropped"],
		["00 01 03 ff fe", "compact JSON game-data payload is not UTF-8 text; dropped"],
		["00 01 04", "payload is not one JSON value; dropped"],
	]
	for row: Array in rows:
		var wire: String = row[0]
		var expected: String = row[1]
		errors.clear()
		_inject(client, wire)
		_assert_equal(1, errors.size(), wire + " reports one violation")
		_assert_contains(errors, expected, wire)
		for error: String in errors:
			_assert_equal(-1, error.find("PAYLOAD-MARKER"), wire + " hides the payload")
	_assert_equal([], events, "no refused frame reaches the game-data signals")
	client.free()
	_done()


func _test_binary_sends_become_compact_frames() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var payload := _hex(MSGPACK)
	_assert_equal(OK, client.send_game_data_binary(payload), "reliable send")
	_assert_equal(OK, client.send_game_data_binary(payload, LATEST, 7), "latest send")
	_assert_equal(OK, client.send_game_data_binary(payload, LATEST, 300), "latest key 300")
	_assert_equal(OK, client.send_game_data_binary(payload, VOLATILE, 9), "volatile send")
	var expected: Array[PackedByteArray] = [
		_hex("04 " + MSGPACK),
		_hex("05 07 " + MSGPACK),
		_hex("05 ac 02 " + MSGPACK),
		_hex("06 " + MSGPACK),
	]
	_assert_equal(expected, fake.sent_binary, "binary sends are compact broadcast frames")
	var text_count := fake.sent_text.size()
	_assert_equal(OK, client.send_game_data({"x": 1}), "json send")
	_assert_equal(text_count + 1, fake.sent_text.size(), "json sends stay text GameData")
	var game_data: Dictionary = JSON.parse_string(fake.sent_text[text_count])
	_assert_equal("GameData", game_data["type"], "json send envelope")
	_assert_equal(4, fake.sent_binary.size(), "json sends add no binary frame")
	_assert_equal(ERR_INVALID_PARAMETER, client.send_game_data_binary(payload, 3), "class 11")
	_assert_equal(ERR_INVALID_PARAMETER, client.send_game_data_binary(payload, LATEST, -1), "")
	var too_big := 4294967296
	_assert_equal(ERR_INVALID_PARAMETER, client.send_game_data_binary(payload, LATEST, too_big), "")
	# The outbound cap counts the compact header.
	client._config.max_outbound_frame_bytes = payload.size() + 1
	_assert_equal(OK, client.send_game_data_binary(payload), "header plus payload at the cap")
	client._config.max_outbound_frame_bytes = payload.size()
	_assert_equal(ERR_INVALID_DATA, client.send_game_data_binary(payload), "header passes the cap")
	_assert_equal(5, fake.sent_binary.size(), "refused sends stay off the wire")
	_assert_equal(4, errors.size(), "each refusal is reported")
	client.free()
	_done()


func _test_classified_sends_need_compact() -> void:
	var client := _compact_room("message_pack", [])
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var payload := _hex(MSGPACK)
	_assert_equal(ERR_UNAVAILABLE, client.send_game_data_binary(payload, LATEST, 7), "latest")
	_assert_equal(ERR_UNAVAILABLE, client.send_game_data_binary(payload, VOLATILE), "volatile")
	_assert_contains(errors, "latest and volatile need compact_game_data", "refusal text")
	_assert_equal(OK, client.send_game_data_binary(payload), "reliable stays legacy")
	_assert_equal([payload], fake.sent_binary, "legacy binary is the bare payload")
	client.free()
	var pending := _authenticated(_config("message_pack", [COMPACT]))
	var pending_fake: FakeTransport = pending.transport
	pending_fake.inject_server_message({"type": "RoomJoined", "data": _room_data([])})
	_assert_equal(ERR_BUSY, pending.send_game_data_binary(payload), "wait for ProtocolInfo")
	_assert_equal([], pending_fake.sent_binary, "nothing before negotiation")
	pending.free()
	_done()


func _test_addressed_compact_frames() -> void:
	var client := _compact_room("message_pack", [ADDRESSED, COMPACT])
	var errors := _errors(client)
	var events := _events(client)
	var fake: FakeTransport = client.transport
	var payload := _hex(MSGPACK)
	_assert_equal(true, client.has_addressed_binary_game_data(), "addressed negotiated")
	_assert_equal(OK, client.send_game_data_binary_to(PLAYER_B, payload), "addressed send")
	_assert_equal([_hex("14 01 " + MSGPACK)], fake.sent_binary, "addressed compact frame")
	_inject(client, "14 01 09 " + MSGPACK)
	_assert_equal([["binary", PLAYER_B, MSGPACK_ENC, payload]], events, "addressed receive")
	fake.inject_server_message(
		{"type": "PlayerReconnected", "data": _reconnect_data(PLAYER_B, 2, 5)}
	)
	_assert_equal(OK, client.send_game_data_binary_to(PLAYER_B, payload), "after reconnect")
	_assert_equal(_hex("14 05 " + MSGPACK), fake.sent_binary[1], "the new index is the target")
	fake.inject_server_message({"type": "PlayerLeft", "data": _left(PLAYER_B, 2, 0)})
	_assert_equal(ERR_UNAVAILABLE, client.send_game_data_binary_to(PLAYER_B, payload), "left")
	_assert_contains(errors, "the recipient has no live sender_index in this room", "left text")
	_assert_equal(2, fake.sent_binary.size(), "no frame to a departed player")
	client.free()
	# A compact connection addresses data in every format, json too.
	var json := _compact_room("json", [ADDRESSED, COMPACT])
	var json_events := _events(json)
	_assert_equal(true, json.has_addressed_binary_game_data(), "json addressed negotiated")
	_inject(json, "10 01 09 " + _text_hex('{"x":1}'))
	_assert_equal([["data", PLAYER_B, {"x": 1.0}]], json_events, "addressed json receive")
	json.free()
	_done()


func _test_lifecycle_messages_drive_the_table() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var events := _events(client)
	var fake: FakeTransport = client.transport
	fake.inject_server_message({"type": "PlayerJoined", "data": {"player": _player(PLAYER_C, 2)}})
	_inject(client, "04 02 01 " + MSGPACK)
	_assert_equal(PLAYER_C, _sender(events, 0), "a joined index resolves")
	fake.inject_server_message(
		{"type": "PlayerReconnected", "data": _reconnect_data(PLAYER_B, 2, 5)}
	)
	_inject(client, "04 01 01 " + MSGPACK)
	_assert_equal(PLAYER_B, _sender(events, 1), "the old index drains old data")
	_inject(client, "04 05 01 " + MSGPACK)
	_assert_equal(PLAYER_B, _sender(events, 2), "the new index resolves")
	_assert_equal([], errors, "the lifecycle so far is valid")
	_inject(client, "04 01 02 " + MSGPACK)
	_assert_contains(errors, "unknown sender_index 1", "the new index retired the old one")
	fake.inject_server_message({"type": "PlayerLeft", "data": _left(PLAYER_C, 1, 2)})
	_inject(client, "04 02 02 " + MSGPACK)
	_assert_equal(PLAYER_C, _sender(events, 3), "a departed index drains to final_seq")
	_inject(client, "04 02 03 " + MSGPACK)
	_assert_contains(errors, "unknown sender_index 2", "final_seq retired the index")
	fake.inject_server_message({"type": "PlayerLeft", "data": _left(PLAYER_B, 2, 4)})
	_inject(client, "04 05 02 " + MSGPACK)
	_assert_equal(5, events.size(), "the departed index still drains")
	fake.inject_server_message({"type": "DeliveryReport", "data": _report(PLAYER_B, 2, 3, 4)})
	_inject(client, "04 05 05 " + MSGPACK)
	_assert_contains(errors, "unknown sender_index 5", "report gaps retired the index")
	_assert_equal(5, events.size(), "retired indexes deliver nothing")
	client.free()
	_done()


func _test_snapshots_must_name_every_index() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var joined: Array[String] = []
	client.player_joined.connect(
		func(player: SFTypesScript.PlayerInfo) -> void: joined.append(player.id)
	)
	var unindexed := _player(PLAYER_C, 0)
	unindexed.erase("sender_index")
	fake.inject_server_message({"type": "PlayerJoined", "data": {"player": unindexed}})
	_assert_contains(errors, "compact PlayerJoined player %s omitted" % PLAYER_C, "join")
	_assert_equal([], joined, "an unindexed join is dropped")
	_assert_equal(2, client.get_players().size(), "the roster ignores the dropped join")
	fake.inject_server_message({"type": "PlayerJoined", "data": {"player": _player(PLAYER_C, 1)}})
	_assert_contains(errors, "sender_index 1 already names another incarnation", "reuse")
	var reconnects: Array[String] = []
	client.player_reconnected.connect(func(id: String) -> void: reconnects.append(id))
	var missing := _reconnect_data(PLAYER_B, 2, 5)
	missing.erase("sender_index")
	fake.inject_server_message({"type": "PlayerReconnected", "data": missing})
	_assert_contains(errors, "compact PlayerReconnected player %s omitted" % PLAYER_B, "reconnect")
	_assert_equal([], reconnects, "an unindexed reconnect is dropped")
	var rooms: Array[String] = []
	client.room_joined.connect(
		func(info: SFTypesScript.RoomJoinedInfo) -> void: rooms.append(info.room_id)
	)
	var bad_room := _room_data([_player(PLAYER_A, 0), unindexed])
	fake.inject_server_message({"type": "RoomJoined", "data": bad_room})
	_assert_contains(errors, "compact RoomJoined player %s omitted" % PLAYER_C, "room")
	_assert_equal([], rooms, "an unindexed RoomJoined is dropped")
	var spectating := Fixtures.spectator_joined_data()
	spectating["current_players"] = [_player(PLAYER_A, 3), _player(PLAYER_C, 3)]
	fake.inject_server_message({"type": "SpectatorJoined", "data": spectating})
	_assert_contains(errors, "SpectatorJoined assigns sender_index 3 to more than one", "dup")
	_assert_equal(5, errors.size(), "each violation is reported once")
	# A refused message leaves the table as it was.
	var events := _events(client)
	_inject(client, "04 01 01 " + MSGPACK)
	_assert_equal(PLAYER_B, _sender(events, 0), "refused snapshots keep the table")
	_assert_equal(5, errors.size(), "the kept index still resolves")
	client.free()
	_done()


## The client keeps the first roster entry of a repeated player. The table
## must name the same incarnation, so addressed sends match the roster.
func _test_the_table_follows_the_kept_roster() -> void:
	var client := _authenticated(_config("message_pack", [COMPACT]))
	_inject_protocol_info(client, 3, [COMPACT])
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var players := [_player(PLAYER_A, 0), _player(PLAYER_B, 1), _player(PLAYER_B, 9)]
	fake.inject_server_message({"type": "RoomJoined", "data": _room_data(players)})
	_assert_equal(1, errors.size(), "the repeated player is reported")
	_assert_equal(1, client._compact.table.live_index_of(PLAYER_B), "the kept index is live")
	_assert_equal(-1, client._compact.table.status_of(9), "the dropped entry is not indexed")
	_assert_equal(2, client._compact.table.size(), "the table holds the kept roster")
	client.free()
	_done()


## A report whose ranges would pass the table's pending-range bound is a
## violation: it is dropped whole, so no range is lost in silence.
func _test_a_report_past_the_range_bound_is_dropped() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var reports: Array[int] = []
	client.delivery_report.connect(
		func(report: SFSessionTypesScript.DeliveryReportInfo) -> void:
			reports.append(report.gaps.size())
	)
	for start: int in range(0, 1024, 256):
		var gaps: Array = []
		for offset: int in 256:
			var seq := 2 * (start + offset + 1)
			gaps.append(_report(PLAYER_B, 1, seq, seq)["gaps"][0])
		fake.inject_server_message(
			{"type": "DeliveryReport", "data": {"per_class": {}, "gaps": gaps}}
		)
	_assert_equal([256, 256, 256, 256], reports, "reports up to the bound apply")
	_assert_equal([], errors, "no violation up to the bound")
	fake.inject_server_message({"type": "DeliveryReport", "data": _report(PLAYER_B, 1, 5000, 5000)})
	_assert_equal(4, reports.size(), "the report past the bound is dropped")
	_assert_contains(errors, "pending ranges, above the bound of 1024", "bound violation")
	_assert_equal(1024, client._compact.table.pending_ranges(), "the dropped report kept state")
	fake.inject_server_message({"type": "DeliveryReport", "data": _report(PLAYER_B, 1, 1, 1)})
	_assert_equal(5, reports.size(), "a report that fills the hole applies at the bound")
	_assert_equal(1023, client._compact.table.pending_ranges(), "seq 1 absorbs the range at 2")
	client.free()
	_done()


func _test_table_clears_on_room_exit_and_connection_end() -> void:
	var client := _compact_room("message_pack", [COMPACT])
	var fake: FakeTransport = client.transport
	_assert_equal(2, client._compact.table.size(), "RoomJoined fills the table")
	fake.inject_server_message({"type": "RoomLeft"})
	_assert_equal(0, client._compact.table.size(), "RoomLeft clears the table")
	var spectating := Fixtures.spectator_joined_data()
	spectating["current_players"] = [_player(PLAYER_A, 6)]
	fake.inject_server_message({"type": "SpectatorJoined", "data": spectating})
	var events := _events(client)
	_inject(client, "04 06 01 " + MSGPACK)
	_assert_equal(PLAYER_A, _sender(events, 0), "SpectatorJoined replaces the table")
	_assert_equal(1, client._compact.table.size(), "spectator table size")
	(
		fake
		. inject_server_message(
			{
				"type": "SpectatorLeft",
				"data": {"room_id": Fixtures.ROOM_ID, "reason": "voluntary_leave"},
			}
		)
	)
	_assert_equal(0, client._compact.table.size(), "SpectatorLeft clears the table")
	fake.inject_server_message({"type": "RoomJoined", "data": _room_data(_room_players())})
	_assert_equal(2, client._compact.table.size(), "a new room refills the table")
	fake.inject_close(1000, "bye")
	_assert_equal(0, client._compact.table.size(), "connection end clears the table")
	_assert_equal(false, client.has_compact_game_data(), "no compact frames without a link")
	client.free()
	_done()


func _test_reconnected_snapshot_replaces_the_table() -> void:
	var client := ClientScript.new()
	var errors := _errors(client)
	var config := _config("message_pack", [COMPACT])
	config.endpoint_url = "ws://example.test/socket"
	_assert_equal(OK, client.configure(config), "configure")
	client.transport = FakeTransport.new()
	var fake: FakeTransport = client.transport
	_assert_equal(OK, client.reconnect(PLAYER_A, Fixtures.ROOM_ID, "token"), "reconnect dial")
	fake.inject_open()
	fake.inject_server_message({"type": "Authenticated", "data": Fixtures.authenticated_data()})
	_inject_protocol_info(client, 3, [COMPACT])
	var data := _room_data([_player(PLAYER_A, 7), _player(PLAYER_B, 8)])
	data["missed_events"] = []
	fake.inject_server_message({"type": "Reconnected", "data": data})
	var events := _events(client)
	_inject(client, "04 08 01 " + MSGPACK)
	_assert_equal(PLAYER_B, _sender(events, 0), "Reconnected indexes resolve")
	_inject(client, "04 01 01 " + MSGPACK)
	_assert_contains(errors, "unknown sender_index 1", "only the snapshot indexes resolve")
	_assert_equal(1, errors.size(), "one violation")
	client.free()
	_done()


func _test_binary_before_protocol_info_is_dropped() -> void:
	var client := _authenticated(_config("message_pack", [COMPACT]))
	var errors := _errors(client)
	var events := _events(client)
	_inject(client, "04 01 01 " + MSGPACK)
	_assert_contains(errors, "binary frame before ProtocolInfo settled compact_game_data", "")
	_assert_equal([], events, "nothing surfaces before negotiation")
	client.free()
	_done()


## Issue #607: a v3 configuration requests compact frames, and codecs with
## them. Below v3 the client asks for neither.
func _test_v3_requests_compact_by_default() -> void:
	var local_ids := []
	for id: int in SFGameDataCodecsScript.local_codec_ids():
		local_ids.append(float(id))
	for version: int in [0, 2, 3]:
		var config := _default_config()
		config.protocol_version = version
		var client := _client(config)
		var data := _authenticate_data(client)
		client.free()
		var label := "v%d default" % version
		if version < 3:
			_assert_equal(false, data.has("requested_capabilities"), label + " asks for none")
			_assert_equal(false, data.has("game_data_codecs"), label + " lists no codecs")
			continue
		var tokens: Variant = data.get("requested_capabilities")
		_assert_equal([COMPACT, "game_data_codecs"], tokens, label + " tokens")
		_assert_equal(local_ids, data.get("game_data_codecs"), label + " codec ids")
	_done()


## A server with protocol.enable_compact_game_data off, or one older than the
## capability, does not echo the request. The client keeps v3 frames and
## reports nothing (#607).
func _test_an_unechoed_request_keeps_v3_frames() -> void:
	var switch_off := Fixtures.protocol_info()
	switch_off["capabilities"] = ["reconnection", "spectator_relay"]
	var no_field := Fixtures.protocol_info()
	no_field.erase("capabilities")
	var v2_only := Fixtures.protocol_info()
	v2_only["protocol_version"] = 2
	var rows := [["switch off", switch_off], ["no capabilities field", no_field], ["v2", v2_only]]
	var payload := _hex(MSGPACK)
	var configs := {"set": _config("message_pack", [COMPACT]), "default": _default_config()}
	for setting: String in configs:
		var config: ConfigScript = configs[setting]
		for row: Array in rows:
			var base: Dictionary = row[1]
			var info := base.duplicate(true)
			var v3: bool = info.get("protocol_version", 3) == 3
			info["protocol_version"] = 3 if v3 else 2
			var label := "%s, %s request" % [row[0], setting]
			var client := _client(config)
			var fake: FakeTransport = client.transport
			var data := _authenticate_data(client)
			var tokens: Array = data.get("requested_capabilities", [])
			_assert_equal(true, COMPACT in tokens, label + " asks for compact frames")
			fake.inject_server_message(
				{"type": "Authenticated", "data": Fixtures.authenticated_data()}
			)
			var errors := _errors(client)
			var events := _events(client)
			fake.inject_server_message({"type": "ProtocolInfo", "data": info})
			fake.inject_server_message({"type": "RoomJoined", "data": _room_data([])})
			_assert_equal(false, client.has_compact_game_data(), label + " stays on v3 frames")
			_assert_equal(OK, client.send_game_data_binary(payload), label + " reliable send")
			_assert_equal([payload], fake.sent_binary, label + " sends the bare payload")
			var latest := client.send_game_data_binary(payload, LATEST, 7)
			_assert_equal(ERR_UNAVAILABLE, latest, label + " refuses latest")
			var frame := {
				"from_player": PLAYER_B.replace("-", "").hex_decode(),
				"encoding": "message_pack",
				"payload": payload,
			}
			if v3:
				frame["seq"] = 1
				frame["epoch"] = 1
			var encoded := SFMsgpackScript.encode(frame)
			var bytes: PackedByteArray = encoded["bytes"]
			fake.inject_binary(bytes)
			var expected := [["binary", PLAYER_B, MSGPACK_ENC, payload]]
			_assert_equal(expected, events, label + " receives the frame")
			_assert_equal(
				["send_game_data_binary: latest and volatile need compact_game_data"],
				errors,
				label + " reports only the refused class"
			)
			client.free()
	_done()


## compact_game_data = false sends no compact request and so no codec
## request. The client owns the token, as it owns game_data_codecs.
func _test_the_app_can_turn_compact_off() -> void:
	var config := _default_config()
	config.compact_game_data = false
	config.requested_capabilities = PackedStringArray([ADDRESSED])
	var client := _client(config)
	var data := _authenticate_data(client)
	_assert_equal([ADDRESSED], data.get("requested_capabilities"), "only the listed token")
	_assert_equal(false, data.has("game_data_codecs"), "no codec ids")
	_assert_equal(false, client._compact.requested, "no compact request is recorded")
	client.free()
	var listed := _default_config()
	listed.requested_capabilities = PackedStringArray([COMPACT])
	var expected := "requested_capabilities must not list compact_game_data; set compact_game_data"
	_assert_equal(expected, listed.validation_error(), "the listed token is refused")
	var refused := ClientScript.new()
	_assert_equal(ERR_INVALID_DATA, refused.configure(listed), "configure refuses it")
	refused.free()
	_done()


func _default_config() -> ConfigScript:
	var config := ConfigScript.new()
	config.app_id = "test-app"
	config.protocol_version = 3
	config.game_data_format = "message_pack"
	return config


## Opens the fake transport and returns the data of the sent Authenticate.
func _authenticate_data(client: ClientScript) -> Dictionary:
	var fake: FakeTransport = client.transport
	fake.inject_open()
	var authenticate: Dictionary = JSON.parse_string(fake.sent_text[0])
	var data: Dictionary = authenticate["data"]
	return data


func _config(format: String, capabilities: Array) -> ConfigScript:
	var config := ConfigScript.new()
	config.app_id = "test-app"
	config.sdk_version = "0.1.0"
	config.platform = "linux"
	config.protocol_version = 3
	config.game_data_format = format
	config.compact_game_data = COMPACT in capabilities
	config.requested_capabilities = _listed(capabilities)
	return config


## The tokens to list: the config refuses the compact token (#607).
func _listed(capabilities: Array) -> PackedStringArray:
	var listed := PackedStringArray()
	for token: String in capabilities:
		if token != COMPACT:
			listed.append(token)
	return listed


func _client(config: ConfigScript) -> ClientScript:
	var client := ClientScript.new()
	_assert_equal(OK, client.configure(config), "configure")
	client.transport = FakeTransport.new()
	_assert_equal(OK, client.connect_to_server("ws://example.test/socket"), "connect")
	return client


func _authenticated(config: ConfigScript) -> ClientScript:
	var client := _client(config)
	var fake: FakeTransport = client.transport
	fake.inject_open()
	fake.inject_server_message({"type": "Authenticated", "data": Fixtures.authenticated_data()})
	return client


func _compact_room(format: String, capabilities: Array) -> ClientScript:
	return _compact_room_with(_config(format, capabilities))


## Joins a room with this client (A, index 0) and B (index 1). The server
## echoes every requested capability on v3.
func _compact_room_with(config: ConfigScript) -> ClientScript:
	var client := _authenticated(config)
	var echoed := Array(config.requested_capabilities)
	if config.compact_game_data:
		echoed.append(COMPACT)
	_inject_protocol_info(client, 3, echoed)
	var fake: FakeTransport = client.transport
	fake.inject_server_message({"type": "RoomJoined", "data": _room_data(_room_players())})
	return client


func _inject_protocol_info(client: ClientScript, version: int, capabilities: Array) -> void:
	var info := Fixtures.protocol_info()
	if version > 0:
		info["protocol_version"] = version
	info["capabilities"] = capabilities
	var format := client._config.game_data_format
	info["game_data_formats"] = ["json"] if format == "json" else ["json", format]
	var fake: FakeTransport = client.transport
	fake.inject_server_message({"type": "ProtocolInfo", "data": info})


func _room_players() -> Array:
	return [_player(PLAYER_A, 0), _player(PLAYER_B, 1)]


func _room_data(players: Array) -> Dictionary:
	return Fixtures.room_joined_data({"current_players": players, "current_spectators": []})


func _player(id: String, sender_index: int) -> Dictionary:
	var player := Fixtures.player(id, "P")
	player["epoch"] = 1
	player["seq"] = 0
	player["sender_index"] = sender_index
	return player


func _reconnect_data(id: String, epoch: int, sender_index: int) -> Dictionary:
	var player := _player(id, sender_index)
	player["epoch"] = epoch
	return {"player_id": id, "epoch": epoch, "sender_index": sender_index, "player": player}


func _left(id: String, epoch: int, final_seq: int) -> Dictionary:
	return {"player_id": id, "epoch": epoch, "final_seq": final_seq}


func _report(id: String, epoch: int, from_seq: int, to_seq: int) -> Dictionary:
	var gap := {
		"from_player": id,
		"epoch": epoch,
		"from_seq": from_seq,
		"to_seq": to_seq,
		"reason": "volatile_dropped",
	}
	return {"per_class": {}, "gaps": [gap]}


func _inject(client: ClientScript, wire: String) -> void:
	var fake: FakeTransport = client.transport
	fake.inject_binary(_hex(wire))


func _events(client: ClientScript) -> Array[Array]:
	var events: Array[Array] = []
	client.game_data_received.connect(
		func(sender: String, data: Variant) -> void: events.append(["data", sender, data])
	)
	client.game_data_binary_received.connect(
		func(sender: String, encoding: int, bytes: PackedByteArray) -> void:
			events.append(["binary", sender, encoding, bytes])
	)
	return events


func _errors(client: ClientScript) -> Array[String]:
	var errors: Array[String] = []
	client.protocol_error.connect(func(error: String) -> void: errors.append(error))
	return errors


func _sender(events: Array[Array], index: int) -> String:
	if index >= events.size():
		return "<no event %d>" % index
	var sender: String = events[index][1]
	return sender


func _text_hex(text: String) -> String:
	return text.to_utf8_buffer().hex_encode()


func _hex(text: String) -> PackedByteArray:
	return text.replace(" ", "").hex_decode()


func _assert_contains(errors: Array, expected: String, label: String) -> void:
	for error: Variant in errors:
		if str(error).find(expected) != -1:
			return
	_failures.append("%s: expected an error containing %s, got %s" % [label, expected, errors])


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true

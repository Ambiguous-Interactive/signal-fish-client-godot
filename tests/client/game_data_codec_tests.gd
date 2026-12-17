extends RefCounted

## Game-data codecs through the client (issue #601): the request and echo
## checks, codec frames in, `zstd` selection out, and batching. The layout
## is the server's `docs/protocol.md`, "Game-data codecs".

const ClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")
const ConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const Frames = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const Codec = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")
const Codecs = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const SFMessagesScript = preload("res://addons/signal_fish/protocol/sf_messages.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const FakeTransport = preload("res://tests/transport/sf_fake_transport.gd")
const Fixtures = preload("res://tests/client/client_fixtures.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const COMPACT := "compact_game_data"
const CODECS := "game_data_codecs"
const ADDRESSED := "addressed_binary_game_data"
const PLAYER_A := Fixtures.PLAYER_A
const PLAYER_B := Fixtures.PLAYER_B
const PLAYER_C := "10000000-0000-0000-0000-000000000003"
const SPECTATOR := "10000000-0000-0000-0000-000000000009"
const MSGPACK_ENC := SFTypesScript.GameDataEncoding.MESSAGE_PACK
const RELIABLE := SFSessionTypesScript.DeliveryClass.RELIABLE
const LATEST := SFSessionTypesScript.DeliveryClass.LATEST
const PER_TICK := ConfigScript.GameDataBatching.PER_TICK
const WINDOW := ConfigScript.GameDataBatching.WINDOW
const SECRET := "SECRET-PAYLOAD-MARKER "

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
		_test_codecs_are_requested_with_compact,
		_test_config_validates_codec_settings,
		_test_echo_negotiates_codecs,
		_test_bad_codec_echoes_are_violations,
		_test_repeated_echo_may_not_change_codecs,
		_test_protocol_info_codec_fields_are_validated,
		_test_resync_message_shape,
		_test_member_codec_fields_are_checked,
		_test_zstd_frames_deliver_the_payload,
		_test_batch_frames_deliver_each_message,
		_test_a_handler_can_close_in_a_batch,
		_test_codec_refusals_drop_the_frame,
		_test_decode_cap_follows_protocol_info,
		_test_decode_cap_has_a_client_ceiling,
		_test_malformed_member_codecs_are_skipped,
		_test_sends_use_zstd_when_every_member_decodes_it,
		_test_one_member_without_zstd_keeps_sends_plain,
		_test_small_or_incompressible_payloads_stay_plain,
		_test_addressed_sends_check_only_the_target,
		_test_player_reconnected_without_metadata_has_no_codecs,
		_test_codec_connection_keeps_its_format_on_error,
		_test_resync_requests_are_ignored,
		_test_batching_is_off_by_default,
		_test_per_tick_batch_flushes_at_the_end_of_the_frame,
		_test_a_reused_buffer_keeps_each_held_message,
		_test_any_other_command_flushes_first,
		_test_another_class_or_key_flushes_first,
		_test_flush_sends_now,
		_test_window_batch_flushes_on_age_and_limits,
		_test_batch_needs_a_codec_room,
		_test_batch_falls_back_to_single_frames,
		_test_batch_respects_the_server_cap,
		_test_batch_frames_fit_the_portable_bound,
		_test_a_failed_flush_in_close_ends_the_session,
		_test_a_command_after_a_failed_flush_returns_an_error,
		_test_a_busy_tick_flush_keeps_the_batch,
		_test_a_busy_flush_by_another_class_keeps_the_order,
		_test_a_busy_flush_send_is_refused,
		_test_dropped_held_messages_are_reported,
		_test_batch_is_dropped_when_the_room_ends,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_codecs_are_requested_with_compact() -> void:
	var local_ids := []
	for id: int in Codecs.local_codec_ids():
		local_ids.append(float(id))
	var rows := [
		[[COMPACT], true, [COMPACT, CODECS], local_ids],
		[[COMPACT], false, [COMPACT], null],
		[[ADDRESSED], true, [ADDRESSED], null],
	]
	for row: Array in rows:
		var tokens: Array = row[0]
		var config := _config(tokens)
		config.game_data_codecs = row[1]
		var client := _client(config)
		var fake: FakeTransport = client.transport
		fake.inject_open()
		var authenticate: Dictionary = JSON.parse_string(fake.sent_text[0])
		var data: Dictionary = authenticate["data"]
		var label := "request %s codecs %s" % [row[0], row[1]]
		_assert_equal(row[2], data["requested_capabilities"], label + " tokens")
		_assert_equal(row[3], data.get("game_data_codecs"), label + " ids")
		client.free()
	_done()


func _test_config_validates_codec_settings() -> void:
	var listed := _config([COMPACT, CODECS])
	_assert_contains([listed.validation_error()], "must not list game_data_codecs", "listed token")
	var window := _config([COMPACT])
	window.game_data_batching = WINDOW
	_assert_equal("", window.validation_error(), "default window settings")
	var rows := [
		["batch_max_delay_sec", 0.0, "batch_max_delay_sec"],
		["batch_max_delay_sec", 1.5, "batch_max_delay_sec"],
		["batch_max_delay_sec", NAN, "batch_max_delay_sec"],
		["batch_max_bytes", 63, "batch_max_bytes"],
		["batch_max_bytes", 1048577, "batch_max_bytes"],
		["batch_max_messages", 1, "batch_max_messages"],
		["batch_max_messages", 4097, "batch_max_messages"],
		["game_data_batching", 7, "game_data_batching"],
	]
	for row: Array in rows:
		var config := _config([COMPACT])
		config.game_data_batching = WINDOW
		var property: String = row[0]
		config.set(property, row[1])
		var label := "%s = %s" % [property, row[1]]
		_assert_contains([config.validation_error()], row[2], label)
	_done()


func _test_echo_negotiates_codecs() -> void:
	var client := _codec_room([0], "message_pack")
	_assert_equal(true, client._compact.codecs.negotiated(), "zstd negotiated")
	_assert_equal([0], client._compact.codecs.accepted, "accepted ids")
	_assert_equal(8388608, client._compact.codecs.decode_cap, "default decode cap")
	client.free()
	# The server may keep compact frames and refuse codecs.
	var refused := _authenticated(_config([COMPACT]))
	var errors := _errors(refused)
	_inject_protocol_info(refused, [COMPACT], null)
	_assert_equal([], errors, "a refused codec request is no violation")
	_assert_equal(true, refused.has_compact_game_data(), "compact without codecs")
	_assert_equal(false, refused._compact.codecs.negotiated(), "no codecs")
	refused.free()
	_done()


func _test_bad_codec_echoes_are_violations() -> void:
	var rows := [
		[[COMPACT], [CODECS], [0], "game_data_codecs without compact_game_data"],
		[[COMPACT], [COMPACT], [0], "listed game_data_codecs without the game_data_codecs"],
		[[COMPACT], [COMPACT, CODECS], null, "without listing the accepted codec ids"],
		[[COMPACT], [COMPACT, CODECS], [], "without listing the accepted codec ids"],
		[[COMPACT], [COMPACT, CODECS], [2], "accepted codec id 2, which this client did not"],
		[[COMPACT], [COMPACT, CODECS], [0, 2], "accepted codec id 2, which this client did not"],
		[[], [COMPACT, CODECS], [0], "enabled unrequested compact_game_data"],
	]
	if not Codecs.has_native_stream():
		# Without the native extension this client does not offer zstd_stream.
		rows.append([[COMPACT], [COMPACT, CODECS], [1], "accepted codec id 1, which this client"])
		rows.append([[COMPACT], [COMPACT, CODECS], [0, 1], "accepted codec id 1, which this"])
	for row: Array in rows:
		var requested: Array = row[0]
		var echoed: Array = row[1]
		var client := _authenticated(_config(requested))
		var errors := _errors(client)
		_inject_protocol_info(client, echoed, row[2])
		var label := "echo %s %s" % [row[1], row[2]]
		_assert_contains(errors, row[3], label)
		_assert_equal(false, client._compact.codecs.negotiated(), label + " stays off")
		client.free()
	# An opted-out client did not request codecs.
	var opted_out := _config([COMPACT])
	opted_out.game_data_codecs = false
	var plain := _authenticated(opted_out)
	var plain_errors := _errors(plain)
	_inject_protocol_info(plain, [COMPACT, CODECS], [0])
	_assert_contains(plain_errors, "enabled unrequested game_data_codecs", "opted out")
	plain.free()
	# Below v3 an echo is refused before the codec rules.
	var old := _authenticated(_config([COMPACT]))
	var old_errors := _errors(old)
	_inject_protocol_info(old, [CODECS], [0], 2)
	_assert_contains(old_errors, "below protocol v3", "v2 echo")
	old.free()
	_done()


func _test_repeated_echo_may_not_change_codecs() -> void:
	var client := _codec_room([0], "message_pack")
	var errors := _errors(client)
	_inject_protocol_info(client, [COMPACT], null)
	_assert_contains(errors, "a repeated ProtocolInfo changed game_data_codecs", "codecs off")
	_assert_equal(true, client._compact.codecs.negotiated(), "repeat keeps codecs")
	errors.clear()
	_inject_protocol_info(client, [COMPACT, CODECS], [0])
	_assert_equal([], errors, "a matching repeat is absorbed")
	_assert_equal(true, client._compact.codecs.selects_zstd(MSGPACK_ENC, ""), "room view kept")
	client.free()
	var late := _authenticated(_config([COMPACT]))
	var late_errors := _errors(late)
	_inject_protocol_info(late, [COMPACT], null)
	_inject_protocol_info(late, [COMPACT, CODECS], [0])
	_assert_contains(late_errors, "a repeated ProtocolInfo changed game_data_codecs", "codecs on")
	_assert_equal(false, late._compact.codecs.negotiated(), "late echo stays off")
	late.free()
	_done()


func _test_protocol_info_codec_fields_are_validated() -> void:
	var rows := [
		[{"game_data_codecs": [256]}, "game_data_codecs must contain u8 ids"],
		[{"game_data_codecs": "zstd"}, "game_data_codecs must be an array"],
		[{"game_data_limits": {}}, "game_data_limits must be an array"],
		[{"game_data_limits": [{"encoding": "json"}]}, "requires encoding and max_bytes"],
	]
	for row: Array in rows:
		var client := _authenticated(_config([COMPACT]))
		var errors := _errors(client)
		var extra: Dictionary = row[0]
		_inject_protocol_info(client, [COMPACT, CODECS], null, 3, extra)
		_assert_contains(errors, row[1], "ProtocolInfo %s" % [extra])
		_assert_equal(false, client._compact.codecs.negotiated(), "%s stays off" % [extra])
		client.free()
	var limited := _authenticated(_config([COMPACT]))
	var limits := [{"encoding": "message_pack", "max_bytes": 4096}]
	_inject_protocol_info(limited, [COMPACT, CODECS], [0], 3, {"game_data_limits": limits})
	_assert_equal(4096, limited._compact.codecs.payload_limit(MSGPACK_ENC, 0), "limit parsed")
	_assert_equal(7, limited._compact.codecs.payload_limit(0, 7), "absent limit")
	limited.free()
	_done()


func _test_resync_message_shape() -> void:
	var message := SFMessagesScript.game_data_codec_resync(3)
	_assert_equal(
		{"type": "GameDataCodecResync", "data": {"sender_index": 3}}, message, "resync request"
	)
	var refused := SFMessagesScript.game_data_codec_resync(-1)
	_assert_equal(false, SFMessagesScript.is_valid_message(refused), "negative index")
	_done()


func _test_member_codec_fields_are_checked() -> void:
	var client := _codec_room([0], "message_pack")
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var bad_player := _player(PLAYER_C, 2, [0])
	bad_player["game_data_codecs"] = [256]
	fake.inject_server_message({"type": "PlayerJoined", "data": {"player": bad_player}})
	_assert_contains(errors, "PlayerJoined carries codec fields", "id above u8")
	var bad_format := _player(PLAYER_C, 2, [0])
	bad_format["game_data_format"] = 1
	fake.inject_server_message({"type": "PlayerJoined", "data": {"player": bad_format}})
	_assert_equal(2, errors.size(), "a format that is not a string")
	var ids: Array[String] = []
	for player: SFTypesScript.PlayerInfo in client.get_players():
		ids.append(player.id)
	_assert_equal(false, PLAYER_C in ids, "both dropped")
	client.free()
	_done()


func _test_zstd_frames_deliver_the_payload() -> void:
	var client := _codec_room([0], "message_pack")
	var events := _events(client)
	var errors := _errors(client)
	var payload := _compressible(300)
	_inject_frame(client, payload, 1, 1, false)
	_assert_equal([["binary", PLAYER_B, MSGPACK_ENC, payload]], events, "zstd payload")
	events.clear()
	var latest := Frames.encode_server(
		0, MSGPACK_ENC, LATEST, 7, 1, 2, Codec.encode_body(payload), Frames.ZSTD
	)
	_inject_bytes(client, latest["bytes"])
	_assert_equal(1, events.size(), "latest zstd frame")
	_assert_equal([], errors, "no protocol error")
	client.free()
	_done()


func _test_batch_frames_deliver_each_message() -> void:
	var config := _config([COMPACT])
	config.decode_msgpack_payloads = true
	var client := _codec_room_with(config, [0], "message_pack")
	var events := _events(client)
	var errors := _errors(client)
	var messages: Array[PackedByteArray] = [
		PackedByteArray([0x81, 0xA1, 0x78, 0x01]), PackedByteArray([0xC1]), PackedByteArray()
	]
	_inject_frame(client, Codec.batch_body(messages), 1, 1, true)
	_assert_equal(3, events.size(), "one event per message")
	_assert_equal(["data", PLAYER_B, {"x": 1}], events[0] if events.size() > 0 else [], "first")
	_assert_equal(
		["binary", PLAYER_B, MSGPACK_ENC, PackedByteArray([0xC1])],
		events[1] if events.size() > 1 else [],
		"an undecodable message is raw"
	)
	_assert_equal(2, errors.size(), "each undecodable message warns")
	client.free()
	_done()


func _test_a_handler_can_close_in_a_batch() -> void:
	var client := _codec_room([0], "message_pack")
	var seen: Array[int] = [0]
	client.game_data_binary_received.connect(
		func(_sender: String, _encoding: int, _bytes: PackedByteArray) -> void:
			seen[0] += 1
			client.close()
	)
	var messages: Array[PackedByteArray] = [PackedByteArray([1]), PackedByteArray([2])]
	_inject_frame(client, Codec.batch_body(messages), 1, 1, true)
	_assert_equal(1, seen[0], "delivery stops when the session ends")
	client.free()
	_done()


func _test_codec_refusals_drop_the_frame() -> void:
	var client := _codec_room([0], "message_pack")
	var events := _events(client)
	var errors := _errors(client)
	var secret := (SECRET.repeat(8)).to_utf8_buffer()
	var body := Codec.encode_body(secret)
	body[body.size() - 1] ^= 0xFF
	var frame := Frames.encode_server(0, MSGPACK_ENC, RELIABLE, 0, 1, 1, body, Frames.ZSTD)
	_inject_bytes(client, frame["bytes"])
	var stream := Frames.encode_server(
		0, MSGPACK_ENC, RELIABLE, 0, 1, 2, Codec.encode_body(secret), Frames.ZSTD_STREAM, 1
	)
	_inject_bytes(client, stream["bytes"])
	var empty_batch := Frames.encode_server(
		0, MSGPACK_ENC, RELIABLE, 0, 1, 3, PackedByteArray([0]), Frames.ZSTD, -1, true
	)
	_inject_bytes(client, empty_batch["bytes"])
	_assert_equal([], events, "refused codec frames deliver nothing")
	_assert_equal(3, errors.size(), "each refusal is reported")
	_assert_contains(errors, "does not decode", "a corrupt body")
	_assert_contains(errors, "codec zstd_stream, which this connection did not negotiate", "stream")
	for error: String in errors:
		_assert_equal(false, error.contains("SECRET"), "no payload in: " + error.left(80))
	client.free()
	# Without negotiated codecs the X bit is reserved.
	var plain := _authenticated(_config([COMPACT]))
	_inject_protocol_info(plain, [COMPACT], null)
	var plain_errors := _errors(plain)
	_inject_bytes(plain, frame["bytes"])
	_assert_contains(plain_errors, "reserved bit", "X without codecs")
	plain.free()
	_done()


func _test_decode_cap_follows_protocol_info() -> void:
	var client := _authenticated(_config([COMPACT]))
	_inject_protocol_info(client, [COMPACT, CODECS], [0], 3, {"max_outbound_message_size": 100})
	_join(client, [0], "message_pack")
	var events := _events(client)
	var errors := _errors(client)
	_inject_frame(client, _compressible(100), 1, 1, false)
	_assert_equal(1, events.size(), "a body at the cap")
	_inject_frame(client, _compressible(101), 1, 2, false)
	_assert_equal(1, events.size(), "a body above the cap")
	_assert_contains(errors, "above the 100-byte cap", "cap refusal")
	client.free()
	_done()


func _test_decode_cap_has_a_client_ceiling() -> void:
	var client := _authenticated(_config([COMPACT]))
	_inject_protocol_info(
		client, [COMPACT, CODECS], [0], 3, {"max_outbound_message_size": 104857600}
	)
	_assert_equal(67108864, client._compact.codecs.decode_cap, "the cap stops at 64 MiB")
	client.free()
	var small := _authenticated(_config([COMPACT]))
	_inject_protocol_info(small, [COMPACT, CODECS], [0], 3, {"max_outbound_message_size": 4096})
	_assert_equal(4096, small._compact.codecs.decode_cap, "a smaller cap is kept")
	small.free()
	_done()


func _test_malformed_member_codecs_are_skipped() -> void:
	# Without negotiated codecs the members' codec fields are not checked, so
	# the table must skip entries that are not u8 ids instead of failing.
	var client := _authenticated(_config([COMPACT]))
	_inject_protocol_info(client, [COMPACT], null)
	_join(client, ["x", null, 1.5, 256, -1, 0, 1], "message_pack")
	var members: Dictionary = client._compact.codecs._members
	_assert_equal(true, members.has(PLAYER_B), "the member is kept")
	if members.has(PLAYER_B):
		var codecs: Array[int] = members[PLAYER_B]["codecs"]
		_assert_equal([0, 1], Array(codecs), "only the u8 ids")
	client.free()
	_done()


func _test_sends_use_zstd_when_every_member_decodes_it() -> void:
	var client := _codec_room([0], "message_pack")
	var fake: FakeTransport = client.transport
	var payload := _compressible(400)
	_assert_equal(OK, client.send_game_data_binary(payload), "send")
	_assert_equal(1, fake.sent_binary.size(), "one frame")
	var sent := Frames.decode_client(fake.sent_binary[0], true)
	_assert_equal(Frames.ZSTD, sent.get("codec"), "zstd frame")
	_assert_equal(false, sent.get("batch"), "not a batch")
	var body: PackedByteArray = sent.get("payload", PackedByteArray())
	_assert_equal(payload, Codec.decode_body(body, 8388608).get("payload"), "body decodes")
	_assert_equal(true, fake.sent_binary[0].size() < payload.size() / 2.0, "the frame shrinks")
	_assert_equal(OK, client.send_game_data_binary(payload, LATEST, 7), "latest send")
	var latest := Frames.decode_client(fake.sent_binary[1], true)
	_assert_equal([Frames.ZSTD, 7], [latest.get("codec"), latest.get("key")], "latest zstd")
	client.free()
	_done()


func _test_one_member_without_zstd_keeps_sends_plain() -> void:
	var payload := _compressible(400)
	var rows := [[[], "message_pack"], [[0], "json"], [[1], "message_pack"], [null, null]]
	for row: Array in rows:
		var client := _codec_room(row[0], row[1])
		var fake: FakeTransport = client.transport
		client.send_game_data_binary(payload)
		var label := "member codecs %s format %s" % [row[0], row[1]]
		_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 0), label)
		client.free()
	# A spectator without codecs counts; its departure restores zstd.
	var watched := _codec_room([0], "message_pack")
	var fake_watched: FakeTransport = watched.transport
	var spectator := Fixtures.spectator(SPECTATOR, "Watcher")
	var joined_spectator := {"type": "NewSpectatorJoined", "data": {"spectator": spectator}}
	fake_watched.inject_server_message(joined_spectator)
	watched.send_game_data_binary(payload)
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake_watched, 0), "a spectator without codecs")
	fake_watched.inject_server_message(
		{"type": "SpectatorDisconnected", "data": {"spectator_id": SPECTATOR}}
	)
	watched.send_game_data_binary(payload)
	_assert_equal(Frames.ZSTD, _sent_codec(fake_watched, 1), "the spectator left")
	# A new player without codecs counts; its departure restores zstd.
	var joined := _player(PLAYER_C, 2, null)
	fake_watched.inject_server_message({"type": "PlayerJoined", "data": {"player": joined}})
	watched.send_game_data_binary(payload)
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake_watched, 2), "a player without codecs")
	fake_watched.inject_server_message(
		{"type": "PlayerLeft", "data": {"player_id": PLAYER_C, "epoch": 1, "final_seq": 0}}
	)
	watched.send_game_data_binary(payload)
	_assert_equal(Frames.ZSTD, _sent_codec(fake_watched, 3), "the player left")
	watched.free()
	# A room without other members selects no codec.
	var alone := _authenticated(_config([COMPACT]))
	_inject_protocol_info(alone, [COMPACT, CODECS], [0])
	var alone_fake: FakeTransport = alone.transport
	var only_me := Fixtures.room_joined_data(
		{"current_players": [_player(PLAYER_A, 0, [0])], "current_spectators": []}
	)
	alone_fake.inject_server_message({"type": "RoomJoined", "data": only_me})
	alone.send_game_data_binary(payload)
	_assert_equal(Frames.NO_CODEC, _sent_codec(alone_fake, 0), "alone in the room")
	alone.free()
	_done()


func _test_small_or_incompressible_payloads_stay_plain() -> void:
	var client := _codec_room([0], "message_pack")
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(63))
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 0), "63 bytes")
	client.send_game_data_binary(_compressible(64))
	_assert_equal(Frames.ZSTD, _sent_codec(fake, 1), "64 bytes")
	client.send_game_data_binary(_random(300))
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 2), "incompressible bytes")
	client._config.max_outbound_frame_bytes = 2000000
	client.send_game_data_binary(_compressible(1048577))
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 3), "above 1 MiB")
	client.free()
	_done()


func _test_addressed_sends_check_only_the_target() -> void:
	var config := _config([ADDRESSED, COMPACT])
	var client := _authenticated(config)
	_inject_protocol_info(client, [ADDRESSED, COMPACT, CODECS], [0])
	var fake: FakeTransport = client.transport
	var players := [
		_player(PLAYER_A, 0, [0]), _player(PLAYER_B, 1, [0]), _player(PLAYER_C, 2, null)
	]
	var room := Fixtures.room_joined_data({"current_players": players, "current_spectators": []})
	fake.inject_server_message({"type": "RoomJoined", "data": room})
	var payload := _compressible(400)
	_assert_equal(OK, client.send_game_data_binary_to(PLAYER_B, payload), "to B")
	_assert_equal(OK, client.send_game_data_binary_to(PLAYER_C, payload), "to C")
	_assert_equal(OK, client.send_game_data_binary(payload), "broadcast")
	var to_b := Frames.decode_client(fake.sent_binary[0], true)
	_assert_equal([Frames.ZSTD, 1], [to_b.get("codec"), to_b.get("index")], "B decodes zstd")
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 1), "C has no codec")
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 2), "a broadcast reaches C")
	client.free()
	_done()


func _test_player_reconnected_without_metadata_has_no_codecs() -> void:
	var client := _codec_room([0], "message_pack")
	var fake: FakeTransport = client.transport
	var data := {"player_id": PLAYER_B, "epoch": 2, "sender_index": 2}
	fake.inject_server_message({"type": "PlayerReconnected", "data": data})
	client.send_game_data_binary(_compressible(400))
	_assert_equal(Frames.NO_CODEC, _sent_codec(fake, 0), "no metadata")
	var metadata := _player(PLAYER_B, 3, [0])
	metadata["epoch"] = 3
	data["player"] = metadata
	data["epoch"] = 3
	data["sender_index"] = 3
	fake.inject_server_message({"type": "PlayerReconnected", "data": data})
	client.send_game_data_binary(_compressible(400))
	_assert_equal(Frames.ZSTD, _sent_codec(fake, 1), "metadata with zstd")
	client.free()
	_done()


## On a codec connection the error notes a frame withheld from this client
## (a stream frame of a Rust peer, say), not a refused format.
func _test_codec_connection_keeps_its_format_on_error() -> void:
	var client := _codec_room([0], "message_pack")
	var fake: FakeTransport = client.transport
	var error := {"message": "withheld", "error_code": "UNSUPPORTED_GAME_DATA_FORMAT"}
	fake.inject_server_message({"type": "Error", "data": error})
	_assert_equal(OK, client.send_game_data_binary(PackedByteArray([1])), "binary still sends")
	client.free()
	var plain := _authenticated(_config([COMPACT]))
	_inject_protocol_info(plain, [COMPACT], null)
	_join(plain, [0], "message_pack")
	var plain_fake: FakeTransport = plain.transport
	plain_fake.inject_server_message({"type": "Error", "data": error})
	_assert_equal(ERR_UNAVAILABLE, plain.send_game_data_binary(PackedByteArray([1])), "downgrade")
	plain.free()
	_done()


func _test_resync_requests_are_ignored() -> void:
	var client := _codec_room([0], "message_pack")
	var errors := _errors(client)
	var fake: FakeTransport = client.transport
	var text_count := fake.sent_text.size()
	fake.inject_server_message({"type": "GameDataCodecResyncRequested", "data": {"by": 1}})
	_assert_equal([], errors, "a resync request is no error")
	_assert_equal(text_count, fake.sent_text.size(), "and has no answer")
	fake.inject_server_message({"type": "GameDataCodecResyncRequested", "data": {"by": -1}})
	_assert_contains(errors, "requires u32 by", "a bad index")
	client.free()
	var plain := _authenticated(_config([COMPACT]))
	_inject_protocol_info(plain, [COMPACT], null)
	var plain_errors := _errors(plain)
	var plain_fake: FakeTransport = plain.transport
	plain_fake.inject_server_message({"type": "GameDataCodecResyncRequested", "data": {"by": 1}})
	_assert_contains(plain_errors, "without negotiated game_data_codecs", "no codecs")
	plain.free()
	_done()


func _test_batching_is_off_by_default() -> void:
	var client := _codec_room([0], "message_pack")
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(100))
	client.send_game_data_binary(_compressible(100))
	_assert_equal(2, fake.sent_binary.size(), "each send is a frame")
	_assert_equal(false, client._tick_flush_queued, "no flush queued")
	client.free()
	_done()


func _test_per_tick_batch_flushes_at_the_end_of_the_frame() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var messages: Array[PackedByteArray] = [_compressible(80), _compressible(90), _compressible(70)]
	for message: PackedByteArray in messages:
		_assert_equal(OK, client.send_game_data_binary(message), "held send")
	_assert_equal(0, fake.sent_binary.size(), "the batch holds")
	_assert_equal(true, client._tick_flush_queued, "a flush is queued")
	# Deferred calls do not run in these tests: run the end of the frame.
	client._end_game_data_tick()
	_assert_equal(false, client._tick_flush_queued, "the flush ran")
	_assert_equal(1, fake.sent_binary.size(), "one batch frame")
	_assert_equal(messages, _batch_messages(fake.sent_binary[0]), "messages in order")
	client._end_game_data_tick()
	_assert_equal(1, fake.sent_binary.size(), "an empty flush sends nothing")
	client.free()
	_done()


func _test_a_reused_buffer_keeps_each_held_message() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	# The application writes each message into one buffer.
	var buffer := _compressible(100)
	var first := buffer.duplicate()
	client.send_game_data_binary(buffer)
	buffer.resize(0)
	buffer.append_array(_random(70))
	var second := buffer.duplicate()
	client.send_game_data_binary(buffer)
	buffer.fill(0)
	client._end_game_data_tick()
	_assert_equal(1, fake.sent_binary.size(), "one batch frame")
	_assert_equal([first, second], _batch_messages(fake.sent_binary[0]), "each message as sent")
	client.free()
	_done()


func _test_any_other_command_flushes_first() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var messages: Array[PackedByteArray] = [_compressible(80), _compressible(90)]
	for message: PackedByteArray in messages:
		client.send_game_data_binary(message)
	_assert_equal(0, fake.sent_binary.size(), "held")
	var text_count := fake.sent_text.size()
	_assert_equal(OK, client.ping(), "ping")
	_assert_equal(1, fake.sent_binary.size(), "the ping flushed the batch")
	_assert_equal(text_count + 1, fake.sent_text.size(), "then the ping went out")
	_assert_equal(messages, _batch_messages(fake.sent_binary[0]), "batch before ping")
	client._end_game_data_tick()
	_assert_equal(1, fake.sent_binary.size(), "no extra frame after the ping")
	client.send_game_data_binary(messages[0])
	client.send_game_data({"x": 1})
	_assert_equal(2, fake.sent_binary.size(), "a JSON send flushes too")
	client.send_game_data_binary(messages[0])
	client.leave_room()
	_assert_equal(3, fake.sent_binary.size(), "leave_room flushes too")
	client.free()
	_done()


func _test_another_class_or_key_flushes_first() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var one := _compressible(80)
	client.send_game_data_binary(one)
	client.send_game_data_binary(one)
	client.send_game_data_binary(one, LATEST, 7)
	_assert_equal(1, fake.sent_binary.size(), "another class flushes")
	_assert_equal([one, one], _batch_messages(fake.sent_binary[0]), "the reliable batch")
	client.send_game_data_binary(one, LATEST, 8)
	_assert_equal(2, fake.sent_binary.size(), "another key flushes")
	var single := Frames.decode_client(fake.sent_binary[1], true)
	var shape := [single.get("delivery_class"), single.get("key"), single.get("batch")]
	_assert_equal([LATEST, 7, false], shape, "a lone message is a plain frame")
	client.free()
	_done()


func _test_flush_sends_now() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var one := _compressible(80)
	client.send_game_data_binary(one)
	_assert_equal(OK, client.send_game_data_binary(one, RELIABLE, 0, true), "flush send")
	_assert_equal(1, fake.sent_binary.size(), "flushed with the send")
	_assert_equal([one, one], _batch_messages(fake.sent_binary[0]), "both messages")
	client.send_game_data_binary(one)
	_assert_equal(OK, client.flush_game_data(), "explicit flush")
	_assert_equal(2, fake.sent_binary.size(), "the explicit flush sent it")
	_assert_equal(OK, client.flush_game_data(), "an empty flush")
	_assert_equal(2, fake.sent_binary.size(), "nothing more")
	client.free()
	_done()


func _test_window_batch_flushes_on_age_and_limits() -> void:
	var config := _config([COMPACT])
	config.game_data_batching = WINDOW
	config.batch_max_messages = 3
	config.batch_max_delay_sec = 0.05
	var client := _codec_room_with(config, [0], "message_pack")
	var fake: FakeTransport = client.transport
	var one := _compressible(80)
	for count: int in 3:
		client.send_game_data_binary(one)
	_assert_equal(1, fake.sent_binary.size(), "the message limit flushes")
	_assert_equal(false, client._tick_flush_queued, "window mode queues no tick flush")
	client.send_game_data_binary(one)
	client._process(0.03)
	_assert_equal(1, fake.sent_binary.size(), "younger than the delay")
	client._process(0.03)
	_assert_equal(2, fake.sent_binary.size(), "the delay flushes")
	client.free()
	var bytes := _config([COMPACT])
	bytes.game_data_batching = WINDOW
	bytes.batch_max_bytes = 200
	var by_size := _codec_room_with(bytes, [0], "message_pack")
	var size_fake: FakeTransport = by_size.transport
	by_size.send_game_data_binary(_compressible(120))
	_assert_equal(0, size_fake.sent_binary.size(), "below the byte limit")
	by_size.send_game_data_binary(_compressible(120))
	_assert_equal(1, size_fake.sent_binary.size(), "a send past the byte limit flushes first")
	by_size.send_game_data_binary(_compressible(300))
	_assert_equal(3, size_fake.sent_binary.size(), "a message above the limit goes alone")
	by_size.free()
	_done()


func _test_batch_needs_a_codec_room() -> void:
	var config := _config([COMPACT])
	config.game_data_batching = PER_TICK
	var client := _codec_room_with(config, [], "message_pack")
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(80))
	_assert_equal(1, fake.sent_binary.size(), "no codec room: sent at once")
	client.free()
	var plain := _authenticated(config)
	_inject_protocol_info(plain, [COMPACT], null)
	_join(plain, [0], "message_pack")
	var plain_fake: FakeTransport = plain.transport
	plain.send_game_data_binary(_compressible(80))
	_assert_equal(1, plain_fake.sent_binary.size(), "no codecs: sent at once")
	plain.free()
	_done()


func _test_batch_falls_back_to_single_frames() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var first := _random(10)
	var second := _random(12)
	client.send_game_data_binary(first)
	client.send_game_data_binary(second)
	client._end_game_data_tick()
	_assert_equal(2, fake.sent_binary.size(), "two single frames")
	_assert_equal([_hex("04") + first, _hex("04") + second], fake.sent_binary, "plain frames")
	client.free()
	_done()


func _test_batch_respects_the_server_cap() -> void:
	var client := _authenticated(_config_batching(PER_TICK))
	var limits := [{"encoding": "message_pack", "max_bytes": 1024}]
	_inject_protocol_info(client, [COMPACT, CODECS], [0], 3, {"game_data_limits": limits})
	_join(client, [0], "message_pack")
	var fake: FakeTransport = client.transport
	# 1024 - (4 + 128) = 892 bytes of batch body: three 230-byte messages
	# fit, and four would fit the cap without the margin.
	for count: int in 3:
		client.send_game_data_binary(_compressible(228))
	_assert_equal(0, fake.sent_binary.size(), "3 x 230 = 690 bytes fit")
	client.send_game_data_binary(_compressible(228))
	_assert_equal(1, fake.sent_binary.size(), "the fourth flushes first")
	_assert_equal(3, _batch_messages(fake.sent_binary[0]).size(), "three messages")
	client.free()
	_done()


func _test_batch_frames_fit_the_portable_bound() -> void:
	var config := _config_batching(PER_TICK)
	config.max_outbound_frame_bytes = 262144
	var client := _authenticated(config)
	var limits := [{"encoding": "message_pack", "max_bytes": 262144}]
	_inject_protocol_info(client, [COMPACT, CODECS], [0], 3, {"game_data_limits": limits})
	_join(client, [0], "message_pack")
	var fake: FakeTransport = client.transport
	var messages: Array[PackedByteArray] = []
	for length: int in [5000, 9000, 12000, 30000, 7000, 25000, 18000, 6000]:
		messages.append(_random(length))
		client.send_game_data_binary(messages[-1])
	client._end_game_data_tick()
	var largest := 0
	for wire: PackedByteArray in fake.sent_binary:
		largest = maxi(largest, wire.size())
	_assert_equal(true, largest <= 65534, "largest frame %d is within 65,534 bytes" % largest)
	_assert_equal(messages, _sent_messages(fake), "every message once, in order")
	client.free()
	_done()


func _test_a_failed_flush_in_close_ends_the_session() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(100))
	fake.fail_on_send = true
	_assert_equal(OK, client.close(), "close")
	var ended := [ClientScript.ConnectionState.CLOSED, ClientScript.ConnectionState.FAILED]
	_assert_equal(true, client._connection_state in ended, "the session ended")
	_assert_equal(null, client.transport, "no transport stays")
	var fresh := FakeTransport.new()
	client.transport = fresh
	_assert_equal(OK, client.connect_to_server("ws://example.test/socket"), "a new dial")
	fresh.inject_open()
	_assert_equal(1, fresh.sent_text.size(), "the new dial authenticates")
	client.free()
	_done()


func _test_a_command_after_a_failed_flush_returns_an_error() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var errors := _errors(client)
	client.send_game_data_binary(_compressible(100))
	fake.fail_on_send = true
	_assert_equal(ERR_UNCONFIGURED, client.ping(), "the command that flushes")
	_assert_contains(errors, "ping requires a connected transport", "the refusal")
	_assert_equal(true, client.ping() != OK, "a later command")
	client.free()
	# A send of another class flushes the held batch first.
	var other := _batching_room(PER_TICK)
	var other_fake: FakeTransport = other.transport
	other.send_game_data_binary(_compressible(100))
	other_fake.fail_on_send = true
	var sent := other.send_game_data_binary(_compressible(100), LATEST, 7)
	_assert_equal(true, sent != OK, "the send after a failed flush")
	other.free()
	_done()


func _test_a_busy_tick_flush_keeps_the_batch() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var errors := _errors(client)
	var messages: Array[PackedByteArray] = [_compressible(80), _compressible(90), _compressible(70)]
	for message: PackedByteArray in messages:
		_assert_equal(OK, client.send_game_data_binary(message), "held send")
	fake.busy_on_send = true
	client._end_game_data_tick()
	client.poll()
	_assert_equal(0, fake.sent_binary.size(), "the busy transport took nothing")
	_assert_equal(3, client._compact.batch.messages.size(), "the messages stay held")
	var text_count := fake.sent_text.size()
	_assert_equal(ERR_BUSY, client.ping(), "a command waits for the held data")
	fake.busy_on_send = false
	client.poll()
	_assert_equal(1, fake.sent_binary.size(), "the poll sent the batch")
	client._end_game_data_tick()
	client.flush_game_data()
	client.poll()
	_assert_equal(messages, _sent_messages(fake), "every message once, in order")
	_assert_equal(OK, client.ping(), "the command after the batch")
	_assert_equal(text_count + 1, fake.sent_text.size(), "one ping went out")
	_assert_equal([] as Array[String], errors, "nothing was dropped")
	client.free()
	_done()


func _test_a_busy_flush_by_another_class_keeps_the_order() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var reliable: Array[PackedByteArray] = [_compressible(80), _compressible(90)]
	for message: PackedByteArray in reliable:
		client.send_game_data_binary(message)
	fake.busy_on_send = true
	var latest := _compressible(100)
	var busy := client.send_game_data_binary(latest, LATEST, 7)
	_assert_equal(ERR_BUSY, busy, "the send is refused, as without batching")
	_assert_equal(2, client._compact.batch.messages.size(), "the reliable batch stays held")
	fake.busy_on_send = false
	_assert_equal(OK, client.send_game_data_binary(latest, LATEST, 7), "the send again")
	client._end_game_data_tick()
	_assert_equal(2, fake.sent_binary.size(), "the batch, then the latest send")
	_assert_equal(reliable, _batch_messages(fake.sent_binary[0]), "the reliable batch first")
	var single := Frames.decode_client(fake.sent_binary[1], true)
	var shape := [single.get("delivery_class"), single.get("key")]
	_assert_equal([LATEST, 7], shape, "then the latest message")
	var expected: Array[PackedByteArray] = reliable.duplicate()
	expected.append(latest)
	_assert_equal(expected, _sent_messages(fake), "every message once, in order")
	client.free()
	_done()


func _test_a_busy_flush_send_is_refused() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	var first := _compressible(80)
	client.send_game_data_binary(first)
	fake.busy_on_send = true
	var urgent := _compressible(90)
	var refused := client.send_game_data_binary(urgent, RELIABLE, 0, true)
	_assert_equal(ERR_BUSY, refused, "a send that must not wait is refused")
	_assert_equal([first] as Array[PackedByteArray], client._compact.batch.messages, "held")
	fake.busy_on_send = false
	_assert_equal(OK, client.flush_game_data(), "the retry")
	_assert_equal([first] as Array[PackedByteArray], _sent_messages(fake), "the held message")
	client.free()
	_done()


func _test_dropped_held_messages_are_reported() -> void:
	var config := _config_batching(PER_TICK)
	config.requested_capabilities = PackedStringArray([ADDRESSED])
	var client := _authenticated(config)
	_inject_protocol_info(client, [ADDRESSED, COMPACT, CODECS], [0])
	_join(client, [0], "message_pack")
	var fake: FakeTransport = client.transport
	var errors := _errors(client)
	client.send_game_data_binary_to(PLAYER_B, _compressible(80))
	client.send_game_data_binary_to(PLAYER_B, _compressible(90))
	var left := {"player_id": PLAYER_B, "epoch": 1, "final_seq": 0}
	fake.inject_server_message({"type": "PlayerLeft", "data": left})
	client.flush_game_data()
	_assert_equal(0, fake.sent_binary.size(), "no frame to a departed target")
	_assert_equal(true, client._compact.batch.is_empty(), "the messages are dropped")
	_assert_contains(errors, "held game-data messages dropped: 2", "the drop is reported")
	client.free()
	_done()


func _test_batch_is_dropped_when_the_room_ends() -> void:
	var client := _batching_room(PER_TICK)
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(80))
	fake.inject_server_message({"type": "RoomLeft", "data": {}})
	client._end_game_data_tick()
	_assert_equal(0, fake.sent_binary.size(), "the room ended")
	client.free()
	var closing := _batching_room(PER_TICK)
	var closing_fake: FakeTransport = closing.transport
	closing.send_game_data_binary(_compressible(80))
	closing.close()
	_assert_equal(1, closing_fake.sent_binary.size(), "a close flushes first")
	closing.free()
	_done()


func _config(capabilities: Array) -> ConfigScript:
	var config := ConfigScript.new()
	config.app_id = "test-app"
	config.sdk_version = "0.1.0"
	config.platform = "linux"
	config.protocol_version = 3
	config.game_data_format = "message_pack"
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


func _config_batching(mode: int) -> ConfigScript:
	var config := _config([COMPACT])
	config.game_data_batching = mode as ConfigScript.GameDataBatching
	return config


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


## This client (A, index 0) and B (index 1, with [param codecs] and
## [param format]) in a room that negotiated zstd.
func _codec_room(codecs: Variant, format: Variant) -> ClientScript:
	return _codec_room_with(_config([COMPACT]), codecs, format)


func _codec_room_with(config: ConfigScript, codecs: Variant, format: Variant) -> ClientScript:
	var client := _authenticated(config)
	_inject_protocol_info(client, [COMPACT, CODECS], [0])
	_join(client, codecs, format)
	return client


func _batching_room(mode: int) -> ClientScript:
	return _codec_room_with(_config_batching(mode), [0], "message_pack")


func _join(client: ClientScript, codecs: Variant, format: Variant) -> void:
	var b := _player(PLAYER_B, 1, codecs)
	if format == null:
		b.erase("game_data_format")
	else:
		b["game_data_format"] = format
	var players := [_player(PLAYER_A, 0, [0]), b]
	var room := Fixtures.room_joined_data({"current_players": players, "current_spectators": []})
	var fake: FakeTransport = client.transport
	fake.inject_server_message({"type": "RoomJoined", "data": room})


func _inject_protocol_info(
	client: ClientScript, capabilities: Array, codecs: Variant, version := 3, extra := {}
) -> void:
	var info := Fixtures.protocol_info()
	info["protocol_version"] = version
	info["capabilities"] = capabilities
	info["game_data_formats"] = ["json", "message_pack"]
	if codecs != null:
		info["game_data_codecs"] = codecs
	info.merge(extra, true)
	var fake: FakeTransport = client.transport
	fake.inject_server_message({"type": "ProtocolInfo", "data": info})


func _player(id: String, sender_index: int, codecs: Variant) -> Dictionary:
	var player := Fixtures.player(id, "P")
	player["epoch"] = 1
	player["seq"] = 0
	player["sender_index"] = sender_index
	player["game_data_format"] = "message_pack"
	if codecs != null:
		player["game_data_codecs"] = codecs
	return player


## Injects one zstd frame from sender [param index] with [param body]
## compressed.
func _inject_frame(
	client: ClientScript, body: PackedByteArray, index: int, seq: int, batch: bool
) -> void:
	var frame := Frames.encode_server(
		0, MSGPACK_ENC, RELIABLE, 0, index, seq, Codec.encode_body(body), Frames.ZSTD, -1, batch
	)
	_inject_bytes(client, frame["bytes"])


func _inject_bytes(client: ClientScript, bytes: Variant) -> void:
	var fake: FakeTransport = client.transport
	var wire: PackedByteArray = bytes
	fake.inject_binary(wire)


func _sent_codec(fake: FakeTransport, index: int) -> int:
	if index >= fake.sent_binary.size():
		_failures.append("no frame %d was sent" % index)
		return -2
	var frame := Frames.decode_client(fake.sent_binary[index], true)
	var codec: int = frame.get("codec", -2)
	return codec


func _batch_messages(wire: PackedByteArray) -> Array[PackedByteArray]:
	var none: Array[PackedByteArray] = []
	var frame := Frames.decode_client(wire, true)
	if frame.get("batch") != true:
		_failures.append("frame %s is no batch" % wire.slice(0, 4).hex_encode())
		return none
	var body: PackedByteArray = frame["payload"]
	var decoded := Codec.decode_body(body, 8388608)
	var payload: PackedByteArray = decoded.get("payload", PackedByteArray())
	var split := Codec.decode_batch(payload, 4096)
	var messages: Array[PackedByteArray] = split.get("messages", none)
	return messages


## The messages of every binary frame sent, in order: each message of a
## batch, the decoded body of a `zstd` frame, or the plain payload.
func _sent_messages(fake: FakeTransport) -> Array[PackedByteArray]:
	var messages: Array[PackedByteArray] = []
	for wire: PackedByteArray in fake.sent_binary:
		var frame := Frames.decode_client(wire, true)
		var payload: PackedByteArray = frame.get("payload", PackedByteArray())
		if frame.get("batch") == true:
			messages.append_array(_batch_messages(wire))
		elif frame.get("codec") == Frames.ZSTD:
			var decoded := Codec.decode_body(payload, 8388608)
			var body: PackedByteArray = decoded.get("payload", PackedByteArray())
			messages.append(body)
		else:
			messages.append(payload)
	return messages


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


## [param length] bytes of repeated JSON text: zstd shrinks it well.
func _compressible(length: int) -> PackedByteArray:
	var text := '{"tick":12,"x":1.5,"y":-3.25,"hp":100},'.repeat(ceili(length / 30.0) + 1)
	return text.to_utf8_buffer().slice(0, length)


func _random(length: int) -> PackedByteArray:
	var random := RandomNumberGenerator.new()
	random.seed = length
	var bytes := PackedByteArray()
	bytes.resize(length)
	for index: int in length:
		bytes[index] = random.randi_range(0, 255)
	return bytes


func _hex(text: String) -> PackedByteArray:
	return text.replace(" ", "").hex_decode()


func _assert_contains(errors: Array, expected: Variant, label: String) -> void:
	for error: Variant in errors:
		if str(error).find(str(expected)) != -1:
			return
	_failures.append("%s: expected an error containing %s, got %s" % [label, expected, errors])


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		if expected_text.length() > 300:
			expected_text = expected_text.left(300) + "..."
		if actual_text.length() > 300:
			actual_text = actual_text.left(300) + "..."
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true

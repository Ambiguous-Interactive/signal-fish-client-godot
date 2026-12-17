extends RefCounted

## `zstd_stream` through the client with the optional native extension
## (issue #601): selection, resets and their basis, inbound streams, stream
## recovery with its resync requests, and stream batches. The rules are the
## server's `docs/protocol.md`, "Game-data codecs", as the Rust SDK applies
## them. Without the extension every case but the first skips.

const ClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")
const ConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const Frames = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const Codec = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")
const Codecs = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const FakeTransport = preload("res://tests/transport/sf_fake_transport.gd")
const Fixtures = preload("res://tests/client/client_fixtures.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const COMPACT := "compact_game_data"
const CODECS := "game_data_codecs"
const PLAYER_A := Fixtures.PLAYER_A
const PLAYER_B := Fixtures.PLAYER_B
const PLAYER_C := "10000000-0000-0000-0000-000000000003"
const SPECTATOR := "10000000-0000-0000-0000-000000000009"
const MSGPACK_ENC := SFTypesScript.GameDataEncoding.MESSAGE_PACK
const RELIABLE := SFSessionTypesScript.DeliveryClass.RELIABLE
const LATEST := SFSessionTypesScript.DeliveryClass.LATEST
const PER_TICK := ConfigScript.GameDataBatching.PER_TICK
const STREAM := Frames.ZSTD_STREAM
const ZSTD := Frames.ZSTD
const NONE := Frames.NO_CODEC

var _failures: Array[String] = []
var _test_done := false
var _native := Codecs.has_native_stream()


func _done() -> void:
	_test_done = true


static func run() -> Array[String]:
	var tests := new()
	tests.run_all()
	return tests._failures


func run_all() -> void:
	var cases: Array[Callable] = [
		_test_stream_is_offered_only_with_the_extension,
		_test_reliable_broadcasts_use_the_stream,
		_test_the_stream_needs_every_member,
		_test_small_payloads_skip_the_stream,
		_test_the_stream_limit_falls_back,
		_test_the_stream_limit_uses_the_portable_bound,
		_test_resets_follow_joins_requests_and_errors,
		_test_unsent_stream_bodies_reset_the_stream,
		_test_inbound_stream_frames_decode,
		_test_a_failed_body_starts_a_recovery,
		_test_a_withheld_frame_starts_a_recovery,
		_test_an_ended_incarnation_starts_no_recovery,
		_test_a_replayed_stream_frame_is_refused,
		_test_stream_batches_are_always_kept,
		_test_a_busy_stream_frame_goes_again_as_it_is,
		_test_a_stale_busy_stream_frame_is_framed_again,
		_test_a_room_change_resets_the_stream,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_stream_is_offered_only_with_the_extension() -> void:
	var client := _authenticated(_config([COMPACT]))
	var fake: FakeTransport = client.transport
	var authenticate: Dictionary = JSON.parse_string(fake.sent_text[0])
	var data: Dictionary = authenticate["data"]
	var expected := [0.0, 1.0] if _native else [0.0]
	_assert_equal(expected, data.get("game_data_codecs"), "Authenticate ids")
	var errors := _errors(client)
	_inject_protocol_info(client, [0, 1])
	if _native:
		_assert_equal([], errors, "the stream echo is valid")
		_assert_equal([0, 1], client._compact.codecs.accepted, "accepted ids")
	else:
		_assert_contains(errors, "accepted codec id 1, which this client did not", "no stream")
	client.free()
	_done()


func _test_reliable_broadcasts_use_the_stream() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var peer := _stream()
	var payloads := [_state(1), _state(2), _state(3)]
	for payload: PackedByteArray in payloads:
		_assert_equal(OK, client.send_game_data_binary(payload), "send")
	_assert_frame(fake, 0, STREAM, 1, "the first frame resets with basis 1")
	_assert_frame(fake, 1, STREAM, -1, "then a continuation")
	_assert_frame(fake, 2, STREAM, -1, "and another")
	for index: int in 3:
		_assert_equal(payloads[index], _decode_sent(peer, fake, index), "frame %d decodes" % index)
	var first := fake.sent_binary[0].size()
	var later := fake.sent_binary[2].size()
	_assert_equal(true, later * 3 < first, "a continuation shrinks: %d vs %d" % [later, first])
	client.send_game_data_binary(_state(4), LATEST, 7)
	_assert_frame(fake, 3, ZSTD, -1, "latest uses zstd")
	client.free()
	_done()


func _test_the_stream_needs_every_member() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var peer := _stream()
	client.send_game_data_binary(_state(1))
	_decode_sent(peer, fake, 0)
	_inject(client, {"type": "PlayerJoined", "data": {"player": _player(PLAYER_C, 2, [0])}})
	client.send_game_data_binary(_state(2))
	_assert_frame(fake, 1, ZSTD, -1, "a zstd-only member")
	var left := {"player_id": PLAYER_C, "epoch": 1, "final_seq": 0}
	_inject(client, {"type": "PlayerLeft", "data": left})
	client.send_game_data_binary(_state(3))
	_assert_frame(fake, 2, STREAM, 2, "the stream resumes with a reset")
	_assert_equal(_state(3), _decode_sent(peer, fake, 2), "the reset decodes")
	var spectator := Fixtures.spectator(SPECTATOR, "Watcher")
	spectator["sender_index"] = 3
	_inject(client, {"type": "NewSpectatorJoined", "data": {"spectator": spectator}})
	client.send_game_data_binary(_state(4))
	_assert_frame(fake, 3, NONE, -1, "a spectator without codecs")
	client.free()
	_done()


func _test_small_payloads_skip_the_stream() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var peer := _stream()
	client.send_game_data_binary(_state(1).slice(0, 15))
	_assert_frame(fake, 0, NONE, -1, "15 bytes")
	client.send_game_data_binary(_state(1).slice(0, 16))
	_assert_frame(fake, 1, STREAM, 1, "16 bytes")
	_decode_sent(peer, fake, 1)
	# Once encoded, a stream body goes out even when it does not shrink.
	var noise := _random(300)
	client.send_game_data_binary(noise)
	_assert_frame(fake, 2, STREAM, -1, "incompressible bytes stay in the stream")
	_assert_equal(noise, _decode_sent(peer, fake, 2), "they decode")
	client.free()
	_done()


func _test_the_stream_limit_falls_back() -> void:
	if not _native:
		_done()
		return
	var limits := [{"encoding": "message_pack", "max_bytes": 1024}]
	var client := _stream_room([0, 1], _config([COMPACT]), {"game_data_limits": limits})
	var fake: FakeTransport = client.transport
	# 1024 - (4 + 128) = 892 bytes: a larger payload never enters the stream.
	client.send_game_data_binary(_compressible(893))
	_assert_frame(fake, 0, ZSTD, -1, "893 bytes use zstd")
	client.send_game_data_binary(_compressible(892))
	_assert_frame(fake, 1, STREAM, 1, "892 bytes use the stream, after a reset")
	client.send_game_data_binary(_random(893))
	_assert_frame(fake, 2, NONE, -1, "incompressible bytes above the limit go plain")
	client.send_game_data_binary(_compressible(500))
	_assert_frame(fake, 3, STREAM, 1, "a reset after the plain send")
	client.free()
	_done()


func _test_the_stream_limit_uses_the_portable_bound() -> void:
	if not _native:
		_done()
		return
	# 65,534 - 12 = 65,522 bytes, less 255 + 128: 65,139 bytes. A larger
	# frame cap or payload cap does not raise the limit.
	var config := _config([COMPACT])
	config.max_outbound_frame_bytes = 262144
	var limits := [{"encoding": "message_pack", "max_bytes": 262144}]
	var client := _stream_room([0, 1], config, {"game_data_limits": limits})
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_compressible(65140))
	_assert_frame(fake, 0, ZSTD, -1, "65,140 bytes use zstd")
	client.send_game_data_binary(_compressible(65139))
	_assert_frame(fake, 1, STREAM, 1, "65,139 bytes use the stream")
	_assert_equal(_compressible(65139), _decode_sent(_stream(), fake, 1), "the frame decodes")
	client.free()
	client = _stream_room([0, 1])
	fake = client.transport
	client.send_game_data_binary(_compressible(65140))
	_assert_frame(fake, 0, ZSTD, -1, "65,140 bytes use zstd with the default caps")
	client.free()
	# A payload cap of 128 bytes gives a limit of 0: no stream and no batch.
	config = _config([COMPACT])
	config.game_data_batching = PER_TICK
	limits = [{"encoding": "message_pack", "max_bytes": 128}]
	client = _stream_room([0, 1], config, {"game_data_limits": limits})
	fake = client.transport
	client.send_game_data_binary(_compressible(100))
	client.send_game_data_binary(_compressible(100))
	_assert_equal(2, fake.sent_binary.size(), "each send goes at once")
	_assert_frame(fake, 0, ZSTD, -1, "no stream")
	client.free()
	_done()


func _test_resets_follow_joins_requests_and_errors() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var peer := _stream()
	var steps := [
		[{}, 1, "own join"],
		[{}, -1, "no event"],
		[{"type": "PlayerJoined", "data": {"player": _player(PLAYER_C, 2, [0, 1])}}, 2, "join"],
		[{"type": "GameDataCodecResyncRequested", "data": {"by": 1}}, 2, "resync request"],
		[{"type": "Error", "data": {"message": "x", "error_code": "INVALID_INPUT"}}, 2, "error"],
		[_spectator_joined(3, [0, 1]), 3, "codec spectator"],
		[_reconnected(PLAYER_B, 4, 2), 4, "reconnect"],
		[{"type": "GameDataCodecResyncRequested", "data": {"by": 4}}, 4, "second request"],
		[{}, -1, "no event"],
	]
	for index: int in steps.size():
		var step: Array = steps[index]
		var event: Dictionary = step[0]
		if not event.is_empty():
			_inject(client, event)
		client.send_game_data_binary(_state(index))
		var label: String = step[2]
		var basis: int = step[1]
		_assert_frame(fake, index, STREAM, basis, label)
		_assert_equal(_state(index), _decode_sent(peer, fake, index), label + " decodes")
	client.free()
	_done()


func _test_unsent_stream_bodies_reset_the_stream() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_state(1))
	client.send_game_data_binary(_state(2))
	# A request above every known index: the basis of the lost reset must
	# come back with the next one.
	_inject(client, {"type": "GameDataCodecResyncRequested", "data": {"by": 6}})
	fake.busy_on_send = true
	_assert_equal(ERR_BUSY, client.send_game_data_binary(_state(3)), "busy")
	fake.busy_on_send = false
	client.send_game_data_binary(_state(4))
	_assert_frame(fake, 2, STREAM, 6, "the next frame resets with the served basis")
	client.send_game_data_binary(_state(5))
	_assert_frame(fake, 3, STREAM, -1, "then continues")
	client._config.max_outbound_frame_bytes = 40
	client.send_game_data_binary(_random(200))
	client._config.max_outbound_frame_bytes = 65536
	client.send_game_data_binary(_state(6))
	_assert_frame(fake, 4, STREAM, 1, "an oversize frame resets too")
	client.free()
	_done()


func _test_inbound_stream_frames_decode() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var events := _events(client)
	var errors := _errors(client)
	var sender := _stream()
	_inject_bytes(client, _server_frame(sender, _state(1), 1, true))
	_inject_bytes(client, _server_frame(sender, _state(2), 2, false))
	var messages: Array[PackedByteArray] = [_state(3), PackedByteArray([0xC0])]
	_inject_bytes(client, _server_frame(sender, Codec.batch_body(messages), 3, false, true))
	var expected := [_state(1), _state(2), _state(3), PackedByteArray([0xC0])]
	_assert_equal(expected, _payloads(events), "four messages in order")
	_assert_equal([], errors, "no protocol error")
	_assert_equal(true, client._compact.codecs._senders.has(1), "a decoder for B")
	client.free()
	_done()


func _test_a_failed_body_starts_a_recovery() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var events := _events(client)
	var errors := _errors(client)
	var sender := _stream()
	_inject_bytes(client, _server_frame(sender, _state(1), 1, true))
	sender.call(&"encode", _state(2), false)
	var corrupt := Frames.encode_server(
		0, MSGPACK_ENC, RELIABLE, 0, 1, 2, _random(40), STREAM, -1, false
	)
	_inject_bytes(client, corrupt["bytes"])
	_assert_contains(errors, "stream recovery started", "the failure is reported")
	_assert_equal([1], _resyncs(fake), "one resync request for B")
	_inject_bytes(client, _server_frame(sender, _state(3), 3, false))
	_assert_equal(1, events.size(), "a continuation in recovery is ignored")
	_assert_equal(1, errors.size(), "without an error")
	client._process(0.5)
	_assert_equal([1], _resyncs(fake), "no repeat within one second")
	client._process(0.6)
	_assert_equal([1, 1], _resyncs(fake), "a repeat after one second")
	_inject_bytes(client, _server_frame(sender, _state(4), 4, true))
	_assert_equal(_state(4), _payloads(events)[-1], "the reset frame ends the recovery")
	_inject_bytes(client, _server_frame(sender, _state(5), 5, false))
	_assert_equal(3, events.size(), "the stream continues")
	client._process(1.5)
	_assert_equal([1, 1], _resyncs(fake), "no request after the recovery")
	client.free()
	_done()


func _test_a_withheld_frame_starts_a_recovery() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var sender := _stream()
	_inject(client, _report(PLAYER_B, 1, 1, "unsupported_format"))
	_assert_equal([], _resyncs(fake), "no stream held: no recovery")
	_inject_bytes(client, _server_frame(sender, _state(1), 2, true))
	_inject(client, _report(PLAYER_B, 3, 3, "volatile_dropped"))
	_assert_equal([], _resyncs(fake), "another reason: no recovery")
	_inject(client, _report(PLAYER_B, 4, 4, "unsupported_format"))
	_assert_equal([1], _resyncs(fake), "a withheld frame after the reset")
	_assert_equal(true, client._compact.codecs.in_recovery(1), "recovering")
	client.free()
	_done()


func _test_an_ended_incarnation_starts_no_recovery() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var events := _events(client)
	var errors := _errors(client)
	var sender := _stream()
	_inject_bytes(client, _server_frame(sender, _state(1), 1, true))
	var left := {"player_id": PLAYER_B, "epoch": 1, "final_seq": 3}
	_inject(client, {"type": "PlayerLeft", "data": left})
	_inject_bytes(client, _server_frame(sender, _state(2), 2, false))
	_assert_equal(2, events.size(), "a trailing frame still decodes")
	var corrupt := Frames.encode_server(0, MSGPACK_ENC, RELIABLE, 0, 1, 3, _random(40), STREAM)
	_inject_bytes(client, corrupt["bytes"])
	_assert_equal(1, errors.size(), "the failure is reported")
	var recovering := errors.size() == 1 and errors[0].contains("recovery")
	_assert_equal(false, recovering, "without a recovery")
	_assert_equal([], _resyncs(fake), "and without a request")
	client.free()
	_done()


func _test_a_replayed_stream_frame_is_refused() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var events := _events(client)
	var errors := _errors(client)
	var sender := _stream()
	_inject_bytes(client, _server_frame(sender, _state(1), 1, true))
	var second := _server_frame(sender, _state(2), 2, false)
	_inject_bytes(client, second)
	_inject_bytes(client, second)
	_assert_contains(errors, "repeats a seq", "the replay is refused")
	_inject_bytes(client, _server_frame(sender, _state(3), 3, false))
	_assert_equal([_state(1), _state(2), _state(3)], _payloads(events), "the stream is intact")
	client.free()
	_done()


func _test_stream_batches_are_always_kept() -> void:
	if not _native:
		_done()
		return
	var config := _config([COMPACT])
	config.game_data_batching = PER_TICK
	var client := _stream_room([0, 1], config)
	var fake: FakeTransport = client.transport
	var messages: Array[PackedByteArray] = [_random(10), _random(12)]
	for message: PackedByteArray in messages:
		client.send_game_data_binary(message)
	client._end_game_data_tick()
	_assert_equal(1, fake.sent_binary.size(), "one batch frame, though it does not shrink")
	var frame := Frames.decode_client(fake.sent_binary[0], true)
	_assert_equal([STREAM, true, 1], [frame.get("codec"), frame.get("batch"), frame.get("basis")])
	var body := _decode_sent(_stream(), fake, 0)
	_assert_equal(messages, Codec.decode_batch(body, 4096).get("messages"), "the messages")
	client.free()
	_done()


func _test_a_busy_stream_frame_goes_again_as_it_is() -> void:
	if not _native:
		_done()
		return
	var config := _config([COMPACT])
	config.game_data_batching = PER_TICK
	var client := _stream_room([0, 1], config)
	var fake: FakeTransport = client.transport
	var peer := _stream()
	client.send_game_data_binary(_state(1))
	client._end_game_data_tick()
	_assert_frame(fake, 0, STREAM, 1, "the first frame resets")
	client.send_game_data_binary(_state(2))
	client.send_game_data_binary(_state(3))
	fake.busy_on_send = true
	client._end_game_data_tick()
	_assert_equal(1, fake.busy_binary.size(), "the transport refused the batch frame")
	fake.busy_on_send = false
	# The batch frame is in the stream. A message that comes after it goes
	# in a later frame.
	_assert_equal(OK, client.send_game_data_binary(_state(4)), "a send while the frame waits")
	client.poll()
	_assert_equal(3, fake.sent_binary.size(), "the busy frame, then the new message")
	if fake.sent_binary.size() > 1 and not fake.busy_binary.is_empty():
		_assert_equal(fake.busy_binary[0], fake.sent_binary[1], "the busy frame goes as it is")
	_assert_frame(fake, 1, STREAM, -1, "no reset for the busy frame")
	_assert_frame(fake, 2, STREAM, -1, "the stream continues")
	var received := []
	for index: int in fake.sent_binary.size():
		received.append_array(_sent_messages(peer, fake, index))
	var expected := [_state(1), _state(2), _state(3), _state(4)]
	_assert_equal(expected, received, "each message decodes once, in order")
	client.free()
	_done()


func _test_a_stale_busy_stream_frame_is_framed_again() -> void:
	if not _native:
		_done()
		return
	var config := _config([COMPACT])
	config.game_data_batching = PER_TICK
	var client := _stream_room([0, 1], config)
	var fake: FakeTransport = client.transport
	client.send_game_data_binary(_state(1))
	client._end_game_data_tick()
	client.send_game_data_binary(_state(2))
	fake.busy_on_send = true
	client._end_game_data_tick()
	# A codec member joins: the busy frame does not reset the stream for C.
	_inject(client, {"type": "PlayerJoined", "data": {"player": _player(PLAYER_C, 2, [0, 1])}})
	fake.busy_on_send = false
	client.poll()
	_assert_frame(fake, 1, STREAM, 2, "a new frame with a reset")
	_assert_equal([_state(2)], _sent_messages(_stream(), fake, 1), "it holds the message")
	# A flush send that the transport refuses never reaches the wire.
	fake.busy_on_send = true
	var flushed := client.send_game_data_binary(_state(3), RELIABLE, 0, true)
	_assert_equal(ERR_BUSY, flushed, "a busy flush send")
	fake.busy_on_send = false
	client.send_game_data_binary(_state(4))
	client._end_game_data_tick()
	_assert_frame(fake, 2, STREAM, 2, "the next frame resets")
	_assert_equal([_state(4)], _sent_messages(_stream(), fake, 2), "without the refused message")
	_assert_equal(3, fake.sent_binary.size(), "three frames")
	client.free()
	_done()


func _test_a_room_change_resets_the_stream() -> void:
	if not _native:
		_done()
		return
	var client := _stream_room([0, 1])
	var fake: FakeTransport = client.transport
	var errors := _errors(client)
	var sender := _stream()
	_inject_bytes(client, _server_frame(sender, _state(1), 1, true))
	client.send_game_data_binary(_state(1))
	_inject(client, {"type": "RoomLeft", "data": {}})
	var players := [_player(PLAYER_A, 0, [0, 1]), _player(PLAYER_C, 5, [0, 1])]
	var room := Fixtures.room_joined_data({"current_players": players, "current_spectators": []})
	_inject(client, {"type": "RoomJoined", "data": room})
	client.send_game_data_binary(_state(2))
	_assert_frame(fake, 1, STREAM, 5, "a new room resets")
	var stale := Frames.encode_server(0, MSGPACK_ENC, RELIABLE, 0, 5, 1, _random(20), STREAM)
	_inject_bytes(client, stale["bytes"])
	_assert_contains(errors, "no stream from this sender", "a continuation without a reset")
	_assert_equal([5], _resyncs(fake), "starts a recovery")
	client.free()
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


func _authenticated(config: ConfigScript) -> ClientScript:
	var client := ClientScript.new()
	_assert_equal(OK, client.configure(config), "configure")
	client.transport = FakeTransport.new()
	_assert_equal(OK, client.connect_to_server("ws://example.test/socket"), "connect")
	var fake: FakeTransport = client.transport
	fake.inject_open()
	fake.inject_server_message({"type": "Authenticated", "data": Fixtures.authenticated_data()})
	return client


## This client (A, index 0) and B (index 1, with [param codecs]) in a room
## that negotiated both codecs.
func _stream_room(codecs: Array, config: ConfigScript = null, extra := {}) -> ClientScript:
	var client := _authenticated(config if config != null else _config([COMPACT]))
	_inject_protocol_info(client, [0, 1], extra)
	var players := [_player(PLAYER_A, 0, [0, 1]), _player(PLAYER_B, 1, codecs)]
	var room := Fixtures.room_joined_data({"current_players": players, "current_spectators": []})
	_inject(client, {"type": "RoomJoined", "data": room})
	return client


func _inject_protocol_info(client: ClientScript, codecs: Array, extra := {}) -> void:
	var info := Fixtures.protocol_info()
	info["protocol_version"] = 3
	info["capabilities"] = [COMPACT, CODECS]
	info["game_data_formats"] = ["json", "message_pack"]
	info["game_data_codecs"] = codecs
	info.merge(extra, true)
	_inject(client, {"type": "ProtocolInfo", "data": info})


func _player(id: String, sender_index: int, codecs: Array, epoch := 1) -> Dictionary:
	var player := Fixtures.player(id, "P")
	player["epoch"] = epoch
	player["seq"] = 0
	player["sender_index"] = sender_index
	player["game_data_format"] = "message_pack"
	player["game_data_codecs"] = codecs
	return player


func _spectator_joined(sender_index: int, codecs: Array) -> Dictionary:
	var spectator := Fixtures.spectator(SPECTATOR, "Watcher")
	spectator["sender_index"] = sender_index
	spectator["game_data_format"] = "message_pack"
	spectator["game_data_codecs"] = codecs
	return {"type": "NewSpectatorJoined", "data": {"spectator": spectator}}


func _reconnected(id: String, sender_index: int, epoch: int) -> Dictionary:
	var data := {
		"player_id": id,
		"epoch": epoch,
		"sender_index": sender_index,
		"player": _player(id, sender_index, [0, 1], epoch),
	}
	return {"type": "PlayerReconnected", "data": data}


func _report(id: String, from_seq: int, to_seq: int, reason: String) -> Dictionary:
	var gap := {
		"from_player": id, "epoch": 1, "from_seq": from_seq, "to_seq": to_seq, "reason": reason
	}
	return {"type": "DeliveryReport", "data": {"per_class": {}, "gaps": [gap]}}


func _inject(client: ClientScript, message: Dictionary) -> void:
	var fake: FakeTransport = client.transport
	fake.inject_server_message(message)


func _inject_bytes(client: ClientScript, bytes: Variant) -> void:
	var fake: FakeTransport = client.transport
	var wire: PackedByteArray = bytes
	fake.inject_binary(wire)


## One stream frame from B (index 1): [param payload] through
## [param sender], reset with basis 0 when [param reset].
func _server_frame(
	sender: Object, payload: PackedByteArray, seq: int, reset: bool, batch := false
) -> PackedByteArray:
	var body: PackedByteArray = sender.call(&"encode", payload, reset)
	var frame := Frames.encode_server(
		0, MSGPACK_ENC, RELIABLE, 0, 1, seq, body, STREAM, 0 if reset else -1, batch
	)
	var bytes: PackedByteArray = frame["bytes"]
	return bytes


func _assert_frame(fake: FakeTransport, index: int, codec: int, basis: int, label: String) -> void:
	if index >= fake.sent_binary.size():
		_failures.append("%s: no frame %d was sent" % [label, index])
		return
	var frame := Frames.decode_client(fake.sent_binary[index], true)
	var found := [frame.get("codec"), frame.get("basis", -1) if codec == STREAM else -1]
	_assert_equal([codec, basis], found, label)


## The payload of sent frame [param index], through the peer decoder.
func _decode_sent(peer: Object, fake: FakeTransport, index: int) -> PackedByteArray:
	if index >= fake.sent_binary.size():
		return PackedByteArray()
	var frame := Frames.decode_client(fake.sent_binary[index], true)
	var decoded: Variant = peer.call(&"decode", frame.get("payload"), frame.get("reset"), 1 << 20)
	if not decoded is PackedByteArray:
		_failures.append("sent frame %d does not decode: %s" % [index, decoded])
		return PackedByteArray()
	var payload: PackedByteArray = decoded
	return payload


## The messages of sent frame [param index], through the peer decoder.
func _sent_messages(peer: Object, fake: FakeTransport, index: int) -> Array:
	if index >= fake.sent_binary.size():
		return []
	var body := _decode_sent(peer, fake, index)
	var frame := Frames.decode_client(fake.sent_binary[index], true)
	if not frame.get("batch", false):
		return [body]
	var split := Codec.decode_batch(body, 4096)
	var messages: Array = split.get("messages", [])
	return messages


func _resyncs(fake: FakeTransport) -> Array[int]:
	var indexes: Array[int] = []
	for text: String in fake.sent_text:
		var message: Dictionary = JSON.parse_string(text)
		if message.get("type") == "GameDataCodecResync":
			var data: Dictionary = message["data"]
			var index: float = data["sender_index"]
			indexes.append(int(index))
	return indexes


func _events(client: ClientScript) -> Array[PackedByteArray]:
	var events: Array[PackedByteArray] = []
	client.game_data_binary_received.connect(
		func(_from: String, _encoding: int, bytes: PackedByteArray) -> void: events.append(bytes)
	)
	return events


func _payloads(events: Array[PackedByteArray]) -> Array:
	var payloads := []
	for payload: PackedByteArray in events:
		payloads.append(payload)
	return payloads


func _errors(client: ClientScript) -> Array[String]:
	var errors: Array[String] = []
	client.protocol_error.connect(func(error: String) -> void: errors.append(error))
	return errors


func _stream() -> Object:
	var stream: Object = ClassDB.instantiate(Codecs.NATIVE_STREAM_CLASS)
	return stream


func _state(tick: int) -> PackedByteArray:
	var text := '{"tick":%d,"ents":[{"id":1,"x":10.5,"y":-3.25,"hp":100}]}' % tick
	return text.repeat(6).to_utf8_buffer()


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


func _assert_contains(errors: Array, expected: String, label: String) -> void:
	for error: Variant in errors:
		if str(error).contains(expected):
			return
	_failures.append("%s: expected an error containing %s, got %s" % [label, expected, errors])


func _assert_equal(expected: Variant, actual: Variant, label := "") -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append(
			"%s: expected %s, got %s" % [label, expected_text.left(300), actual_text.left(300)]
		)
		return false
	return true

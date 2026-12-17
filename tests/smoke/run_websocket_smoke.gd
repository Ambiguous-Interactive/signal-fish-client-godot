extends SceneTree

## Opt-in headless smoke test for the real WebSocketPeer adapter path.
## Runs a local RFC 6455 server (tests/smoke/ws_test_server.gd) and drives
## SFWebSocketTransport against it: open, text/binary echo round-trip,
## client- and server-initiated close handshakes, a message above Godot's
## default inbound buffer, and a refused dial.
## Run via: python3 -E scripts/run-runtime-checks.py smoke

const SFWebSocketTransportScript = preload(
	"res://addons/signal_fish/transport/sf_websocket_transport.gd"
)
const WsTestServerScript = preload("res://tests/smoke/ws_test_server.gd")

const WAIT_TIMEOUT_SEC := 5.0
const WATCHDOG_MS := 30000

var _failures: Array[String] = []
var _server: WsTestServerScript = null
var _transport: SFWebSocketTransportScript = null
var _opened_count := 0
var _packets: Array[Dictionary] = []
var _closed_events: Array[Array] = []
var _failure_messages: Array[String] = []
var _done := false
var _started_ms := 0


func _initialize() -> void:
	_started_ms = Time.get_ticks_msec()
	_run()


func _process(_delta: float) -> bool:
	if _server != null:
		_server.poll()
	if _transport != null:
		_transport.poll()
	if not _done and Time.get_ticks_msec() - _started_ms > WATCHDOG_MS:
		_finish_watchdog()
	return false


func _run() -> void:
	var passed := true
	if passed:
		passed = _phase_ok(await _smoke_echo_round_trip_and_client_close(), "echo round-trip")
	if passed:
		passed = _phase_ok(await _smoke_server_initiated_close(), "remote close")
	if passed:
		passed = _phase_ok(await _smoke_message_then_close_surfaces_both(), "message then close")
	if passed:
		passed = _phase_ok(await _smoke_large_message_reaches_sized_peer(), "large message")
	if passed:
		passed = _phase_ok(await _smoke_failed_dial_is_terminal(), "refused dial")
	if _server != null:
		_server.stop()
	_server = null
	_transport = null
	_done = true
	if _failures.is_empty():
		print("websocket smoke passed")
		quit(0)
		return
	push_error("websocket smoke failed: %d failure(s)" % _failures.size())
	for failure: String in _failures:
		push_error(failure)
	quit(1)


func _phase_ok(result: Variant, label: String) -> bool:
	if result == true:
		return true
	_failures.append("%s phase did not complete" % label)
	return false


func _smoke_echo_round_trip_and_client_close() -> bool:
	_start_server()
	_reset_transport(16)
	_assert_equal(
		OK, _transport.connect_to_url("ws://127.0.0.1:%d" % _server.get_port()), "smoke connect"
	)
	if not await _wait_until(func() -> bool: return _opened_count == 1, "transport open"):
		return false
	_assert_equal(WebSocketPeer.STATE_OPEN, _transport.get_ready_state(), "smoke open state")
	_assert_equal(
		ERR_INVALID_DATA, _transport.send_text(String.chr(0x20ac).repeat(6)), "UTF8 capacity"
	)
	_assert_equal(
		ERR_INVALID_DATA, _transport.send_binary(PackedByteArray(range(17))), "binary capacity"
	)
	_assert_equal(WebSocketPeer.STATE_OPEN, _transport.get_ready_state(), "capacity keeps session")
	_assert_equal([], _failure_messages, "capacity emits no failure")

	_assert_equal(OK, _transport.send_text("hello-smoke"), "smoke send text")
	if not await _wait_until(
		func() -> bool: return _server.received_text.size() == 1, "server text receipt"
	):
		return false
	_assert_equal("hello-smoke", _server.received_text[0], "server text content")
	if not await _wait_until(func() -> bool: return _packets.size() == 1, "text echo receipt"):
		return false

	var binary := PackedByteArray([1, 2, 3, 250])
	_assert_equal(OK, _transport.send_binary(binary), "smoke send binary")
	if not await _wait_until(
		func() -> bool: return _server.received_binary.size() == 1, "server binary receipt"
	):
		return false
	_assert_equal(binary, _server.received_binary[0], "server binary content")
	if not await _wait_until(func() -> bool: return _packets.size() == 2, "binary echo receipt"):
		return false

	var text_payload: PackedByteArray = _packets[0]["payload"]
	_assert_equal(true, _packets[0]["is_text"], "text echo is_text flag")
	_assert_equal("hello-smoke", text_payload.get_string_from_utf8(), "text echo content")
	_assert_equal(false, _packets[1]["is_text"], "binary echo is_text flag")
	_assert_equal(binary, _packets[1]["payload"], "binary echo content")
	_assert_equal(0, _transport.get_buffered_amount(), "buffered amount drained")
	_assert_equal(OK, _transport.send_text("x".repeat(16)), "exact-capacity text send")
	if await _wait_until(func() -> bool: return _packets.size() == 3, "exact-capacity echo"):
		_assert_equal("x".repeat(16), _server.received_text[1], "exact-capacity receipt")
		_assert_equal(
			"x".repeat(16).to_utf8_buffer(), _packets[2]["payload"], "exact-capacity echo bytes"
		)

	_transport.close(3400, "smoke-done")
	if not await _wait_until(func() -> bool: return _closed_events.size() == 1, "client close"):
		return false
	_assert_equal([[3400, "smoke-done"]], _closed_events, "client close code/reason")
	if not await _wait_until(
		func() -> bool: return _server.client_close_codes.size() == 1, "server close receipt"
	):
		return false
	_assert_equal(3400, _server.client_close_codes[0], "server close code")
	_assert_equal([], _failure_messages, "echo phase failures")
	return _failures.is_empty()


func _smoke_server_initiated_close() -> bool:
	_reset_transport()
	_assert_equal(
		OK, _transport.connect_to_url("ws://127.0.0.1:%d" % _server.get_port()), "smoke reconnect"
	)
	if not await _wait_until(func() -> bool: return _opened_count == 1, "reopen"):
		return false
	_server.close_connection(4321, "server-bye")
	if not await _wait_until(func() -> bool: return _closed_events.size() == 1, "remote close"):
		return false
	_assert_equal([[4321, "server-bye"]], _closed_events, "remote close code/reason")
	_assert_equal([], _failure_messages, "remote close phase failures")
	return _failures.is_empty()


func _smoke_message_then_close_surfaces_both() -> bool:
	# Issue #70 regression: data delivered before a server close must surface
	# before `closed`. The message is drained while still OPEN, then the close
	# arrives: native wslay wipes queued packets when the close handshake
	# completes inside one poll(), so the coalesced single-write case is an
	# upstream engine limitation (web keeps them queued and the transport
	# drains them at CLOSED).
	_reset_transport()
	_assert_equal(
		OK, _transport.connect_to_url("ws://127.0.0.1:%d" % _server.get_port()), "smoke redial"
	)
	if not await _wait_until(func() -> bool: return _opened_count == 1, "reopen for final message"):
		return false
	_server.send_text_frame("final-word")
	if not await _wait_until(func() -> bool: return _packets.size() == 1, "final message receipt"):
		return false
	var final_payload: PackedByteArray = _packets[0]["payload"]
	_assert_equal(true, _packets[0]["is_text"], "final message is_text flag")
	_assert_equal("final-word", final_payload.get_string_from_utf8(), "final message content")
	_server.close_connection(4999, "after-message")
	if not await _wait_until(
		func() -> bool: return _closed_events.size() == 1, "post-message close"
	):
		return false
	_assert_equal([[4999, "after-message"]], _closed_events, "close after message code/reason")
	_assert_equal([], _failure_messages, "message-then-close phase failures")
	return _failures.is_empty()


func _smoke_large_message_reaches_sized_peer() -> bool:
	# Issue #605: Godot's default inbound buffer (65,535 bytes) refuses this
	# message; SignalFishClient sizes the buffer from max_inbound_frame_bytes.
	_reset_transport()
	_transport.inbound_buffer_bytes = 262144
	_assert_equal(
		OK, _transport.connect_to_url("ws://127.0.0.1:%d" % _server.get_port()), "large dial"
	)
	if not await _wait_until(func() -> bool: return _opened_count == 1, "large open"):
		return false
	var body := PackedByteArray()
	body.resize(65560)
	for index: int in body.size():
		body[index] = index % 251
	_assert_equal(
		OK,
		_server.send_message_fragments(body, WsTestServerScript.OP_BINARY, body.size()),
		"large send"
	)
	if not await _wait_until(func() -> bool: return _packets.size() == 1, "large receipt"):
		return false
	_assert_equal(false, _packets[0]["is_text"], "large message is binary")
	_assert_equal(body, _packets[0]["payload"], "large message bytes")
	_server.close_connection(1000, "large-done")
	if not await _wait_until(func() -> bool: return _closed_events.size() == 1, "large close"):
		return false
	_assert_equal([], _failure_messages, "large message phase failures")
	return _failures.is_empty()


func _smoke_failed_dial_is_terminal() -> bool:
	_reset_transport()
	var probe := TCPServer.new()
	_assert_equal(OK, probe.listen(0, "127.0.0.1"), "dead-port probe listen")
	var dead_port: int = probe.get_local_port()
	probe.stop()
	_assert_equal(OK, _transport.connect_to_url("ws://127.0.0.1:%d" % dead_port), "dead dial")
	if not await _wait_until(
		func() -> bool: return _failure_messages.size() == 1, "refused dial failure"
	):
		return false
	_assert_equal(0, _opened_count, "refused dial opened count")
	_assert_equal([], _closed_events, "refused dial closed events")
	_assert_equal(WebSocketPeer.STATE_CLOSED, _transport.get_ready_state(), "refused dial state")
	return _failures.is_empty()


func _reset_transport(outbound_limit := 0) -> void:
	_opened_count = 0
	_packets = []
	_closed_events = []
	_failure_messages = []
	if outbound_limit > 0:
		var limited := LimitedTransport.new()
		limited.limit = outbound_limit
		_transport = limited
	else:
		_transport = SFWebSocketTransportScript.new()
	_transport.opened.connect(func() -> void: _opened_count += 1)
	_transport.packet_received.connect(
		func(payload: PackedByteArray, is_text: bool) -> void:
			_packets.append({"payload": payload, "is_text": is_text})
	)
	_transport.closed.connect(
		func(code: int, reason: String) -> void: _closed_events.append([code, reason])
	)
	_transport.failed.connect(func(error: String) -> void: _failure_messages.append(error))


class LimitedTransport:
	extends "res://addons/signal_fish/transport/sf_websocket_transport.gd"
	var limit := 16

	# gdscript-private-helper: allow _make_peer
	func _make_peer() -> SFWebSocketPeerAdapterScript:
		var peer := WebSocketPeer.new()
		peer.outbound_buffer_size = limit
		return SFWebSocketPeerAdapterScript.new(peer)


func _start_server() -> void:
	_server = WsTestServerScript.new()
	_assert_equal(OK, _server.listen(), "smoke server listen")
	if _server.get_port() <= 0:
		_failures.append("smoke server reported no port")


func _wait_until(condition: Callable, label: String) -> bool:
	var deadline_ms := Time.get_ticks_msec() + int(WAIT_TIMEOUT_SEC * 1000)
	while true:
		var satisfied: bool = condition.call()
		if satisfied:
			return true
		if Time.get_ticks_msec() > deadline_ms:
			var transport_state := "null"
			if _transport != null:
				transport_state = str(_transport.get_ready_state())
			_failures.append(
				(
					(
						"%s: timed out (transport_state=%s opened=%d packets=%d closed=%d"
						+ " failures=%d server_text=%d server_binary=%d server_close=%d)"
					)
					% [
						label,
						transport_state,
						_opened_count,
						_packets.size(),
						_closed_events.size(),
						_failure_messages.size(),
						_server.received_text.size(),
						_server.received_binary.size(),
						_server.client_close_codes.size()
					]
				)
			)
			return false
		await process_frame
	return true


func _finish_watchdog() -> void:
	_done = true
	push_error(
		"websocket smoke watchdog timeout after %dms" % (Time.get_ticks_msec() - _started_ms)
	)
	for failure: String in _failures:
		push_error(failure)
	quit(1)


func _assert_equal(expected: Variant, actual: Variant, label: String) -> void:
	if expected == actual:
		return
	var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
	var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
	_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])

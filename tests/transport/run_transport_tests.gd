extends SceneTree

const SFFakeTransportScript = preload("res://tests/transport/sf_fake_transport.gd")
const SFWebSocketTransportScript = preload(
	"res://addons/signal_fish/transport/sf_websocket_transport.gd"
)
const TestWebSocketPeerAdapterScript = preload(
	"res://tests/transport/test_websocket_peer_adapter.gd"
)
const CompletionGuard = preload("res://tests/completion_guard.gd")

var _failures: Array[String] = []
var _test_done := false
# Completion sentinel: a runtime abort inside _run() would otherwise leave
# the process hanging until CI kills it.
var _run_completed := false
# Session under test for _redial_packet_handler. The connection binds the
# long-lived SceneTree instead of a lambda capturing the transport local.
var _redial_transport: SFWebSocketTransportScript = null


func _done() -> void:
	_test_done = true


func _init() -> void:
	_run()
	if not _run_completed:
		push_error("transport tests aborted before completion")
		quit(1)
		return
	if _failures.is_empty():
		print("transport tests passed")
		quit(0)
	else:
		push_error("transport tests failed: %d failure(s)" % _failures.size())
		for failure: String in _failures:
			push_error(failure)
		quit(1)


func _run() -> void:
	var cases: Array[Callable] = [
		_test_redial_during_poll_preserves_open_order,
		_test_fake_connect_open_send_receive_and_close,
		_test_fake_fail_on_send_mirrors_real_cascade,
		_test_fake_reconnect_resets_terminal_flags,
		_test_fake_failure_and_backpressure_getter,
		_test_fake_fail_on_connect_close_does_not_emit_closed,
		_test_fake_inject_failure_close_does_not_emit_closed,
		_test_fake_connecting_close_fails_without_closed,
		_test_fake_terminal_sessions_do_not_reopen_or_emit_packets,
		_test_fake_reconnect_clears_sent_history,
		_test_websocket_invalid_scheme_and_send_error_without_network,
		_test_websocket_never_opened_closed_emits_failed_without_closed,
		_test_websocket_case_insensitive_scheme_validation,
		_test_websocket_connect_resets_close_active_peer,
		_test_websocket_connecting_close_fails_without_closed,
		_test_websocket_open_unobserved_close_fails_without_opened,
		_test_websocket_connecting_close_surfaces_caller_reason,
		_test_websocket_read_error_is_terminal_once,
		_test_websocket_closed_state_delivers_queued_packets,
		_test_close_at_closed_drains_queued_packets,
		_test_handler_close_at_closed_terminates_outside_handlers,
		_test_preopen_close_keeps_the_caller_reason_regardless_of_engine_timing,
		_test_websocket_nonpositive_drain_cap_clamps_to_one,
		_test_websocket_inbound_buffer_applies_before_connect,
		_test_websocket_buffered_send_cap_drops_without_failing,
		_test_native_send_capacity_preserves_session,
		_test_websocket_send_error_platform_policy,
		_test_native_send_byte_capacity,
		_test_websocket_send_race_preserves_close_and_queued_packets,
		_test_websocket_send_race_has_a_bounded_fallback,
	]
	CompletionGuard.self_check(self, _failures)
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)
	_run_completed = true


func _test_redial_during_poll_preserves_open_order() -> void:
	for phase: String in ["opened", "packet_open", "packet_closing", "packet_closed"]:
		var transport := SFWebSocketTransportScript.new()
		var old := TestWebSocketPeerAdapterScript.new()
		var fresh := TestWebSocketPeerAdapterScript.new()
		old.ready_state = WebSocketPeer.STATE_OPEN
		fresh.ready_state = WebSocketPeer.STATE_OPEN
		fresh.packets = [PackedByteArray([2])]
		transport._peer = old
		var events: Array[String] = []
		transport.opened.connect(func() -> void: events.append("opened"))
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.closed.connect(func(_code: int, _reason: String) -> void: events.append("closed"))
		transport.packet_received.connect(
			func(payload: PackedByteArray, _is_text: bool) -> void:
				events.append("packet-%d" % payload[0])
		)
		if phase != "opened":
			transport.poll()
		if phase == "packet_closing":
			old.ready_state = WebSocketPeer.STATE_CLOSING
		elif phase == "packet_closed":
			old.ready_state = WebSocketPeer.STATE_CLOSED
		old.packets = [PackedByteArray([1])]
		var replace := func() -> void:
			transport._peer = fresh
			transport._reset_session_flags()
		if phase == "opened":
			transport.opened.connect(replace, CONNECT_ONE_SHOT)
		else:
			transport.packet_received.connect(
				func(_payload: PackedByteArray, _is_text: bool) -> void: replace.call(),
				CONNECT_ONE_SHOT
			)
		transport.poll()
		_assert_equal(1, fresh.packets.size(), "%s: old poll leaves fresh packets queued" % phase)
		transport.poll()
		var expected := ["opened", "opened", "packet-2"]
		if phase != "opened":
			expected = ["opened", "packet-1", "opened", "packet-2"]
		_assert_equal(expected, events, "%s: fresh packets follow their own opened signal" % phase)
	_done()


func _test_fake_connect_open_send_receive_and_close() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var opened_count: Array[int] = [0]
	var closed_events: Array[Array] = []
	var packets: Array[Dictionary] = []
	transport.opened.connect(func() -> void: opened_count[0] += 1)
	transport.closed.connect(
		func(code: int, reason: String) -> void: closed_events.append([code, reason])
	)
	transport.packet_received.connect(
		func(payload: PackedByteArray, is_text: bool) -> void:
			packets.append({"payload": payload, "is_text": is_text})
	)

	_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), "fake connect")
	_assert_equal(WebSocketPeer.STATE_CONNECTING, transport.get_ready_state(), "fake connecting")
	transport.inject_open()
	transport.inject_open()
	_assert_equal(1, opened_count[0], "fake opened once")
	_assert_equal(WebSocketPeer.STATE_OPEN, transport.get_ready_state(), "fake open state")

	_assert_equal(OK, transport.send_text("hello"), "fake send text")
	_assert_equal(PackedStringArray(["hello"]), PackedStringArray(transport.sent_text), "sent text")
	var binary := PackedByteArray([1, 2, 3])
	_assert_equal(OK, transport.send_binary(binary), "fake send binary")
	_assert_equal(binary, transport.sent_binary[0], "sent binary")

	transport.inject_text("server text")
	transport.inject_server_message({"type": "Pong"})
	transport.inject_binary(PackedByteArray([202, 254]))
	_assert_equal(3, packets.size(), "fake packet count")
	var first_payload: PackedByteArray = packets[0]["payload"]
	var server_payload: PackedByteArray = packets[1]["payload"]
	_assert_equal(true, packets[0]["is_text"], "fake text packet flag")
	_assert_equal("server text", first_payload.get_string_from_utf8(), "fake text packet")
	_assert_equal('{"type":"Pong"}', server_payload.get_string_from_utf8(), "server message")
	_assert_equal(false, packets[2]["is_text"], "fake binary packet flag")
	_assert_equal(PackedByteArray([202, 254]), packets[2]["payload"], "fake binary packet")

	transport.inject_close(1001, "going away")
	transport.inject_close(1006, "duplicate")
	_assert_equal(1, closed_events.size(), "fake closed once")
	_assert_equal([1001, "going away"], closed_events[0], "fake close event")
	_assert_equal(WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "fake closed state")
	_done()


func _test_fake_fail_on_send_mirrors_real_cascade() -> void:
	# Issue #24 send-failure parity: the fake must kill the session exactly
	# like the real transport's synchronous send failure.
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var failures: Array[String] = []
	transport.failed.connect(func(error: String) -> void: failures.append(error))
	_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), "fake connect")
	transport.inject_open()
	transport.fail_on_send = true
	_assert_equal(
		ERR_CONNECTION_ERROR, transport.send_text("lost"), "failing send returns the error"
	)
	_assert_equal(
		ERR_UNCONFIGURED,
		transport.send_binary(PackedByteArray([1])),
		"post-failure binary send refused"
	)
	_assert_equal(1, failures.size(), "failed emitted once")
	var send_failure: String = failures[0]
	_assert_string_contains(send_failure, "failed to send", "failure names the send")
	_assert_equal([], transport.sent_text, "failed text not recorded")
	_assert_equal([], transport.sent_binary, "failed binary not recorded")
	_assert_equal(WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "session dead")
	_assert_equal(0, transport.get_buffered_amount(), "dead session reports zero buffered")
	_assert_equal(ERR_UNCONFIGURED, transport.send_text("late"), "post-failure send refused")
	_assert_equal(1, failures.size(), "failed emitted exactly once")
	_done()


func _test_fake_reconnect_resets_terminal_flags() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var opened_count: Array[int] = [0]
	var closed_events: Array[Array] = []
	var failures: Array[String] = []
	transport.opened.connect(func() -> void: opened_count[0] += 1)
	transport.closed.connect(
		func(code: int, reason: String) -> void: closed_events.append([code, reason])
	)
	transport.failed.connect(func(error: String) -> void: failures.append(error))

	_assert_equal(OK, transport.connect_to_url("ws://example.test/one"), "fake first connect")
	transport.inject_open()
	transport.inject_close(1000, "done")
	_assert_equal(1, opened_count[0], "fake first open")
	_assert_equal([[1000, "done"]], closed_events, "fake first close")

	_assert_equal(OK, transport.connect_to_url("ws://example.test/two"), "fake second connect")
	transport.inject_open()
	transport.inject_close(1001, "again")
	_assert_equal(2, opened_count[0], "fake reconnect opened")
	_assert_equal([[1000, "done"], [1001, "again"]], closed_events, "fake reconnect closed")

	transport.fail_on_connect = true
	_assert_equal(
		ERR_CANT_CONNECT, transport.connect_to_url("ws://example.test/three"), "fake fail"
	)
	transport.fail_on_connect = false
	_assert_equal(OK, transport.connect_to_url("ws://example.test/four"), "fake connect after fail")
	transport.inject_open()
	_assert_equal(3, opened_count[0], "fake open after failed connect")
	_assert_equal(1, failures.size(), "fake reconnect failure count")
	_done()


func _test_fake_failure_and_backpressure_getter() -> void:
	var connect_failure_transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var failures: Array[String] = []
	connect_failure_transport.failed.connect(func(error: String) -> void: failures.append(error))
	connect_failure_transport.fail_on_connect = true
	_assert_equal(
		ERR_CANT_CONNECT,
		connect_failure_transport.connect_to_url("ws://example.test/socket"),
		"fake fail on connect"
	)
	_assert_equal(1, failures.size(), "fake connect failure count")
	var connect_failure: String = failures[0]
	_assert_string_contains(connect_failure, "connect failure", "fake connect failure message")

	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	transport.failed.connect(func(error: String) -> void: failures.append(error))
	_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), "fake connect")
	transport.inject_open()
	transport.buffered_amount = 512
	_assert_equal(512, transport.get_buffered_amount(), "fake buffered amount")
	transport.inject_failure("boom")
	_assert_equal(WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "fake failure state")
	_assert_equal("boom", failures[1], "fake injected failure")
	_assert_equal(0, transport.get_buffered_amount(), "fake terminal buffered amount")
	_done()


func _test_fake_fail_on_connect_close_does_not_emit_closed() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var terminal_events: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	transport.fail_on_connect = true
	_assert_equal(
		ERR_CANT_CONNECT,
		transport.connect_to_url("ws://example.test/socket"),
		"fake fail on connect"
	)
	transport.close()

	_assert_equal(["failed"], terminal_events, "fake fail-on-connect terminal ordering")
	_done()


func _test_fake_inject_failure_close_does_not_emit_closed() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var terminal_events: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), "fake connect")
	transport.inject_failure("boom")
	transport.close()

	_assert_equal(["failed"], terminal_events, "fake injected failure terminal ordering")
	_done()


func _test_fake_connecting_close_fails_without_closed() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var terminal_events: Array[String] = []
	var failures: Array[String] = []
	transport.failed.connect(
		func(error: String) -> void:
			terminal_events.append("failed")
			failures.append(error)
	)
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	transport.close()
	_assert_equal([], terminal_events, "fake idle close does not emit terminal event")
	_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), "fake connect")
	transport.close(1000, "abort")

	_assert_equal(["failed"], terminal_events, "fake connecting close terminal ordering")
	var connecting_failure: String = failures[0]
	_assert_string_contains(
		connecting_failure, "abort", "fake connecting close surfaces caller reason"
	)
	_assert_equal(
		WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "fake connecting close state"
	)
	_done()


func _test_fake_reconnect_clears_sent_history() -> void:
	var transport: SFFakeTransportScript = SFFakeTransportScript.new()
	_assert_equal(OK, transport.connect_to_url("ws://example.test/one"), "fake first connect")
	transport.inject_open()
	transport.send_text("first session")
	transport.send_binary(PackedByteArray([9]))
	_assert_equal(1, transport.sent_text.size(), "fake first session sent text")
	_assert_equal(1, transport.sent_binary.size(), "fake first session sent binary")

	_assert_equal(OK, transport.connect_to_url("ws://example.test/two"), "fake second connect")
	_assert_equal([], transport.sent_text, "fake reconnect clears sent text")
	_assert_equal([], transport.sent_binary, "fake reconnect clears sent binary")

	transport.fail_on_connect = true
	_assert_equal(
		ERR_CANT_CONNECT, transport.connect_to_url("ws://example.test/three"), "fake fail"
	)
	transport.fail_on_connect = false
	_assert_equal([], transport.sent_text, "fake failed connect clears sent text")
	_done()


func _test_fake_terminal_sessions_do_not_reopen_or_emit_packets() -> void:
	var failed_transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var failed_events: Array[String] = []
	var failed_packets: Array[String] = []
	failed_transport.opened.connect(func() -> void: failed_events.append("opened"))
	failed_transport.failed.connect(func(_error: String) -> void: failed_events.append("failed"))
	failed_transport.closed.connect(
		func(_code: int, _reason: String) -> void: failed_events.append("closed")
	)
	failed_transport.packet_received.connect(
		func(_payload: PackedByteArray, _is_text: bool) -> void: failed_packets.append("packet")
	)

	_assert_equal(OK, failed_transport.connect_to_url("ws://example.test/socket"), "fake connect")
	failed_transport.inject_open()
	failed_transport.inject_failure("boom")
	failed_transport.inject_close(1000, "late close")
	failed_transport.inject_open()
	failed_transport.inject_text("late")
	failed_transport.inject_binary(PackedByteArray([1]))
	_assert_equal(["opened", "failed"], failed_events, "fake failure terminal boundary")
	_assert_equal([], failed_packets, "fake failure suppresses late packets")
	_assert_equal(
		ERR_UNCONFIGURED,
		failed_transport.send_text("late send"),
		"fake failed session rejects text send"
	)

	var closed_transport: SFFakeTransportScript = SFFakeTransportScript.new()
	var closed_events: Array[String] = []
	var closed_packets: Array[String] = []
	closed_transport.opened.connect(func() -> void: closed_events.append("opened"))
	closed_transport.failed.connect(func(_error: String) -> void: closed_events.append("failed"))
	closed_transport.closed.connect(
		func(_code: int, _reason: String) -> void: closed_events.append("closed")
	)
	closed_transport.packet_received.connect(
		func(_payload: PackedByteArray, _is_text: bool) -> void: closed_packets.append("packet")
	)

	_assert_equal(OK, closed_transport.connect_to_url("ws://example.test/socket"), "fake connect 2")
	closed_transport.inject_open()
	closed_transport.inject_close(1000, "done")
	closed_transport.inject_failure("late failure")
	closed_transport.inject_open()
	closed_transport.inject_text("late")
	_assert_equal(["opened", "closed"], closed_events, "fake closed terminal boundary")
	_assert_equal([], closed_packets, "fake close suppresses late packets")
	_assert_equal(
		ERR_UNCONFIGURED,
		closed_transport.send_binary(PackedByteArray([1])),
		"fake closed session rejects binary send"
	)
	_done()


func _test_websocket_invalid_scheme_and_send_error_without_network() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var failures: Array[String] = []
	transport.failed.connect(func(error: String) -> void: failures.append(error))
	var token := "sf_token_secret_123"

	_assert_equal(
		ERR_INVALID_PARAMETER,
		transport.connect_to_url("http://example.test/socket?access_token=%s" % token),
		"websocket invalid scheme"
	)
	_assert_equal(1, failures.size(), "websocket invalid scheme failure count")
	var scheme_failure: String = failures[0]
	_assert_string_contains(
		scheme_failure, "invalid WebSocket URL scheme", "invalid scheme message"
	)
	_assert_string_not_contains(scheme_failure, token, "invalid scheme message redacts query token")
	_assert_equal(WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "invalid scheme state")
	_assert_equal(0, transport.get_buffered_amount(), "invalid scheme buffered amount")

	_assert_equal(ERR_UNCONFIGURED, transport.send_text("not open"), "websocket send text not open")
	_assert_equal(
		ERR_UNCONFIGURED,
		transport.send_binary(PackedByteArray([1])),
		"websocket send binary not open"
	)
	_assert_equal(1, failures.size(), "websocket invalid scheme is terminal once")
	_done()


func _test_websocket_never_opened_closed_emits_failed_without_closed() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var terminal_events: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_CLOSED
	transport._peer = peer
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	transport.close()
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)

	_assert_equal(["failed"], terminal_events, "never-opened terminal signal ordering")
	_done()


func _test_websocket_case_insensitive_scheme_validation() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()

	_assert(transport._is_valid_websocket_url("WS://example.test/socket"), "uppercase ws scheme")
	_assert(transport._is_valid_websocket_url("WSS://example.test/socket"), "uppercase wss scheme")
	_assert(transport._is_valid_websocket_url("wSs://example.test/socket"), "mixed wss scheme")
	_assert(not transport._is_valid_websocket_url("HTTP://example.test/socket"), "invalid scheme")
	_done()


func _test_websocket_connect_resets_close_active_peer() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_OPEN
	transport._peer = peer
	transport._opened_emitted = true
	var terminal_events: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	_assert_equal(
		ERR_INVALID_PARAMETER,
		transport.connect_to_url("http://example.test/socket"),
		"websocket reset invalid scheme"
	)

	_assert_equal(
		[
			[
				SFWebSocketTransportScript.SESSION_RESET_CLOSE_CODE,
				SFWebSocketTransportScript.SESSION_RESET_CLOSE_REASON
			]
		],
		peer.close_calls,
		"websocket reset closes active peer"
	)
	_assert_equal(["failed"], terminal_events, "websocket new invalid session failure")
	_assert_equal(WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "websocket reset state")
	_done()


func _test_websocket_connecting_close_fails_without_closed() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_CONNECTING
	transport._peer = peer
	var terminal_events: Array[String] = []
	var failures: Array[String] = []
	transport.failed.connect(
		func(error: String) -> void:
			terminal_events.append("failed")
			failures.append(error)
	)
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	transport.close(1000, "abort")
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)

	_assert_equal(["failed"], terminal_events, "websocket connecting close terminal ordering")
	var connecting_failure: String = failures[0]
	_assert_string_contains(
		connecting_failure, "abort", "websocket connecting close surfaces reason"
	)
	_assert_equal([[1000, "abort"]], peer.close_calls, "websocket connecting close closes peer")
	_assert_equal(
		WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "websocket connecting close state"
	)
	_done()


func _test_websocket_open_unobserved_close_fails_without_opened() -> void:
	# Issue #119: after the engine handshake completed but before a poll
	# observed STATE_OPEN, a consumer close() used to emit `opened` and
	# terminalize as `closed` — diverging from the documented failed-open
	# contract based on an engine-timing race. The close must fail the
	# session like every other pre-observation close.
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_OPEN
	transport._peer = peer
	var terminal_events: Array[String] = []
	var opened_count: Array[int] = [0]
	transport.opened.connect(func() -> void: opened_count[0] += 1)
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)

	transport.close(1000, "abort")

	_assert_equal(0, opened_count[0], "websocket unobserved-open close never emits opened")
	_assert_equal(["failed"], terminal_events, "websocket unobserved-open close failed-open")
	_assert_equal(
		[[1000, "abort"]], peer.close_calls, "websocket unobserved-open close closes peer"
	)
	# Terminal stays terminal: later polls must not emit anything further.
	transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	_assert_equal(["failed"], terminal_events, "websocket unobserved-open close stays terminal")
	_assert_equal(
		WebSocketPeer.STATE_CLOSED,
		transport.get_ready_state(),
		"websocket unobserved-open close state"
	)
	_done()


func _test_websocket_connecting_close_surfaces_caller_reason() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_CONNECTING
	transport._peer = peer
	var failures: Array[String] = []
	transport.failed.connect(func(error: String) -> void: failures.append(error))

	transport.close(4321, "custom abort")

	_assert_equal(1, failures.size(), "websocket custom abort failure count")
	var abort_failure: String = failures[0]
	_assert_string_contains(abort_failure, "custom abort", "websocket custom abort reason")
	_assert_equal([[4321, "custom abort"]], peer.close_calls, "websocket custom abort close args")

	var retry_transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var retry_peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	retry_peer.ready_state = WebSocketPeer.STATE_CONNECTING
	retry_transport._peer = retry_peer
	retry_transport.failed.connect(func(error: String) -> void: failures.append(error))
	retry_transport.close(4321)
	var code_only_failure: String = failures[1]
	_assert_string_contains(
		code_only_failure, "close code 4321", "websocket abort code-only message"
	)
	_assert_equal([[4321, ""]], retry_peer.close_calls, "websocket code-only close args")
	_done()


func _test_websocket_read_error_is_terminal_once() -> void:
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	peer.ready_state = WebSocketPeer.STATE_OPEN
	peer.packets.append(PackedByteArray([1, 2, 3]))
	peer.packet_errors.append(ERR_FILE_CORRUPT)
	peer.packet_is_text.append(false)
	transport._peer = peer
	transport._opened_emitted = true
	var terminal_events: Array[String] = []
	var packets: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: terminal_events.append("failed"))
	transport.closed.connect(
		func(_code: int, _reason: String) -> void: terminal_events.append("closed")
	)
	transport.packet_received.connect(
		func(_payload: PackedByteArray, _is_text: bool) -> void: packets.append("packet")
	)

	transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	transport.poll()
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)

	_assert_equal(["failed"], terminal_events, "websocket read error terminal once")
	_assert_equal([], packets, "websocket read error suppresses corrupt packet")
	_assert_equal([[1000, ""]], peer.close_calls, "websocket read error closes peer")
	_assert_equal(
		WebSocketPeer.STATE_CLOSED, transport.get_ready_state(), "websocket read error state"
	)
	_done()


func _test_websocket_closed_state_delivers_queued_packets() -> void:
	# Issue #70: packets queued at STATE_CLOSED must surface before `closed`.
	# The scripted peer models the web peer, which keeps messages received
	# before the close event queued; native wslay drops them engine-side, so
	# this drain is the only recovery a transport can offer.
	# Cases: [label, queued packets, per-poll cap, expected packets after
	# poll 1, expected events after poll 1, expected packets after poll 2,
	# expected events after poll 2].
	var message := "kicked".to_utf8_buffer()
	var second := "last".to_utf8_buffer()
	var cases := [
		[
			"drains within the cap in one poll",
			[message],
			64,
			1,
			["opened", ["closed", 1000, "gone"]],
			null,
			null
		],
		[
			"defers close while the cap leaves packets queued",
			[message, second],
			1,
			1,
			["opened"],
			2,
			["opened", ["closed", 1000, "gone"]]
		],
	]
	for case: Array in cases:
		var case_transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
		var case_peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
		case_transport._peer = case_peer
		case_transport.max_packets_per_poll = case[2]
		var case_events: Array = []
		var case_packets: Array[String] = []
		case_transport.opened.connect(func() -> void: case_events.append("opened"))
		case_transport.failed.connect(func(_error: String) -> void: case_events.append("failed"))
		case_transport.closed.connect(
			func(code: int, reason: String) -> void: case_events.append(["closed", code, reason])
		)
		case_transport.packet_received.connect(
			func(_payload: PackedByteArray, _is_text: bool) -> void: case_packets.append("packet")
		)

		case_peer.ready_state = WebSocketPeer.STATE_OPEN
		case_transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
		case_peer.ready_state = WebSocketPeer.STATE_CLOSED
		case_peer.close_code = 1000
		case_peer.close_reason = "gone"
		var raw_queued: Array = case[1]
		var queued: Array[PackedByteArray] = Array(raw_queued, TYPE_PACKED_BYTE_ARRAY, &"", null)
		case_peer.packets.append_array(queued)
		case_transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
		_assert_equal(case[3], case_packets.size(), "%s: packets after poll 1" % case[0])
		_assert_equal(case[4], case_events, "%s: events after poll 1" % case[0])
		if case[5] != null:
			case_transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
			_assert_equal(case[5], case_packets.size(), "%s: packets after poll 2" % case[0])
			_assert_equal(case[6], case_events, "%s: events after poll 2" % case[0])
	# A read error on a packet queued at CLOSED fails the session instead of
	# emitting `closed` — the failure wins, mirroring the OPEN-state path.
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	transport._peer = peer
	var events: Array[String] = []
	var packets: Array[String] = []
	transport.failed.connect(func(_error: String) -> void: events.append("failed"))
	transport.closed.connect(func(_code: int, _reason: String) -> void: events.append("closed"))
	transport.packet_received.connect(
		func(_payload: PackedByteArray, _is_text: bool) -> void: packets.append("packet")
	)
	peer.ready_state = WebSocketPeer.STATE_OPEN
	transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	peer.ready_state = WebSocketPeer.STATE_CLOSED
	peer.packets = [PackedByteArray([1])]
	peer.packet_errors = [ERR_FILE_CORRUPT]
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	_assert_equal(["failed"], events, "read error at closed is terminal once")
	_assert_equal([], packets, "read error at closed suppresses the packet")

	# A synchronous redial from a packet handler during the CLOSED drain must
	# not fail the fresh dial with the old session's close (review finding).
	var redial_transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	_redial_transport = redial_transport
	var redial_peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	redial_transport._peer = redial_peer
	var redial_events: Array[String] = []
	redial_transport.opened.connect(func() -> void: redial_events.append("opened"))
	redial_transport.failed.connect(func(_error: String) -> void: redial_events.append("failed"))
	redial_transport.closed.connect(
		func(_code: int, _reason: String) -> void: redial_events.append("closed")
	)
	redial_transport.packet_received.connect(_redial_packet_handler)
	redial_peer.ready_state = WebSocketPeer.STATE_OPEN
	redial_transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	redial_peer.ready_state = WebSocketPeer.STATE_CLOSED
	redial_peer.packets = [PackedByteArray([1])]
	redial_transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	_assert_equal(["opened"], redial_events, "redial mid-drain survives the old session")
	_assert_equal(
		WebSocketPeer.STATE_CONNECTING, redial_transport.get_ready_state(), "redial state intact"
	)
	_done()


func _redial_packet_handler(_payload: PackedByteArray, _is_text: bool) -> void:
	# Mimics connect_to_url's session swap synchronously from the packet path.
	var fresh: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	fresh.ready_state = WebSocketPeer.STATE_CONNECTING
	_redial_transport._peer = fresh
	_redial_transport._reset_session_flags()


## Issue #101: an explicit close() at STATE_CLOSED must honor the same
## issue-#70 drain contract as the poll path instead of dropping the queue.
func _test_close_at_closed_drains_queued_packets() -> void:
	var message := "kicked".to_utf8_buffer()
	var second := "last".to_utf8_buffer()
	# Cases: [label, queued packets, per-poll cap, expected packets after
	# close, expected events after close].
	var cases := [
		[
			"close drains queued packets before closed",
			[message],
			64,
			1,
			["opened", ["closed", 1000, "gone"]],
		],
		[
			"close defers closed while the cap leaves packets queued",
			[message, second],
			1,
			1,
			["opened"],
		],
	]
	for case: Array in cases:
		var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
		var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
		transport._peer = peer
		transport.max_packets_per_poll = case[2]
		var events: Array = []
		var packets: Array[String] = []
		transport.opened.connect(func() -> void: events.append("opened"))
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.closed.connect(
			func(code: int, reason: String) -> void: events.append(["closed", code, reason])
		)
		transport.packet_received.connect(
			func(_payload: PackedByteArray, _is_text: bool) -> void: packets.append("packet")
		)
		peer.ready_state = WebSocketPeer.STATE_OPEN
		transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
		peer.ready_state = WebSocketPeer.STATE_CLOSED
		peer.close_code = 1000
		peer.close_reason = "gone"
		var raw_queued: Array = case[1]
		var queued: Array[PackedByteArray] = Array(raw_queued, TYPE_PACKED_BYTE_ARRAY, &"", null)
		peer.packets.append_array(queued)
		transport.close(1000, "consumer")
		_assert_equal(case[3], packets.size(), "%s: packets after close" % case[0])
		_assert_equal(case[4], events, "%s: events after close" % case[0])
		if events.has(["closed", 1000, "gone"]):
			continue
		# The deferred remainder resurfaces on the consumer's next poll.
		transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
		_assert_equal(2, packets.size(), "%s: packets after follow-up poll" % case[0])
		_assert_equal(
			["opened", ["closed", 1000, "gone"]],
			events,
			"%s: events after follow-up poll" % case[0]
		)
	# A read error during the close-drain fails the session instead of
	# emitting `closed` — the shared drain mirrors the poll path.
	var error_transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var error_peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	error_transport._peer = error_peer
	var error_events: Array[String] = []
	error_transport.failed.connect(func(_error: String) -> void: error_events.append("failed"))
	error_transport.closed.connect(
		func(_code: int, _reason: String) -> void: error_events.append("closed")
	)
	error_peer.ready_state = WebSocketPeer.STATE_OPEN
	error_transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	error_peer.ready_state = WebSocketPeer.STATE_CLOSED
	error_peer.packets = [PackedByteArray([1])]
	error_peer.packet_errors = [ERR_FILE_CORRUPT]
	error_transport.close(1000, "consumer")
	_assert_equal(["failed"], error_events, "read error during close-drain is terminal once")
	_done()


func _test_handler_close_at_closed_terminates_outside_handlers() -> void:
	# A packet handler may close() re-entrantly (a kick path can only react
	# from inside the packet it was handed). The drain must finish in the
	# outer invocation and terminalize once from the outermost frame; the
	# old per-invocation drain counter recursed once per queued packet
	# instead, so a flood plus a closing handler drove the call depth to the
	# script stack limit.
	var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	transport._peer = peer
	var state := {"packets": 0, "closed": 0, "closed_inside_handler": false, "in_handler": false}
	transport.packet_received.connect(
		func(_payload: PackedByteArray, _is_text: bool) -> void:
			state["packets"] += 1
			state["in_handler"] = true
			transport.close(4321, "kick")
			state["in_handler"] = false
	)
	transport.closed.connect(
		func(_code: int, _reason: String) -> void:
			state["closed"] += 1
			state["closed_inside_handler"] = state["in_handler"]
	)
	peer.ready_state = WebSocketPeer.STATE_OPEN
	transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
	peer.ready_state = WebSocketPeer.STATE_CLOSED
	peer.packets = [PackedByteArray([1]), PackedByteArray([2]), PackedByteArray([3])]
	transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	_assert_equal(3, state["packets"], "handler close at closed delivers every queued packet")
	_assert_equal(1, state["closed"], "handler close at closed terminalizes exactly once")
	_assert_equal(
		false,
		state["closed_inside_handler"],
		"handler close at closed never terminalizes inside a packet handler"
	)
	_done()


func _test_preopen_close_keeps_the_caller_reason_regardless_of_engine_timing() -> void:
	# Issue #119 class: a consumer abort before `opened` was observed must
	# name the caller's reason whether the engine is still CONNECTING or
	# already flipped to STATE_CLOSED ahead of the next poll. A relay-closed
	# session with no consumer close keeps the relay's own reason.
	var cases := [
		["abort at CONNECTING", WebSocketPeer.STATE_CONNECTING, "before open: custom abort"],
		[
			"abort after the engine closed first",
			WebSocketPeer.STATE_CLOSED,
			"before open: custom abort",
		],
	]
	for case: Array in cases:
		var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
		var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
		peer.ready_state = case[1]
		transport._peer = peer
		var failures: Array[String] = []
		transport.failed.connect(func(error: String) -> void: failures.append(error))
		transport.close(4321, "custom abort")
		_assert_equal(1, failures.size(), "%s: abort failure count" % case[0])
		if not failures.is_empty():
			var expected_fragment: String = case[2]
			var abort_failure: String = failures[0]
			_assert_string_contains(
				abort_failure, expected_fragment, "%s: abort names the caller reason" % case[0]
			)
	# Without a consumer close, a relay that closed before the first poll
	# still reports its own close reason — including on a later dial of the
	# same transport, where the earlier abort request must not survive the
	# session reset.
	var relay_transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
	var relay_peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
	relay_peer.ready_state = WebSocketPeer.STATE_CONNECTING
	relay_transport._peer = relay_peer
	var relay_failures: Array[String] = []
	relay_transport.failed.connect(func(error: String) -> void: relay_failures.append(error))
	relay_transport.close(4321, "custom abort")
	_assert_equal(OK, relay_transport.connect_to_url("ws://example.test/next"), "relay redial")
	relay_transport._peer = relay_peer
	relay_peer.close_calls.clear()
	relay_peer.close_reason = "relay gave up"
	relay_peer.ready_state = WebSocketPeer.STATE_CLOSED
	relay_transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
	_assert_equal(2, relay_failures.size(), "relay-closed pre-open failure count")
	if not relay_failures.is_empty():
		_assert_string_contains(
			relay_failures[1], "relay gave up", "relay-closed pre-open keeps the relay reason"
		)
	_done()


## Issue #605: Godot reads `inbound_buffer_size` only when the peer connects.
## The default 65,535 bytes refused relayed frames from a default server.
func _test_websocket_inbound_buffer_applies_before_connect() -> void:
	var engine_default := WebSocketPeer.new().inbound_buffer_size
	_assert_equal(65535, engine_default, "Godot default inbound buffer")
	for row: Array in [[0, engine_default], [65560, 65560], [262144, 262144]]:
		var transport := InboundRecordingTransport.new()
		transport.inbound_buffer_bytes = row[0]
		var label := "inbound_buffer_bytes %d" % row[0]
		_assert_equal(OK, transport.connect_to_url("ws://example.test/socket"), label + " connect")
		_assert_equal(row[1], transport.peer.size_at_connect, label + " engine size at connect")
	_done()


class InboundRecordingPeer:
	extends "res://addons/signal_fish/transport/sf_websocket_peer_adapter.gd"
	var size_at_connect := -1

	func connect_to_url(_url: String) -> Error:
		size_at_connect = _peer.inbound_buffer_size
		return OK


class InboundRecordingTransport:
	extends "res://addons/signal_fish/transport/sf_websocket_transport.gd"
	var peer := InboundRecordingPeer.new()

	# gdscript-private-helper: allow _make_peer
	func _make_peer() -> SFWebSocketPeerAdapterScript:
		return peer


## Issue #343: a non-positive `max_packets_per_poll` used to disable the
## drain forever — no packets at OPEN, and a CLOSED session that never
## reached `closed`. The drain must clamp the cap to 1 and always progress.
func _test_websocket_nonpositive_drain_cap_clamps_to_one() -> void:
	# Cases: [label, cap].
	var cases := [
		["zero cap", 0],
		["negative cap", -3],
	]
	for case: Array in cases:
		var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
		var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
		transport._peer = peer
		transport.max_packets_per_poll = case[1]
		var events: Array = []
		var packets: Array[String] = []
		transport.opened.connect(func() -> void: events.append("opened"))
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.closed.connect(
			func(code: int, reason: String) -> void: events.append(["closed", code, reason])
		)
		transport.packet_received.connect(
			func(_payload: PackedByteArray, _is_text: bool) -> void: packets.append("packet")
		)
		peer.ready_state = WebSocketPeer.STATE_OPEN
		peer.packets = [PackedByteArray([1]), PackedByteArray([2])]
		transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
		_assert_equal(
			1, packets.size(), "%s: first poll delivers exactly the clamped packet" % case[0]
		)
		_assert(
			transport._warned_nonpositive_drain_cap,
			"%s: the clamp warning fired once for the session" % case[0]
		)
		peer.ready_state = WebSocketPeer.STATE_CLOSED
		peer.close_code = 1000
		peer.close_reason = "gone"
		transport._handle_polled_state(WebSocketPeer.STATE_CLOSED)
		_assert_equal(2, packets.size(), "%s: closed drain delivers the remainder" % case[0])
		_assert_equal(
			["opened", ["closed", 1000, "gone"]], events, "%s: session terminates" % case[0]
		)
	_done()


## Issue #343: the optional transport-level buffered-send cap. Default 0
## disables it. Over the cap, a send drops with ERR_BUSY without touching
## the engine or failing the session — the same soft backpressure contract
## the client applies at its layer.
func _test_websocket_buffered_send_cap_drops_without_failing() -> void:
	# Cases: [label, cap, buffered bytes].
	var cases := [
		["cap disabled", 0, 500],
		["at the cap", 10, 10],
		["over the cap", 10, 11],
	]
	for case: Array in cases:
		var transport: SFWebSocketTransportScript = SFWebSocketTransportScript.new()
		var peer: TestWebSocketPeerAdapterScript = TestWebSocketPeerAdapterScript.new()
		transport._peer = peer
		transport.max_buffered_bytes = case[1]
		peer.buffered_amount = case[2]
		var failures: Array[String] = []
		transport.failed.connect(func(_error: String) -> void: failures.append("failed"))
		peer.ready_state = WebSocketPeer.STATE_OPEN
		transport._handle_polled_state(WebSocketPeer.STATE_OPEN)
		var over_cap: bool = case[1] > 0 and case[2] > case[1]
		var expected: Error = ERR_BUSY if over_cap else OK
		_assert_equal(expected, transport.send_text("hello"), "%s: text send result" % case[0])
		var text_sends := 0 if over_cap else 1
		_assert_equal(text_sends, peer.sent_text.size(), "%s: engine text sends" % case[0])
		_assert_equal(
			expected,
			transport.send_binary(PackedByteArray([1])),
			"%s: binary send result" % case[0]
		)
		var binary_sends := 0 if over_cap else 1
		_assert_equal(binary_sends, peer.sent_binary.size(), "%s: engine binary sends" % case[0])
		_assert_equal([], failures, "%s: session stays live" % case[0])
		peer.buffered_amount = 0
		_assert_equal(OK, transport.send_text("again"), "%s: send resumes after drain" % case[0])
	_done()


func _test_native_send_byte_capacity() -> void:
	for native: bool in [false, true]:
		for binary: bool in [false, true]:
			for capacity: int in [0, 2, 3, 4, 5, 6]:
				var peer := TestWebSocketPeerAdapterScript.new()
				peer._native_send_capacity = native
				peer.ready_state = WebSocketPeer.STATE_OPEN
				peer.outbound_buffer_size = capacity
				peer.buffered_amount = 2
				var transport := SFWebSocketTransportScript.new()
				transport._peer = peer
				transport._opened_emitted = true
				var failures: Array[String] = []
				transport.failed.connect(func(message: String) -> void: failures.append(message))
				var bytes := PackedByteArray([0xc3, 0xa9, 0x61])
				var result: Error = (
					transport.send_binary(bytes)
					if binary
					else transport.send_text(bytes.get_string_from_utf8())
				)
				var oversized := native and capacity == 2
				var busy := native and capacity in [3, 4]
				var expected: Error = ERR_INVALID_DATA if oversized else ERR_BUSY if busy else OK
				_assert_equal(expected, result, "full UTF8 frame capacity")
				_assert_equal(
					0 if busy or oversized else 1,
					peer.sent_text.size() + peer.sent_binary.size(),
					"byte refusal skips engine"
				)
				peer.buffered_amount = 0
				result = (
					transport.send_binary(bytes)
					if binary
					else transport.send_text(bytes.get_string_from_utf8())
				)
				_assert_equal(
					ERR_INVALID_DATA if oversized else OK, result, "same frame after drain"
				)
				_assert_equal([], failures, "refused frame preserves session")
				_assert_equal([], peer.close_calls, "refused frame never closes peer")
				var expected_sends := 0 if oversized else 1 if busy else 2
				_assert_equal(
					expected_sends,
					peer.sent_text.size() + peer.sent_binary.size(),
					"exact send count after drain"
				)
				for sent: PackedByteArray in peer.sent_binary:
					_assert_equal(bytes, sent, "retry preserves exact binary bytes")
				for sent: String in peer.sent_text:
					_assert_equal(bytes, sent.to_utf8_buffer(), "retry preserves exact text bytes")
				peer.ready_state = WebSocketPeer.STATE_CLOSED
				peer.send_text_error = FAILED
				peer.send_binary_error = FAILED
				result = (
					peer.send_binary(bytes)
					if binary
					else peer.send_text(bytes.get_string_from_utf8())
				)
				_assert_equal(FAILED, result, "closed engine failure stays distinct")
	_done()


func _test_websocket_send_error_platform_policy() -> void:
	for native: bool in [false, true]:
		for binary: bool in [false, true]:
			for error: Error in [FAILED, ERR_OUT_OF_MEMORY]:
				var transport := SFWebSocketTransportScript.new()
				var peer := TestWebSocketPeerAdapterScript.new()
				peer._native_send_capacity = native
				peer.ready_state = WebSocketPeer.STATE_OPEN
				peer.send_text_error = error
				peer.send_binary_error = error
				transport._peer = peer
				transport._opened_emitted = true
				transport._send_close_grace_ms = 0
				var failures: Array[String] = []
				transport.failed.connect(func(message: String) -> void: failures.append(message))
				var actual: Error = (
					transport.send_binary(PackedByteArray([1]))
					if binary
					else transport.send_text("data")
				)
				var busy := native and error == ERR_OUT_OF_MEMORY
				_assert_equal(ERR_BUSY if busy else error, actual, "platform send result")
				_assert_equal(0 if busy else 1, failures.size(), "only native capacity recovers")
				_assert_equal(
					0 if busy else 1, peer.close_calls.size(), "fatal failure closes peer"
				)
	_done()


func _test_native_send_capacity_preserves_session() -> void:
	for binary: bool in [false, true]:
		var transport := SFWebSocketTransportScript.new()
		var peer := TestWebSocketPeerAdapterScript.new()
		peer._native_send_capacity = true
		peer.ready_state = WebSocketPeer.STATE_OPEN
		peer.send_text_error = ERR_OUT_OF_MEMORY
		peer.send_binary_error = ERR_OUT_OF_MEMORY
		transport._peer = peer
		transport._opened_emitted = true
		var events: Array[String] = []
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.closed.connect(
			func(code: int, reason: String) -> void: events.append("%d:%s" % [code, reason])
		)
		transport.packet_received.connect(
			func(packet: PackedByteArray, _text: bool) -> void:
				events.append(packet.get_string_from_utf8())
		)
		var error: Error = (
			transport.send_binary(PackedByteArray([1])) if binary else transport.send_text("data")
		)
		_assert_equal(ERR_BUSY, error, "native capacity is recoverable")
		_assert_equal(
			WebSocketPeer.STATE_OPEN, transport.get_ready_state(), "capacity keeps peer open"
		)
		_assert_equal([], events, "capacity emits no terminal signal")
		peer.send_text_error = OK
		peer.send_binary_error = OK
		_assert_equal(OK, transport.send_text("retry"), "text resumes after drain")
		_assert_equal(OK, transport.send_binary(PackedByteArray([1])), "binary resumes after drain")
		peer.packets = ["GoingAway".to_utf8_buffer()]
		peer.ready_state = WebSocketPeer.STATE_CLOSED
		peer.close_code = 4000
		peer.close_reason = "server_shutdown"
		transport.poll()
		transport.poll()
		_assert_equal(
			["GoingAway", "4000:server_shutdown"], events, "capacity preserves close once"
		)
		_assert_equal([], peer.close_calls, "capacity never closes the peer")
	_done()


func _test_websocket_send_race_preserves_close_and_queued_packets() -> void:
	for binary: bool in [false, true]:
		var transport := SFWebSocketTransportScript.new()
		var peer := TestWebSocketPeerAdapterScript.new()
		peer.ready_state = WebSocketPeer.STATE_OPEN
		peer.send_text_error = FAILED
		peer.send_binary_error = FAILED
		transport._peer = peer
		transport._opened_emitted = true
		transport._send_close_grace_ms = 1000
		transport.max_packets_per_poll = 1
		var events: Array[String] = []
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.packet_received.connect(
			func(packet: PackedByteArray, _text: bool) -> void:
				events.append(packet.get_string_from_utf8())
		)
		transport.closed.connect(
			func(code: int, reason: String) -> void: events.append("%d:%s" % [code, reason])
		)
		var error: Error
		if binary:
			error = transport.send_binary(PackedByteArray([1]))
		else:
			error = transport.send_text("application data")
		_assert_equal(FAILED, error, "send race returns original refusal")
		_assert_equal([], events, "send race waits for browser close callback")
		_assert_equal(ERR_UNCONFIGURED, transport.send_text("late"), "pending text refused")
		_assert_equal(
			ERR_UNCONFIGURED, transport.send_binary(PackedByteArray([2])), "pending binary refused"
		)
		transport.poll()
		_assert_equal([], events, "open state leaves close window active")
		peer.ready_state = WebSocketPeer.STATE_CLOSED
		peer.close_code = 4000
		peer.close_reason = "server_shutdown"
		transport._send_failure_deadline_ms = 0
		peer.packets = ["first".to_utf8_buffer(), "second".to_utf8_buffer()]
		transport.poll()
		_assert_equal(["first"], events, "close race respects receive drain cap")
		transport.poll()
		transport.poll()
		_assert_equal(
			["first", "second", "4000:server_shutdown"], events, "close metadata wins once"
		)
		_assert_equal([], peer.close_calls, "send race keeps peer close metadata")
	_done()


func _test_websocket_send_race_has_a_bounded_fallback() -> void:
	for case: Array in [[1000, FAILED], [0, FAILED], [1000, ERR_OUT_OF_MEMORY]]:
		var transport := SFWebSocketTransportScript.new()
		var peer := TestWebSocketPeerAdapterScript.new()
		peer.ready_state = WebSocketPeer.STATE_OPEN
		peer.send_text_error = case[1]
		peer._native_send_capacity = false
		transport._peer = peer
		transport._opened_emitted = true
		transport._send_close_grace_ms = case[0]
		var events: Array[String] = []
		transport.failed.connect(func(_error: String) -> void: events.append("failed"))
		transport.closed.connect(func(_code: int, _reason: String) -> void: events.append("closed"))
		_assert_equal(case[1], transport.send_text("data"), "send failure error preserved")
		if case[0] > 0 and case[1] == FAILED:
			_assert_equal([], events, "browser failure starts bounded close wait")
			transport._send_failure_deadline_ms = 0
		else:
			_assert_equal(["failed"], events, "other send failures remain immediate")
		transport.poll()
		transport.poll()
		_assert_equal(["failed"], events, "missing callback fails once at bound")
		_assert_equal(1, peer.close_calls.size(), "fallback closes active peer")
		transport._reset_session_flags()
		var fresh := TestWebSocketPeerAdapterScript.new()
		fresh.ready_state = WebSocketPeer.STATE_OPEN
		transport._peer = fresh
		_assert_equal(OK, transport.send_text("fresh"), "new dial clears pending failure")
	_done()


func _assert(condition: bool, label: String) -> bool:
	if not condition:
		_failures.append("%s: expected condition to be true" % label)
		return false
	return true


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true


func _assert_string_not_contains(actual: String, substring: String, label: String) -> bool:
	if actual.find(substring) != -1:
		_failures.append(
			"%s: expected %s not to contain %s" % [label, var_to_str(actual), var_to_str(substring)]
		)
		return false
	return true


func _assert_string_contains(actual: String, expected_substring: String, label: String) -> bool:
	if actual.find(expected_substring) == -1:
		_failures.append(
			(
				"%s: expected %s to contain %s"
				% [label, var_to_str(actual), var_to_str(expected_substring)]
			)
		)
		return false
	return true

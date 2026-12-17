class_name SFWebSocketTransport
extends "res://addons/signal_fish/transport/sf_transport.gd"

# Typed via preloaded script instead of the global `class_name`: global class
# registration is cold-cache-fragile (see check-gdscript-private-helpers.py).
const SFWebSocketPeerAdapterScript = preload(
	"res://addons/signal_fish/transport/sf_websocket_peer_adapter.gd"
)
const DEFAULT_MAX_PACKETS_PER_POLL := 64
## Godot's default [member WebSocketPeer.inbound_buffer_size].
const ENGINE_INBOUND_BUFFER_BYTES := 65535
const SESSION_RESET_CLOSE_CODE := 1000
const SESSION_RESET_CLOSE_REASON := "transport session reset"

var max_packets_per_poll := DEFAULT_MAX_PACKETS_PER_POLL
## The largest inbound message, in bytes, that the next dial accepts. The
## transport sets [member WebSocketPeer.inbound_buffer_size] to it before
## the peer connects. Godot refuses a larger message, and allocates two to
## three times this value for each connection. [code]0[/code] (default)
## keeps Godot's default of 65,535 bytes. [SignalFishClient] sets it from
## [member SignalFishConfig.max_inbound_frame_bytes] (issue #605).
var inbound_buffer_bytes := 0
## Optional outbound backpressure cap for direct transport users: with more
## than this many engine-buffered bytes, sends drop with `ERR_BUSY` and the
## session stays live instead of an engine send failure ending it on web.
## Default `0` disables the cap; leave it at `0` when driving through
## `SignalFishClient`, which frames its own cap (issue #343).
var max_buffered_bytes := 0

var _peer: SFWebSocketPeerAdapterScript = null
var _opened_emitted := false
var _closed_emitted := false
var _failed_emitted := false
# Guards the drain against re-entrant close()/poll() from a packet handler:
# the queued remainder stays with the outer drain instead of recursing once
# per queued packet.
var _drain_active := false
# The latest consumer close request; a pre-open abort must name it no matter
# when the engine reaches STATE_CLOSED (issue #119).
var _close_requested := false
var _requested_close_code := 1000
var _requested_close_reason := ""
var _warned_nonpositive_drain_cap := false
# Browser readyState can be CLOSING before Godot receives onclose (#482).
var _send_close_grace_ms := 1000 if OS.has_feature("web") else 0
var _pending_send_failure := ""
var _send_failure_deadline_ms := 0


func connect_to_url(url: String) -> Error:
	_close_peer_for_session_reset()
	_reset_session_flags()
	if not _is_valid_websocket_url(url):
		_fail_current_session("invalid WebSocket URL scheme; expected ws:// or wss://", false)
		return ERR_INVALID_PARAMETER

	_peer = _make_peer()
	if inbound_buffer_bytes > 0:
		_peer.set_inbound_buffer_size(inbound_buffer_bytes)
	var error: Error = _peer.connect_to_url(url)
	if error != OK:
		_fail_current_session("failed to connect WebSocket: %s" % error_string(error))
		return error
	return OK


func poll() -> void:
	if _peer == null or _is_terminal():
		return

	var polled_peer: SFWebSocketPeerAdapterScript = _peer
	polled_peer.poll()
	if _peer != polled_peer or _is_terminal():
		return
	_handle_polled_state(_peer.get_ready_state())
	if (
		_peer == polled_peer
		and not _is_terminal()
		and _peer.get_ready_state() != WebSocketPeer.STATE_CLOSED
		and not _pending_send_failure.is_empty()
		and Time.get_ticks_msec() >= _send_failure_deadline_ms
	):
		_fail_current_session(_pending_send_failure)


func send_text(text: String) -> Error:
	if not _can_send():
		return ERR_UNCONFIGURED
	if _over_send_cap():
		return ERR_BUSY
	var error: Error = _peer.send_text(text)
	if error != OK and error != ERR_BUSY and error != ERR_INVALID_DATA:
		_handle_send_error(error, "text")
	return error


func send_binary(bytes: PackedByteArray) -> Error:
	if not _can_send():
		return ERR_UNCONFIGURED
	if _over_send_cap():
		return ERR_BUSY
	var error: Error = _peer.send_binary(bytes)
	if error != OK and error != ERR_BUSY and error != ERR_INVALID_DATA:
		_handle_send_error(error, "binary")
	return error


func _handle_send_error(error: Error, frame: String) -> void:
	var message := "failed to send WebSocket %s frame: %s" % [frame, error_string(error)]
	if error == FAILED and _send_close_grace_ms > 0:
		_pending_send_failure = message
		_send_failure_deadline_ms = Time.get_ticks_msec() + _send_close_grace_ms
	else:
		_fail_current_session(message)


func get_buffered_amount() -> int:
	if _peer == null or _is_terminal():
		return 0
	return _peer.get_current_outbound_buffered_amount()


func get_ready_state() -> int:
	if _peer == null:
		return WebSocketPeer.STATE_CLOSED
	var state := _peer.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN and not _pending_send_failure.is_empty():
		return WebSocketPeer.STATE_CLOSING
	return state


func close(code := 1000, reason := "") -> void:
	if _peer == null or _is_terminal():
		return
	_close_requested = true
	_requested_close_code = code
	_requested_close_reason = reason
	var state: int = _peer.get_ready_state()
	if state == WebSocketPeer.STATE_CLOSED:
		# Issue #101: a consumer close must not race queued frames out of the
		# queue — the same issue-#70 drain the poll path performs applies.
		_drain_queued_then_close()
		return
	# Issue #119: a consumer close before `opened` was observed is a failed
	# open even if the engine handshake already completed — otherwise the
	# terminal outcome (failed/FAILED vs closed/CLOSED) races engine timing
	# that the caller cannot see. `opened` stays suppressed.
	if not _opened_emitted:
		_fail_current_session(_preopen_close_message(code, reason), true, code, reason)
		return
	_peer.close(code, reason)


func _close_peer_for_session_reset() -> void:
	if _peer == null:
		return
	if _peer.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		_peer.close(SESSION_RESET_CLOSE_CODE, SESSION_RESET_CLOSE_REASON)
	_peer = null


func _reset_session_flags() -> void:
	_opened_emitted = false
	_closed_emitted = false
	_failed_emitted = false
	_close_requested = false
	_pending_send_failure = ""
	_send_failure_deadline_ms = 0


func _make_peer() -> SFWebSocketPeerAdapterScript:
	return SFWebSocketPeerAdapterScript.new()


func _is_valid_websocket_url(url: String) -> bool:
	var lower_url := url.to_lower()
	return lower_url.begins_with("ws://") or lower_url.begins_with("wss://")


func _handle_polled_state(state: int) -> void:
	if _is_terminal():
		return
	var polled_peer: SFWebSocketPeerAdapterScript = _peer
	if state == WebSocketPeer.STATE_OPEN:
		_emit_opened_once()
		if _peer != polled_peer or _is_terminal():
			return

	if state == WebSocketPeer.STATE_OPEN or state == WebSocketPeer.STATE_CLOSING:
		if not _drain_packets():
			return
	elif state == WebSocketPeer.STATE_CLOSED:
		# Data frames delivered before a server close can still be queued once
		# the state flips to CLOSED (issue #70). The web peer keeps them, so
		# they must drain before `closed` fires; native wslay wipes them when
		# the close handshake completes inside one poll() — an upstream engine
		# limitation this layer cannot recover. While the per-poll cap leaves
		# packets queued, the close emission defers to the next poll; close
		# code/reason stay readable in the CLOSED state.
		_drain_queued_then_close()


func _drain_queued_then_close() -> void:
	var drained_peer: SFWebSocketPeerAdapterScript = _peer
	if not _drain_packets():
		return
	if _peer != drained_peer:
		return
	if _peer.get_available_packet_count() > 0:
		return
	_handle_closed_state()


func _drain_packets() -> bool:
	if _drain_active:
		return false
	_drain_active = true
	var drained := _drain_queued_packets()
	_drain_active = false
	return drained


func _drain_queued_packets() -> bool:
	if _peer == null or _is_terminal():
		return false
	var drained_peer: SFWebSocketPeerAdapterScript = _peer
	var drained := 0
	while _peer.get_available_packet_count() > 0 and drained < _drain_cap():
		var packet: PackedByteArray = _peer.get_packet()
		var error: Error = _peer.get_packet_error()
		if error != OK:
			_fail_current_session("failed to read WebSocket packet: %s" % error_string(error))
			return false
		packet_received.emit(packet, _peer.was_string_packet())
		drained += 1
		if _peer != drained_peer or _is_terminal():
			return false
	return true


func _handle_closed_state() -> void:
	if _is_terminal():
		return
	if not _opened_emitted:
		if _close_requested:
			_fail_current_session(
				_preopen_close_message(_requested_close_code, _requested_close_reason),
				false,
				_requested_close_code,
				_requested_close_reason
			)
			return
		_fail_current_session(_closed_error_message(), false)
		return
	_emit_closed_once()


func _emit_opened_once() -> void:
	if _opened_emitted or _is_terminal():
		return
	_opened_emitted = true
	opened.emit()


func _emit_closed_once() -> void:
	if _peer == null or _closed_emitted or _failed_emitted:
		return
	var close_code: int = _peer.get_close_code()
	var close_reason: String = _peer.get_close_reason()
	_peer = null
	_closed_emitted = true
	closed.emit(close_code, close_reason)


func _fail_current_session(
	error: String, close_peer := true, close_code := 1000, close_reason := ""
) -> void:
	if _failed_emitted or _closed_emitted:
		return
	var peer: SFWebSocketPeerAdapterScript = _peer
	_peer = null
	_failed_emitted = true
	if close_peer and peer != null and peer.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		peer.close(close_code, close_reason)
	failed.emit(error)


func _is_terminal() -> bool:
	return _closed_emitted or _failed_emitted


func _drain_cap() -> int:
	if max_packets_per_poll >= 1:
		return max_packets_per_poll
	if not _warned_nonpositive_drain_cap:
		_warned_nonpositive_drain_cap = true
		push_warning(
			(
				(
					"SFWebSocketTransport: max_packets_per_poll %d is not positive;"
					+ " clamping to 1 packet per poll"
				)
				% max_packets_per_poll
			)
		)
	return 1


func _over_send_cap() -> bool:
	return (
		_peer != null
		and max_buffered_bytes > 0
		and _peer.get_current_outbound_buffered_amount() > max_buffered_bytes
	)


func _can_send() -> bool:
	return (
		_peer != null
		and not _is_terminal()
		and _pending_send_failure.is_empty()
		and _peer.get_ready_state() == WebSocketPeer.STATE_OPEN
	)


func _closed_error_message() -> String:
	if _peer == null:
		return "WebSocket connection failed"
	var reason: String = _peer.get_close_reason()
	if not reason.is_empty():
		return "WebSocket connection failed: %s" % reason
	return "WebSocket connection failed"


func _preopen_close_message(code: int, reason: String) -> String:
	var detail := ""
	if not reason.is_empty():
		detail = reason
	elif code != 1000:
		detail = "close code %d" % code
	if detail.is_empty():
		return "WebSocket connection failed before open"
	return "WebSocket connection failed before open: %s" % detail

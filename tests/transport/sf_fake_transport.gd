class_name SFFakeTransport
extends "res://addons/signal_fish/transport/sf_transport.gd"

var sent_text: Array[String] = []
var sent_binary: Array[PackedByteArray] = []
## The binary frames that [member busy_on_send] refused.
var busy_binary: Array[PackedByteArray] = []
var buffered_amount := 0
var fail_on_connect := false
## When true, sends fail the session exactly like the real transport: a
## synchronous [signal failed] plus an [code]ERR_CONNECTION_ERROR[/code]
## return (issue #24 send-failure parity). Both terminal shapes of the
## client's reconnect-handshake failure path become fake-testable.
var fail_on_send := false
var busy_on_send := false
## When true, close() moves to STATE_CLOSING and waits for the peer like the
## real transport, instead of terminating the session immediately: the real
## transport can sit in CLOSING forever on a silently dead link (issue #126).
var hold_close := false

var _ready_state := WebSocketPeer.STATE_CLOSED
var _opened_emitted := false
var _closed_emitted := false
var _failed_emitted := false
var _connected_url := ""


func connect_to_url(url: String) -> Error:
	_connected_url = url
	sent_text = []
	sent_binary = []
	busy_binary = []
	_reset_session_flags()
	if fail_on_connect:
		_ready_state = WebSocketPeer.STATE_CLOSED
		_emit_failed_once("fake transport connect failure")
		return ERR_CANT_CONNECT
	_ready_state = WebSocketPeer.STATE_CONNECTING
	return OK


func poll() -> void:
	pass


func send_text(text: String) -> Error:
	if _ready_state != WebSocketPeer.STATE_OPEN or _is_terminal():
		return ERR_UNCONFIGURED
	if fail_on_send:
		return _fail_send("failed to send WebSocket text frame: fake transport send failure")
	if busy_on_send:
		return ERR_BUSY
	sent_text.append(text)
	return OK


func send_binary(bytes: PackedByteArray) -> Error:
	if _ready_state != WebSocketPeer.STATE_OPEN or _is_terminal():
		return ERR_UNCONFIGURED
	if fail_on_send:
		return _fail_send("failed to send WebSocket binary frame: fake transport send failure")
	if busy_on_send:
		busy_binary.append(bytes.duplicate())
		return ERR_BUSY
	sent_binary.append(bytes.duplicate())
	return OK


func get_buffered_amount() -> int:
	if _is_terminal():
		return 0
	return buffered_amount


func get_ready_state() -> int:
	return _ready_state


func close(code := 1000, reason := "") -> void:
	if hold_close:
		_ready_state = WebSocketPeer.STATE_CLOSING
		return
	inject_close(code, reason)


func inject_open() -> void:
	if _ready_state != WebSocketPeer.STATE_CONNECTING or _opened_emitted or _is_terminal():
		return
	_ready_state = WebSocketPeer.STATE_OPEN
	_opened_emitted = true
	opened.emit()


func inject_text(text: String) -> void:
	if _ready_state != WebSocketPeer.STATE_OPEN or _is_terminal():
		return
	packet_received.emit(text.to_utf8_buffer(), true)


func inject_server_message(message: Dictionary) -> void:
	inject_text(JSON.stringify(message, "", false))


func inject_binary(bytes: PackedByteArray) -> void:
	if _ready_state != WebSocketPeer.STATE_OPEN or _is_terminal():
		return
	packet_received.emit(bytes.duplicate(), false)


func inject_close(code := 1000, reason := "") -> void:
	if _is_terminal():
		return
	if _ready_state == WebSocketPeer.STATE_CLOSED and not _opened_emitted:
		return
	_ready_state = WebSocketPeer.STATE_CLOSED
	if not _opened_emitted:
		_emit_failed_once(_failure_from_close_message(code, reason))
		return
	_emit_closed_once(code, reason)


func inject_failure(error: String) -> void:
	if _is_terminal():
		return
	_ready_state = WebSocketPeer.STATE_CLOSED
	_emit_failed_once(error)


func _reset_session_flags() -> void:
	_opened_emitted = false
	_closed_emitted = false
	_failed_emitted = false


func _is_terminal() -> bool:
	return _closed_emitted or _failed_emitted


## Mirrors the real transport's client-observable send-failure cascade: the
## session dies (ready state CLOSED, [signal failed] emitted once) and the
## caller still receives an error code. Note the concrete code differs from
## the real transport (which surfaces the underlying WebSocketPeer error);
## the client only branches on OK/not-OK.
func _fail_send(message: String) -> Error:
	_ready_state = WebSocketPeer.STATE_CLOSED
	_emit_failed_once(message)
	return ERR_CONNECTION_ERROR


func _emit_closed_once(code: int, reason: String) -> void:
	if _closed_emitted or _failed_emitted:
		return
	_closed_emitted = true
	closed.emit(code, reason)


func _emit_failed_once(error: String) -> void:
	if _closed_emitted or _failed_emitted:
		return
	_failed_emitted = true
	failed.emit(error)


func _failure_from_close_message(code: int, reason: String) -> String:
	if not reason.is_empty():
		return "fake transport connection failed before open: %s" % reason
	if code != 1000:
		return "fake transport connection failed before open: close code %d" % code
	return "fake transport connection failed before open"

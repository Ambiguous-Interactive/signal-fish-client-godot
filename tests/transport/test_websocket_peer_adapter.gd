extends "res://addons/signal_fish/transport/sf_websocket_peer_adapter.gd"

var ready_state := WebSocketPeer.STATE_CONNECTING
var close_code := 1000
var close_reason := ""
var connect_error := OK
var send_text_error := OK
var send_binary_error := OK
var buffered_amount := 0
var outbound_buffer_size := 0
var inbound_buffer_size := 0
var inbound_buffer_size_at_connect := -1
var close_calls: Array[Array] = []
var sent_text: Array[String] = []
var sent_binary: Array[PackedByteArray] = []
var packets: Array[PackedByteArray] = []
var packet_errors: Array[int] = []
var packet_is_text: Array[bool] = []
var poll_count := 0
var _last_packet_error := OK
var _last_was_string := false


func _init() -> void:
	pass


func connect_to_url(_url: String) -> Error:
	inbound_buffer_size_at_connect = inbound_buffer_size
	return connect_error


func set_inbound_buffer_size(bytes: int) -> void:
	inbound_buffer_size = bytes


func poll() -> void:
	poll_count += 1


func get_ready_state() -> int:
	return ready_state


func close(code := 1000, reason := "") -> void:
	close_calls.append([code, reason])
	close_code = code
	close_reason = reason
	ready_state = WebSocketPeer.STATE_CLOSED


# gdscript-private-helper: allow _send_text
func _send_text(text: String) -> Error:
	sent_text.append(text)
	return send_text_error


# gdscript-private-helper: allow _send_binary
func _send_binary(bytes: PackedByteArray) -> Error:
	sent_binary.append(bytes.duplicate())
	return send_binary_error


# gdscript-private-helper: allow _get_outbound_buffer_size
func _get_outbound_buffer_size() -> int:
	return outbound_buffer_size


func get_current_outbound_buffered_amount() -> int:
	return buffered_amount


func get_available_packet_count() -> int:
	return packets.size()


func get_packet() -> PackedByteArray:
	if packet_errors.is_empty():
		_last_packet_error = OK
	else:
		var packet_error: int = packet_errors.pop_front()
		_last_packet_error = packet_error as Error
	if packet_is_text.is_empty():
		_last_was_string = false
	else:
		var was_string: bool = packet_is_text.pop_front()
		_last_was_string = was_string
	if packets.is_empty():
		return PackedByteArray()
	return packets.pop_front()


func get_packet_error() -> Error:
	return _last_packet_error


func was_string_packet() -> bool:
	return _last_was_string


func get_close_code() -> int:
	return close_code


func get_close_reason() -> String:
	return close_reason

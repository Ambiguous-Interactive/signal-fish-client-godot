class_name SFCompactGameData
extends RefCounted

## Compact game-data state of one connection (signal-fish-server #2049):
## the capability request and echo, the sender-index table, the map from
## inbound frames to the game-data signals, and the outbound frames.
## [SFCompactFrames] is the codec. [SFSenderIndexTable] holds the indexes.

const CAPABILITY := "compact_game_data"

const SFBinaryGameDataScript = preload("res://addons/signal_fish/protocol/sf_binary_game_data.gd")
const SFCompactFramesScript = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFGameDataFormatScript = preload("res://addons/signal_fish/protocol/sf_game_data_format.gd")
const SFJsonGuardScript = preload("res://addons/signal_fish/protocol/sf_json_guard.gd")
const SFMsgpackScript = preload("res://addons/signal_fish/protocol/sf_msgpack.gd")
const SFSenderIndexTableScript = preload(
	"res://addons/signal_fish/protocol/sf_sender_index_table.gd"
)
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")

## True after the Authenticate that carries the request was sent.
var requested := false
## True after a valid v3 ProtocolInfo echoed the request.
var negotiated := false
var table := SFSenderIndexTableScript.new()


## Forgets the connection: a new dial starts without compact frames.
func reset() -> void:
	requested = false
	negotiated = false
	table.clear()


## Checks one decoded server message against the compact rules before it
## applies. Every [code]ProtocolInfo[/code], a repeat included, has its echo
## checked. On a compact connection, each message that announces an
## incarnation must name a valid sender index. Returns "" when valid; the
## caller drops the message otherwise.
func lifecycle_error(event: SFTypesScript.DecodedEvent, protocol_info_seen: bool) -> String:
	if event.signal_name == &"protocol_info":
		var info: SFTypesScript.ProtocolInfo = event.args[0]
		return echo_error(info, not protocol_info_seen)
	if not negotiated:
		return ""
	match event.signal_name:
		&"room_joined", &"reconnected":
			var room: SFTypesScript.RoomJoinedInfo = event.args[0]
			return SFSenderIndexTableScript.snapshot_error(event.type_name, room.current_players)
		&"spectator_joined":
			var spectator: SFTypesScript.SpectatorJoinedInfo = event.args[0]
			return SFSenderIndexTableScript.snapshot_error(
				event.type_name, spectator.current_players
			)
		&"player_joined":
			var player: SFTypesScript.PlayerInfo = event.args[0]
			return table.join_error(player)
		&"player_reconnected":
			var data: Dictionary = event.raw.get("data", {})
			return table.reconnect_error(data)
		&"delivery_report":
			var report: SFSessionTypesScript.DeliveryReportInfo = event.args[0]
			return table.report_error(report.gaps)
	return ""


## Checks the compact echo of one [code]ProtocolInfo[/code]. An echo needs
## protocol v3 and this connection's request. A repeat may not switch
## compact frames on or off. Returns "" when valid.
func echo_error(info: SFTypesScript.ProtocolInfo, first: bool) -> String:
	var echoed := CAPABILITY in info.capabilities
	if echoed and info.protocol_version < 3:
		return "lifecycle violation: ProtocolInfo advertised compact_game_data below protocol v3"
	if echoed and not requested:
		return "lifecycle violation: ProtocolInfo enabled unrequested compact_game_data"
	if not first and echoed != negotiated:
		return "lifecycle violation: a repeated ProtocolInfo changed compact_game_data"
	return ""


## Applies the first valid [code]ProtocolInfo[/code] of a connection.
func apply_protocol_info(info: SFTypesScript.ProtocolInfo) -> void:
	negotiated = CAPABILITY in info.capabilities
	table.clear()


## Applies a room or spectator snapshot: it replaces the whole table.
func apply_snapshot(players: Array[SFTypesScript.PlayerInfo]) -> void:
	if negotiated:
		table.replace(players)
	else:
		table.clear()


func apply_player_joined(player: SFTypesScript.PlayerInfo) -> void:
	if negotiated:
		table.join(player)


func apply_player_reconnected(data: Dictionary) -> void:
	if negotiated:
		table.reconnect(data)


func apply_player_left(data: Dictionary) -> void:
	if negotiated:
		table.leave(data)


func apply_delivery_report(report: SFSessionTypesScript.DeliveryReportInfo) -> void:
	if negotiated:
		table.record_gaps(report.gaps)


## Maps one compact server frame to the shape of
## [method SFBinaryGameData.decode]: [code]{ok, from_player, encoding,
## payload}[/code], plus [code]value[/code] for a JSON payload or a decoded
## MessagePack payload. A refusal returns [code]{ok: false, error}[/code].
## A refusal never quotes the payload.
func decode(
	wire: PackedByteArray, negotiated_format: int, allow_addressed: bool, decode_msgpack: bool
) -> Dictionary:
	var frame := SFCompactFramesScript.decode_server(wire)
	if not frame["ok"]:
		return _refusal("%s; dropped" % str(frame["error"]))
	var broadcast: bool = frame["kind"] == SFCompactFramesScript.Kind.BROADCAST
	if not broadcast and not allow_addressed:
		return _representation("an addressed frame, but this session takes no addressed data")
	var encoding: int = frame["encoding"]
	var json := encoding == SFTypesScript.GameDataEncoding.JSON
	if (
		not json
		and (
			encoding != negotiated_format
			or not SFBinaryGameDataScript.supports_encoding(negotiated_format)
		)
	):
		return _representation(
			(
				"enc %s, which is neither json nor the negotiated %s encoding"
				% [
					SFGameDataFormatScript.label(encoding),
					SFGameDataFormatScript.label(negotiated_format)
				]
			)
		)
	var index: int = frame["index"]
	var sequence: int = frame["sequence"]
	var sender := table.resolve(index, sequence, broadcast)
	if not sender["ok"]:
		return {"ok": false, "error": sender["error"]}
	var payload: PackedByteArray = frame["payload"]
	var result := {
		"ok": true,
		"from_player": sender["player_id"],
		"encoding": encoding,
		"payload": payload,
	}
	if json:
		var parsed := _parse_json(payload)
		if not parsed["ok"]:
			return parsed
		result["value"] = parsed["value"]
	elif decode_msgpack and encoding == SFTypesScript.GameDataEncoding.MESSAGE_PACK:
		var decoded := SFMsgpackScript.decode(payload)
		if decoded["ok"]:
			result["value"] = decoded["value"]
		else:
			result["warning"] = (
				"message_pack payload decode failed (%s); surfacing raw bytes" % decoded["error"]
			)
	return result


## Frames one outbound binary send. An empty [param recipient_id] makes a
## broadcast. An addressed send names the recipient's live index. Returns
## [code]{ok, bytes}[/code] or [code]{ok: false, error}[/code].
func encode(
	bytes: PackedByteArray, encoding: int, delivery_class: int, key: int, recipient_id: String
) -> Dictionary:
	var kind := SFCompactFramesScript.Kind.BROADCAST
	var index := 0
	if not recipient_id.is_empty():
		index = table.live_index_of(recipient_id)
		if index < 0:
			return _refusal("the recipient has no live sender_index in this room")
		kind = SFCompactFramesScript.Kind.ADDRESSED
	var frame := SFCompactFramesScript.encode_client(
		kind, encoding, delivery_class, key, index, bytes
	)
	if not frame["ok"]:
		return {"ok": false, "error": frame["error"]}
	return frame


static func _parse_json(bytes: PackedByteArray) -> Dictionary:
	var text := bytes.get_string_from_utf8()
	if text.to_utf8_buffer() != bytes:
		return _refusal("compact JSON game-data payload is not UTF-8 text; dropped")
	if not SFJsonGuardScript.duplicate_key_error(text).is_empty():
		return _refusal("compact JSON game-data payload repeats an object key; dropped")
	var json := JSON.new()
	if json.parse(text) != OK:
		return _refusal("compact JSON game-data payload is not one JSON value; dropped")
	var value: Variant = json.data
	var nested_error := SFTypeUtils.passthrough_payload_error(value)
	if not nested_error.is_empty():
		return _refusal("compact JSON game-data payload: %s; dropped" % nested_error)
	return {"ok": true, "value": value}


static func _representation(shape: String) -> Dictionary:
	return _refusal(
		"delivery accountability violation: compact frame representation carried %s" % shape
	)


static func _refusal(error: String) -> Dictionary:
	return {"ok": false, "error": error}

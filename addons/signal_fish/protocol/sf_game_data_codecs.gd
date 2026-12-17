class_name SFGameDataCodecs
extends RefCounted

## Game-data codec state of one connection (signal-fish-server #2057): the
## codec request and its echo, the room view that selects a codec for each
## send, and the codec bodies of inbound frames. The server's
## `docs/protocol.md`, "Game-data codecs", is the specification.
##
## This client encodes and decodes `zstd` (id 0) only. GDScript has no zstd
## stream API, so it cannot offer `zstd_stream` (id 1). The server then sends
## it no stream frame, and every sender in its room falls back to `zstd`.
## [method local_codec_ids] is the one place that names the codecs.

const CAPABILITY := "game_data_codecs"
const SFCompactFramesScript = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFZstdCodecScript = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")

const ZSTD := SFCompactFramesScript.ZSTD
## The decoded-size cap when [code]ProtocolInfo[/code] names no
## [code]max_outbound_message_size[/code].
const DEFAULT_DECODE_CAP := 8388608
## The client-side ceiling of the decoded-size cap: the protocol bound of
## [code]max_outbound_message_size[/code] (1 to 67,108,864 bytes), which the
## Rust and C# SDKs also apply. A larger advertised value does not raise the
## cap, so one frame can never make this client allocate more.
const MAX_DECODE_CAP := 67108864
## The most messages that one batch may hold.
const MAX_BATCH_MESSAGES := 4096
## Smaller payloads rarely shrink: a `zstd` body adds a length varint and a
## frame header.
const MIN_ZSTD_PAYLOAD := 64
## Godot's zstd sizes the frame window to the payload. A larger payload goes
## without a codec, so no frame has a window above 1 MiB.
const MAX_ZSTD_PAYLOAD := 1048576
const MAX_MEMBERS := 512
const _CODEC_NAMES := ["zstd", "zstd_stream"]

## The codec ids that [code]ProtocolInfo[/code] accepted. Empty unless the
## connection negotiated codecs.
var accepted: Array[int] = []
var decode_cap := DEFAULT_DECODE_CAP
## Server payload caps by encoding, from [code]ProtocolInfo.game_data_limits[/code].
var payload_limits: Dictionary = {}
var _own_id := ""
## Member id -> [code]{codecs, format}[/code] for each other player and
## spectator of the room.
var _members: Dictionary = {}
## The room has more members than the view holds: no codec is selected.
var _overflow := false


## The codec ids that this build encodes and decodes.
static func local_codec_ids() -> Array[int]:
	return [ZSTD]


## The wire name of a codec id.
static func codec_name(codec: int) -> String:
	if codec < 0 or codec >= _CODEC_NAMES.size():
		return str(codec)
	var name: String = _CODEC_NAMES[codec]
	return name


func negotiated() -> bool:
	return not accepted.is_empty()


## Forgets the connection.
func reset() -> void:
	accepted.clear()
	decode_cap = DEFAULT_DECODE_CAP
	payload_limits = {}
	clear_room()


## Checks the codec echo of one [code]ProtocolInfo[/code]. An echo needs
## protocol v3, this connection's request ([param requested], the ids that
## the sent [code]Authenticate[/code] listed) and the compact echo, and lists
## a non-empty subset of the requested ids. A repeat may not change the
## result. Returns "" when valid.
func echo_error(
	info: SFTypesScript.ProtocolInfo, first: bool, compact_echoed: bool, requested: Array[int]
) -> String:
	var echoed := CAPABILITY in info.capabilities
	var ids := _unique(info.game_data_codecs)
	var prefix := "lifecycle violation: ProtocolInfo"
	if echoed and info.protocol_version < 3:
		return "%s advertised game_data_codecs below protocol v3" % prefix
	if echoed and requested.is_empty():
		return "%s enabled unrequested game_data_codecs" % prefix
	if not echoed and info.raw.get("game_data_codecs") != null:
		return "%s listed game_data_codecs without the game_data_codecs capability" % prefix
	if echoed and not compact_echoed:
		return "%s enabled game_data_codecs without compact_game_data" % prefix
	if echoed and ids.is_empty():
		return "%s enabled game_data_codecs without listing the accepted codec ids" % prefix
	for id: int in ids:
		if not id in requested:
			return "%s accepted codec id %d, which this client did not request" % [prefix, id]
	if not first and ids != accepted:
		return "lifecycle violation: a repeated ProtocolInfo changed game_data_codecs"
	return ""


## Applies the first valid [code]ProtocolInfo[/code] of a connection.
func apply_protocol_info(info: SFTypesScript.ProtocolInfo) -> void:
	accepted.clear()
	if CAPABILITY in info.capabilities:
		accepted = _unique(info.game_data_codecs)
	decode_cap = (
		mini(info.max_outbound_message_size, MAX_DECODE_CAP)
		if info.max_outbound_message_size > 0
		else DEFAULT_DECODE_CAP
	)
	payload_limits = info.game_data_limits.duplicate()
	clear_room()


## Checks the codec fields of the members that one message announces: a
## present [code]game_data_codecs[/code] is a list of u8 ids, and a present
## [code]game_data_format[/code] is a string. Returns "" when valid.
func member_error(event: SFTypesScript.DecodedEvent) -> String:
	if not negotiated():
		return ""
	var members: Array[Dictionary] = []
	match event.signal_name:
		&"room_joined", &"reconnected":
			var room: SFTypesScript.RoomJoinedInfo = event.args[0]
			_collect(members, room.current_players, room.current_spectators)
		&"spectator_joined":
			var watch: SFTypesScript.SpectatorJoinedInfo = event.args[0]
			_collect(members, watch.current_players, watch.current_spectators)
		&"player_joined":
			var player: SFTypesScript.PlayerInfo = event.args[0]
			members.append(player.raw)
		&"new_spectator_joined":
			var spectator: SFTypesScript.SpectatorInfo = event.args[0]
			members.append(spectator.raw)
		&"player_reconnected":
			var data: Dictionary = event.raw.get("data", {})
			var metadata: Variant = data.get("player")
			if metadata is Dictionary:
				var metadata_fields: Dictionary = metadata
				members.append(metadata_fields)
	for member: Dictionary in members:
		if not _fields_valid(member):
			return (
				"lifecycle violation: %s carries codec fields that are not u8 ids and a format"
				% event.type_name
			)
	return ""


## Replaces the room view from a room or spectator snapshot.
func enter_room(
	own_id: String,
	players: Array[SFTypesScript.PlayerInfo],
	spectators: Array[SFTypesScript.SpectatorInfo]
) -> void:
	clear_room()
	_own_id = own_id
	for player: SFTypesScript.PlayerInfo in players:
		upsert(player.raw)
	for spectator: SFTypesScript.SpectatorInfo in spectators:
		upsert(spectator.raw)


## Adds or replaces one member from its [code]PlayerInfo[/code] or
## [code]SpectatorInfo[/code] fields. A member without codec fields has no
## codec.
func upsert(member: Dictionary) -> void:
	var id: String = SFTypeUtils.string_or_empty(member.get("id"))
	if id.is_empty() or id == _own_id:
		return
	if not _members.has(id) and _members.size() >= MAX_MEMBERS:
		_overflow = true
		return
	var codecs: Array[int] = []
	var listed: Variant = member.get("game_data_codecs")
	if listed is Array:
		# Only a connection that negotiated codecs checks the members' codec
		# fields, so skip any entry that is not a u8 id.
		for value: Variant in listed:
			if SFTypeUtils.is_integral_number(value) and value >= 0 and value <= 255:
				var number: float = value
				codecs.append(int(number))
	var format: Variant = member.get("game_data_format")
	_members[id] = {
		"codecs": codecs,
		"format": SFTypesScript.game_data_encoding_from_string(format if format is String else ""),
	}


## [code]PlayerReconnected[/code]: the new incarnation's metadata replaces
## the member. Without metadata its codecs are unknown, so it has none.
func reconnect(data: Dictionary) -> void:
	var player: Variant = data.get("player")
	if player is Dictionary:
		var metadata: Dictionary = player
		upsert(metadata)
	else:
		upsert({"id": data.get("player_id")})


func remove(member_id: String) -> void:
	_members.erase(member_id)


func clear_room() -> void:
	_own_id = ""
	_members.clear()
	_overflow = false


## Whether a send in [param format] can use `zstd`: every other member
## lists it and uses this format, or only the [param target_id] member for
## an addressed send. A room without other members selects no codec.
func selects_zstd(format: int, target_id: String) -> bool:
	if not ZSTD in accepted or _overflow:
		return false
	if not target_id.is_empty():
		return _decodes(_members.get(target_id), format)
	if _members.is_empty():
		return false
	for member: Variant in _members.values():
		if not _decodes(member, format):
			return false
	return true


## The largest decoded body that this client codec-encodes.
func encode_cap() -> int:
	return mini(decode_cap, MAX_ZSTD_PAYLOAD)


## The `zstd` body of one outbound payload, or an empty array to send the
## payload without a codec: the room selects no codec, the payload is below
## [constant MIN_ZSTD_PAYLOAD] or above [method encode_cap], or the body
## with its codec byte is not smaller.
func encode_payload(payload: PackedByteArray, format: int, target_id: String) -> PackedByteArray:
	var none := PackedByteArray()
	if payload.size() < MIN_ZSTD_PAYLOAD or payload.size() > encode_cap():
		return none
	if not selects_zstd(format, target_id):
		return none
	var body := SFZstdCodecScript.encode_body(payload)
	if body.is_empty() or body.size() >= payload.size() - 1:
		return none
	return body


## The `zstd` body of one outbound batch, or an empty array when the room
## selects no codec or the batch breaks a receiver's limit.
func encode_batch(
	messages: Array[PackedByteArray], format: int, target_id: String
) -> PackedByteArray:
	var none := PackedByteArray()
	if messages.size() > MAX_BATCH_MESSAGES or not selects_zstd(format, target_id):
		return none
	var body := SFZstdCodecScript.batch_body(messages)
	if body.size() > encode_cap():
		return none
	return SFZstdCodecScript.encode_body(body)


## Decodes the codec body of one inbound frame from
## [method SFCompactFrames.decode_server] into its messages. The caller
## checked that the codec was accepted. Returns [code]{ok, messages}[/code]
## or [code]{ok: false, error}[/code]. An error never quotes the body.
func decode(frame: Dictionary) -> Dictionary:
	var body: PackedByteArray = frame["payload"]
	var decoded := SFZstdCodecScript.decode_body(body, decode_cap)
	if not decoded["ok"]:
		return decoded
	var payload: PackedByteArray = decoded["payload"]
	if not frame["batch"]:
		var single: Array[PackedByteArray] = [payload]
		return {"ok": true, "messages": single}
	return SFZstdCodecScript.decode_batch(payload, MAX_BATCH_MESSAGES)


## The server's payload cap for [param format], or [param fallback].
func payload_limit(format: int, fallback: int) -> int:
	var limit: int = payload_limits.get(format, fallback)
	return limit


static func _collect(
	members: Array[Dictionary],
	players: Array[SFTypesScript.PlayerInfo],
	spectators: Array[SFTypesScript.SpectatorInfo]
) -> void:
	for player: SFTypesScript.PlayerInfo in players:
		members.append(player.raw)
	for spectator: SFTypesScript.SpectatorInfo in spectators:
		members.append(spectator.raw)


static func _decodes(member: Variant, format: int) -> bool:
	if not member is Dictionary:
		return false
	var codecs: Array[int] = member["codecs"]
	return ZSTD in codecs and member["format"] == format


static func _fields_valid(member: Dictionary) -> bool:
	var listed: Variant = member.get("game_data_codecs")
	if listed != null:
		if not listed is Array:
			return false
		for value: Variant in listed:
			if not SFTypeUtils.is_integral_number(value) or value < 0 or value > 255:
				return false
	var format: Variant = member.get("game_data_format")
	return format == null or format is String


static func _unique(ids: Array[int]) -> Array[int]:
	var result: Array[int] = []
	for id: int in ids:
		if not id in result:
			result.append(id)
	result.sort()
	return result

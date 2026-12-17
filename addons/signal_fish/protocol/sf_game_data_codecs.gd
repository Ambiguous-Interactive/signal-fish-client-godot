class_name SFGameDataCodecs
extends RefCounted

## Game-data codec state of one connection (signal-fish-server #2057): the
## codec request and its echo, the room view that selects a codec for each
## send, the codec bodies of inbound frames, and the `zstd_stream` state. The
## server's `docs/protocol.md`, "Game-data codecs", is the specification.
##
## GDScript encodes and decodes `zstd` (id 0). It has no zstd stream API, so
## `zstd_stream` (id 1) needs the optional native extension, which adds the
## [code]SignalFishZstdStream[/code] class (signal-fish-server #2051).
## Without it this client does not offer id 1: the server sends it no stream
## frame, and every sender in its room falls back to `zstd`.
## [method local_codec_ids] is the one place that names the codecs.
##
## The stream rules, as in the Rust and C# SDKs:
##
## - A reliable broadcast uses `zstd_stream` when every other member lists
##   it and uses this format. A payload above the stream limit goes as
##   `zstd` or plain: once encoded, a stream body must reach the wire.
## - The next stream frame is a reset after this client's own join, after a
##   codec member joins or reconnects, after a resync request, after any
##   server error, after a stream body that did not reach the wire, and
##   when a reliable broadcast could not use the stream. Its basis is the
##   highest room index known, at least the [code]by[/code] of each request.
## - A failed stream body, or an [code]unsupported_format[/code] gap from a
##   sender whose stream this client holds, starts a recovery: drop the
##   decoder, ignore the sender's stream frames up to its next reset, and
##   send [code]GameDataCodecResync[/code] again every second. An ended
##   incarnation starts no recovery.

const CAPABILITY := "game_data_codecs"
const SFCompactFramesScript = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFSenderIndexTableScript = preload(
	"res://addons/signal_fish/protocol/sf_sender_index_table.gd"
)
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFZstdCodecScript = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")

const NO_CODEC := SFCompactFramesScript.NO_CODEC
const ZSTD := SFCompactFramesScript.ZSTD
const ZSTD_STREAM := SFCompactFramesScript.ZSTD_STREAM
## The class of the optional native extension, and the API version that
## this addon uses.
const NATIVE_STREAM_CLASS := &"SignalFishZstdStream"
const NATIVE_API_VERSION := 1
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
## A flushed stream body has a block header: a smaller payload saves little,
## and each body commits the recipients' decoders.
const MIN_STREAM_PAYLOAD := 16
## The wait for a reset frame before a recovery sends its request again.
## The server relays one request per requester and sender each second.
const RESYNC_RETRY_SEC := 1.0
const _CODEC_NAMES := ["zstd", "zstd_stream"]
const _RELIABLE := SFSessionTypesScript.DeliveryClass.RELIABLE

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
## The highest room index known in the room, this client's own included.
var _highest_index := -1
var _stream_encoder: Object = null
## The next stream frame must be a reset.
var _stream_needs_reset := true
## The highest [code]by[/code] of the resync requests since the last reset.
var _resync_basis := -1
## The [member _resync_basis] that the last reset frame served. A reset that
## does not reach the wire hands it back.
var _framed_resync_basis := -1
## Sender index -> [_Sender].
var _senders: Dictionary = {}
## Sender indexes whose [code]GameDataCodecResync[/code] waits to be sent.
var _outbox: Array[int] = []
## Seconds of [method tick], for the resync retries.
var _clock := 0.0


## The codec ids that this build encodes and decodes: `zstd`, and
## `zstd_stream` when the native extension is present.
static func local_codec_ids() -> Array[int]:
	if has_native_stream():
		return [ZSTD, ZSTD_STREAM]
	return [ZSTD]


## Whether the optional native extension is present, with the API version
## that this addon uses.
static func has_native_stream() -> bool:
	if not ClassDB.class_exists(NATIVE_STREAM_CLASS):
		return false
	if not ClassDB.can_instantiate(NATIVE_STREAM_CLASS):
		return false
	var probe := _native_stream()
	if probe == null or not probe.has_method(&"api_version"):
		return false
	var version: Variant = probe.call(&"api_version")
	return version is int and version == NATIVE_API_VERSION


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
	_stream_encoder = null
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


## Replaces the room view from a room or spectator snapshot. The next
## stream frame is a reset.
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
## codec. A member with a codec makes the next stream frame a reset, before
## the application sees the event.
func upsert(member: Dictionary) -> void:
	_note_index(member.get("sender_index"))
	var id: String = SFTypeUtils.string_or_empty(member.get("id"))
	if id.is_empty() or id == _own_id:
		return
	if not _members.has(id) and _members.size() >= MAX_MEMBERS:
		_overflow = true
		_stream_needs_reset = true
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
	if not codecs.is_empty():
		_stream_needs_reset = true


## [code]PlayerReconnected[/code]: the new incarnation's metadata replaces
## the member, and the old incarnation [param old_index] ends. Without
## metadata the new codecs are unknown, so the member has none.
func reconnect(data: Dictionary, old_index := -1) -> void:
	var index: Variant = data.get("sender_index")
	if old_index >= 0 and _wire_index(index) != old_index:
		end_incarnation(old_index)
	var player: Variant = data.get("player")
	if player is Dictionary:
		var metadata: Dictionary = player
		upsert(metadata)
	else:
		upsert({"id": data.get("player_id"), "sender_index": index})


func remove(member_id: String) -> void:
	_members.erase(member_id)


## Forgets the room: the view, the decoders and the recoveries. The next
## stream frame is a reset.
func clear_room() -> void:
	_own_id = ""
	_members.clear()
	_overflow = false
	_highest_index = -1
	_senders.clear()
	_outbox.clear()
	_stream_needs_reset = true
	_resync_basis = -1
	_framed_resync_basis = -1


## The codec of one send in [param format]: `zstd_stream` for a reliable
## broadcast when every other member decodes it, else `zstd` when every
## other member decodes that (only the [param target_id] member for an
## addressed send), else [constant NO_CODEC]. A room without other members
## selects no codec.
func select(format: int, delivery_class: int, target_id: String) -> int:
	if (
		target_id.is_empty()
		and delivery_class == _RELIABLE
		and _all_decode(ZSTD_STREAM, format, "")
	):
		return ZSTD_STREAM
	if _all_decode(ZSTD, format, target_id):
		return ZSTD
	return NO_CODEC


## Whether a send in [param format] can use `zstd`.
func selects_zstd(format: int, target_id: String) -> bool:
	return _all_decode(ZSTD, format, target_id)


## [code]GameDataCodecResyncRequested[/code]: the next stream frame is a
## reset with a basis of at least [param by].
func resync_requested(by: int) -> void:
	_stream_needs_reset = true
	_resync_basis = maxi(_resync_basis, by)


## A server error. The server ends the stream at each refused codec frame
## and names the refusal only in an error, so every error resets.
func server_error() -> void:
	if negotiated():
		_stream_needs_reset = true


## A stream body that will not reach the wire: the next stream frame is a
## reset. A discarded reset hands back the resync basis that it served.
func force_stream_reset() -> void:
	_stream_needs_reset = true
	_resync_basis = maxi(_resync_basis, _framed_resync_basis)
	_framed_resync_basis = -1


## The basis of the next reset: the highest room index known, at least the
## [code]by[/code] of each pending request.
func reset_basis() -> int:
	return maxi(maxi(_highest_index, 0), _resync_basis)


## Whether the next stream frame is a reset.
func stream_needs_reset() -> bool:
	return _stream_needs_reset


## The largest decoded body that this client codec-encodes.
func encode_cap() -> int:
	return mini(decode_cap, MAX_ZSTD_PAYLOAD)


## The codec of one outbound payload: [code]{codec, body, basis}[/code],
## where a [code]basis[/code] of -1 is no reset, or [code]{codec:
## NO_CODEC}[/code] to send the payload plain, with [code]warning[/code]
## after an encoder failure. A payload above the decode cap goes plain. A
## stream payload above [param stream_limit] goes as `zstd` or plain: its
## body can be larger than the payload. A `zstd` payload must be from
## [constant MIN_ZSTD_PAYLOAD] to [method encode_cap] bytes, and its body
## with the codec byte must be smaller.
func encode_payload(
	payload: PackedByteArray, format: int, delivery_class: int, target_id: String, stream_limit: int
) -> Dictionary:
	var none := {"codec": NO_CODEC}
	if payload.size() > decode_cap:
		return none
	var codec := select(format, delivery_class, target_id)
	if codec == ZSTD_STREAM and payload.size() > stream_limit:
		codec = ZSTD if _all_decode(ZSTD, format, "") else NO_CODEC
	_note_selection(delivery_class, target_id, codec)
	if codec == ZSTD_STREAM:
		return _encode_stream(payload) if payload.size() >= MIN_STREAM_PAYLOAD else none
	if codec != ZSTD or payload.size() < MIN_ZSTD_PAYLOAD or payload.size() > encode_cap():
		return none
	var body := SFZstdCodecScript.encode_body(payload)
	if body.is_empty() or body.size() >= payload.size() - 1:
		return none
	return {"codec": ZSTD, "body": body, "basis": -1}


## The codec of one outbound batch, as [method encode_payload] returns it,
## or [code]{codec: NO_CODEC}[/code] when the room selects no codec or the
## batch breaks a receiver's limit: more than [constant MAX_BATCH_MESSAGES]
## messages, or a body above [param max_body].
func encode_batch(
	messages: Array[PackedByteArray],
	format: int,
	delivery_class: int,
	target_id: String,
	max_body: int
) -> Dictionary:
	var none := {"codec": NO_CODEC}
	if messages.size() > MAX_BATCH_MESSAGES:
		return none
	var body := SFZstdCodecScript.batch_body(messages)
	if body.size() > mini(max_body, decode_cap):
		return none
	var codec := select(format, delivery_class, target_id)
	_note_selection(delivery_class, target_id, codec)
	if codec == ZSTD_STREAM:
		return _encode_stream(body)
	if codec != ZSTD or body.size() > encode_cap():
		return none
	return {"codec": ZSTD, "body": SFZstdCodecScript.encode_body(body), "basis": -1}


## Decodes the codec body of one inbound frame from
## [method SFCompactFrames.decode_server] into its messages. The caller
## checked that the codec was accepted. Returns [code]{ok, messages}[/code],
## with no message for a stream frame that waits for its sender's reset, or
## [code]{ok: false, error, recovery}[/code]. An error never quotes the body.
func decode(frame: Dictionary) -> Dictionary:
	var body: PackedByteArray = frame["payload"]
	if frame["codec"] == ZSTD_STREAM:
		return _decode_stream(frame, body)
	var decoded := SFZstdCodecScript.decode_body(body, decode_cap)
	if not decoded["ok"]:
		return decoded
	var payload: PackedByteArray = decoded["payload"]
	var batch: bool = frame["batch"]
	return _split(payload, batch)


## A [code]DeliveryReport[/code] gap with reason
## [code]unsupported_format[/code] from the sender incarnation
## [param index] up to [param to_seq]. While this client holds that
## sender's stream, a gap after its reset frame starts a recovery: a later
## stream frame can depend on a withheld one.
func delivery_gap(index: int, to_seq: int) -> void:
	var sender: _Sender = _senders.get(index)
	if sender != null and sender.holds_stream() and to_seq > sender.reset_seq:
		_start_recovery(index)


## The sender incarnation [param index] ended (it left, or a reconnect
## replaced it): its recovery ends, and no new one starts. A healthy decoder
## still decodes its trailing frames.
func end_incarnation(index: int) -> void:
	if not negotiated() or index < 0:
		return
	var sender := _sender(index)
	sender.recovering = false
	sender.ended = true
	_outbox.erase(index)


## Drops the stream state of each sender index that [param table] retired.
func prune_senders(table: SFSenderIndexTableScript) -> void:
	if _senders.is_empty():
		return
	for index: int in _senders.keys():
		if table.status_of(index) < 0:
			_senders.erase(index)
			_outbox.erase(index)


## Advances the resync clock by [param delta] seconds. Each recovery whose
## request is [constant RESYNC_RETRY_SEC] old queues the request again.
func tick(delta: float) -> void:
	if _senders.is_empty():
		return
	_clock += delta
	for index: int in _senders:
		var sender: _Sender = _senders[index]
		if (
			sender.recovering
			and sender.requested_at >= 0.0
			and _clock >= sender.requested_at + RESYNC_RETRY_SEC
		):
			sender.requested_at = -1.0
			_queue_resync(index)


## The next sender index to name in a [code]GameDataCodecResync[/code], or
## -1. Taking it starts its retry wait.
func take_resync() -> int:
	while not _outbox.is_empty():
		var index: int = _outbox.pop_front()
		var sender: _Sender = _senders.get(index)
		if sender != null and sender.recovering:
			sender.requested_at = _clock
			return index
	return -1


## Whether a recovery of the sender incarnation [param index] runs.
func in_recovery(index: int) -> bool:
	var sender: _Sender = _senders.get(index)
	return sender != null and sender.recovering


## The server's payload cap for [param format], or [param fallback].
func payload_limit(format: int, fallback: int) -> int:
	var limit: int = payload_limits.get(format, fallback)
	return limit


func _all_decode(codec: int, format: int, target_id: String) -> bool:
	if not codec in accepted or _overflow:
		return false
	if not target_id.is_empty():
		return _decodes(_members.get(target_id), codec, format)
	if _members.is_empty():
		return false
	for member: Variant in _members.values():
		if not _decodes(member, codec, format):
			return false
	return true


## A reliable broadcast that cannot use the stream pauses it: when the
## selection returns to the stream, its first frame resets.
func _note_selection(delivery_class: int, target_id: String, codec: int) -> void:
	if target_id.is_empty() and delivery_class == _RELIABLE and codec != ZSTD_STREAM:
		_stream_needs_reset = true


func _encode_stream(payload: PackedByteArray) -> Dictionary:
	if _stream_encoder == null:
		_stream_encoder = _native_stream()
	if _stream_encoder == null:
		_stream_needs_reset = true
		return {"codec": NO_CODEC, "warning": "the native zstd_stream class is missing"}
	var basis := reset_basis()
	var has_stream: bool = _stream_encoder.call(&"has_stream")
	var resets := _stream_needs_reset or not has_stream
	var body: Variant = _stream_encoder.call(&"encode", payload, resets)
	if not body is PackedByteArray:
		_stream_needs_reset = true
		return {"codec": NO_CODEC, "warning": "zstd_stream encoding failed: %s" % str(body)}
	if resets:
		_stream_needs_reset = false
		_framed_resync_basis = _resync_basis
		_resync_basis = -1
	else:
		_framed_resync_basis = -1
	return {"codec": ZSTD_STREAM, "body": body, "basis": basis if resets else -1}


func _decode_stream(frame: Dictionary, body: PackedByteArray) -> Dictionary:
	var index: int = frame["index"]
	var resets: bool = frame["reset"]
	var batch: bool = frame["batch"]
	var sender := _sender(index)
	if resets:
		sender.recovering = false
		sender.reset_seq = frame["sequence"]
		_outbox.erase(index)
	elif sender.recovering or (sender.ended and not sender.holds_stream()):
		var none: Array[PackedByteArray] = []
		return {"ok": true, "messages": none}
	if sender.decoder == null and resets:
		sender.decoder = _native_stream()
	var error := "no stream from this sender; a reset must come first"
	if sender.decoder != null:
		var decoded: Variant = sender.decoder.call(&"decode", body, resets, decode_cap)
		if decoded is PackedByteArray:
			var payload: PackedByteArray = decoded
			var split := _split(payload, batch)
			if split["ok"]:
				return split
			error = split["error"]
		else:
			error = str(decoded)
	var recovery := _start_recovery(index)
	return {"ok": false, "error": error, "recovery": recovery}


## Starts a recovery for [param index] unless one runs or its incarnation
## ended. Returns whether it queued a request.
func _start_recovery(index: int) -> bool:
	var sender := _sender(index)
	sender.drop_stream()
	if sender.recovering or sender.ended:
		return false
	sender.recovering = true
	sender.requested_at = -1.0
	_queue_resync(index)
	return true


func _queue_resync(index: int) -> void:
	if not index in _outbox:
		_outbox.append(index)


func _sender(index: int) -> _Sender:
	var sender: _Sender = _senders.get(index)
	if sender == null:
		sender = _Sender.new()
		_senders[index] = sender
	return sender


func _note_index(value: Variant) -> void:
	_highest_index = maxi(_highest_index, _wire_index(value))


## A wire u32 index, or -1.
static func _wire_index(value: Variant) -> int:
	if not SFTypeUtils.is_integral_number(value):
		return -1
	var number: float = value
	if number < 0.0 or number > SFCompactFramesScript.U32_MAX:
		return -1
	return int(number)


static func _split(payload: PackedByteArray, batch: bool) -> Dictionary:
	if not batch:
		var single: Array[PackedByteArray] = [payload]
		return {"ok": true, "messages": single}
	return SFZstdCodecScript.decode_batch(payload, MAX_BATCH_MESSAGES)


static func _native_stream() -> Object:
	if not ClassDB.class_exists(NATIVE_STREAM_CLASS):
		return null
	var stream: Object = ClassDB.instantiate(NATIVE_STREAM_CLASS)
	return stream


static func _collect(
	members: Array[Dictionary],
	players: Array[SFTypesScript.PlayerInfo],
	spectators: Array[SFTypesScript.SpectatorInfo]
) -> void:
	for player: SFTypesScript.PlayerInfo in players:
		members.append(player.raw)
	for spectator: SFTypesScript.SpectatorInfo in spectators:
		members.append(spectator.raw)


static func _decodes(member: Variant, codec: int, format: int) -> bool:
	if not member is Dictionary:
		return false
	var codecs: Array[int] = member["codecs"]
	return codec in codecs and member["format"] == format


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


## The `zstd_stream` state of one sender incarnation (room index).
class _Sender:
	extends RefCounted

	## The native decoder, or null without a stream.
	var decoder: Object = null
	## The [code]seq[/code] of the reset frame that started the stream.
	var reset_seq := 0
	var recovering := false
	## When the last request was sent, or -1 while it waits to be sent.
	var requested_at := -1.0
	## The incarnation ended: no new recovery starts.
	var ended := false

	func holds_stream() -> bool:
		if decoder == null:
			return false
		var held: bool = decoder.call(&"has_stream")
		return held

	func drop_stream() -> void:
		decoder = null
		reset_seq = 0

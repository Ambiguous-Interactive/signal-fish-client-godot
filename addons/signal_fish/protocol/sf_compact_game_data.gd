class_name SFCompactGameData
extends RefCounted

## Compact game-data state of one connection (signal-fish-server #2049): the
## capability request and echo, the sender-index table, the map from inbound
## frames to the game-data signals, and the outbound frames.
## [SFCompactFrames] is the frame codec. [SFSenderIndexTable] holds the
## indexes. [SFGameDataCodecs] compresses bodies (#2057), and
## [SFGameDataBatch] holds batched sends (#2050).

const CAPABILITY := "compact_game_data"

const SFBinaryGameDataScript = preload("res://addons/signal_fish/protocol/sf_binary_game_data.gd")
const SFCompactFramesScript = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFGameDataBatchScript = preload("res://addons/signal_fish/protocol/sf_game_data_batch.gd")
const SFGameDataCodecsScript = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const SFGameDataFormatScript = preload("res://addons/signal_fish/protocol/sf_game_data_format.gd")
const SFJsonGuardScript = preload("res://addons/signal_fish/protocol/sf_json_guard.gd")
const SFMsgpackScript = preload("res://addons/signal_fish/protocol/sf_msgpack.gd")
const SFSenderIndexTableScript = preload(
	"res://addons/signal_fish/protocol/sf_sender_index_table.gd"
)
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFZstdCodecScript = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")
const SignalFishConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")

## The server's game-data payload cap when [code]ProtocolInfo[/code] names
## none for the format.
const DEFAULT_PAYLOAD_CAP := 65536
## The largest batch frame. The outbound buffer of Godot's WebSocketPeer
## holds 65,535 bytes by default, and the client keeps that value. The native
## transport refuses a larger frame, and the web export refuses a frame of
## 65,535 bytes. The Rust SDK uses the same bound.
const PORTABLE_MAX_FRAME := 65534

## True after the Authenticate that carries the request was sent.
var requested := false
## True after a valid v3 ProtocolInfo echoed the request.
var negotiated := false
var table := SFSenderIndexTableScript.new()
var codecs := SFGameDataCodecsScript.new()
var batch := SFGameDataBatchScript.new()
## [member SignalFishConfig.max_outbound_frame_bytes].
var frame_cap := 65536
## [member SignalFishConfig.game_data_codecs]: a compact request also
## requests codecs.
var codecs_wanted := false
## The `zstd_stream` frame of the first held messages, after the transport
## refused it as busy: [code]{frame, count, stream}[/code], or empty. Its
## body is in the stream, so it goes again as it is, or the stream resets.
var _busy_stream: Dictionary = {}


## Forgets the connection: a new dial starts without compact frames.
func reset() -> void:
	requested = false
	negotiated = false
	table.clear()
	codecs.reset()
	batch.clear()
	_busy_stream = {}


## Takes the settings of a new dial. Call it after [method reset].
func configure(config: SignalFishConfigScript) -> void:
	batch.configure(config)
	frame_cap = config.max_outbound_frame_bytes
	codecs_wanted = config.game_data_codecs


## The capability tokens of one [code]Authenticate[/code]: the configured
## tokens, plus the compact request on v3 (#607) and
## [code]game_data_codecs[/code] with it.
static func requested_tokens(config: SignalFishConfigScript) -> PackedStringArray:
	var tokens := config.requested_capabilities.duplicate()
	if config.compact_game_data and config.protocol_version >= 3:
		tokens.append(CAPABILITY)
		if config.game_data_codecs:
			tokens.append(SFGameDataCodecsScript.CAPABILITY)
	return tokens


## The [code]Authenticate.game_data_codecs[/code] value for [param tokens].
static func requested_codec_ids(tokens: PackedStringArray) -> Variant:
	if SFGameDataCodecsScript.CAPABILITY in tokens:
		return SFGameDataCodecsScript.local_codec_ids()
	return null


## The codec ids of the sent request. [member requested] is true only
## after the Authenticate went out, and that Authenticate carried
## [method requested_tokens].
func requested_codecs() -> Array[int]:
	if requested and codecs_wanted:
		return SFGameDataCodecsScript.local_codec_ids()
	return []


## Checks one decoded server message against the compact rules before it
## applies. Every [code]ProtocolInfo[/code], a repeat included, has its echo
## checked. On a compact connection, each message that announces an
## incarnation must name a valid sender index. Returns "" when valid; the
## caller drops the message otherwise.
func lifecycle_error(event: SFTypesScript.DecodedEvent, protocol_info_seen: bool) -> String:
	if event.signal_name == &"protocol_info":
		var info: SFTypesScript.ProtocolInfo = event.args[0]
		return echo_error(info, not protocol_info_seen)
	if event.signal_name == &"game_data_codec_resync_requested" and not codecs.negotiated():
		return (
			"lifecycle violation: GameDataCodecResyncRequested arrived without negotiated"
			+ " game_data_codecs"
		)
	if not negotiated:
		return ""
	var error := _index_error(event)
	return error if not error.is_empty() else codecs.member_error(event)


## Checks the compact and codec echo of one [code]ProtocolInfo[/code]. An
## echo needs protocol v3 and this connection's request. A repeat may not
## switch compact frames on or off. Returns "" when valid.
func echo_error(info: SFTypesScript.ProtocolInfo, first: bool) -> String:
	var echoed := CAPABILITY in info.capabilities
	if echoed and info.protocol_version < 3:
		return "lifecycle violation: ProtocolInfo advertised compact_game_data below protocol v3"
	if echoed and not requested:
		return "lifecycle violation: ProtocolInfo enabled unrequested compact_game_data"
	if not first and echoed != negotiated:
		return "lifecycle violation: a repeated ProtocolInfo changed compact_game_data"
	return codecs.echo_error(info, first, echoed, requested_codecs())


## Applies the first valid [code]ProtocolInfo[/code] of a connection.
func apply_protocol_info(info: SFTypesScript.ProtocolInfo) -> void:
	negotiated = CAPABILITY in info.capabilities
	table.clear()
	codecs.apply_protocol_info(info)


## Applies a room or spectator snapshot: it replaces the whole table.
func apply_snapshot(players: Array[SFTypesScript.PlayerInfo]) -> void:
	if negotiated:
		table.replace(players)
	else:
		table.clear()


## Replaces the codec room view from a room or spectator snapshot.
## [param own_id] is this client's id in the room.
func enter_room(
	own_id: String,
	players: Array[SFTypesScript.PlayerInfo],
	spectators: Array[SFTypesScript.SpectatorInfo]
) -> void:
	codecs.enter_room(own_id, players, spectators)


func apply_player_joined(player: SFTypesScript.PlayerInfo) -> void:
	if negotiated:
		table.join(player)
		codecs.upsert(player.raw)


func apply_player_reconnected(data: Dictionary) -> void:
	if negotiated:
		var old_index := table.live_index_of(SFTypeUtils.string_or_empty(data.get("player_id")))
		table.reconnect(data)
		codecs.reconnect(data, old_index)


## Marks the departed incarnation. Its codec stream ends: no recovery
## starts for it, while its trailing frames still decode.
func apply_player_left(data: Dictionary) -> void:
	if negotiated:
		var player_id := SFTypeUtils.string_or_empty(data.get("player_id"))
		codecs.end_incarnation(table.index_of(player_id, data.get("epoch")))
		table.leave(data)
		codecs.prune_senders(table)


## Applies the gaps of one checked report. An [code]unsupported_format[/code]
## gap can hide a stream frame, so it can start a stream recovery. The other
## reasons cover only [code]latest[/code] and [code]volatile[/code] frames,
## which never use the stream.
func apply_delivery_report(report: SFSessionTypesScript.DeliveryReportInfo) -> void:
	if not negotiated:
		return
	if codecs.negotiated():
		for gap: SFSessionTypesScript.DeliveryGapInfo in report.gaps:
			if gap.reason == SFSessionTypesScript.DeliveryGapReason.UNSUPPORTED_FORMAT:
				var index := table.index_of(gap.from_player, gap.epoch)
				if index >= 0:
					codecs.delivery_gap(index, gap.to_seq)
	table.record_gaps(report.gaps)
	codecs.prune_senders(table)


## Forgets the room: the table, the codec room view and the held batch.
func clear_room() -> void:
	table.clear()
	codecs.clear_room()
	batch.clear()
	_busy_stream = {}


## Maps one compact server frame to [code]{ok, from_player, encoding,
## messages}[/code]. A codec frame can carry a batch of messages, and each
## message is [code]{payload}[/code] plus [code]value[/code] for a JSON or
## decoded MessagePack payload, [code]warning[/code], or [code]error[/code]
## for a JSON payload that does not parse. A stream frame that waits for its
## sender's reset has no message. A refusal returns [code]{ok: false,
## error}[/code]. A refusal never quotes the payload.
func decode(
	wire: PackedByteArray, negotiated_format: int, allow_addressed: bool, decode_msgpack: bool
) -> Dictionary:
	var frame := SFCompactFramesScript.decode_server(wire, codecs.negotiated())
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
	var codec: int = frame["codec"]
	if codec != SFCompactFramesScript.NO_CODEC and not codec in codecs.accepted:
		return _refusal(
			(
				"compact frame uses codec %s, which this connection did not negotiate; dropped"
				% SFGameDataCodecsScript.codec_name(codec)
			)
		)
	var index: int = frame["index"]
	var sequence: int = frame["sequence"]
	# A replayed stream frame never reaches the decoder: it would break the
	# sender's stream.
	var replayed := codec == SFCompactFramesScript.ZSTD_STREAM and table.covers(index, sequence)
	var sender := table.resolve(index, sequence, broadcast)
	if not sender["ok"]:
		return {"ok": false, "error": sender["error"]}
	if replayed:
		return _refusal(
			(
				(
					"lifecycle violation: zstd_stream frame seq %d of sender_index %d repeats a seq"
					+ " that this client already has; dropped"
				)
				% [sequence, index]
			)
		)
	var payload: PackedByteArray = frame["payload"]
	var single: Array[PackedByteArray] = [payload]
	var decoded := {"ok": true, "messages": single}
	if codec != SFCompactFramesScript.NO_CODEC:
		decoded = codecs.decode(frame)
	# A frame that covers a departed incarnation's final_seq retires its
	# index, after the frame passed through its stream.
	codecs.prune_senders(table)
	if not decoded["ok"]:
		var recovery := " (stream recovery started)" if decoded.get("recovery", false) else ""
		return _refusal(
			(
				"codec frame from sender_index %d does not decode: %s%s; dropped"
				% [index, decoded["error"], recovery]
			)
		)
	var bodies: Array[PackedByteArray] = decoded["messages"]
	var messages: Array[Dictionary] = []
	for body: PackedByteArray in bodies:
		messages.append(_message(body, encoding, decode_msgpack))
	return {
		"ok": true,
		"from_player": sender["player_id"],
		"encoding": encoding,
		"messages": messages,
	}


## Takes one binary send. Returns [code]{flush_first: true}[/code] when the
## send cannot join the held batch: send the held messages, then call again.
## Another class, key or target, or a send that cannot join any batch, needs
## that. Returns [code]{held: true, due}[/code] when the batch holds the send
## ([code]due[/code]: the batch reached a limit), else the
## [code]{frame}[/code] or [code]{error}[/code] of the send alone.
func queue(
	bytes: PackedByteArray, encoding: int, delivery_class: int, key: int, recipient_id: String
) -> Dictionary:
	var limits := _batch_limits(encoding)
	var max_body: int = limits.get("max_body", 0)
	var framed := SFZstdCodecScript.framed_length(bytes.size())
	var batchable := (
		not limits.is_empty()
		and framed <= max_body
		and codecs.select(encoding, delivery_class, recipient_id) != SFCompactFramesScript.NO_CODEC
	)
	var joins := (
		batchable and batch.accepts(encoding, delivery_class, key, recipient_id, framed, limits)
	)
	if not joins and not batch.is_empty():
		return {"flush_first": true}
	if not batchable:
		return encode(bytes, encoding, delivery_class, key, recipient_id)
	batch.add(bytes, framed, encoding, delivery_class, key, recipient_id)
	var max_messages: int = limits["max_messages"]
	return {"held": true, "due": batch.is_full(max_messages, max_body)}


## The frames of the first held messages, in order. The messages stay held:
## call [method release_held] for each item that the transport takes or that
## fails, and [method hold_busy] when the transport is busy. Call again while
## messages stay held. The items are one batch frame, or each message alone
## when a `zstd` batch frame would not be smaller on the wire or the room no
## longer selects a codec. A `zstd_stream` batch frame is always kept: its
## body is in the stream. A `zstd_stream` item is the last item, and a busy
## one comes again as it is (see [method hold_busy]). Each item is
## [code]{frame, count}[/code] or [code]{error, count}[/code]:
## [code]count[/code] is the number of held messages in it.
func held_frames() -> Array[Dictionary]:
	var items: Array[Dictionary] = []
	if not _busy_stream.is_empty():
		if _busy_stream_current():
			items.append(_busy_stream)
			return items
		_drop_busy_stream()
	if batch.messages.size() > 1:
		var framed := _frame_batch(batch.messages)
		if not framed.is_empty():
			framed["count"] = batch.messages.size()
			items.append(framed)
			return items
	for message: PackedByteArray in batch.messages:
		var item := encode(message, batch.encoding, batch.delivery_class, batch.key, batch.target)
		item["count"] = 1
		items.append(item)
		if item.get("stream", false):
			break  # The next stream body waits until this one is on the wire.
	return items


## The transport refused [param items], the rest of one
## [method held_frames] result, as busy. Their messages stay held. A
## `zstd_stream` frame at the head stays as it is for the next try: its
## body is in the stream. A later stream frame never reaches the wire, so
## the stream resets.
func hold_busy(items: Array[Dictionary]) -> void:
	for index: int in items.size():
		if items[index].get("stream", false):
			if index == 0:
				_busy_stream = items[index]
			else:
				codecs.force_stream_reset()


## Removes [param count] held messages from the head of the batch.
func release_held(count: int) -> void:
	_busy_stream = {}
	batch.release(count)


## Removes the last held message: a send that asked for a flush and could
## not go. A busy stream frame that holds it cannot go, so the stream resets.
func drop_last_held() -> void:
	if not _busy_stream.is_empty() and _busy_stream["count"] >= batch.messages.size():
		_drop_busy_stream()
	batch.drop_last()


## Frames one outbound binary message with the codec that the room selects
## (see [method SFGameDataCodecs.encode_payload]). An empty
## [param recipient_id] makes a broadcast. An addressed send names the
## recipient's live index. Returns [code]{frame}[/code] or
## [code]{error}[/code]; [code]stream[/code] marks a `zstd_stream` frame,
## and [code]warning[/code] an encoder failure.
func encode(
	bytes: PackedByteArray, encoding: int, delivery_class: int, key: int, recipient_id: String
) -> Dictionary:
	var target := _target_index(recipient_id)
	if target < -1:
		return {"error": "the recipient has no live sender_index in this room"}
	var encoded := codecs.encode_payload(
		bytes, encoding, delivery_class, recipient_id, _stream_limit(encoding)
	)
	var codec: int = encoded["codec"]
	var body: PackedByteArray = encoded.get("body", bytes)
	var basis: int = encoded.get("basis", -1)
	var frame := SFCompactFramesScript.encode_client(
		_kind(target), encoding, delivery_class, key, maxi(target, 0), body, codec, basis
	)
	return _item(frame, codec, encoded)


## Ages the held batch by [param delta] seconds. Returns true when a window
## batch is due.
func tick_batch(delta: float) -> bool:
	return batch.tick(delta)


## Whether the held batch waits for the end of the engine frame.
func holds_tick_batch() -> bool:
	return batch.mode == SignalFishConfigScript.GameDataBatching.PER_TICK and not batch.is_empty()


func _index_error(event: SFTypesScript.DecodedEvent) -> String:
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


## The limits of one batch in [param encoding], or an empty dictionary when
## batching does not apply: it is off, the connection has no codec, or the
## codec limit is not positive. The decoded body stays within
## [method _stream_limit].
func _batch_limits(encoding: int) -> Dictionary:
	if batch.mode == SignalFishConfigScript.GameDataBatching.OFF or not codecs.negotiated():
		return {}
	var max_body := mini(_stream_limit(encoding), codecs.encode_cap())
	if max_body <= 0:
		return {}
	var max_messages := SFGameDataCodecsScript.MAX_BATCH_MESSAGES
	if batch.mode == SignalFishConfigScript.GameDataBatching.WINDOW:
		max_body = mini(max_body, batch.max_bytes)
		max_messages = batch.max_messages
	return {"max_body": max_body, "max_messages": max_messages}


## The largest payload, or decoded batch body, that a codec may expand in
## [param encoding]: a `zstd_stream` payload, or a batch. The codec body cap
## is the server's payload cap for the format, and the frame bound less the
## largest client header. The frame bound is [constant PORTABLE_MAX_FRAME],
## or [member frame_cap] when it is smaller. The limit is that cap less a
## margin for the codec, so the server never refuses the frame as too large
## and every transport can send it. A limit of 0 or less allows no stream
## payload and no batch. The Rust SDK uses the same limit.
func _stream_limit(encoding: int) -> int:
	var header := (
		SFCompactFramesScript.CLIENT_ENVELOPE_MAX_LEN + SFCompactFramesScript.CODEC_SECTION_MAX_LEN
	)
	var frame_body_cap := mini(frame_cap, PORTABLE_MAX_FRAME) - header
	var body_cap := mini(codecs.payload_limit(encoding, DEFAULT_PAYLOAD_CAP), frame_body_cap)
	return body_cap - (floori(body_cap / 256.0) + 128)


## The batch frame of the held [param messages], or an empty dictionary to
## send them one by one.
func _frame_batch(messages: Array[PackedByteArray]) -> Dictionary:
	var target := _target_index(batch.target)
	if target < -1:
		return {}
	var max_body: int = _batch_limits(batch.encoding).get("max_body", 0)
	var encoded := codecs.encode_batch(
		messages, batch.encoding, batch.delivery_class, batch.target, max_body
	)
	var codec: int = encoded["codec"]
	if codec == SFCompactFramesScript.NO_CODEC:
		return {}
	var body: PackedByteArray = encoded["body"]
	var basis: int = encoded["basis"]
	var frame := SFCompactFramesScript.encode_client(
		_kind(target),
		batch.encoding,
		batch.delivery_class,
		batch.key,
		maxi(target, 0),
		body,
		codec,
		basis,
		true
	)
	var stream := codec == SFCompactFramesScript.ZSTD_STREAM
	if not frame["ok"]:
		if stream:
			codecs.force_stream_reset()
		return {}
	if stream:
		return {"frame": frame["bytes"], "stream": true}
	var envelope := 1
	if target >= 0:
		envelope += SFCompactFramesScript.varint_length(target)
	elif batch.delivery_class == SFSessionTypesScript.DeliveryClass.LATEST:
		envelope += SFCompactFramesScript.varint_length(batch.key)
	var singles := 0
	for message: PackedByteArray in messages:
		singles += _websocket_frame_length(envelope + message.size())
	var bytes: PackedByteArray = frame["bytes"]
	if _websocket_frame_length(bytes.size()) >= singles:
		return {}
	return {"frame": bytes}


## The send item of one framed message. A stream body that is not framed
## never reaches the wire, so the stream resets.
func _item(frame: Dictionary, codec: int, encoded: Dictionary) -> Dictionary:
	var stream := codec == SFCompactFramesScript.ZSTD_STREAM
	var item := {"frame": frame.get("bytes", PackedByteArray()), "stream": stream}
	if not frame["ok"]:
		if stream:
			codecs.force_stream_reset()
		item = {"error": frame["error"]}
	if encoded.has("warning"):
		item["warning"] = encoded["warning"]
	return item


## Whether the busy stream frame can still go as it is: the stream needs
## no reset, and the room still selects the stream for the batch. A member
## who joins, a resync request or a server error makes it stale.
func _busy_stream_current() -> bool:
	var codec := codecs.select(batch.encoding, batch.delivery_class, batch.target)
	return (
		codec == SFCompactFramesScript.ZSTD_STREAM
		and not codecs.stream_needs_reset()
		and _busy_stream["count"] <= batch.messages.size()
	)


## Drops the busy stream frame. Its body never reaches the wire, so the
## stream resets, and the messages get a new frame.
func _drop_busy_stream() -> void:
	_busy_stream = {}
	codecs.force_stream_reset()


## The recipient's live index, -1 for a broadcast, or -2 when the
## recipient has no live index.
func _target_index(recipient_id: String) -> int:
	if recipient_id.is_empty():
		return -1
	var index := table.live_index_of(recipient_id)
	return index if index >= 0 else -2


static func _kind(target: int) -> int:
	if target >= 0:
		return SFCompactFramesScript.Kind.ADDRESSED
	return SFCompactFramesScript.Kind.BROADCAST


## Bytes on the wire of a client WebSocket frame: the header, the mask and
## an extended length.
static func _websocket_frame_length(payload_length: int) -> int:
	if payload_length > 65535:
		return payload_length + 14
	if payload_length > 125:
		return payload_length + 8
	return payload_length + 6


static func _message(body: PackedByteArray, encoding: int, decode_msgpack: bool) -> Dictionary:
	var message := {"payload": body}
	if encoding == SFTypesScript.GameDataEncoding.JSON:
		var parsed := _parse_json(body)
		if not parsed["ok"]:
			message["error"] = parsed["error"]
		else:
			message["value"] = parsed["value"]
	elif decode_msgpack and encoding == SFTypesScript.GameDataEncoding.MESSAGE_PACK:
		var decoded := SFMsgpackScript.decode(body)
		if decoded["ok"]:
			message["value"] = decoded["value"]
		else:
			message["warning"] = (
				"message_pack payload decode failed (%s); surfacing raw bytes" % decoded["error"]
			)
	return message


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

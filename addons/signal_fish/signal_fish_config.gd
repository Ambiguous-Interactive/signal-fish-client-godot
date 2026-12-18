class_name SignalFishConfig
extends Resource

## Connection settings for [SignalFishClient]. Author as a Resource in the
## editor or build in code, then pass to [method SignalFishClient.configure].
##
## ## Credential hygiene (PLAN §12)
## [member credential] carries the upstream [code]connect_token[/code]
## tenant credential (rust SDK 0.14.0, upstream issue #517): it is sent only
## as that [code]Authenticate[/code] wire field — never stitched into URLs,
## never included in [method _to_string], and redacted by
## [code]sf_log.gd[/code] when the client logs. Do not save a config
## Resource containing a credential to a committed file.

## How [SignalFishClient] batches binary game data (signal-fish-server
## #2050). See [member game_data_batching].
enum GameDataBatching {
	## Each message is its own frame.
	OFF,
	## Hold messages until the end of the engine frame or a flush.
	PER_TICK,
	## Hold messages until the oldest one is [member batch_max_delay_sec] old,
	## or the batch reaches [member batch_max_bytes] or [member batch_max_messages].
	WINDOW,
}

const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const COMPACT_GAME_DATA_CAPABILITY := "compact_game_data"
const GAME_DATA_CODECS_CAPABILITY := "game_data_codecs"
## The protocol bound of [code]max_outbound_message_size[/code].
const MAX_INBOUND_FRAME_BYTES := 67108864

## Public application identifier. Safe to ship in game builds.
@export var app_id: String = ""

## Optional SDK version reported to the server. Empty = omitted from the wire.
@export var sdk_version: String = ""

## Optional platform identifier reported to the server. Empty = omitted.
@export var platform: String = ""

## Game data format preference sent with [code]Authenticate[/code]:
## empty/`json` (server default), `message_pack`, or the opaque
## [code]rkyv[/code]/[code]protobuf[/code] pass-through encodings (server
## issue #627; deployments negotiate them only with their opt-in knobs on).
## Binary formats surface received payloads through
## [signal SignalFishClient.game_data_binary_received] — decoded values for
## [code]message_pack[/code] through [signal SignalFishClient.game_data_received]
## when [member decode_msgpack_payloads] is on; opaque payloads always stay
## bytes. The opaque encodings are v3-only (a v2 negotiation has no sender
## attribution), so the client falls back to JSON when the server negotiates
## v2 or does not advertise the requested format (see [signal protocol_info]).
@export var game_data_format: String = ""

## Opt-in MessagePack payload decode: with [code]message_pack[/code] game data
## negotiated, received payloads are decoded to Godot values and surfaced
## through [signal SignalFishClient.game_data_received]; decode failures fall
## back to the bytes path. Default off (raw bytes, no transcode).
@export var decode_msgpack_payloads: bool = false

## Default endpoint used when [method SignalFishClient.connect_to_server] is
## called without an explicit URL.
@export var endpoint_url: String = ""

## Call [method SignalFishClient.poll] automatically from [code]_process[/code].
## Disable to drive polling manually (headless tests, custom loops).
@export var auto_poll: bool = true

## The largest inbound frame, in bytes, 1 to 67,108,864. The client drops a
## larger frame before any decode work. The WebSocket transport also sets
## Godot's receive buffer to this value (at least 65,535 bytes) before it
## connects, and Godot refuses a larger message. The default covers relayed
## game data from a server with default limits. For larger frames, such as
## big room snapshots, raise it up to the server's
## [code]max_outbound_message_size[/code] (8 MiB by default). Godot allocates
## two to three times this value for each connection (issue #605).
@export var max_inbound_frame_bytes: int = 262144

## Refuse to send when the transport has more than this many bytes queued.
@export var max_buffered_bytes: int = 262144

## Refuse to queue one outbound text/binary frame larger than this many wire
## bytes. Mirrors the upstream server's default inbound cap
## (`max_message_size`, 65536 in `src/config/defaults.rs`): the server
## refuses an oversized text frame with `Error{MessageTooLarge}` and the
## action is silently lost, while a failed token-bound binary frame is
## farewelled (session dropped, issue #333). Local refusal surfaces the
## problem at the call site; raise this when the deployment raises the
## server limit (the value is not advertised to the client).
@export var max_outbound_frame_bytes: int = 65536

## Upper bound on packets drained per [method SignalFishClient.poll]; overflow
## is picked up on the next poll.
@export var max_inbound_packets_per_poll: int = 64

## Budget of automatic reconnection attempts per lost session
## ([method SignalFishClient.set_auto_reconnect]). Manual
## [method SignalFishClient.reconnect] calls ignore this.
@export var reconnect_max_attempts: int = 5

## Optional dead-link heartbeat (PLAN §4.7): seconds between automatic
## [code]Ping[/code]s while the session is authenticated and connected.
## [code]0[/code] (default) disables the ping cycle. Silent link
## death (NAT rebinding, radio loss) produces no WebSocket close, so without
## this the client stays "connected" forever and auto-reconnect never fires.
## The [code]CONNECTING[/code], [code]AUTHENTICATING[/code], and
## [code]CLOSING[/code] silence deadlines always run. A directed reconnect
## also has a room-response deadline, independent of incoming Pong replies.
## Runs from [code]_process[/code] like the reconnect backoff: the client
## node must be in the tree (or the ticks driven manually).
@export var heartbeat_interval_sec: float = 0.0

## Grace period for a [signal SignalFishClient.pong] reply after a heartbeat
## ping. A silent link past this deadline is treated as dead: the client
## tears the link down through the transport-failure path
## ([signal SignalFishClient.connection_failed]), so opt-in auto-reconnect
## engages. The same silence deadline covers the CONNECTING dial (issue
## #341), the AUTHENTICATING window, where protocol Ping is not allowed but
## a link that never delivers [code]Authenticated[/code] is just as dead
## (issue #121), and the CLOSING window, where a close handshake that never
## completes strands every recovery entry (issue #126). All of these windows
## are bounded by this knob even when [member heartbeat_interval_sec] is
## off. The dial and the authentication windows are separate budgets: the
## dial window measures from the dial, and the authentication window
## measures from the open, so a slow dial does not shorten the silence
## deadline that follows it. A directed reconnect gets a separate full
## window for its room response, starting when it sends Reconnect (#385).
@export var pong_timeout_sec: float = 10.0

## Highest protocol version advertised with [code]Authenticate[/code]
## (upstream `Authenticate.protocol_version`). [code]0[/code] = omit: the
## client stays on the v2 relay floor and v3-only messages never appear.
## Advertise [code]3[/code] (plus the lists below) to opt into peer-to-peer
## session plans; the negotiated result arrives through
## [signal SignalFishClient.protocol_info].
@export var protocol_version: int = 0

## Data-path transports this client can actually fulfill, as wire tokens
## ([code]relay[/code], [code]direct[/code], [code]webrtc[/code]). Absent
## means relay-only upstream, even on [code]/v3/ws[/code]. Always include
## [code]relay[/code] so the connection keeps the universal relay floor.
@export var supported_transports: PackedStringArray = PackedStringArray()

## Session topologies this client can participate in, as wire tokens
## ([code]relay[/code], [code]host[/code], [code]mesh[/code]). Absent means
## relay-only upstream.
@export var supported_topologies: PackedStringArray = PackedStringArray()

## Additive protocol capability tokens the client is prepared to use (e.g.
## [code]room_operation_ids[/code]). A requested token may be used only after
## the server echoes it in [code]ProtocolInfo.capabilities[/code].
@export var requested_capabilities: PackedStringArray = PackedStringArray()

## Request compact game-data frames (signal-fish-server #2049). With
## [member protocol_version] 3 or higher, the client requests
## [code]compact_game_data[/code] and uses compact frames only after the
## server echoes it. A server that does not echo it keeps v3 frames. Set false
## to send no compact request, and so no codec request. Do not list that
## token yourself.
@export var compact_game_data: bool = true

## Compress binary game data automatically (signal-fish-server #2057). With
## the [member compact_game_data] request, the client also requests
## [code]game_data_codecs[/code]. Set false to send no codec request. Do not
## list that token yourself.
@export var game_data_codecs: bool = true

## Batching of binary game data on a connection with game-data codecs.
## Several messages then share one frame and one compressed body. A held
## message waits, so batching adds delay. Off by default.
@export var game_data_batching: GameDataBatching = GameDataBatching.OFF

## [constant GameDataBatching.WINDOW]: the longest wait of the oldest held
## message, 0.001 to 1 second. The client ages a batch in
## [code]_process[/code], so a batch flushes at the first frame at or after
## this delay.
@export var batch_max_delay_sec: float = 0.02

## [constant GameDataBatching.WINDOW]: the largest decoded batch, 64 to
## 1048576 bytes. The server's payload cap and a 65,534-byte frame bound
## also apply.
@export var batch_max_bytes: int = 16384

## [constant GameDataBatching.WINDOW]: the most messages in one batch, 2 to
## 4096.
@export var batch_max_messages: int = 64

## Tenant credential sent as the [code]connect_token[/code] field of
## [code]Authenticate[/code] (upstream [code]sfct_v1.[/code] Ed25519 tenant
## token, rust SDK 0.14.0). Empty = omitted from the wire.
## Deliberately NOT an [code]@export[/code]: secrets must be set in code only,
## so the Resource pipeline (.tres/.tscn saves) can never persist it, and it is
## excluded from [method _to_string] and redacted by the logger (issue #33).
var credential: String = ""


func _to_string() -> String:
	var fields := PackedStringArray()
	fields.append("app_id=%s" % app_id)
	fields.append("endpoint_url=%s" % endpoint_url)
	fields.append("game_data_format=%s" % game_data_format)
	fields.append("max_inbound_frame_bytes=%d" % max_inbound_frame_bytes)
	fields.append("max_buffered_bytes=%d" % max_buffered_bytes)
	fields.append("max_outbound_frame_bytes=%d" % max_outbound_frame_bytes)
	fields.append("max_inbound_packets_per_poll=%d" % max_inbound_packets_per_poll)
	return "<%s %s>" % [get_class(), " ".join(fields)]


func validation_error() -> String:
	if app_id.is_empty():
		return "app_id is required"
	if not game_data_format.is_empty():
		var format_error := _game_data_format_error()
		if not format_error.is_empty():
			return format_error
	var cap_error := ""
	if max_inbound_frame_bytes <= 0 or max_inbound_frame_bytes > MAX_INBOUND_FRAME_BYTES:
		cap_error = "max_inbound_frame_bytes must be in range 1..%d" % MAX_INBOUND_FRAME_BYTES
	elif max_buffered_bytes <= 0:
		cap_error = "max_buffered_bytes must be positive"
	elif max_outbound_frame_bytes <= 0:
		cap_error = "max_outbound_frame_bytes must be positive"
	elif max_inbound_packets_per_poll <= 0:
		cap_error = "max_inbound_packets_per_poll must be positive"
	elif reconnect_max_attempts <= 0:
		cap_error = "reconnect_max_attempts must be positive"
	if not cap_error.is_empty():
		return cap_error
	if not is_finite(heartbeat_interval_sec) or heartbeat_interval_sec < 0.0:
		return "heartbeat_interval_sec must be zero or a positive finite number"
	# The CONNECTING, AUTHENTICATING, and CLOSING silence deadlines read this
	# even with the heartbeat off, so the bound is unconditional; a non-finite
	# value would disarm them (every comparison against NaN is false).
	if not is_finite(pong_timeout_sec) or pong_timeout_sec <= 0.0:
		return "pong_timeout_sec must be a positive finite number"
	return _v3_capabilities_error()


func _v3_capabilities_error() -> String:
	if protocol_version < 0 or protocol_version > SFSessionTypesScript.U16_MAX:
		return "protocol_version must be in range 0..%d" % SFSessionTypesScript.U16_MAX
	for token: String in supported_transports:
		if (
			SFSessionTypesScript.transport_kind_from_string(token)
			== SFSessionTypesScript.TransportKind.UNKNOWN
		):
			return "supported_transports contains an unknown token: %s" % token
	for token: String in supported_topologies:
		if (
			SFSessionTypesScript.topology_from_string(token)
			== SFSessionTypesScript.Topology.UNKNOWN
		):
			return "supported_topologies contains an unknown token: %s" % token
	for token: String in requested_capabilities:
		if token.is_empty():
			return "requested_capabilities must not contain empty strings"
	if COMPACT_GAME_DATA_CAPABILITY in requested_capabilities:
		return "requested_capabilities must not list compact_game_data; set compact_game_data"
	if GAME_DATA_CODECS_CAPABILITY in requested_capabilities:
		return "requested_capabilities must not list game_data_codecs; set game_data_codecs"
	return _batching_error()


func _batching_error() -> String:
	if not game_data_batching in GameDataBatching.values():
		return "game_data_batching is unknown"
	if game_data_batching != GameDataBatching.WINDOW:
		return ""
	if (
		not is_finite(batch_max_delay_sec)
		or batch_max_delay_sec < 0.001
		or batch_max_delay_sec > 1.0
	):
		return "batch_max_delay_sec must be in range 0.001..1"
	if batch_max_bytes < 64 or batch_max_bytes > 1048576:
		return "batch_max_bytes must be in range 64..1048576"
	if batch_max_messages < 2 or batch_max_messages > 4096:
		return "batch_max_messages must be in range 2..4096"
	return ""


func _game_data_format_error() -> String:
	var encoding := SFTypesScript.game_data_encoding_from_string(game_data_format)
	if encoding == SFTypesScript.GameDataEncoding.UNKNOWN:
		return "game_data_format is unknown: %s" % game_data_format
	return ""

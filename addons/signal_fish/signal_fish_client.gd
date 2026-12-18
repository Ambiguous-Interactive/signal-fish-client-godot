class_name SignalFishClient
extends "res://addons/signal_fish/sf_client_state.gd"

## GDScript Signal Fish client. Configure with [SignalFishConfig] and use typed
## methods and event signals. Drive [method poll] or enable
## [member SignalFishConfig.auto_poll]. Calls never block and work on web.

signal connected
signal disconnected(code: int, reason: String)
signal connection_failed(error: String)
signal protocol_error(error: String)
## Server accepted the app authentication. Not emitted on reconnect dials:
## those re-authenticate internally and the consumer observes
## [signal reconnected] (or [signal reconnection_failed]) instead.
signal authenticated(
	app_name: String, organization: String, rate_limits: SFTypesScript.RateLimitInfo
)
signal protocol_info(info: SFTypesScript.ProtocolInfo)
signal authentication_error(error: String, error_code: int)
signal room_joined(info: SFTypesScript.RoomJoinedInfo)
signal room_join_failed(reason: String, error_code: int)
signal room_left
signal player_joined(player: SFTypesScript.PlayerInfo)
signal player_left(player_id: String)
signal player_reconnected(player_id: String)
signal game_data_received(from_player: String, data: Variant)
signal game_data_binary_received(from_player: String, encoding: int, payload: PackedByteArray)
signal authority_changed(authority_player: String, you_are_authority: bool)
signal authority_response(granted: bool, reason: String, error_code: int)
signal lobby_state_changed(lobby_state: int, ready_players: PackedStringArray, all_ready: bool)
signal game_starting(peer_connections: Array[SFTypesScript.PeerConnectionInfo])
signal pong
## [param missed_events] carries decoded [code]DecodedEvent[/code]s; malformed
## entries decode to [code]signal_name == &"protocol_error"[/code] sentinels —
## check them when replaying (see SFEvents).
signal reconnected(
	info: SFTypesScript.RoomJoinedInfo, missed_events: Array[SFTypesScript.DecodedEvent]
)
## [param error_code] is the server's error code, or [code]Code.NONE[/code]
## for a local failure (e.g. a handshake send that never reached the wire).
signal reconnection_failed(reason: String, error_code: int)
signal spectator_joined(info: SFTypesScript.SpectatorJoinedInfo)
signal spectator_join_failed(reason: String, error_code: int)
signal spectator_left(
	room_id: String,
	room_code: String,
	reason: int,
	current_spectators: Array[SFTypesScript.SpectatorInfo]
)
signal new_spectator_joined(
	spectator: SFTypesScript.SpectatorInfo,
	current_spectators: Array[SFTypesScript.SpectatorInfo],
	reason: int
)
signal spectator_disconnected(
	spectator_id: String, reason: int, current_spectators: Array[SFTypesScript.SpectatorInfo]
)
signal server_error(message: String, error_code: int)
## Relayed v3 signal, forwarded verbatim. Payload may be null or a future
## shape; check it before indexing. Empty generation marks a legacy plan.
signal signal_received(from_player: String, generation: String, signal_payload: Variant)
signal new_peer(peer_id: String, you_initiate: bool)
## Latest v3 plan wins. A relay plan with no peers resets the mesh floor.
signal session_plan(plan: SFSessionTypesScript.SessionPlanInfo)
signal peer_transport_status(peer_id: String, transport: int, connected: bool)
## Graceful server-shutdown advisory (v3 only). Informational: the structured
## close that follows stays authoritative; the client never acts on it.
## [code]retry_after_secs[/code] is -1 when the server sent no hint.
signal going_away(deadline_ms: int, retry_after_secs: int)
## Exact delivery-accountability report (v3 only). Informational.
signal delivery_report(report: SFSessionTypesScript.DeliveryReportInfo)
## Terminal response for any room operation (v3 only), surfaced verbatim.
signal room_operation_result(result: SFSessionTypesScript.RoomOperationResultInfo)
## Matching response to [method promote_to_mesh] for the current room.
## [code]SessionPromoted[/code] carries [code]data.generation[/code].
## [code]OperationFailed[/code] carries [code]data.reason[/code] and may
## carry [code]data.error_code[/code]. [signal session_plan] directs routing.
signal mesh_promotion_result(result: SFSessionTypesScript.RoomOperationResultInfo)

const SFEventsScript = preload("res://addons/signal_fish/protocol/sf_events.gd")
const SFErrorCodesScript = preload("res://addons/signal_fish/protocol/sf_error_codes.gd")
const SFLogScript = preload("res://addons/signal_fish/protocol/sf_log.gd")
const SFMessagesScript = preload("res://addons/signal_fish/protocol/sf_messages.gd")
const SFBinaryGameDataScript = preload("res://addons/signal_fish/protocol/sf_binary_game_data.gd")
const SFGameDataFormatScript = preload("res://addons/signal_fish/protocol/sf_game_data_format.gd")
const SFDiagnosticsScript = preload("res://addons/signal_fish/protocol/sf_diagnostics.gd")
const SFTransportScript = preload("res://addons/signal_fish/transport/sf_transport.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFWebSocketTransportScript = preload(
	"res://addons/signal_fish/transport/sf_websocket_transport.gd"
)
const SignalFishConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")

## Auto-reconnect backoff (PLAN §4.7): full jitter is deterministic-hostile in
## tests, so the RNG stays internal and the jitter fraction small.
const RECONNECT_BASE_DELAY_SEC := 0.5
const RECONNECT_BACKOFF_FACTOR := 2.0
const RECONNECT_MAX_DELAY_SEC := 15.0
const RECONNECT_JITTER_FRACTION := 0.25

## Redaction-list bound for rotating secrets (issue #274): a hostile relay
## cycling fresh reconnection tokens per baseline must not grow the list
## without a bound. Per-baseline tokens rotate under the cap, evicting the
## oldest; pinned secrets are bounded by the same cap and evict oldest-first,
## so the live credential (re-pinned on every dial) stays redacted (issue #335).
const MAX_REMEMBERED_SECRETS := 16

## Upstream `CloseReason::Kicked`: a kick removes the reconnection record, so
## the episode is over and retrying can never rejoin.
const CLOSE_CODE_KICKED := 4007

## Request this capability through [member SignalFishConfig.requested_capabilities]
## to enable [method send_game_data_binary_to] on compatible servers.
const ADDRESSED_BINARY_GAME_DATA_CAPABILITY := "addressed_binary_game_data"

## Request this capability through [member SignalFishConfig.requested_capabilities]
## to enable [method promote_to_mesh] on compatible servers.
const ROOM_OPERATION_IDS_CAPABILITY := "room_operation_ids"

## Compact game-data frames on v3 servers that offer them. The client requests
## this capability by default; see [member SignalFishConfig.compact_game_data].
const COMPACT_GAME_DATA_CAPABILITY := "compact_game_data"

const _PLAYER_ROOM_STATES: Array[SessionState] = [
	SessionState.IN_ROOM_WAITING,
	SessionState.IN_ROOM_LOBBY,
	SessionState.IN_ROOM_FINALIZED,
]

## Active transport adapter. Tests may inject an [code]SFTransport[/code]
## before [method connect_to_server]; otherwise the client builds an
## [code]SFWebSocketTransport[/code].
var transport: SFTransportScript = null

var _config: SignalFishConfigScript = null
var _secrets: PackedStringArray = PackedStringArray()
var _pinned_secrets := 0
var _player_epochs: Dictionary = {}
var _player_reconnects: Dictionary = {}
var _departed_player_epochs: Dictionary = {}
# Credentials for the in-flight reconnect dial (sent on transport open instead
# of Authenticate). Empty auth_token = the next open authenticates normally.
var _reconnect_player_id := ""
var _reconnect_room_id := ""
var _reconnect_auth_token := ""
# Once-per-dial guard for the directed Reconnect handshake: a duplicate
# `Authenticated` server event must never resend the handshake.
var _reconnect_handshake_sent := false
# Once-per-dial guard for `Authenticated` itself: a duplicate event on any
# dial (issue #24) must not re-emit `authenticated` or re-set session state.
var _authenticated_seen := false
# Once-per-dial guard for `Reconnected`: a duplicate event on any dial
# (issue #71) must not re-emit the baseline or replay `missed_events`.
var _reconnected_seen := false
# Once-per-dial guard for `ProtocolInfo`: duplicates must not re-reconcile
# the game-data format or re-emit (issue #82).
var _protocol_info_seen := false
# Stable per-dial fact recorded while the dial credentials are still live;
# handlers consult this, not the credential state `authentication_error` clears.
var _reconnect_dial := false
# Last URL a dial was attempted against. Reconnect/auto-reconnect dials reuse
# it so a session opened with an explicit connect_to_server override rejoins
# the same endpoint; it falls back to config.endpoint_url when never set.
var _last_dial_url := ""
# Retained last-baseline identity for opt-in auto-reconnect (upstream
# client_core.rs AutoReconnectContext: player baselines store, spectator and
# tokenless baselines clear). Survives disconnects; never serialized.
var _context_player_id := ""
var _context_room_id := ""
var _context_auth_token := ""
var _auto_reconnect_enabled := false
var _auto_reconnect_attempts := 0
var _reconnect_timer_running := false
var _reconnect_delay_remaining := 0.0
var _user_close_requested := false
var _reconnect_rng := RandomNumberGenerator.new()
# Dead-link detection (PLAN §4.7, issue #91): delta-accumulated heartbeat.
# A silent link produces no FIN/RST on NAT rebinding or radio loss, so
# without a pong deadline the client sits CONNECTED forever and
# auto-reconnect can never engage.
var _heartbeat_elapsed := 0.0
var _awaiting_pong := false
var _pong_elapsed := 0.0
# True only while the last beat's send was accepted; a refused beat keeps
# retrying each interval while the same pong deadline runs (issue #128).
var _beat_in_flight := false
## Set by [method _reset_heartbeat], cleared at the top of [method _process]:
## a window reset mid-frame (during the poll) charges no part of that frame's
## delta, so a refocus frame cannot kill a window it just opened.
var _heartbeat_reset_this_frame := false
# Effective negotiated game-data format. UNKNOWN = follow the configured
# preference; the server may downgrade an unsupported preference to JSON at
# Authenticate (an `Error{UnsupportedGameDataFormat}` event and/or an absence
# from `ProtocolInfo.game_data_formats`), and binary sends/receives must
# follow the effective format, not the request.
var _effective_game_data_format: int = SFTypesScript.GameDataEncoding.UNKNOWN
# Protocol version the server negotiated (v3+ only; 0 = v2 or not yet seen).
# Gates the v3-only opaque wire shapes (rkyv/protobuf) on the version the
# server actually picked, not the one the config requested.
var _negotiated_protocol_version := 0
var _addressed_binary_requested := false
var _room_operation_ids_requested := false
var _room_operation_ids_negotiated := false
var _room_operation_sequence := 0
var _pending_mesh_promotion_id := ""
var _dispatching_mesh_promotion_result := false
# Latest authoritative session plan. Sends gated on it mirror the rust
# client's ensure_v3 + SessionPlanUnavailable + stale-generation refusals:
# the server relays signals verbatim but refuses generation-less frames at
# parse time (server v0.10.0 required `Signal.generation`), so a stale or
# absent plan generation would only ever surface as a distant generic error
# while the peer waits for a signal that never arrives (issue #330).
var _session_plan_seen := false
var _session_plan_generation := ""
var _session_plan_is_relay := false
## A deferred flush of a per-tick batch is queued.
var _tick_flush_queued := false
## The transport refused held game data with ERR_BUSY: [method poll] tries
## again.
var _game_data_retry := false


func configure(config: SignalFishConfigScript) -> Error:
	if config == null:
		_emit_protocol_error("configure requires a SignalFishConfig")
		return ERR_INVALID_PARAMETER
	if (
		_connection_state
		in [ConnectionState.CONNECTING, ConnectionState.CONNECTED, ConnectionState.CLOSING]
	):
		_emit_protocol_error("cannot reconfigure while a connection is active")
		return ERR_BUSY
	var problem := config.validation_error()
	if not problem.is_empty():
		_emit_protocol_error("invalid config: %s" % problem)
		return ERR_INVALID_DATA
	_config = config
	_secrets = PackedStringArray()
	_pinned_secrets = 0
	_effective_game_data_format = SFTypesScript.GameDataEncoding.UNKNOWN
	_negotiated_protocol_version = 0
	_remember_secret(config.credential, true)
	# Retained reconnect identities may outlive configure() (it is allowed
	# whenever no connection is active); keep them on the redaction list.
	_remember_secret(_reconnect_auth_token, true)
	_remember_secret(_context_auth_token, true)
	return OK


func connect_to_server(url := "") -> Error:
	if _config == null:
		_emit_protocol_error("connect_to_server requires configure() first")
		return ERR_UNCONFIGURED
	if (
		_connection_state
		in [ConnectionState.CONNECTING, ConnectionState.CONNECTED, ConnectionState.CLOSING]
	):
		_emit_protocol_error("connect_to_server called while a connection is active")
		return ERR_BUSY
	var target := url
	if target.is_empty():
		target = _config.endpoint_url
	# A fresh dial starts a normal Authenticate session, never a stale
	# reconnect handshake.
	_clear_reconnect_credentials()
	return _open_transport(target)


## Opens a fresh transport, authenticates, and then rejoins the room with a
## [code]Reconnect[/code] handshake (player_id + room_id + the server-issued
## auth_token) once [code]Authenticated[/code] arrives. This mirrors the
## upstream Rust client, which re-authenticates on every reconnection round
## because enforcing servers reject any pre-auth message
## (`client_core.rs` @ `fdab2e83`; server `websocket/connection.rs`
## @ `eaae1ca3`). The dial target is the URL the most recent dial targeted
## (an explicit [method connect_to_server] override, else
## [member SignalFishConfig.endpoint_url]); reconfiguring does not retarget a
## retained reconnection identity because tokens are endpoint-bound. On
## [code]Reconnected[/code] the full room state is restored and
## [signal reconnected] fires with the decoded [code]missed_events[/code] for
## the consumer to replay. [signal connected] fires on reconnect dials;
## [signal authenticated] does not (re-authentication is internal, so a
## join-on-auth handler cannot race the handshake). The dial's credentials
## become the retained auto-reconnect identity (issue #73): a rotated token
## replaces a stale one, so a later retry never reuses the old credential.
## Backoff-driven retries need the client in the scene tree so
## [code]_process[/code] runs.
func reconnect(player_id: String, room_id: String, auth_token: String) -> Error:
	if _config == null:
		_emit_protocol_error("reconnect requires configure() first")
		return ERR_UNCONFIGURED
	if (
		_connection_state
		in [ConnectionState.CONNECTING, ConnectionState.CONNECTED, ConnectionState.CLOSING]
	):
		_emit_protocol_error("reconnect called while a connection is active")
		return ERR_BUSY
	if player_id.is_empty() or room_id.is_empty() or auth_token.is_empty():
		_emit_protocol_error("reconnect requires player_id, room_id, and auth_token")
		return ERR_INVALID_PARAMETER
	# Same gate the builders apply (issue #151): a non-UUID identity would be
	# refused by the server's serde parse, so fail fast with the parameter
	# error instead of mid-dial.
	if not SFTypeUtils.is_canonical_uuid_text(player_id):
		_emit_protocol_error("reconnect player_id must be a lowercase hyphenated UUID")
		return ERR_INVALID_PARAMETER
	if not SFTypeUtils.is_canonical_uuid_text(room_id):
		_emit_protocol_error("reconnect room_id must be a lowercase hyphenated UUID")
		return ERR_INVALID_PARAMETER
	var target := _last_dial_url
	if target.is_empty():
		target = _config.endpoint_url
	if target.is_empty():
		_emit_protocol_error(
			"reconnect requires a configured endpoint_url or a previous connect_to_server url"
		)
		return ERR_INVALID_PARAMETER
	# A manual dial carries the freshest known identity: capture it (and its
	# secret) so auto-reconnect never re-arms with a stale token (issue #73).
	_capture_reconnect_context(player_id, room_id, auth_token)
	_reconnect_player_id = player_id
	_reconnect_room_id = room_id
	_reconnect_auth_token = auth_token
	return _open_transport(target)


## Enables opt-in automatic reconnection after an abnormal termination: a
## non-user-initiated close, or a transport failure (including failed dials,
## even ones you initiate). Uses the freshest reconnection identity (the last
## server-issued token, or a later manual [method reconnect] dial's
## credentials); a clean [method close], a terminal reconnection error, or a
## `4007` (kicked) close stops it. When the retry budget is exhausted, a final
## [signal connection_failed] ("auto-reconnect exhausted") is emitted, the
## retained token is dropped, and retrying stops until a fresh baseline
## re-establishes a session. Off by default.
func set_auto_reconnect(enabled: bool) -> void:
	_auto_reconnect_enabled = enabled
	if not enabled:
		_cancel_auto_reconnect()


## Drives the transport. Called from [code]_process[/code] when
## [member SignalFishConfig.auto_poll] is on; call manually otherwise.
func poll() -> void:
	if transport == null:
		return
	transport.poll()
	# The poll can make room in the transport for held game data.
	if _game_data_retry and _connection_state == ConnectionState.CONNECTED:
		flush_game_data()


func close(code := 1000, reason := "") -> Error:
	# A deliberate close stops any pending auto-reconnect, marks the resulting
	# transport close as clean, and drops the retained reconnection identity:
	# nothing after a user close may silently rejoin a room.
	_reconnect_timer_running = false
	_reconnect_delay_remaining = 0.0
	_user_close_requested = true
	_capture_reconnect_context("", "", "")
	match _connection_state:
		ConnectionState.CONNECTING:
			_connection_state = ConnectionState.CLOSING
			_reset_heartbeat()
			transport.close(code, reason)
			return OK
		ConnectionState.CONNECTED:
			var open_transport := transport
			flush_game_data()
			if transport != open_transport:
				# A failed flush ended the session, so it is closed already.
				return OK
			_connection_state = ConnectionState.CLOSING
			_reset_heartbeat()
			transport.close(code, reason)
			return OK
		_:
			return OK


func get_buffered_amount() -> int:
	if transport == null:
		return 0
	return transport.get_buffered_amount()


func join_room(params: JoinRoomParams) -> Error:
	var guard := _guard_session_send("join_room")
	if guard != OK:
		return guard
	# Join passwords are secrets like tokens: redact them from any log line.
	_remember_secret(params.password, true)
	var max_players: Variant = null
	if params.max_players > 0:
		max_players = params.max_players
	var envelope := SFMessagesScript.join_room(
		params.game_name,
		params.player_name,
		_optional_string(params.room_code),
		max_players,
		params.supports_authority,
		params.relay_transport,
		_optional_string(params.password),
		params.join_only
	)
	return _send_envelope(envelope, "join_room")


func leave_room() -> Error:
	var guard := _guard_player_send("leave_room")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.leave_room(), "leave_room")


func send_game_data(data: Variant) -> Error:
	var guard := _guard_player_send("send_game_data")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.game_data(data), "send_game_data")


## Broadcasts opaque game data using the negotiated binary format.
## [param delivery_class] is an [enum SFSessionTypes.DeliveryClass] value.
## LATEST (with its u32 [param key]) and VOLATILE need
## [method has_compact_game_data], else [code]ERR_UNAVAILABLE[/code].
## [param flush] sends a held batch at once, with this message
## ([member SignalFishConfig.game_data_batching]). When the transport is
## busy, this send then returns [code]ERR_BUSY[/code] and the batch waits.
func send_game_data_binary(
	bytes: PackedByteArray,
	delivery_class: int = SFSessionTypesScript.DeliveryClass.RELIABLE,
	key := 0,
	flush := false
) -> Error:
	return _send_binary_game_data(bytes, "send_game_data_binary", "", delivery_class, key, flush)


## Sends opaque bytes to a current seated peer with the same binary format
## and negotiated addressed capability. The server validates the seat.
## Returns [code]ERR_UNAVAILABLE[/code] without negotiation and [code]ERR_BUSY[/code]
## while negotiation is pending or transport capacity is unavailable.
func send_game_data_binary_to(
	recipient_uuid: String, bytes: PackedByteArray, flush := false
) -> Error:
	if not SFTypeUtils.is_canonical_uuid_text(recipient_uuid) or recipient_uuid == _player_id:
		_emit_protocol_error("send_game_data_binary_to requires another player's UUID")
		return ERR_INVALID_PARAMETER
	return _send_binary_game_data(bytes, "send_game_data_binary_to", recipient_uuid, 0, 0, flush)


## Sends the binary game data that batching holds
## ([member SignalFishConfig.game_data_batching]). Any other send also
## flushes it first, so the wire keeps the call order. When the transport is
## busy, the messages stay held and this returns [code]ERR_BUSY[/code]. The
## client then tries again at the next poll, tick or flush.
func flush_game_data() -> Error:
	return _flush_held("flush_game_data")


func _send_binary_game_data(
	bytes: PackedByteArray,
	action: String,
	recipient: String,
	delivery_class: int,
	key: int,
	flush: bool
) -> Error:
	var guard := _guard_player_send(action)
	if guard != OK:
		return guard
	var class_known := delivery_class in [0, 1, 2]
	if bytes.is_empty() or not class_known or key < 0 or key > SFSessionTypesScript.U32_MAX:
		_emit_protocol_error("%s requires non-empty bytes, a class and a u32 key" % action)
		return ERR_INVALID_PARAMETER
	if (_addressed_binary_requested or _compact.requested) and not _protocol_info_seen:
		return ERR_BUSY
	if delivery_class != SFSessionTypesScript.DeliveryClass.RELIABLE and not _compact.negotiated:
		_emit_protocol_error("%s: latest and volatile need compact_game_data" % action)
		return ERR_UNAVAILABLE
	if not recipient.is_empty():
		if not has_addressed_binary_game_data():
			return ERR_UNAVAILABLE
		if not _session_state in _PLAYER_ROOM_STATES:
			_emit_protocol_error("%s requires a seated room member" % action)
			return ERR_UNAUTHORIZED
	return _send_binary_frame(bytes, action, recipient, delivery_class, key, flush)


func _send_binary_frame(
	bytes: PackedByteArray,
	action: String,
	recipient: String,
	delivery_class: int,
	key: int,
	flush: bool
) -> Error:
	var format := _negotiated_game_data_format()
	var format_error := SFBinaryGameDataScript.send_format_error(
		action, format, _negotiated_protocol_version
	)
	if not format_error.is_empty():
		_emit_protocol_error(format_error)
		return ERR_UNAVAILABLE
	if _over_outbound_buffer_cap(action):
		return ERR_BUSY
	if not _compact.negotiated:
		var recipient_bytes := recipient.replace("-", "").hex_decode()
		var frame := SFBinaryGameDataScript.encode(
			bytes, recipient_bytes, _addressed_binary_negotiated
		)
		return _send_compact_item({"frame": frame}, action)
	var sent_on := transport
	var step := _compact.queue(bytes, format, delivery_class, key, recipient)
	while step.has("flush_first"):
		# This send cannot join the held batch, so the batch goes first. A busy
		# transport refuses this send, as without batching.
		var flushed := _flush_held(action)
		if flushed == ERR_BUSY or transport != sent_on:
			return flushed if flushed != OK else ERR_UNCONFIGURED
		step = _compact.queue(bytes, format, delivery_class, key, recipient)
	if not step.has("held"):
		return _send_compact_item(step, action)
	var result := OK
	if flush or step["due"]:
		result = _flush_held(action)
		if result == ERR_BUSY and flush:
			_compact.drop_last_held()  # A send that must not wait is refused.
		elif result == ERR_BUSY:
			result = OK  # The batch holds this send for the retry.
	if transport == sent_on and _compact.holds_tick_batch() and not _tick_flush_queued:
		# The end of this engine step: the engine runs deferred calls after
		# the physics step and after the process step.
		_tick_flush_queued = true
		call_deferred("_end_game_data_tick")
	return result


func _send_compact_item(item: Dictionary, action: String) -> Error:
	var reasons := PackedStringArray()
	var error := _transmit(item, action, reasons)
	if error == ERR_BUSY and item.get("stream", false):
		# The client does not hold this send, so its stream body never
		# reaches the wire.
		_compact.codecs.force_stream_reset()
	for reason: String in reasons:
		_emit_protocol_error(reason)
	return error


## Sends one framed item. Appends the error to report to [param reasons],
## except for OK and ERR_BUSY. A stream body that fails resets the stream.
func _transmit(item: Dictionary, action: String, reasons: PackedStringArray) -> Error:
	if item.has("warning"):
		SFLogScript.warn("%s: %s; sent without a codec" % [action, item["warning"]], _secrets)
	if item.has("error"):
		reasons.append("%s: %s" % [action, item["error"]])
		return ERR_UNAVAILABLE
	var frame: PackedByteArray = item["frame"]
	var error := ERR_INVALID_DATA
	if frame.size() > _config.max_outbound_frame_bytes:
		reasons.append(
			(
				"%s: %d bytes exceeds outbound cap %d"
				% [action, frame.size(), _config.max_outbound_frame_bytes]
			)
		)
	else:
		error = transport.send_binary(frame)
		if error != OK and error != ERR_BUSY:
			reasons.append("%s send failed: %s" % [action, error_string(error)])
	if error != OK and error != ERR_BUSY and item.get("stream", false):
		# The stream body never reached the wire.
		_compact.codecs.force_stream_reset()
	return error


## Sends the held game data in order. A message stays held until the
## transport takes its frame or the message fails. When the transport is
## busy, the rest stays held for a retry, and this returns ERR_BUSY: a busy
## `zstd_stream` frame goes again as it is. Each failed message is reported
## with a count. Returns OK, ERR_BUSY, or the error of the last failed send.
func _flush_held(action: String) -> Error:
	var sent_on := transport
	var result := OK
	var dropped := {}
	var items: Array[Dictionary] = []
	while true:
		if items.is_empty():
			if _compact.batch.is_empty():
				break
			if transport == null:
				result = ERR_UNCONFIGURED
				break
			# Frame the held messages only for a transport that can take
			# them: a stream body must reach the wire.
			items = _compact.held_frames()
		var item: Dictionary = items.pop_front()
		var reasons := PackedStringArray()
		var error := _transmit(item, action, reasons)
		if transport != sent_on:
			# The send ended the session, and the held messages with it.
			for reason: String in reasons:
				_emit_protocol_error(reason)
			result = error if error != OK else ERR_UNCONFIGURED
			break
		if error == ERR_BUSY:
			items.push_front(item)
			_compact.hold_busy(items)
			result = ERR_BUSY
			break
		var count: int = item["count"]
		_compact.release_held(count)
		if error != OK:
			result = error
			for reason: String in reasons:
				var earlier: int = dropped.get(reason, 0)
				dropped[reason] = earlier + count
	_game_data_retry = result == ERR_BUSY
	for reason: String in dropped:
		_emit_protocol_error("%s; held game-data messages dropped: %d" % [reason, dropped[reason]])
	return result


func _end_game_data_tick() -> void:
	_tick_flush_queued = false
	if _connection_state == ConnectionState.CONNECTED:
		flush_game_data()


func set_ready() -> Error:
	var guard := _guard_player_send("set_ready")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.player_ready(), "set_ready")


## Explicitly finalizes the lobby with its current members (upstream
## `StartGame`). The server accepts it only when every current player is ready
## and the sender may start (authority-designated rooms restrict it to the
## authority); failures surface through [signal server_error] with
## [code]GameStartNotReady[/code] / [code]GameStartForbidden[/code].
func start_game() -> Error:
	var guard := _guard_player_send("start_game")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.start_game(), "start_game")


func request_authority(become_authority: bool) -> Error:
	var guard := _guard_player_send("request_authority")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.authority_request(become_authority), "request_authority")


func provide_connection_info(info: SFTypesScript.ConnectionInfo) -> Error:
	var guard := _guard_player_send("provide_connection_info")
	if guard != OK:
		return guard
	if info == null:
		_emit_protocol_error("provide_connection_info requires a ConnectionInfo")
		return ERR_INVALID_PARAMETER
	return _send_envelope(
		SFMessagesScript.provide_connection_info(info.to_dict()), "provide_connection_info"
	)


func ping() -> Error:
	var guard := _guard_session_send("ping")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.ping(), "ping")


func join_as_spectator(
	game_name: String, room_code: String, spectator_name: String, password := ""
) -> Error:
	var guard := _guard_session_send("join_as_spectator")
	if guard != OK:
		return guard
	_remember_secret(password, true)
	return _send_envelope(
		SFMessagesScript.join_as_spectator(
			game_name, room_code, spectator_name, _optional_string(password)
		),
		"join_as_spectator"
	)


func leave_spectator() -> Error:
	var guard := _guard_session_send("leave_spectator")
	if guard != OK:
		return guard
	return _send_envelope(SFMessagesScript.leave_spectator(), "leave_spectator")


## Relay one opaque WebRTC signal to [param to_peer] (protocol v3). Refused
## locally — with nothing on the wire — unless the connection negotiated v3,
## a [signal session_plan] has arrived, and [param generation] equals that
## plan's generation ("" only on legacy plans whose own generation is ""):
## the pinned server (v0.9.1+) requires `generation` at parse time, so an
## off-plan signal would be dropped server-side with only a generic error
## while the peer waits (issue #330, rust-client parity). [param
## signal_payload] is forwarded verbatim.
func send_signal(to_peer: String, generation: String, signal_payload: Variant) -> Error:
	var guard := _guard_player_send("send_signal")
	if guard != OK:
		return guard
	if _refuse_pre_v3("send_signal"):
		return ERR_UNAVAILABLE
	if not _session_plan_seen:
		_emit_protocol_error("send_signal requires a session plan; none seen on this connection")
		return ERR_UNAVAILABLE
	if generation != _session_plan_generation:
		_emit_protocol_error("send_signal generation must match the latest session_plan generation")
		return ERR_INVALID_PARAMETER
	return _send_envelope(
		SFMessagesScript.peer_signal(to_peer, generation, signal_payload), "send_signal"
	)


## Report the current data-path transport state (protocol v3; informational).
## Refused locally before a v3 negotiation for the same reason as
## [method send_signal]. [param transport_kind] takes a
## [enum SFSessionTypes.TransportKind] value.
func send_transport_status(transport_kind: int, is_up: bool) -> Error:
	var guard := _guard_player_send("send_transport_status")
	if guard != OK:
		return guard
	if _refuse_pre_v3("send_transport_status"):
		return ERR_UNAVAILABLE
	return _send_envelope(
		SFMessagesScript.transport_status(transport_kind, is_up), "send_transport_status"
	)


## Request a Mesh + WebRTC plan over the current connection (protocol v3).
## Requires negotiated [constant ROOM_OPERATION_IDS_CAPABILITY] and a finalized
## player room with a live relay plan. Returns OK when the transport accepts
## the request, or ERR_BUSY if another promotion is pending or the send is
## blocked. Subscribe to [signal mesh_promotion_result] for the server result.
## Leaving or replacing the room or closing the connection discards the pending request.
func promote_to_mesh() -> Error:
	if (
		_connection_state != ConnectionState.CONNECTED
		or transport == null
		or _session_state != SessionState.IN_ROOM_FINALIZED
		or not _room_operation_ids_negotiated
		or not _session_plan_is_relay
	):
		return ERR_UNAVAILABLE
	if not _pending_mesh_promotion_id.is_empty():
		return ERR_BUSY
	# Encode a client-lifetime sequence into the custom UUID fields. Keep the
	# sequence across room and socket resets so old terminal results cannot match.
	_room_operation_sequence += 1
	var operation_id := (
		"%08x-%04x-8000-8000-%012x"
		% [
			_room_operation_sequence >> 48,
			(_room_operation_sequence >> 32) & 0xffff,
			_room_operation_sequence & 0xffffffff,
		]
	)
	_pending_mesh_promotion_id = operation_id
	var error := _send_envelope(
		SFMessagesScript.promote_to_mesh(operation_id), "promote_to_mesh", false
	)
	if error != OK and _pending_mesh_promotion_id == operation_id:
		_pending_mesh_promotion_id = ""
	return error


func _refuse_pre_v3(action: String) -> bool:
	if _negotiated_protocol_version >= 3:
		return false
	if _negotiated_protocol_version == 0:
		_emit_protocol_error("%s requires protocol version 3; no v3 negotiation seen" % action)
	else:
		_emit_protocol_error(
			(
				"%s requires protocol version 3; this connection negotiates v%d"
				% [action, _negotiated_protocol_version]
			)
		)
	return true


func _process(delta: float) -> void:
	# Snapshot at frame start: a retry armed by this frame's poll or tick
	# spends its backoff from the next frame on, never on this same delta.
	var countdown_armed := _reconnect_timer_running
	# Only a reset that lands mid-frame (during the poll below) may charge no
	# part of this delta; resets from earlier frames are real window time.
	_heartbeat_reset_this_frame = false
	# Poll first: a web refocus frame carries the whole hidden duration as one
	# delta, and buffered link progress (auth, pong, close completion) must
	# drain before the watchdog judges liveness (issue #341).
	if _config != null and _config.auto_poll:
		poll()
	if _compact.tick_batch(delta) and _connection_state == ConnectionState.CONNECTED:
		flush_game_data()
	_compact.codecs.tick(delta)
	_send_codec_resyncs()
	_tick_heartbeat(delta)
	if countdown_armed and _reconnect_timer_running:
		_reconnect_delay_remaining -= delta
		if _reconnect_delay_remaining <= 0.0:
			_reconnect_timer_running = false
			_start_auto_reconnect()


func _tick_heartbeat(delta: float) -> void:
	if _config == null or _heartbeat_reset_this_frame:
		return
	if _connection_state in [ConnectionState.CONNECTING, ConnectionState.CLOSING]:
		# A dial or close handshake that never completes strands the client in
		# a state where every recovery entry refuses with ERR_BUSY (issues
		# #341, #126): silence past the pong deadline fails the link.
		_heartbeat_elapsed += delta
		if _heartbeat_elapsed >= _config.pong_timeout_sec:
			var window := "dial" if _connection_state == ConnectionState.CONNECTING else "close"
			_on_transport_failed("heartbeat %s timeout" % window)
		return
	if _connection_state != ConnectionState.CONNECTED:
		_reset_heartbeat()
		return
	var waiting_for_room := (
		_reconnect_handshake_sent and not _reconnected_seen and not _reconnect_auth_token.is_empty()
	)
	if not is_authenticated() or waiting_for_room:
		# Pong proves link liveness, not completion of the room handshake (#385).
		_heartbeat_elapsed += delta
		if _heartbeat_elapsed >= _config.pong_timeout_sec:
			var window := "reconnect" if waiting_for_room else "auth"
			_on_transport_failed("heartbeat %s timeout" % window)
		return
	# The deadlines above send nothing, so unlike the ping cycle they run
	# with the heartbeat off (issues #121, #126, #346); the beat is opt-in.
	if _config.heartbeat_interval_sec <= 0.0:
		_reset_heartbeat()
		return
	if _awaiting_pong:
		_pong_elapsed += delta
		if _pong_elapsed >= _config.pong_timeout_sec:
			_on_transport_failed("heartbeat pong timeout")
			return
		if _beat_in_flight:
			return
	# A refused beat falls through and retries after a full interval (a
	# per-frame retry would spam protocol_error on a congested link) while
	# the pong deadline it armed keeps running (issue #128).
	_heartbeat_elapsed += delta
	if _heartbeat_elapsed < _config.heartbeat_interval_sec:
		return
	_heartbeat_elapsed = 0.0
	if not _awaiting_pong:
		_awaiting_pong = true
		_pong_elapsed = 0.0
	_beat_in_flight = ping() == OK


func _reset_heartbeat() -> void:
	_heartbeat_reset_this_frame = true
	_heartbeat_elapsed = 0.0
	_awaiting_pong = false
	_pong_elapsed = 0.0
	_beat_in_flight = false


func _exit_tree() -> void:
	close()


class JoinRoomParams:
	extends RefCounted
	## Parameters for [method SignalFishClient.join_room]; see each field's omission value.

	var game_name: String = ""
	var player_name: String = ""
	var room_code: String = ""
	var max_players: int = 0
	var supports_authority: Variant = null
	var relay_transport: Variant = null
	## Set true with a room code to refuse a missing room (#509). Null omits it.
	var join_only: Variant = null
	## Empty omits the password; a value seals new rooms and must match existing rooms.
	var password: String = ""


## Returns a non-empty error message when connecting to [param url] would hit
## a browser mixed-content block. Static and pure so tests can drive it.
static func insecure_scheme_error(url: String, is_web_platform: bool, secure_page: bool) -> String:
	var lower_url := url.to_lower()
	if not (lower_url.begins_with("ws://") or lower_url.begins_with("wss://")):
		return "invalid WebSocket URL scheme; expected ws:// or wss://"
	if is_web_platform and secure_page and lower_url.begins_with("ws://"):
		return "ws:// is blocked from secure pages (mixed content); use wss://"
	return ""


func _open_transport(target: String) -> Error:
	var scheme_error := insecure_scheme_error(target, _is_web_platform(), _is_secure_page())
	if not scheme_error.is_empty():
		# A refused dial never starts, so any pending reconnect handshake
		# credentials are dropped here instead of lingering in memory until
		# the next dial overwrites them.
		_clear_reconnect_credentials()
		_emit_protocol_error(scheme_error)
		return ERR_INVALID_PARAMETER
	if _reconnect_auth_token.is_empty():
		_cancel_auto_reconnect()
	_last_dial_url = target
	_user_close_requested = false
	_reconnect_handshake_sent = false
	_authenticated_seen = false
	_reconnected_seen = false
	_protocol_info_seen = false
	_reconnect_dial = not _reconnect_auth_token.is_empty()
	_effective_game_data_format = SFTypesScript.GameDataEncoding.UNKNOWN
	_negotiated_protocol_version = 0
	_addressed_binary_requested = false
	_addressed_binary_negotiated = false
	_compact.reset()
	_compact.configure(_config)
	_room_operation_ids_requested = false
	_room_operation_ids_negotiated = false
	# Reconnect dials keep their budget until a room baseline arrives.
	_reconnect_timer_running = false
	_reset_session()
	_connection_state = ConnectionState.CONNECTING
	if transport == null:
		transport = _make_transport()
	_wire_transport_signals()
	var error: Error = transport.connect_to_url(target)
	if error != OK:
		return error
	return OK


func _make_transport() -> SFTransportScript:
	return SFWebSocketTransportScript.new()


func _wire_transport_signals() -> void:
	transport.opened.connect(_on_transport_opened)
	transport.packet_received.connect(_on_transport_packet)
	transport.closed.connect(_on_transport_closed)
	transport.failed.connect(_on_transport_failed)
	if transport.get("max_packets_per_poll") != null:
		transport.set("max_packets_per_poll", _config.max_inbound_packets_per_poll)
	# Never below Godot's default, so a small cap still drops with protocol_error (#605).
	if transport.get("inbound_buffer_bytes") != null:
		var engine_floor := SFWebSocketTransportScript.ENGINE_INBOUND_BUFFER_BYTES
		transport.set("inbound_buffer_bytes", maxi(_config.max_inbound_frame_bytes, engine_floor))


func _on_transport_opened() -> void:
	# A connected handler can end the session before authentication (#73).
	if (
		_connection_state
		in [ConnectionState.CLOSING, ConnectionState.CLOSED, ConnectionState.FAILED]
	):
		return
	_connection_state = ConnectionState.CONNECTED
	_session_state = SessionState.AUTHENTICATING
	# Separate budgets: the dial window measures from the dial (issue #341),
	# and the AUTHENTICATING window measures from this open, so a slow dial
	# cannot eat the silence deadline that follows it.
	_reset_heartbeat()
	connected.emit()
	if _connection_state != ConnectionState.CONNECTED:
		return
	var opened_transport := transport
	var error: Error = _send_authenticate()
	if (
		error != OK
		and transport == opened_transport
		and _connection_state == ConnectionState.CONNECTED
		and not _defer_handshake_close()
	):
		# A refused auth needs a terminal event unless its handler redialed (#73).
		_on_transport_failed("authenticate send failed")


func _send_reconnect() -> Error:
	var envelope := SFMessagesScript.reconnect(
		_reconnect_player_id, _reconnect_room_id, _reconnect_auth_token
	)
	return _send_envelope(envelope, "reconnect")


func _fail_reconnect_handshake(failed_transport: SFTransportScript) -> void:
	# Keep closing handshakes for terminal metadata; resolve other refusals (#482).
	if transport == failed_transport or transport == null:
		_clear_reconnect_credentials()
	reconnection_failed.emit("reconnect handshake send failed", SFErrorCodesScript.Code.NONE)
	if transport == failed_transport and not _defer_handshake_close():
		_terminate_reconnection_attempt()


func _defer_handshake_close() -> bool:
	if transport == null or _connection_state != ConnectionState.CONNECTED:
		return false
	if transport.get_ready_state() not in [WebSocketPeer.STATE_CLOSING, WebSocketPeer.STATE_CLOSED]:
		return false
	_connection_state = ConnectionState.CLOSING
	_reset_heartbeat()
	return true


func _send_authenticate() -> Error:
	# The credential rides this dial; keep it on the redaction list and at
	# the newest pin so bounded eviction cannot age it out (issue #335).
	_remember_secret(_config.credential, true)
	_touch_pinned_secret(_config.credential)
	var protocol_version: Variant = null
	if _config.protocol_version > 0:
		protocol_version = _config.protocol_version
	var requested_capabilities := SFCompactGameDataScript.requested_tokens(_config)
	_addressed_binary_requested = ADDRESSED_BINARY_GAME_DATA_CAPABILITY in requested_capabilities
	_room_operation_ids_requested = ROOM_OPERATION_IDS_CAPABILITY in requested_capabilities
	var envelope := SFMessagesScript.authenticate(
		_config.app_id,
		_optional_string(_config.sdk_version),
		_optional_string(_config.platform),
		_optional_string(_config.game_data_format),
		protocol_version,
		_string_list_or_null(_config.supported_transports),
		_string_list_or_null(_config.supported_topologies),
		_string_list_or_null(requested_capabilities),
		_optional_string(_config.credential),
		SFCompactGameDataScript.requested_codec_ids(requested_capabilities)
	)
	var sent_on := transport
	var error := _send_envelope(envelope, "authenticate")
	if transport == sent_on:  # A handler may have redialed during the send.
		_compact.requested = error == OK and COMPACT_GAME_DATA_CAPABILITY in requested_capabilities
	return error


func _string_list_or_null(values: PackedStringArray) -> Variant:
	if values.is_empty():
		return null
	return Array(values)


func _on_transport_packet(payload: PackedByteArray, is_text: bool) -> void:
	if (
		_connection_state == ConnectionState.CLOSING
		and transport != null
		and transport.get_ready_state() == WebSocketPeer.STATE_CLOSED
	):
		_reset_heartbeat()
	if payload.size() > _config.max_inbound_frame_bytes:
		_emit_protocol_error(
			(
				"inbound frame of %d bytes exceeds cap %d; dropped"
				% [payload.size(), _config.max_inbound_frame_bytes]
			)
		)
		return
	if not is_text:
		_handle_binary_frame(payload)
	else:
		var event: SFTypesScript.DecodedEvent = SFEventsScript.decode_text(
			payload.get_string_from_utf8()
		)
		_handle_event(event)
	_send_codec_resyncs()


## Sends the [code]GameDataCodecResync[/code] requests of stream recoveries.
func _send_codec_resyncs() -> void:
	var index := _compact.codecs.take_resync()
	while index >= 0 and _connection_state == ConnectionState.CONNECTED:
		_send_envelope(SFMessagesScript.game_data_codec_resync(index), "game_data_codec_resync")
		index = _compact.codecs.take_resync()


func _handle_binary_frame(payload: PackedByteArray) -> void:
	if _connection_state != ConnectionState.CONNECTED:
		# As on the text path, late data during close must stay silent.
		return
	if _compact.requested and not _protocol_info_seen:
		_emit_protocol_error("binary frame before ProtocolInfo settled compact_game_data; dropped")
		return
	var allow_addressed := _addressed_binary_negotiated and _session_state in _PLAYER_ROOM_STATES
	var format := _negotiated_game_data_format()
	var decode_msgpack := _config.decode_msgpack_payloads
	var frame := (
		_compact.decode(payload, format, allow_addressed, decode_msgpack)
		if _compact.negotiated
		else SFBinaryGameDataScript.decode(payload, format, allow_addressed, decode_msgpack)
	)
	if not frame["ok"]:
		var frame_error: String = frame["error"]
		_emit_protocol_error(frame_error)
		return
	var from_player: String = frame["from_player"]
	var frame_encoding: int = frame["encoding"]
	var messages: Array = frame.get("messages", [frame])
	for message: Dictionary in messages:
		# A handler can end the session in the middle of a batch.
		if _connection_state != ConnectionState.CONNECTED:
			return
		var message_error: String = message.get("error", "")
		if not message_error.is_empty():
			_emit_protocol_error(message_error)
		elif message.has("value"):
			game_data_received.emit(from_player, message["value"])
		else:
			if message.has("warning"):
				_emit_protocol_error(str(message["warning"]))
			var payload_bytes: PackedByteArray = message["payload"]
			game_data_binary_received.emit(from_player, frame_encoding, payload_bytes)


func _negotiated_game_data_format() -> int:
	if _config == null:
		return SFTypesScript.GameDataEncoding.UNKNOWN
	return SFGameDataFormatScript.negotiated(_config.game_data_format, _effective_game_data_format)


func _reconcile_game_data_format(supported_formats: Array[int]) -> void:
	var reason := SFGameDataFormatScript.downgrade_reason(
		_config.game_data_format, supported_formats
	)
	if not reason.is_empty():
		_downgrade_game_data_format(reason)


func _downgrade_game_data_format(reason: String) -> void:
	if _effective_game_data_format == SFTypesScript.GameDataEncoding.JSON:
		return
	_effective_game_data_format = SFTypesScript.GameDataEncoding.JSON
	# A compact connection addresses data in every format.
	_addressed_binary_negotiated = _addressed_binary_negotiated and _compact.negotiated
	# WARN keeps this send-blocking fallback visible at the default log level (#146).
	SFLogScript.warn("%s; falling back to json" % reason, _secrets)


func _on_transport_closed(code: int, reason: String) -> void:
	var user_close := _user_close_requested
	_user_close_requested = false
	_connection_state = ConnectionState.CLOSED
	_reset_session()
	_teardown_transport()
	# Issue #282: the close reason is relay-controlled wire text, so the
	# log line redacts secrets first, then renders it bounded and
	# single-line; the signal keeps the raw value.
	SFLogScript.info(
		(
			"transport closed (code %d): %s"
			% [code, SFDiagnosticsScript.render_key(SFLogScript.redact(reason, _secrets))]
		),
		_secrets
	)
	var kicked := code == CLOSE_CODE_KICKED
	if kicked:
		# Cancel before the emit so a consumer redialing from the handler
		# captures a fresh retained identity (issue #73 contract), like the
		# terminal-ReconnectionFailed path. A kick removes the reconnection
		# record server-side, so the old identity must not survive the emit.
		_cancel_auto_reconnect()
	disconnected.emit(code, reason)
	if not kicked and _auto_reconnect_enabled and not user_close:
		_schedule_auto_reconnect()


func _on_transport_failed(error: String) -> void:
	var user_close := _user_close_requested
	_user_close_requested = false
	_connection_state = ConnectionState.FAILED
	_reset_session()
	_teardown_transport()
	SFLogScript.info(
		"transport failed: %s" % SFDiagnosticsScript.render_failure(error, _secrets), _secrets
	)
	connection_failed.emit(error)
	if _auto_reconnect_enabled and not user_close:
		_schedule_auto_reconnect()


func _handle_event(event: SFTypesScript.DecodedEvent) -> void:
	if _connection_state != ConnectionState.CONNECTED:
		# While CLOSING the client keeps polling to read the close frame, so
		# late packets can still arrive. Applying them is moot and dangerous:
		# a late baseline would resurrect the room state (and re-capture the
		# reconnection identity) that the user's close just cleared.
		return
	var compact_error := _compact.lifecycle_error(event, _protocol_info_seen)
	if not compact_error.is_empty():
		_emit_protocol_error(compact_error)
		return
	match event.signal_name:
		&"protocol_error":
			var message: String = event.args[0]
			_emit_protocol_error(message)
		&"authenticated":
			# Once-per-dial: a duplicate `Authenticated` on any dial is
			# hostile-server input (issue #24) and must stay fully silent —
			# no second `authenticated` emission and no session-state reset.
			if not _authenticated_seen:
				_authenticated_seen = true
				if _reconnect_dial:
					# Keep authenticated silent on reconnect dials: a join-on-auth
					# handler could race the directed handshake (issue #82).
					if (
						not _reconnect_handshake_sent
						and not _reconnect_auth_token.is_empty()
						and _connection_state == ConnectionState.CONNECTED
					):
						_session_state = SessionState.AUTHENTICATED
						_reset_heartbeat()
						_reconnect_handshake_sent = true
						var reconnect_transport := transport
						if _send_reconnect() != OK:
							_fail_reconnect_handshake(reconnect_transport)
				else:
					_session_state = SessionState.AUTHENTICATED
					authenticated.emit(event.args[0], event.args[1], event.args[2])
		&"protocol_info":
			if not _protocol_info_seen:
				_protocol_info_seen = true
				var info: SFTypesScript.ProtocolInfo = event.args[0]
				_negotiated_protocol_version = info.protocol_version
				_compact.apply_protocol_info(info)
				_reconcile_game_data_format(info.game_data_formats)
				# The opaque wire shapes are v3-only (server issue #627): a
				# v2 negotiation has no sender attribution, so an opaque
				# request falls back to JSON like any unsupported preference.
				var reason := SFGameDataFormatScript.version_downgrade_reason(
					_negotiated_game_data_format(), info.protocol_version
				)
				if not reason.is_empty():
					_downgrade_game_data_format(reason)
				_addressed_binary_negotiated = (
					_addressed_binary_requested
					and info.protocol_version >= 3
					and (
						SFBinaryGameDataScript.supports_encoding(_negotiated_game_data_format())
						or _compact.negotiated
					)
					and ADDRESSED_BINARY_GAME_DATA_CAPABILITY in info.capabilities
				)
				_room_operation_ids_negotiated = (
					_room_operation_ids_requested
					and info.protocol_version >= 3
					and ROOM_OPERATION_IDS_CAPABILITY in info.capabilities
				)
				protocol_info.emit(info)
		&"authentication_error":
			_session_state = SessionState.UNAUTHENTICATED
			# The silence deadline measures from the error (issue #346).
			_reset_heartbeat()
			# A failed authentication kills any pending reconnect handshake;
			# room state dies with the session too (issue #342).
			_clear_reconnect_credentials()
			_clear_room_state()
			authentication_error.emit(event.args[0], event.args[1])
		&"room_joined":
			# A baseline before an authenticated session forges in-room state
			# (#100, #340): loud refusal (#108 posture). Gated on the live
			# session, not a dial latch: an AuthenticationError keeps it armed.
			if not is_authenticated():
				_emit_protocol_error("RoomJoined before an authenticated session on this dial")
				return
			# Every RoomJoined replaces the baseline, including duplicates (#107).
			var info: SFTypesScript.RoomJoinedInfo = event.args[0]
			_reset_room_plan()
			_apply_room_info(info)
			_session_state = _session_state_for_lobby(_lobby_state)
			_auto_reconnect_attempts = 0
			room_joined.emit(info)
		&"room_join_failed":
			room_join_failed.emit(event.args[0], event.args[1])
		&"room_left":
			# Off-flow RoomLeft must preserve the retained rejoin identity (#106).
			if _session_state in _PLAYER_ROOM_STATES:
				_clear_room_state()
				# Leaving ends the identity used for automatic rejoin.
				_capture_reconnect_context("", "", "")
				_session_state = SessionState.AUTHENTICATED
			room_left.emit()
		&"player_joined":
			var player: SFTypesScript.PlayerInfo = event.args[0]
			_compact.apply_player_joined(player)
			_player_reconnects.erase(player.id)
			_upsert_player(player)
			_remember_player_epoch(player.id, player.raw.get("epoch"))
			player_joined.emit(player)
		&"player_left":
			var player_id: String = event.args[0]
			var data: Dictionary = event.raw.get("data", {})
			_compact.apply_player_left(data)
			var epoch: Variant = data.get("epoch")
			if SFTypeUtils.is_integral_number(epoch) and epoch < _get_player_epoch(player_id):
				return
			_compact.codecs.remove(player_id)
			_remember_player_departure(player_id)
			_remove_player(player_id)
			_player_epochs.erase(player_id)
			_player_reconnects.erase(player_id)
			player_left.emit(player_id)
		&"player_reconnected":
			var data: Dictionary = event.raw.get("data", {})
			var player_id: String = event.args[0]
			if not _apply_player_reconnect(player_id, data):
				return
			_compact.apply_player_reconnected(data)
			_remember_player_epoch(player_id, data.get("epoch"))
			player_reconnected.emit(event.args[0])
		&"game_data_received":
			game_data_received.emit(event.args[0], event.args[1])
		&"game_data_binary_received":
			game_data_binary_received.emit(event.args[0], event.args[1], event.args[2])
		&"authority_changed":
			var authority_player: String = event.args[0]
			_apply_player_flags("is_authority", PackedStringArray([authority_player]))
			authority_changed.emit(authority_player, event.args[1])
		&"authority_response":
			authority_response.emit(event.args[0], event.args[1], event.args[2])
		&"lobby_state_changed":
			# Require a room baseline to preserve pre-auth send guards (#100).
			# Lobby updates preserve the spectator role.
			if not _room_id.is_empty():
				_lobby_state = event.args[0]
				var ready_players: PackedStringArray = event.args[1]
				_apply_player_flags("is_ready", ready_players)
				if _session_state != SessionState.SPECTATING:
					_session_state = _session_state_for_lobby(_lobby_state)
			lobby_state_changed.emit(event.args[0], event.args[1], event.args[2])
		&"game_starting":
			if (
				not _room_id.is_empty()
				and (
					_session_state in _PLAYER_ROOM_STATES
					or _session_state == SessionState.SPECTATING
				)
			):
				_lobby_state = SFTypesScript.LobbyState.FINALIZED
				if _session_state != SessionState.SPECTATING:
					_session_state = SessionState.IN_ROOM_FINALIZED
			game_starting.emit(event.args[0])
		&"pong":
			_awaiting_pong = false
			_pong_elapsed = 0.0
			_beat_in_flight = false
			pong.emit()
		&"signal_received":
			signal_received.emit(event.args[0], event.args[1], event.args[2])
		&"new_peer":
			new_peer.emit(event.args[0], event.args[1])
		&"session_plan":
			# A plan is room-scoped (issue #120): like the mesh, a plan landing
			# before any room baseline is off-contract server input and must
			# not arm the send gate.
			if not _room_id.is_empty():
				var plan: SFSessionTypesScript.SessionPlanInfo = event.args[0]
				_session_plan_seen = true
				_session_plan_generation = plan.generation
				_session_plan_is_relay = (
					plan.topology == SFSessionTypesScript.Topology.RELAY
					and plan.transport == SFSessionTypesScript.TransportKind.RELAY
				)
			session_plan.emit(event.args[0])
		&"peer_transport_status":
			peer_transport_status.emit(event.args[0], event.args[1], event.args[2])
		&"going_away":
			going_away.emit(event.args[0], event.args[1])
		&"delivery_report":
			var report: SFSessionTypesScript.DeliveryReportInfo = event.args[0]
			_compact.apply_delivery_report(report)
			delivery_report.emit(report)
		&"room_operation_result":
			var result: SFSessionTypesScript.RoomOperationResultInfo = event.args[0]
			_handle_room_operation_result(result)
		&"reconnected":
			# Duplicates would replay game events twice (#71, #24).
			# Only a directed reconnect handshake permits this baseline (#82).
			if _reconnected_seen:
				return
			if not _reconnect_handshake_sent or not is_authenticated():
				# No handshake on this dial, or the session already died
				# (issue #340): stays loud, not silently dropped (issue #108).
				_emit_protocol_error(
					"Reconnected without an authenticated reconnect handshake on this dial"
				)
				return
			_reconnected_seen = true
			_reset_heartbeat()
			var info: SFTypesScript.RoomJoinedInfo = event.args[0]
			# Replayed plans stay informational; sends require a fresh live plan.
			_reset_room_plan()
			_apply_room_info(info)
			_session_state = _session_state_for_lobby(_lobby_state)
			_clear_reconnect_credentials()
			_auto_reconnect_attempts = 0
			reconnected.emit(info, event.args[1])
		&"reconnection_failed":
			_clear_reconnect_credentials()
			if (
				event.args[1]
				in [
					SFErrorCodesScript.Code.RECONNECTION_TOKEN_INVALID,
					SFErrorCodesScript.Code.RECONNECTION_EXPIRED,
				]
			):
				_cancel_auto_reconnect()
			reconnection_failed.emit(event.args[0], event.args[1])
			_terminate_reconnection_attempt()
		&"spectator_joined":
			# Mirrors the room_joined refusal (issue #340).
			if not is_authenticated():
				_emit_protocol_error("SpectatorJoined before an authenticated session on this dial")
				return
			# Mirror of `room_joined`: no duplicate latch; every
			# SpectatorJoined is an authoritative baseline (issue #107).
			var info: SFTypesScript.SpectatorJoinedInfo = event.args[0]
			_reset_room_plan()
			_apply_spectator_info(info)
			_session_state = SessionState.SPECTATING
			spectator_joined.emit(info)
		&"spectator_join_failed":
			spectator_join_failed.emit(event.args[0], event.args[1])
		&"spectator_left":
			# Spectator-flow-scoped (issue #106): a `SpectatorLeft` for a
			# session that is not spectating is off-contract and must stay
			# informational — mirrors the `room_left` guard.
			if _session_state == SessionState.SPECTATING:
				_clear_room_state()
				# Mirrors room_left: a voluntary exit ends any retained identity.
				_capture_reconnect_context("", "", "")
				_session_state = SessionState.AUTHENTICATED
			spectator_left.emit(event.args[0], event.args[1], event.args[2], event.args[3])
		&"new_spectator_joined":
			var spectator: SFTypesScript.SpectatorInfo = event.args[0]
			_compact.codecs.upsert(spectator.raw)
			_upsert_spectator(spectator)
			new_spectator_joined.emit(spectator, event.args[1], event.args[2])
		&"spectator_disconnected":
			var spectator_id: String = event.args[0]
			_compact.codecs.remove(spectator_id)
			_remove_spectator(spectator_id)
			spectator_disconnected.emit(spectator_id, event.args[1], event.args[2])
		&"game_data_codec_resync_requested":
			var by: int = event.args[0]
			_compact.codecs.resync_requested(by)
		&"server_error":
			# The server ends the stream at each refused codec frame.
			_compact.codecs.server_error()
			# On a codec connection the error notes a frame withheld from
			# this client, not a refused format (server #2057).
			if (
				event.args[1] == SFErrorCodesScript.Code.UNSUPPORTED_GAME_DATA_FORMAT
				and not _compact.codecs.negotiated()
			):
				_downgrade_game_data_format("server rejected the requested game_data_format")
			server_error.emit(event.args[0], event.args[1])
		_:
			_emit_protocol_error("client has no handler for decoded event %s" % event.type_name)


func _handle_room_operation_result(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
	var operation_id := result.operation_id
	var promotion: SFSessionTypesScript.RoomOperationResultInfo = null
	if (
		not _dispatching_mesh_promotion_result
		and operation_id == _pending_mesh_promotion_id
		and result.result_type in ["SessionPromoted", "OperationFailed"]
	):
		_dispatching_mesh_promotion_result = true
		promotion = SFSessionTypesScript.make_room_operation_result(result.to_dict())
	room_operation_result.emit(result)
	# Generic listeners may retire the room, or scoped listeners may submit a new request.
	if (
		promotion != null
		and operation_id == _pending_mesh_promotion_id
		and is_connected_to_server()
	):
		_dispatching_mesh_promotion_result = false
		_pending_mesh_promotion_id = ""
		mesh_promotion_result.emit(promotion)


func _guard_player_send(action: String) -> Error:
	var guard := _guard_session_send(action)
	if guard == OK and _session_state == SessionState.SPECTATING:
		_emit_protocol_error("%s is unavailable while spectating" % action)
		return ERR_UNAUTHORIZED
	return guard


func _guard_session_send(action: String) -> Error:
	if _session_state in [SessionState.UNAUTHENTICATED, SessionState.AUTHENTICATING]:
		_emit_protocol_error("%s requires an authenticated session" % action)
		return ERR_UNAUTHORIZED
	if transport == null or _connection_state != ConnectionState.CONNECTED:
		_emit_protocol_error("%s requires a connected transport" % action)
		return ERR_UNCONFIGURED
	return OK


func _send_envelope(envelope: Dictionary, action: String, report_pressure := true) -> Error:
	if not SFMessagesScript.is_valid_message(envelope):
		_emit_protocol_error("%s: %s" % [action, SFMessagesScript.validation_error(envelope)])
		return ERR_INVALID_DATA
	if transport == null:
		# A synchronous terminal event (close/failure) can tear the session
		# down mid-dispatch, e.g. from a `connected` signal handler.
		_emit_protocol_error("%s requires a connected transport" % action)
		return ERR_UNCONFIGURED
	var sent_on := transport
	var flushed := flush_game_data()
	if transport != sent_on:
		# A failed flush ended the session before this message.
		_emit_protocol_error("%s requires a connected transport" % action)
		return ERR_UNCONFIGURED
	if flushed == ERR_BUSY:
		return ERR_BUSY  # Held game data goes first, so the wire keeps the call order.
	if _over_outbound_buffer_cap(action, report_pressure):
		return ERR_BUSY
	# Reject unrepresentable nested Variants before sending an empty frame.
	var wire := SFMessagesScript.encode(envelope)
	if wire.is_empty():
		_emit_protocol_error("%s: payload is not losslessly JSON-representable" % action)
		return ERR_INVALID_DATA
	var frame_bytes := wire.to_utf8_buffer().size()
	if frame_bytes > _config.max_outbound_frame_bytes:
		_emit_protocol_error(
			(
				"%s: frame %d bytes exceeds outbound cap %d"
				% [action, frame_bytes, _config.max_outbound_frame_bytes]
			)
		)
		return ERR_INVALID_DATA
	return _report_send_error(transport.send_text(wire), action)


func _over_outbound_buffer_cap(action: String, report_pressure := true) -> bool:
	var buffered: int = transport.get_buffered_amount()
	if buffered <= _config.max_buffered_bytes:
		return false
	if report_pressure:
		_emit_protocol_error(
			(
				"transport backpressure: %d buffered bytes exceeds cap %d; %s dropped"
				% [buffered, _config.max_buffered_bytes, action]
			)
		)
	return true


func _report_send_error(error: Error, action: String) -> Error:
	if error != OK and error != ERR_BUSY:
		_emit_protocol_error("%s send failed: %s" % [action, error_string(error)])
	return error


func _apply_room_info(info: SFTypesScript.RoomJoinedInfo) -> void:
	_room_id = info.room_id
	_room_code = info.room_code
	_player_id = info.player_id
	_lobby_state = info.lobby_state
	_supports_authority = info.supports_authority
	# Keep later roster changes out of previously emitted payloads.
	_players = info.current_players.duplicate()
	_bound_roster(_players, "current_players")
	_player_epochs.clear()
	_player_reconnects.clear()
	_departed_player_epochs.clear()
	for player: SFTypesScript.PlayerInfo in _players:
		_remember_player_epoch(player.id, player.raw.get("epoch"))
	_compact.apply_snapshot(_players)
	_spectators = info.current_spectators.duplicate()
	_bound_roster(_spectators, "current_spectators")
	# Every listed member counts, also one past the roster cap.
	_compact.enter_room(info.player_id, info.current_players, info.current_spectators)
	# Rust client_core.rs replaces reconnect identity on every baseline.
	_capture_reconnect_context(info.player_id, info.room_id, info.reconnection_token)


func _apply_spectator_info(info: SFTypesScript.SpectatorJoinedInfo) -> void:
	_player_id = ""
	_supports_authority = false
	_room_id = info.room_id
	_room_code = info.room_code
	_lobby_state = info.lobby_state
	_players = info.current_players.duplicate()
	_bound_roster(_players, "current_players")
	_player_epochs.clear()
	_player_reconnects.clear()
	_departed_player_epochs.clear()
	for player: SFTypesScript.PlayerInfo in _players:
		_remember_player_epoch(player.id, player.raw.get("epoch"))
	_compact.apply_snapshot(_players)
	_spectators = info.current_spectators.duplicate()
	_bound_roster(_spectators, "current_spectators")
	# Every listed member counts, also one past the roster cap.
	_compact.enter_room(info.spectator_id, info.current_players, info.current_spectators)
	# The protocol has no spectator reconnect: drop any retained identity.
	_capture_reconnect_context("", "", "")


func _clear_room_state() -> void:
	_room_id = ""
	_room_code = ""
	_player_id = ""
	_lobby_state = SFTypesScript.LobbyState.UNKNOWN
	_supports_authority = false
	_players = []
	_player_epochs.clear()
	_player_reconnects.clear()
	_departed_player_epochs.clear()
	_spectators = []
	_compact.clear_room()
	_reset_room_plan()


func _reset_room_plan() -> void:
	_session_plan_seen = false
	_session_plan_generation = ""
	_session_plan_is_relay = false
	_pending_mesh_promotion_id = ""
	_dispatching_mesh_promotion_result = false


func _bound_roster(roster: Array, label: String) -> void:
	# Duplicate ids would strand roster entries after a leave (#92, #273).
	var seen := {}
	var write := 0
	for index: int in roster.size():
		var id: String = roster[index].id
		if seen.has(id):
			continue
		seen[id] = true
		if write != index:
			roster[write] = roster[index]
		write += 1
	if write < roster.size():
		_emit_protocol_error(
			(
				"%s contains duplicate ids; kept the first occurrence, dropped %d"
				% [label, roster.size() - write]
			)
		)
		roster.resize(write)
	if roster.size() <= SFTypeUtils.MAX_TRACKED_PEERS:
		return
	var dropped: int = roster.size() - SFTypeUtils.MAX_TRACKED_PEERS
	roster.resize(SFTypeUtils.MAX_TRACKED_PEERS)
	_emit_protocol_error(
		"%s exceeds %d entries; dropped %d" % [label, SFTypeUtils.MAX_TRACKED_PEERS, dropped]
	)


func _apply_player_reconnect(player_id: String, data: Dictionary) -> bool:
	var has_metadata: bool = data.get("player") != null
	if _room_id.is_empty():
		return not has_metadata
	var epoch := SFTypeUtils.int_or_zero(data["epoch"]) if data.get("epoch") != null else -1
	var departed_epoch: int = _departed_player_epochs.get(player_id, -1)
	if epoch != -1 and epoch <= maxi(_get_player_epoch(player_id), departed_epoch):
		return false
	if (
		_player_reconnects.has(player_id)
		and (epoch == -1 or _player_reconnects[player_id] == epoch)
	):
		return false
	if has_metadata:
		var metadata: Dictionary = data["player"]
		_upsert_player(SFTypesScript.make_player_info(metadata))
	for current: SFTypesScript.PlayerInfo in _players:
		if current.id == player_id:
			_player_reconnects[player_id] = epoch
			return true
	return not has_metadata


func _remember_player_departure(player_id: String) -> void:
	var epoch := _get_player_epoch(player_id)
	if epoch < 0:
		return
	var previous: int = _departed_player_epochs.get(player_id, -1)
	if epoch <= previous:
		return
	if (
		not _departed_player_epochs.has(player_id)
		and _departed_player_epochs.size() >= SFTypeUtils.MAX_TRACKED_PEERS
	):
		_departed_player_epochs.erase(_departed_player_epochs.keys()[0])
	_departed_player_epochs[player_id] = epoch


func _get_player_epoch(player_id: String) -> int:
	return _player_epochs.get(player_id, -1)


func _remember_player_epoch(player_id: String, value: Variant) -> void:
	for player: SFTypesScript.PlayerInfo in _players:
		if player.id != player_id:
			continue
		if SFTypeUtils.is_integral_number(value) and value >= 0 and value <= 4294967295:
			var numeric_epoch: float = value
			_player_epochs[player_id] = maxi(_get_player_epoch(player_id), int(numeric_epoch))
		else:
			_player_epochs.erase(player_id)
		return


func _upsert_player(player: SFTypesScript.PlayerInfo) -> void:
	for index: int in _players.size():
		if _players[index].id == player.id:
			_players[index] = player
			return
	if _players.size() >= SFTypeUtils.MAX_TRACKED_PEERS:
		_emit_protocol_error(
			"player roster is at cap %d; PlayerJoined not tracked" % SFTypeUtils.MAX_TRACKED_PEERS
		)
		return
	_players.append(player)


func _remove_player(player_id: String) -> void:
	for index: int in _players.size():
		if _players[index].id == player_id:
			_players.remove_at(index)
			return


func _apply_player_flags(field: String, player_ids: PackedStringArray) -> void:
	var selected := {}
	for player_id: String in player_ids:
		selected[player_id] = true
	for index: int in _players.size():
		var player: SFTypesScript.PlayerInfo = _players[index]
		var flag: bool = selected.has(player.id)
		if player.get(field) == flag:
			continue
		var raw: Dictionary = player.raw.duplicate(true)
		raw[field] = flag
		_players[index] = SFTypesScript.PlayerInfo.new(raw)


func _upsert_spectator(spectator: SFTypesScript.SpectatorInfo) -> void:
	for index: int in _spectators.size():
		if _spectators[index].id == spectator.id:
			_spectators[index] = spectator
			return
	if _spectators.size() >= SFTypeUtils.MAX_TRACKED_PEERS:
		_emit_protocol_error(
			(
				"spectator roster is at cap %d; NewSpectatorJoined not tracked"
				% SFTypeUtils.MAX_TRACKED_PEERS
			)
		)
		return
	_spectators.append(spectator)


func _remove_spectator(spectator_id: String) -> void:
	for index: int in _spectators.size():
		if _spectators[index].id == spectator_id:
			_spectators.remove_at(index)
			return


func _session_state_for_lobby(lobby_state: int) -> SessionState:
	match lobby_state:
		SFTypesScript.LobbyState.LOBBY:
			return SessionState.IN_ROOM_LOBBY
		SFTypesScript.LobbyState.FINALIZED:
			return SessionState.IN_ROOM_FINALIZED
		_:
			return SessionState.IN_ROOM_WAITING


func _reset_session() -> void:
	# Synchronous redials must not inherit prior heartbeat deadlines (#121, #341).
	_reset_heartbeat()
	_session_state = SessionState.UNAUTHENTICATED
	_clear_room_state()


func _capture_reconnect_context(player_id: String, room_id: String, auth_token: String) -> void:
	if auth_token.is_empty():
		_context_player_id = ""
		_context_room_id = ""
		_context_auth_token = ""
		return
	_context_player_id = player_id
	_context_room_id = room_id
	_context_auth_token = auth_token
	_remember_secret(auth_token)


func _clear_reconnect_credentials() -> void:
	_reconnect_player_id = ""
	_reconnect_room_id = ""
	_reconnect_auth_token = ""


func _schedule_auto_reconnect() -> void:
	if _reconnect_timer_running:
		# Already armed (e.g. a consumer's handler redial failed and
		# scheduled first): one termination cascade arms exactly one retry.
		return
	if _user_close_requested:
		# A synchronous consumer close wins over retry scheduling (issue #73).
		return
	if (
		_connection_state
		in [
			ConnectionState.CONNECTING,
			ConnectionState.CONNECTED,
			ConnectionState.CLOSING,
		]
	):
		# A handler may have started a new dial during the close cascade.
		return
	if _context_auth_token.is_empty():
		return
	if _auto_reconnect_attempts >= _config.reconnect_max_attempts:
		connection_failed.emit(
			"auto-reconnect exhausted after %d attempt(s)" % _auto_reconnect_attempts
		)
		if _connection_state == ConnectionState.CONNECTING:
			# Emission is synchronous; do not erase a handler's fresh identity.
			return
		_context_player_id = ""
		_context_room_id = ""
		_context_auth_token = ""
		return
	_auto_reconnect_attempts += 1
	var raw_delay: float = (
		RECONNECT_BASE_DELAY_SEC * pow(RECONNECT_BACKOFF_FACTOR, _auto_reconnect_attempts - 1)
	)
	_reconnect_delay_remaining = (
		minf(raw_delay, RECONNECT_MAX_DELAY_SEC)
		* (1.0 + _reconnect_rng.randf() * RECONNECT_JITTER_FRACTION)
	)
	_reconnect_timer_running = true
	SFLogScript.info(
		(
			"auto-reconnect attempt %d/%d in %.2fs"
			% [_auto_reconnect_attempts, _config.reconnect_max_attempts, _reconnect_delay_remaining]
		),
		_secrets
	)


func _start_auto_reconnect() -> void:
	if _context_auth_token.is_empty():
		return
	if (
		_connection_state
		in [ConnectionState.CONNECTING, ConnectionState.CONNECTED, ConnectionState.CLOSING]
	):
		return
	var error: Error = reconnect(_context_player_id, _context_room_id, _context_auth_token)
	if error == OK:
		return
	# A rejected dial still consumes the attempt; schedule the next one.
	# _schedule_auto_reconnect deduplicates a transport-failure cascade.
	_schedule_auto_reconnect()


func _cancel_auto_reconnect() -> void:
	_reconnect_timer_running = false
	_reconnect_delay_remaining = 0.0
	_auto_reconnect_attempts = 0
	_context_player_id = ""
	_context_room_id = ""
	_context_auth_token = ""


func _terminate_reconnection_attempt() -> void:
	if _connection_state != ConnectionState.CONNECTED:
		return
	_connection_state = ConnectionState.CLOSED
	_reset_session()
	_teardown_transport()
	disconnected.emit(-1, "reconnection failed")
	if _auto_reconnect_enabled:
		_schedule_auto_reconnect()


func _remember_secret(secret: String, pinned := false) -> void:
	if secret.is_empty() or _secrets.has(secret):
		return
	if pinned:
		_secrets.insert(_pinned_secrets, secret)
		_pinned_secrets += 1
		if _pinned_secrets > MAX_REMEMBERED_SECRETS:
			# Distinct pins (rotated room passwords) are bounded like the
			# rotating half; pins in active use re-pin on every use, so
			# oldest-first eviction only ages out dead credentials
			# (issue #335).
			_secrets.remove_at(0)
			_pinned_secrets -= 1
		return
	_secrets.append(secret)
	if _secrets.size() > _pinned_secrets + MAX_REMEMBERED_SECRETS:
		_secrets.remove_at(_pinned_secrets)


## Moves an already-tracked pin to the newest pin slot: eviction is
## oldest-first, so a secret on its way onto the wire must never sit at the
## eviction end (issue #335).
func _touch_pinned_secret(secret: String) -> void:
	if secret.is_empty():
		return
	var index := _secrets.find(secret)
	if index == -1 or index >= _pinned_secrets:
		return
	_secrets.remove_at(index)
	_pinned_secrets -= 1
	_secrets.insert(_pinned_secrets, secret)
	_pinned_secrets += 1


func _teardown_transport() -> void:
	if transport != null:
		transport.opened.disconnect(_on_transport_opened)
		transport.packet_received.disconnect(_on_transport_packet)
		transport.closed.disconnect(_on_transport_closed)
		transport.failed.disconnect(_on_transport_failed)
		# Close after unwiring; reclamation may prevent handshake flushing (#24).
		transport.close(1000, "client teardown")
	transport = null


func _emit_protocol_error(message: String) -> void:
	SFLogScript.debug(message, _secrets)
	protocol_error.emit(message)


func _optional_string(value: String) -> Variant:
	if value.is_empty():
		return null
	return value


func _is_web_platform() -> bool:
	return OS.has_feature("web")


func _is_secure_page() -> bool:
	if not OS.has_feature("web"):
		return false
	var window: Variant = JavaScriptBridge.get_interface("window")
	if window == null:
		return false
	var location: Variant = window.location
	return str(location.protocol) == "https:"

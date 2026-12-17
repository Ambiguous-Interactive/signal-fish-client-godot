class_name SFEvents
extends RefCounted

## Maximum nesting depth for decoded envelopes, sourced from the shared
## protocol cap (SFTypeUtils.MAX_MESSAGE_DEPTH). Wire-reachable inputs are
## already bounded (the engine's JSON parser rejects overly deep documents,
## and nested Reconnected entries are rejected as non-replayable below); this
## cap is defense in depth for any future recursive message variant, matching
## the spirit of serde's 128-level recursion cap in the Rust client.
const MAX_MESSAGE_DEPTH := SFTypeUtils.MAX_MESSAGE_DEPTH

## Maximum number of Reconnected.missed_events entries decoded per envelope.
## Bounds decode work and the number of per-entry decoded objects against a
## hostile or misbehaving server; excess entries are dropped with a single
## protocol_error entry.
const MAX_MISSED_EVENTS := 256

const SFBinaryCodecScript = preload("res://addons/signal_fish/protocol/sf_binary_codec.gd")
const SFDiagnosticsScript = preload("res://addons/signal_fish/protocol/sf_diagnostics.gd")
const SFEnvelopeScript = preload("res://addons/signal_fish/protocol/sf_envelope.gd")
const SFErrorCodesScript = preload("res://addons/signal_fish/protocol/sf_error_codes.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")


static func decode_text(text: String) -> SFTypesScript.DecodedEvent:
	var decoded := SFEnvelopeScript.decode_text(text)
	if not decoded["ok"]:
		var error_text: String = decoded["error"]
		return _protocol_error(error_text)
	var decoded_envelope: Dictionary = decoded["envelope"]
	return decode_envelope(decoded_envelope)


static func decode_envelope(envelope: Dictionary, depth := 0) -> SFTypesScript.DecodedEvent:
	if depth > MAX_MESSAGE_DEPTH:
		return _protocol_error("message nesting exceeds depth %d" % MAX_MESSAGE_DEPTH, envelope)
	var decoded := SFEnvelopeScript.decode_envelope(envelope)
	if not decoded["ok"]:
		var error_text: String = decoded["error"]
		return _protocol_error(error_text, envelope)
	var type_name: String = envelope["type"]
	var data := SFEnvelopeScript.data_or_empty(envelope)
	match type_name:
		"Authenticated":
			return _decode_authenticated(type_name, data, envelope)
		"ProtocolInfo":
			var protocol_info_error := SFTypesScript.validate_protocol_info(data)
			if not protocol_info_error.is_empty():
				return _protocol_error(protocol_info_error, envelope)
			return _event(
				type_name, &"protocol_info", [SFTypesScript.make_protocol_info(data)], envelope
			)
		"AuthenticationError":
			if not _has_string(data, "error"):
				return _protocol_error("AuthenticationError requires error", envelope)
			var authentication_error_code_error := _validate_required_error_code(
				data, "AuthenticationError"
			)
			if not authentication_error_code_error.is_empty():
				return _protocol_error(authentication_error_code_error, envelope)
			return _event(
				type_name,
				&"authentication_error",
				[
					SFTypeUtils.string_or_empty(data["error"]),
					SFErrorCodesScript.from_string(data["error_code"])
				],
				envelope
			)
		"RoomJoined":
			return _decode_room_joined(type_name, data, envelope)
		"RoomJoinFailed":
			if not _has_string(data, "reason"):
				return _protocol_error("RoomJoinFailed requires reason", envelope)
			var room_join_error_code_error := _validate_optional_error_code(data, "RoomJoinFailed")
			if not room_join_error_code_error.is_empty():
				return _protocol_error(room_join_error_code_error, envelope)
			return _event(
				type_name,
				&"room_join_failed",
				[
					SFTypeUtils.string_or_empty(data["reason"]),
					SFErrorCodesScript.from_string(data.get("error_code"))
				],
				envelope
			)
		"RoomLeft":
			return _event(type_name, &"room_left", [], envelope)
		"PlayerJoined":
			if not _has_dict(data, "player"):
				return _protocol_error("PlayerJoined requires player", envelope)
			var player_error := SFTypesScript.validate_player_info(data["player"])
			if not player_error.is_empty():
				return _protocol_error(player_error, envelope)
			var player_data: Dictionary = data["player"]
			return _event(
				type_name, &"player_joined", [SFTypesScript.make_player_info(player_data)], envelope
			)
		"PlayerLeft":
			if not _has_string(data, "player_id"):
				return _protocol_error("PlayerLeft requires player_id", envelope)
			if not SFTypeUtils.is_canonical_uuid_text(data["player_id"]):
				return _protocol_error(
					"PlayerLeft player_id must be a lowercase hyphenated UUID", envelope
				)
			return _event(
				type_name,
				&"player_left",
				[SFTypeUtils.string_or_empty(data["player_id"])],
				envelope
			)
		"GameData":
			if not _has_string(data, "from_player") or not data.has("data"):
				return _protocol_error("GameData requires from_player and data", envelope)
			if not SFTypeUtils.is_canonical_uuid_text(data["from_player"]):
				return _protocol_error(
					"GameData from_player must be a lowercase hyphenated UUID", envelope
				)
			# The payload tree is consumer-facing passthrough: bound its
			# nesting and refuse non-finite numbers (issue #88).
			var game_data_payload_error := SFTypeUtils.passthrough_payload_error(data["data"])
			if not game_data_payload_error.is_empty():
				return _protocol_error(game_data_payload_error, envelope)
			return _event(
				type_name,
				&"game_data_received",
				[SFTypeUtils.string_or_empty(data["from_player"]), data["data"]],
				envelope
			)
		"GameDataBinary":
			return _decode_game_data_binary(type_name, data, envelope)
		"AuthorityChanged":
			if not data.has("authority_player") or not _has_bool(data, "you_are_authority"):
				return _protocol_error(
					"AuthorityChanged requires authority_player and you_are_authority", envelope
				)
			var authority_value: Variant = data["authority_player"]
			if authority_value != null and typeof(authority_value) != TYPE_STRING:
				return _protocol_error(
					"AuthorityChanged authority_player must be a string", envelope
				)
			# Wire null maps to the "" no-authority sentinel; a present value
			# must be canonical UUID text (upstream Option<PlayerId>,
			# issues #149/#151).
			if authority_value != null and not SFTypeUtils.is_canonical_uuid_text(authority_value):
				return _protocol_error(
					"AuthorityChanged authority_player must be a lowercase hyphenated UUID",
					envelope
				)
			var authority_player := SFTypeUtils.string_or_empty(authority_value)
			return _event(
				type_name,
				&"authority_changed",
				[authority_player, SFTypeUtils.bool_or_false(data["you_are_authority"])],
				envelope
			)
		"AuthorityResponse":
			if not _has_bool(data, "granted"):
				return _protocol_error("AuthorityResponse requires granted", envelope)
			if (
				data.has("reason")
				and data["reason"] != null
				and typeof(data["reason"]) != TYPE_STRING
			):
				return _protocol_error("AuthorityResponse reason must be a string", envelope)
			var authority_error_code_error := _validate_optional_error_code(
				data, "AuthorityResponse"
			)
			if not authority_error_code_error.is_empty():
				return _protocol_error(authority_error_code_error, envelope)
			return _event(
				type_name,
				&"authority_response",
				[
					SFTypeUtils.bool_or_false(data["granted"]),
					SFTypeUtils.string_or_empty(data.get("reason")),
					SFErrorCodesScript.from_string(data.get("error_code"))
				],
				envelope
			)
		"LobbyStateChanged":
			return _decode_lobby_state_changed(type_name, data, envelope)
		"GameStarting":
			if not data.has("peer_connections"):
				return _protocol_error("GameStarting requires peer_connections", envelope)
			var peer_connections_error := SFTypesScript.validate_peer_connections_array(
				data["peer_connections"]
			)
			if not peer_connections_error.is_empty():
				return _protocol_error(
					"GameStarting peer_connections: %s" % peer_connections_error, envelope
				)
			return _event(
				type_name,
				&"game_starting",
				[SFTypesScript.peer_connections_from_array(data["peer_connections"])],
				envelope
			)
		"Pong":
			return _event(type_name, &"pong", [], envelope)
		"Signal":
			return _decode_signal(type_name, data, envelope)
		"NewPeer":
			if not _has_string(data, "peer_id") or not _has_bool(data, "you_initiate"):
				return _protocol_error("NewPeer requires peer_id and you_initiate", envelope)
			if not SFTypeUtils.is_canonical_uuid_text(data["peer_id"]):
				return _protocol_error(
					"NewPeer peer_id must be a lowercase hyphenated UUID", envelope
				)
			return _event(
				type_name,
				&"new_peer",
				[
					SFTypeUtils.string_or_empty(data["peer_id"]),
					SFTypeUtils.bool_or_false(data["you_initiate"])
				],
				envelope
			)
		"SessionPlan":
			var session_plan_error := SFSessionTypesScript.validate_session_plan_info(data)
			if not session_plan_error.is_empty():
				return _protocol_error(session_plan_error, envelope)
			return _event(
				type_name,
				&"session_plan",
				[SFSessionTypesScript.make_session_plan_info(data)],
				envelope
			)
		"PeerTransportStatus":
			if not _has_string(data, "peer_id") or not _has_bool(data, "connected"):
				return _protocol_error(
					"PeerTransportStatus requires peer_id and connected", envelope
				)
			if not SFTypeUtils.is_canonical_uuid_text(data["peer_id"]):
				return _protocol_error(
					"PeerTransportStatus peer_id must be a lowercase hyphenated UUID", envelope
				)
			if (
				SFSessionTypesScript.transport_kind_from_string(data.get("transport", ""))
				== SFSessionTypesScript.TransportKind.UNKNOWN
			):
				return _protocol_error("PeerTransportStatus transport is unknown", envelope)
			return _event(
				type_name,
				&"peer_transport_status",
				[
					SFTypeUtils.string_or_empty(data["peer_id"]),
					SFSessionTypesScript.transport_kind_from_string(data["transport"]),
					SFTypeUtils.bool_or_false(data["connected"])
				],
				envelope
			)
		"GoingAway":
			return _decode_going_away(type_name, data, envelope)
		"DeliveryReport":
			var delivery_report_error := SFSessionTypesScript.validate_delivery_report(data)
			if not delivery_report_error.is_empty():
				return _protocol_error(delivery_report_error, envelope)
			return _event(
				type_name,
				&"delivery_report",
				[SFSessionTypesScript.make_delivery_report(data)],
				envelope
			)
		"RoomOperationResult":
			return _decode_room_operation_result(type_name, data, envelope)
		"GameDataCodecResyncRequested":
			var by: Variant = data.get("by")
			if not SFTypeUtils.is_integral_number(by) or by < 0 or by > SFTypesScript.U32_MAX:
				return _protocol_error("GameDataCodecResyncRequested requires u32 by", envelope)
			return _event(
				type_name,
				&"game_data_codec_resync_requested",
				[SFTypeUtils.int_or_zero(by)],
				envelope
			)
		"Reconnected":
			return _decode_reconnected(type_name, data, envelope, depth)
		"ReconnectionFailed":
			if not _has_string(data, "reason"):
				return _protocol_error("ReconnectionFailed requires reason", envelope)
			var reconnection_error_code_error := _validate_required_error_code(
				data, "ReconnectionFailed"
			)
			if not reconnection_error_code_error.is_empty():
				return _protocol_error(reconnection_error_code_error, envelope)
			return _event(
				type_name,
				&"reconnection_failed",
				[
					SFTypeUtils.string_or_empty(data["reason"]),
					SFErrorCodesScript.from_string(data["error_code"])
				],
				envelope
			)
		"PlayerReconnected":
			return _decode_player_reconnected(type_name, data, envelope)
		"SpectatorJoined":
			return _decode_spectator_joined(type_name, data, envelope)
		"SpectatorJoinFailed":
			if not _has_string(data, "reason"):
				return _protocol_error("SpectatorJoinFailed requires reason", envelope)
			var spectator_join_error_code_error := _validate_optional_error_code(
				data, "SpectatorJoinFailed"
			)
			if not spectator_join_error_code_error.is_empty():
				return _protocol_error(spectator_join_error_code_error, envelope)
			return _event(
				type_name,
				&"spectator_join_failed",
				[
					SFTypeUtils.string_or_empty(data["reason"]),
					SFErrorCodesScript.from_string(data.get("error_code"))
				],
				envelope
			)
		"SpectatorLeft":
			# room_id is an upstream Option<RoomId> UUID: present values must be
			# canonical UUID text; null means "not in a room" and decodes to ""
			# (issues #149/#151). room_code is free text.
			if data.has("room_id") and data["room_id"] != null:
				if typeof(data["room_id"]) != TYPE_STRING:
					return _protocol_error("SpectatorLeft room_id must be a string", envelope)
				if not SFTypeUtils.is_canonical_uuid_text(data["room_id"]):
					return _protocol_error(
						"SpectatorLeft room_id must be a lowercase hyphenated UUID", envelope
					)
			if (
				data.has("room_code")
				and data["room_code"] != null
				and typeof(data["room_code"]) != TYPE_STRING
			):
				return _protocol_error("SpectatorLeft room_code must be a string", envelope)
			var spectator_left_reason_error := SFTypesScript.validate_optional_spectator_reason(
				data, "reason", "SpectatorLeft"
			)
			if not spectator_left_reason_error.is_empty():
				return _protocol_error(spectator_left_reason_error, envelope)
			var spectator_left_error := SFTypesScript.validate_spectators_array(
				data.get("current_spectators", [])
			)
			if not spectator_left_error.is_empty():
				return _protocol_error(
					"SpectatorLeft current_spectators: %s" % spectator_left_error, envelope
				)
			return _event(
				type_name,
				&"spectator_left",
				[
					SFTypeUtils.string_or_empty(data.get("room_id")),
					SFTypeUtils.string_or_empty(data.get("room_code")),
					SFTypesScript.spectator_reason_from_string(data.get("reason", "")),
					SFTypesScript.spectators_from_array(data.get("current_spectators", []))
				],
				envelope
			)
		"NewSpectatorJoined":
			if not _has_dict(data, "spectator"):
				return _protocol_error("NewSpectatorJoined requires spectator", envelope)
			var new_spectator_reason_error := SFTypesScript.validate_optional_spectator_reason(
				data, "reason", "NewSpectatorJoined"
			)
			if not new_spectator_reason_error.is_empty():
				return _protocol_error(new_spectator_reason_error, envelope)
			var new_spectator_error := SFTypesScript.validate_spectator_info(data["spectator"])
			if not new_spectator_error.is_empty():
				return _protocol_error(new_spectator_error, envelope)
			var new_current_spectators_error := SFTypesScript.validate_spectators_array(
				data.get("current_spectators", [])
			)
			if not new_current_spectators_error.is_empty():
				return _protocol_error(
					"NewSpectatorJoined current_spectators: %s" % new_current_spectators_error,
					envelope
				)
			var spectator_data: Dictionary = data["spectator"]
			return _event(
				type_name,
				&"new_spectator_joined",
				[
					SFTypesScript.make_spectator_info(spectator_data),
					SFTypesScript.spectators_from_array(data.get("current_spectators", [])),
					SFTypesScript.spectator_reason_from_string(data.get("reason", ""))
				],
				envelope
			)
		"SpectatorDisconnected":
			if not _has_string(data, "spectator_id"):
				return _protocol_error("SpectatorDisconnected requires spectator_id", envelope)
			if not SFTypeUtils.is_canonical_uuid_text(data["spectator_id"]):
				return _protocol_error(
					"SpectatorDisconnected spectator_id must be a lowercase hyphenated UUID",
					envelope
				)
			var disconnected_reason_error := SFTypesScript.validate_optional_spectator_reason(
				data, "reason", "SpectatorDisconnected"
			)
			if not disconnected_reason_error.is_empty():
				return _protocol_error(disconnected_reason_error, envelope)
			var disconnected_spectators_error := SFTypesScript.validate_spectators_array(
				data.get("current_spectators", [])
			)
			if not disconnected_spectators_error.is_empty():
				return _protocol_error(
					"SpectatorDisconnected current_spectators: %s" % disconnected_spectators_error,
					envelope
				)
			return _event(
				type_name,
				&"spectator_disconnected",
				[
					SFTypeUtils.string_or_empty(data["spectator_id"]),
					SFTypesScript.spectator_reason_from_string(data.get("reason", "")),
					SFTypesScript.spectators_from_array(data.get("current_spectators", []))
				],
				envelope
			)
		"Error":
			if not _has_string(data, "message"):
				return _protocol_error("Error requires message", envelope)
			var server_error_code_error := _validate_optional_error_code(data, "Error")
			if not server_error_code_error.is_empty():
				return _protocol_error(server_error_code_error, envelope)
			return _event(
				type_name,
				&"server_error",
				[
					SFTypeUtils.string_or_empty(data["message"]),
					SFErrorCodesScript.from_string(data.get("error_code"))
				],
				envelope
			)
		_:
			return _protocol_error(
				"unknown message type: %s" % SFDiagnosticsScript.render_key(type_name), envelope
			)


static func _decode_player_reconnected(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not SFTypeUtils.is_canonical_uuid_text(data.get("player_id")):
		return _protocol_error(
			"PlayerReconnected requires lowercase hyphenated UUID player_id", envelope
		)
	var epoch: Variant = data.get("epoch")
	if (
		epoch != null
		and (not SFTypeUtils.is_integral_number(epoch) or epoch < 0 or epoch > 4294967295)
	):
		return _protocol_error("PlayerReconnected epoch must be u32", envelope)
	if data.get("player") != null:
		var error := SFTypesScript.validate_player_info(data["player"])
		if not error.is_empty():
			return _protocol_error(error, envelope)
		var player: Dictionary = data["player"]
		var incarnation_matches := player.get("epoch") == null and player.get("seq") == null
		if epoch != null:
			incarnation_matches = (
				SFTypeUtils.is_integral_number(player.get("epoch"))
				and player.get("epoch") == epoch
				and SFTypeUtils.is_integral_number(player.get("seq"))
				and player.get("seq") == 0
			)
		# Server b264ec7, protocol/messages.rs: one lifecycle, one current snapshot.
		if player["id"] != data["player_id"] or not incarnation_matches:
			return _protocol_error("PlayerReconnected metadata does not match lifecycle", envelope)
	return _event(type_name, &"player_reconnected", [data["player_id"]], envelope)


static func _decode_authenticated(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not _has_string(data, "app_name") or not _has_dict(data, "rate_limits"):
		return _protocol_error("Authenticated requires app_name and rate_limits", envelope)
	var rate_limits_error := SFTypesScript.validate_rate_limit_info(data["rate_limits"])
	if not rate_limits_error.is_empty():
		return _protocol_error(rate_limits_error, envelope)
	if (
		data.has("organization")
		and data["organization"] != null
		and typeof(data["organization"]) != TYPE_STRING
	):
		return _protocol_error("Authenticated organization must be a string", envelope)
	var rate_limits: Dictionary = data["rate_limits"]
	return _event(
		type_name,
		&"authenticated",
		[
			SFTypeUtils.string_or_empty(data["app_name"]),
			SFTypeUtils.string_or_empty(data.get("organization")),
			SFTypesScript.make_rate_limit_info(rate_limits)
		],
		envelope
	)


static func _decode_room_joined(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	var required: PackedStringArray = [
		"room_id",
		"room_code",
		"player_id",
		"game_name",
		"max_players",
		"supports_authority",
		"current_players",
		"is_authority",
		"lobby_state",
		"ready_players",
		"relay_type"
	]
	for key: String in required:
		if not data.has(key):
			# type_name is RoomJoined or Reconnected: both share the payload
			# shape, so diagnostics must name the envelope they came from.
			return _protocol_error("%s requires %s" % [type_name, key], envelope)
	var room_error := SFTypesScript.validate_room_joined_info(data)
	if not room_error.is_empty():
		return _protocol_error(room_error, envelope)
	return _event(type_name, &"room_joined", [SFTypesScript.make_room_joined_info(data)], envelope)


static func _decode_game_data_binary(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if (
		not _has_string(data, "from_player")
		or not _has_string(data, "encoding")
		or not data.has("payload")
	):
		return _protocol_error(
			"GameDataBinary requires from_player, encoding, and payload", envelope
		)
	if SFTypeUtils.string_or_empty(data["encoding"]).is_empty():
		return _protocol_error("GameDataBinary encoding must not be empty", envelope)
	# The binary-frame path enforces a 16-byte UUID and formats it as
	# canonical lowercase hyphenated text, so the text-form frame must be the
	# same shape (empty collided with the "" sender-unknowable sentinel of the
	# envelope-less pre-#627 negotiated-rkyv path; rkyv returned v3-only with
	# a real UUID sender, server issue #627; sentinel, issue #149; shape,
	# issue #151).
	if not SFTypeUtils.is_canonical_uuid_text(data["from_player"]):
		return _protocol_error(
			"GameDataBinary from_player must be a lowercase hyphenated UUID", envelope
		)
	var payload_result := SFBinaryCodecScript.decode_payload(data["payload"])
	if not payload_result["ok"]:
		var payload_error: String = payload_result["error"]
		return _protocol_error(payload_error, envelope)
	var encoding: int = SFTypesScript.game_data_encoding_from_string(data["encoding"])
	var payload_bytes: PackedByteArray = payload_result["bytes"]
	return _event(
		type_name,
		&"game_data_binary_received",
		[SFTypeUtils.string_or_empty(data["from_player"]), encoding, payload_bytes],
		envelope
	)


static func _decode_signal(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not _has_string(data, "from") or not data.has("signal"):
		return _protocol_error("Signal requires from and signal", envelope)
	if not SFTypeUtils.is_canonical_uuid_text(data["from"]):
		return _protocol_error("Signal from must be a lowercase hyphenated UUID", envelope)
	if data.has("generation") and data["generation"] != null:
		if typeof(data["generation"]) != TYPE_STRING:
			return _protocol_error("Signal generation must be a string", envelope)
		# Upstream SessionGeneration is a Uuid: the "" sentinel means the
		# legacy Server 0.4 plan sent no usable generation (absent or null),
		# never an off-shape token (issues #149/#151).
		if not SFTypeUtils.is_canonical_uuid_text(data["generation"]):
			return _protocol_error(
				"Signal generation must be a lowercase hyphenated UUID", envelope
			)
	# The relayed payload is consumer-facing passthrough: bound its nesting
	# and refuse non-finite numbers (issue #88).
	var signal_payload_error := SFTypeUtils.passthrough_payload_error(data["signal"])
	if not signal_payload_error.is_empty():
		return _protocol_error(signal_payload_error, envelope)
	return _event(
		type_name,
		&"signal_received",
		[
			SFTypeUtils.string_or_empty(data["from"]),
			SFTypeUtils.string_or_empty(data.get("generation")),
			data["signal"]
		],
		envelope
	)


static func _decode_lobby_state_changed(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not data.has("lobby_state") or not data.has("ready_players") or not data.has("all_ready"):
		return _protocol_error(
			"LobbyStateChanged requires lobby_state, ready_players, and all_ready", envelope
		)
	if typeof(data["ready_players"]) != TYPE_ARRAY or not _has_bool(data, "all_ready"):
		return _protocol_error("LobbyStateChanged has invalid field types", envelope)
	var ready_players: Array = data["ready_players"]
	if (
		typeof(data["lobby_state"]) != TYPE_STRING
		or (
			SFTypesScript.lobby_state_from_string(data["lobby_state"])
			== SFTypesScript.LobbyState.UNKNOWN
		)
	):
		return _protocol_error("LobbyStateChanged lobby_state is unknown", envelope)
	# ready_players carries upstream PlayerId UUIDs: entries must be
	# canonical UUID text (issues #149/#151).
	if not _array_contains_canonical_uuids(ready_players):
		return _protocol_error(
			"LobbyStateChanged ready_players must be lowercase hyphenated UUIDs", envelope
		)
	return _event(
		type_name,
		&"lobby_state_changed",
		[
			SFTypesScript.lobby_state_from_string(data["lobby_state"]),
			_strings_from_array(ready_players),
			SFTypeUtils.bool_or_false(data["all_ready"])
		],
		envelope
	)


static func _decode_going_away(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not SFSessionTypesScript.is_u64_wire_integer(data.get("deadline_ms")):
		return _protocol_error("GoingAway requires u64 deadline_ms", envelope)
	# retry_after_secs is an upstream Option<u64>: absent/null decodes to the
	# -1 sentinel, so a real 0-second hint stays representable.
	var retry_after_secs := -1
	if data.has("retry_after_secs") and data["retry_after_secs"] != null:
		if not SFSessionTypesScript.is_u64_wire_integer(data["retry_after_secs"]):
			return _protocol_error("GoingAway retry_after_secs must be u64", envelope)
		retry_after_secs = SFTypeUtils.int_or_zero(data["retry_after_secs"])
	return _event(
		type_name,
		&"going_away",
		[SFTypeUtils.int_or_zero(data["deadline_ms"]), retry_after_secs],
		envelope
	)


static func _decode_room_operation_result(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	if not SFTypeUtils.is_canonical_uuid_text(data.get("operation_id")):
		return _protocol_error(
			"RoomOperationResult operation_id must be a lowercase hyphenated UUID", envelope
		)
	if not _has_dict(data, "result"):
		return _protocol_error("RoomOperationResult requires a result object", envelope)
	var result: Dictionary = data["result"]
	if not _has_string(result, "type"):
		return _protocol_error("RoomOperationResult requires a result type", envelope)
	var result_type := SFTypeUtils.string_or_empty(result["type"])
	if result_type.is_empty():
		return _protocol_error("RoomOperationResult result type must not be empty", envelope)
	if not SFSessionTypesScript.ROOM_OPERATION_RESULT_TYPES.has(result_type):
		return _protocol_error(
			(
				"RoomOperationResult result type is unknown: %s"
				% SFDiagnosticsScript.render_key(result_type)
			),
			envelope
		)
	var payload_error := _validate_room_operation_result_payload(result_type, result.get("data"))
	if not payload_error.is_empty():
		return _protocol_error(
			"RoomOperationResult %s: %s" % [result_type, payload_error], envelope
		)
	return _event(
		type_name,
		&"room_operation_result",
		[SFSessionTypesScript.make_room_operation_result(data)],
		envelope
	)


static func _validate_room_operation_result_payload(
	result_type: String, payload: Variant
) -> String:
	if result_type == "RoomLeft":
		return "data must be omitted" if payload != null else ""
	if not payload is Dictionary:
		return "requires a data object"
	var data: Dictionary = payload
	match result_type:
		"RoomJoined":
			return SFTypesScript.validate_room_joined_info(data)
		"Reconnected":
			# Upstream ReconnectedPayload requires missed_events; the
			# top-level event refuses its absence too.
			if not data.has("missed_events") or typeof(data["missed_events"]) != TYPE_ARRAY:
				return "requires a missed_events array"
			return SFTypesScript.validate_room_joined_info(data)
		"SpectatorJoined":
			return SFTypesScript.validate_spectator_joined_info(data)
		"PlayerKicked", "PlayerBanned", "PlayerUnbanned", "AuthorityTransferred":
			if not SFTypeUtils.is_canonical_uuid_text(data.get("player_id")):
				return "player_id must be a lowercase hyphenated UUID"
			return ""
		"RoomCodeRegenerated":
			if (
				not _has_string(data, "room_code")
				or SFTypeUtils.string_or_empty(data["room_code"]).is_empty()
			):
				return "room_code must be a non-empty string"
			return ""
		"RoomAccessUpdated":
			if not _has_bool(data, "requires_password"):
				return "requires_password must be a bool"
			return ""
		"SessionPromoted":
			if not SFTypeUtils.is_canonical_uuid_text(data.get("generation")):
				return "generation must be a lowercase hyphenated UUID"
			return ""
		"RoomJoinFailed", "SpectatorJoinFailed", "OperationFailed":
			if not _has_string(data, "reason"):
				return "requires string reason"
			return _validate_optional_error_code(data, result_type)
		"ReconnectionFailed":
			if not _has_string(data, "reason"):
				return "requires string reason"
			return _validate_required_error_code(data, result_type)
		"SpectatorLeft":
			return _validate_room_operation_spectator_left(data)
	return ""


static func _validate_room_operation_spectator_left(data: Dictionary) -> String:
	if data.has("room_id") and data["room_id"] != null:
		if not SFTypeUtils.is_canonical_uuid_text(data["room_id"]):
			return "room_id must be a lowercase hyphenated UUID"
	if (
		data.has("room_code")
		and data["room_code"] != null
		and typeof(data["room_code"]) != TYPE_STRING
	):
		return "room_code must be a string"
	var reason_error := SFTypesScript.validate_optional_spectator_reason(
		data, "reason", "SpectatorLeft"
	)
	if not reason_error.is_empty():
		return reason_error
	return SFTypesScript.validate_spectators_array(data.get("current_spectators", []))


static func _decode_reconnected(
	type_name: String, data: Dictionary, envelope: Dictionary, depth := 0
) -> SFTypesScript.DecodedEvent:
	if not data.has("missed_events") or typeof(data["missed_events"]) != TYPE_ARRAY:
		return _protocol_error("Reconnected requires missed_events", envelope)
	var missed_source: Array = data["missed_events"]
	var room_event := _decode_room_joined(type_name, data, envelope)
	if room_event.signal_name == &"protocol_error":
		return room_event
	var missed_events: Array[SFTypesScript.DecodedEvent] = []
	# `replay: truncated` means missed_events is the most-recent suffix
	# (sf_types ReplayStatus): when the wire array exceeds the decode cap,
	# drop the OLDEST entries and keep the ones closest to now (issue #129).
	var missed_start := 0
	if missed_source.size() > MAX_MISSED_EVENTS:
		missed_start = missed_source.size() - MAX_MISSED_EVENTS
	for index: int in range(missed_start, missed_source.size()):
		var missed: Variant = missed_source[index]
		if typeof(missed) != TYPE_DICTIONARY:
			missed_events.append(
				_protocol_error("Reconnected missed_events[%d] must be an object" % index, missed)
			)
			continue
		var missed_envelope: Dictionary = missed
		if _is_reconnected_envelope(missed_envelope):
			missed_events.append(
				_protocol_error(
					(
						(
							"Reconnected missed_events[%d]: Reconnected is not replayable inside"
							+ " missed_events"
						)
						% index
					),
					missed
				)
			)
			continue
		var decoded_missed := decode_envelope(missed_envelope, depth + 1)
		if decoded_missed.signal_name == &"protocol_error":
			missed_events.append(
				_protocol_error(
					"Reconnected missed_events[%d]: %s" % [index, decoded_missed.args[0]], missed
				)
			)
			continue
		missed_events.append(decoded_missed)
	if missed_source.size() > MAX_MISSED_EVENTS:
		missed_events.append(
			_protocol_error(
				(
					"Reconnected missed_events exceeds %d entries; dropped %d"
					% [MAX_MISSED_EVENTS, missed_source.size() - MAX_MISSED_EVENTS]
				),
				envelope
			)
		)
	return _event(
		type_name,
		&"reconnected",
		[SFTypesScript.make_room_joined_info(data), missed_events],
		envelope
	)


static func _is_reconnected_envelope(envelope: Dictionary) -> bool:
	var type_value: Variant = envelope.get("type", null)
	if not type_value is String:
		return false
	var type_name: String = type_value
	return type_name == "Reconnected"


static func _decode_spectator_joined(
	type_name: String, data: Dictionary, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	var required: PackedStringArray = [
		"room_id",
		"room_code",
		"spectator_id",
		"game_name",
		"current_players",
		"current_spectators",
		"lobby_state"
	]
	for key: String in required:
		if not data.has(key):
			return _protocol_error("SpectatorJoined requires %s" % key, envelope)
	var spectator_joined_error := SFTypesScript.validate_spectator_joined_info(data)
	if not spectator_joined_error.is_empty():
		return _protocol_error(spectator_joined_error, envelope)
	return _event(
		type_name, &"spectator_joined", [SFTypesScript.make_spectator_joined_info(data)], envelope
	)


static func _event(
	type_name: String, signal_name: StringName, args: Array, envelope: Dictionary
) -> SFTypesScript.DecodedEvent:
	return SFTypesScript.make_decoded_event(type_name, signal_name, args, envelope)


static func _protocol_error(
	message: String, envelope: Variant = null
) -> SFTypesScript.DecodedEvent:
	var raw: Dictionary = {}
	if typeof(envelope) == TYPE_DICTIONARY:
		raw = envelope
	return SFTypesScript.make_decoded_event("ProtocolError", &"protocol_error", [message], raw)


static func _has_string(data: Dictionary, key: String) -> bool:
	return data.has(key) and typeof(data[key]) == TYPE_STRING


static func _has_bool(data: Dictionary, key: String) -> bool:
	return data.has(key) and typeof(data[key]) == TYPE_BOOL


static func _has_dict(data: Dictionary, key: String) -> bool:
	return data.has(key) and typeof(data[key]) == TYPE_DICTIONARY


static func _validate_required_error_code(data: Dictionary, event_name: String) -> String:
	if not data.has("error_code") or typeof(data["error_code"]) != TYPE_STRING:
		return "%s requires string error_code" % event_name
	if SFTypeUtils.string_or_empty(data["error_code"]).is_empty():
		return "%s error_code must not be empty" % event_name
	return ""


static func _validate_optional_error_code(data: Dictionary, event_name: String) -> String:
	if not data.has("error_code") or data["error_code"] == null:
		return ""
	if typeof(data["error_code"]) != TYPE_STRING:
		return "%s error_code must be a string" % event_name
	if SFTypeUtils.string_or_empty(data["error_code"]).is_empty():
		return "%s error_code must not be empty" % event_name
	return ""


static func _strings_from_array(values: Array) -> PackedStringArray:
	var result := PackedStringArray()
	for value: Variant in values:
		var text: String = value
		result.append(text)
	return result


static func _array_contains_canonical_uuids(values: Array) -> bool:
	for value: Variant in values:
		if not SFTypeUtils.is_canonical_uuid_text(value):
			return false
	return true

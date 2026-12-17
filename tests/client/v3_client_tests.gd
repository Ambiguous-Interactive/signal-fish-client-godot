extends RefCounted

## Protocol v3-era client tests: the session-plan/WebRTC signaling surface and
## the v0.14.0 `connect_token` auth field. Receives the client runner instance
## so connect/auth fakes stay defined in one place.

const SFGameDataCodecsScript = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const SFMessagesScript = preload("res://addons/signal_fish/protocol/sf_messages.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SignalFishClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")

const PLAYER_B := "10000000-0000-0000-0000-000000000002"
const SignalFishConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const SFFakeTransportScript = preload("res://tests/transport/sf_fake_transport.gd")
const ClientFixtures = preload("res://tests/client/client_fixtures.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

var _failures: Array[String] = []
var _test_done := false
var _runner: Object = null


func _done() -> void:
	_test_done = true


static func run(runner: Object) -> Array[String]:
	var tests := new()
	tests._runner = runner
	tests.run_all()
	return tests._failures


func run_all() -> void:
	var cases: Array[Callable] = [
		_test_v3_config_advertises_capabilities,
		_test_v3_events_surface,
		_test_peer_transport_reports_keep_wire_order,
		_test_peer_transport_reports_after_reconnect,
		_test_v3_advisory_events_surface,
		_test_v3_send_methods,
		_test_signal_gate_tracks_plan_identity,
		_test_mesh_promotion,
		_test_mesh_promotion_lifetime,
		_test_mesh_promotion_reentrant_result_order,
		_test_connect_token_reaches_wire,
		_test_encode_boundary_refuses_unserializable_payload,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _make_config() -> SignalFishConfigScript:
	return _runner.call("_make_config")


func _connect_new_client(config: SignalFishConfigScript) -> SignalFishClientScript:
	return _runner.call("_connect_new_client", config)


func _make_authenticated_client() -> SignalFishClientScript:
	return _runner.call("_make_authenticated_client")


func _track_protocol_errors(client: SignalFishClientScript) -> Array[String]:
	return _runner.call("_track_protocol_errors", client)


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true


func _test_v3_config_advertises_capabilities() -> void:
	var client := SignalFishClientScript.new()
	_track_protocol_errors(client)
	var config := _make_config()
	config.app_id = "test-app"
	config.protocol_version = -1
	_assert_equal(ERR_INVALID_DATA, client.configure(config), "negative version rejected")
	config.protocol_version = 70000
	_assert_equal(ERR_INVALID_DATA, client.configure(config), "oversized version rejected")
	config.protocol_version = 3
	config.supported_transports = PackedStringArray(["relay", "carrier_pigeon"])
	_assert_equal(ERR_INVALID_DATA, client.configure(config), "unknown transport rejected")
	config.supported_transports = PackedStringArray(["relay", "direct", "webrtc"])
	config.supported_topologies = PackedStringArray(["relay", "star"])
	_assert_equal(ERR_INVALID_DATA, client.configure(config), "unknown topology rejected")
	config.supported_topologies = PackedStringArray(["relay", "host", "mesh"])
	config.requested_capabilities = PackedStringArray(["room_operation_ids"])
	_assert_equal(OK, client.configure(config), "v3 capability config accepted")
	client.free()

	# Compact frames and codecs are requested by default on v3 (#607).
	var v3_client := _connect_new_client(config)
	var v3_fake: SFFakeTransportScript = v3_client.transport
	v3_fake.inject_open()
	var expected := SFMessagesScript.encode(
		SFMessagesScript.authenticate(
			"test-app",
			"0.1.0",
			"linux",
			"json",
			3,
			["relay", "direct", "webrtc"],
			["relay", "host", "mesh"],
			["room_operation_ids", "compact_game_data", "game_data_codecs"],
			null,
			SFGameDataCodecsScript.local_codec_ids()
		)
	)
	_assert_equal([expected], v3_fake.sent_text, "v3 authenticate bytes")
	v3_client.free()

	config.compact_game_data = false
	var plain_client := _connect_new_client(config)
	var plain_fake: SFFakeTransportScript = plain_client.transport
	plain_fake.inject_open()
	var plain := SFMessagesScript.encode(
		SFMessagesScript.authenticate(
			"test-app",
			"0.1.0",
			"linux",
			"json",
			3,
			["relay", "direct", "webrtc"],
			["relay", "host", "mesh"],
			["room_operation_ids"]
		)
	)
	_assert_equal([plain], plain_fake.sent_text, "v3 authenticate bytes with compact off")
	plain_client.free()

	var v2_client := _connect_new_client(_make_config())
	var v2_fake: SFFakeTransportScript = v2_client.transport
	v2_fake.inject_open()
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.authenticate("test-app", "0.1.0", "linux", "json")
			)
		],
		v2_fake.sent_text,
		"default config keeps v2 authenticate bytes"
	)
	v2_client.free()
	_done()


func _test_v3_events_surface() -> void:
	var client := _make_authenticated_client()
	var fake: SFFakeTransportScript = client.transport
	var plans: Array[SFSessionTypesScript.SessionPlanInfo] = []
	client.session_plan.connect(
		func(plan: SFSessionTypesScript.SessionPlanInfo) -> void: plans.append(plan)
	)
	var new_peers: Array[Array] = []
	client.new_peer.connect(
		func(peer_id: String, you_initiate: bool) -> void: new_peers.append([peer_id, you_initiate])
	)
	var signals_in: Array[Array] = []
	client.signal_received.connect(
		func(from_player: String, generation: String, payload: Variant) -> void:
			signals_in.append([from_player, generation, payload])
	)
	var statuses: Array[Array] = []
	client.peer_transport_status.connect(
		func(peer_id: String, transport: int, connected: bool) -> void:
			statuses.append([peer_id, transport, connected])
	)

	(
		fake
		. inject_server_message(
			{
				"type": "SessionPlan",
				"data":
				{
					"generation": "40000000-0000-0000-0000-000000000001",
					"topology": "mesh",
					"transport": "webrtc",
					"peers":
					[
						{
							"player_id": PLAYER_B,
							"player_name": "Bob",
							"is_authority": false,
							"initiate": true,
						},
					],
					"ice_servers": [{"urls": ["stun:stun.l.google.com:19302"]}],
					"fallback": "relay",
				}
			}
		)
	)
	_assert_equal(1, plans.size(), "session_plan surfaced")
	var first_plan: SFSessionTypesScript.SessionPlanInfo = plans[0]
	_assert_equal(
		"40000000-0000-0000-0000-000000000001", first_plan.generation, "plan generation surfaced"
	)
	_assert_equal(SFSessionTypesScript.Topology.MESH, first_plan.topology, "plan topology surfaced")
	_assert_equal(1, first_plan.peers.size(), "plan peers surfaced")
	_assert_equal(PLAYER_B, first_plan.peers[0].player_id, "plan peer id surfaced")
	_assert_equal(true, first_plan.peers[0].initiate, "plan initiate surfaced")
	_assert_equal(1, first_plan.ice_servers.size(), "plan ice surfaced")

	fake.inject_server_message(
		{"type": "NewPeer", "data": {"peer_id": PLAYER_B, "you_initiate": false}}
	)
	_assert_equal(1, new_peers.size(), "new_peer surfaced")
	_assert_equal([PLAYER_B, false], new_peers[0], "new_peer args surfaced")

	(
		fake
		. inject_server_message(
			{
				"type": "Signal",
				"data":
				{
					"from": PLAYER_B,
					"generation": "40000000-0000-0000-0000-000000000001",
					"signal":
					{"IceCandidate": "candidate:1 1 UDP 2130706431 10.0.0.5 54321 typ host"},
				}
			}
		)
	)
	_assert_equal(1, signals_in.size(), "signal_received surfaced")
	_assert_equal(PLAYER_B, signals_in[0][0], "signal from surfaced")
	_assert_equal(
		"40000000-0000-0000-0000-000000000001", signals_in[0][1], "signal generation surfaced"
	)
	_assert_equal(
		"candidate:1 1 UDP 2130706431 10.0.0.5 54321 typ host",
		signals_in[0][2]["IceCandidate"],
		"signal payload round-trips"
	)

	(
		fake
		. inject_server_message(
			{
				"type": "Signal",
				"data": {"from": PLAYER_B, "signal": {"Answer": "v=0"}},
			}
		)
	)
	_assert_equal(2, signals_in.size(), "legacy signal surfaced")
	_assert_equal("", signals_in[1][1], "missing generation is empty string")

	fake.inject_server_message(
		{
			"type": "PeerTransportStatus",
			"data": {"peer_id": PLAYER_B, "transport": "webrtc", "connected": true}
		}
	)
	_assert_equal(1, statuses.size(), "peer_transport_status surfaced")
	_assert_equal(
		[PLAYER_B, SFSessionTypesScript.TransportKind.WEBRTC, true],
		statuses[0],
		"status args surfaced"
	)

	(
		fake
		. inject_server_message(
			{
				"type": "SessionPlan",
				"data":
				{
					"generation": "40000000-0000-0000-0000-000000000002",
					"topology": "relay",
					"transport": "relay",
					"peers": [],
					"fallback": "relay",
				}
			}
		)
	)
	_assert_equal(2, plans.size(), "relay reset plan surfaced")
	var relay_plan: SFSessionTypesScript.SessionPlanInfo = plans[1]
	_assert_equal(0, relay_plan.peers.size(), "relay reset plan has no peers")
	client.free()
	_done()


func _test_peer_transport_reports_keep_wire_order() -> void:
	for transport_case: Array in [
		["webrtc", SFSessionTypesScript.TransportKind.WEBRTC],
		["direct", SFSessionTypesScript.TransportKind.DIRECT],
		["relay", SFSessionTypesScript.TransportKind.RELAY],
	]:
		for states: Array in [[true, false], [false, true], [true, true, false, false]]:
			var client: SignalFishClientScript = _runner.call("_make_in_room_client")
			var fake: SFFakeTransportScript = client.transport
			var errors := _track_protocol_errors(client)
			var trace: Array[Array] = []
			client.peer_transport_status.connect(
				func(peer_id: String, kind: int, connected: bool) -> void:
					trace.append(["status", peer_id, kind, connected])
			)
			client.player_joined.connect(
				func(player: SFTypesScript.PlayerInfo) -> void: trace.append(["joined", player.id])
			)
			client.player_reconnected.connect(
				func(peer_id: String) -> void: trace.append(["reconnected", peer_id])
			)
			client.player_left.connect(
				func(peer_id: String) -> void: trace.append(["left", peer_id])
			)
			var expected: Array[Array] = []
			fake.inject_server_message(
				{"type": "PlayerJoined", "data": {"player": ClientFixtures.player(PLAYER_B, "Bob")}}
			)
			expected.append(["joined", PLAYER_B])
			for index: int in states.size():
				if index == 1:
					fake.inject_server_message(
						{"type": "PlayerReconnected", "data": {"player_id": PLAYER_B}}
					)
					expected.append(["reconnected", PLAYER_B])
				(
					fake
					. inject_server_message(
						{
							"type": "PeerTransportStatus",
							"data":
							{
								"peer_id": PLAYER_B,
								"transport": transport_case[0],
								"connected": states[index]
							},
						}
					)
				)
				expected.append(["status", PLAYER_B, transport_case[1], states[index]])
			fake.inject_server_message({"type": "PlayerLeft", "data": {"player_id": PLAYER_B}})
			expected.append(["left", PLAYER_B])
			_assert_equal(
				expected, trace, "%s reports retain wire order %s" % [transport_case[0], states]
			)
			_assert_equal(1, client.get_players().size(), "status reports preserve roster updates")
			_assert_equal(
				ClientFixtures.ROOM_ID, client.get_room_id(), "reports preserve room membership"
			)
			_assert_equal([], errors, "ordered reports and membership events decode cleanly")
			client.free()
	_done()


func _test_peer_transport_reports_after_reconnect() -> void:
	var client: SignalFishClientScript = _runner.call("_make_reconnect_dial_client")
	var fake: SFFakeTransportScript = client.transport
	var errors := _track_protocol_errors(client)
	var trace: Array[Array] = []
	client.reconnected.connect(
		func(
			_info: SFTypesScript.RoomJoinedInfo, missed: Array[SFTypesScript.DecodedEvent]
		) -> void:
			for event: SFTypesScript.DecodedEvent in missed:
				trace.append(["replay", event.signal_name, event.args])
	)
	client.peer_transport_status.connect(
		func(peer_id: String, kind: int, connected: bool) -> void:
			trace.append(["live", peer_id, kind, connected])
	)
	var report := {
		"type": "PeerTransportStatus",
		"data": {"peer_id": PLAYER_B, "transport": "webrtc", "connected": true},
	}
	fake.inject_server_message(
		{"type": "Authenticated", "data": ClientFixtures.authenticated_data()}
	)
	var baseline := ClientFixtures.room_joined_data()
	baseline["missed_events"] = [report]
	fake.inject_server_message({"type": "Reconnected", "data": baseline})
	fake.inject_server_message(report)
	report["data"]["connected"] = false
	fake.inject_server_message(report)
	var expected_kind := SFSessionTypesScript.TransportKind.WEBRTC
	_assert_equal(
		[
			["replay", &"peer_transport_status", [PLAYER_B, expected_kind, true]],
			["live", PLAYER_B, expected_kind, true],
			["live", PLAYER_B, expected_kind, false],
		],
		trace,
		"replay stays consumer-owned and live transport reports retain order after reconnect"
	)
	_assert_equal(
		ClientFixtures.ROOM_ID, client.get_room_id(), "reports preserve restored membership"
	)
	_assert_equal([], errors, "reconnected transport reports decode cleanly")
	client.free()
	_done()


## The v0.10.0 advisory/accountability events surface through the client as
## signals only: no session state moves, and no protocol_error fires.
func _test_v3_advisory_events_surface() -> void:
	var client := _make_authenticated_client()
	var fake: SFFakeTransportScript = client.transport
	var protocol_errors := _track_protocol_errors(client)
	var going_aways: Array[Array] = []
	client.going_away.connect(
		func(deadline_ms: int, retry_after_secs: int) -> void:
			going_aways.append([deadline_ms, retry_after_secs])
	)
	var reports: Array[SFSessionTypesScript.DeliveryReportInfo] = []
	client.delivery_report.connect(
		func(report: SFSessionTypesScript.DeliveryReportInfo) -> void: reports.append(report)
	)
	var operation_results: Array[SFSessionTypesScript.RoomOperationResultInfo] = []
	client.room_operation_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			operation_results.append(result)
	)

	(
		fake
		. inject_server_message(
			{
				"type": "GoingAway",
				"data": {"deadline_ms": 1700000000000, "retry_after_secs": 30},
			}
		)
	)
	(
		fake
		. inject_server_message(
			{
				"type": "DeliveryReport",
				"data":
				{
					"per_class":
					{"reliable": {"delivered": 8, "abandoned": 0, "unsupported_format": 0}},
					"gaps":
					[
						{
							"from_player": PLAYER_B,
							"epoch": 1,
							"from_seq": 42,
							"to_seq": 42,
							"reason": "latest_superseded",
						},
					],
				}
			}
		)
	)
	(
		fake
		. inject_server_message(
			{
				"type": "RoomOperationResult",
				"data":
				{
					"operation_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
					"result": {"type": "RoomLeft"},
				}
			}
		)
	)
	_assert_equal(1, going_aways.size(), "going_away surfaced")
	if going_aways.size() == 1:
		_assert_equal(1700000000000, going_aways[0][0], "going_away deadline surfaced")
		_assert_equal(30, going_aways[0][1], "going_away retry hint surfaced")
	_assert_equal(1, reports.size(), "delivery_report surfaced")
	if reports.size() == 1:
		_assert_equal(
			8, reports[0].counters_for("reliable").get_count("delivered"), "report counters"
		)
		_assert_equal(1, reports[0].gaps.size(), "report gaps surfaced")
	_assert_equal(1, operation_results.size(), "room_operation_result surfaced")
	if operation_results.size() == 1:
		_assert_equal("RoomLeft", operation_results[0].result_type, "operation result type")
		_assert_equal(
			"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
			operation_results[0].operation_id,
			"operation id surfaced"
		)
	_assert_equal(0, protocol_errors.size(), "advisory events are not protocol errors")
	client.free()
	_done()


func _test_v3_send_methods() -> void:
	# Signal gating matrix (rust parity: ensure_v3, then SessionPlanUnavailable,
	# then the stale-generation check): each refusal explains itself and puts
	# nothing on the wire, since a dropped frame would only surface as a
	# distant generic server error while the peer waits (issue #330).
	var generation := "40000000-0000-0000-0000-000000000001"
	var payload: Dictionary = {"Offer": "v=0"}

	var ungated := _make_authenticated_client()
	var ungated_fake: SFFakeTransportScript = ungated.transport
	var ungated_errors: Array[String] = _track_protocol_errors(ungated)
	var ungated_before: int = ungated_fake.sent_text.size()
	_assert_equal(
		ERR_UNAVAILABLE,
		ungated.send_signal(PLAYER_B, generation, payload),
		"pre-negotiation signal refused"
	)
	var v2_info: Dictionary = _runner.call("_protocol_info")
	v2_info["protocol_version"] = 2
	ungated_fake.inject_server_message({"type": "ProtocolInfo", "data": v2_info})
	_assert_equal(
		ERR_UNAVAILABLE,
		ungated.send_signal(PLAYER_B, generation, payload),
		"v2-negotiated signal refused"
	)
	_assert_equal(2, ungated_errors.size(), "every version refusal explains itself")
	_assert_string_contains(
		ungated_errors[0], "no v3 negotiation seen", "pre-negotiation diagnostic"
	)
	_assert_string_contains(ungated_errors[1], "v2", "v2 diagnostic")
	_assert_equal(
		ERR_UNAVAILABLE,
		ungated.send_transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true),
		"v2-negotiated transport status refused"
	)
	_assert_string_contains(ungated_errors[2], "negotiates v2", "v2 transport status diagnostic")
	_assert_equal(
		ungated_before, ungated_fake.sent_text.size(), "refused signals stay off the wire"
	)
	ungated.free()

	# An off-contract plan (no room baseline yet, issue #120) must not arm
	# the gate: the mesh drops the same frame.
	var baseline_less := _make_authenticated_client()
	var baseline_less_fake: SFFakeTransportScript = baseline_less.transport
	var baseline_less_errors: Array[String] = _track_protocol_errors(baseline_less)
	var baseline_less_info: Dictionary = _runner.call("_protocol_info")
	baseline_less_info["protocol_version"] = 3
	baseline_less_fake.inject_server_message({"type": "ProtocolInfo", "data": baseline_less_info})
	_inject_session_plan(baseline_less_fake, generation)
	_assert_equal(
		ERR_UNAVAILABLE,
		baseline_less.send_signal(PLAYER_B, generation, payload),
		"pre-baseline plan does not arm the gate"
	)
	_assert_string_contains(baseline_less_errors[0], "session plan", "pre-baseline diagnostic")
	baseline_less.free()

	var planned: SignalFishClientScript = _runner.call("_make_in_room_client")
	var fake: SFFakeTransportScript = planned.transport
	var errors: Array[String] = _track_protocol_errors(planned)
	var v3_info: Dictionary = _runner.call("_protocol_info")
	v3_info["protocol_version"] = 3
	fake.inject_server_message({"type": "ProtocolInfo", "data": v3_info})
	_assert_equal(
		ERR_UNAVAILABLE,
		planned.send_signal(PLAYER_B, generation, payload),
		"signal without a session plan refused"
	)
	_assert_string_contains(errors[0], "session plan", "no-plan diagnostic")

	_inject_session_plan(fake, generation)
	var before: int = fake.sent_text.size()
	_assert_equal(OK, planned.send_signal(PLAYER_B, generation, payload), "send_signal")
	var expected_signal := SFMessagesScript.encode(
		SFMessagesScript.peer_signal(PLAYER_B, generation, payload)
	)
	_assert_equal(expected_signal, fake.sent_text[before], "send_signal wire bytes")
	_assert_equal(
		ERR_INVALID_PARAMETER,
		planned.send_signal(PLAYER_B, "40000000-0000-0000-0000-000000000009", payload),
		"stale generation refused"
	)
	_assert_equal(
		ERR_INVALID_PARAMETER,
		planned.send_signal(PLAYER_B, "", payload),
		"empty generation refused on a real plan"
	)
	_assert_equal(3, errors.size(), "every signal refusal explains itself")

	_assert_equal(
		ERR_INVALID_DATA,
		planned.send_signal(PLAYER_B, generation, null),
		"null signal payload refused locally"
	)
	_assert_equal(
		ERR_INVALID_DATA,
		planned.send_signal("", generation, {"Offer": "s"}),
		"empty peer refused locally"
	)

	_assert_equal(
		OK,
		planned.send_transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true),
		"send_transport_status"
	)
	var expected_status := SFMessagesScript.encode(
		SFMessagesScript.transport_status("webrtc", true)
	)
	_assert_equal(expected_status, fake.sent_text[before + 1], "status wire bytes")

	_assert_equal(
		ERR_INVALID_DATA,
		planned.send_transport_status(SFSessionTypesScript.TransportKind.UNKNOWN, true),
		"unknown transport refused locally"
	)
	var pre_negotiation := _make_authenticated_client()
	_assert_equal(
		ERR_UNAVAILABLE,
		pre_negotiation.send_transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true),
		"transport status refused pre-negotiation"
	)
	_assert_equal(before + 2, fake.sent_text.size(), "refused sends put nothing on the wire")
	planned.free()
	pre_negotiation.free()
	_done()


func _test_signal_gate_tracks_plan_identity() -> void:
	# The gate rides the latest authoritative plan: legacy plans (generation
	# omitted) keep the "" wire shape, re-plans restale the old generation,
	# and room-scoped teardown ends the gate (issue #330).
	var client: SignalFishClientScript = _runner.call("_make_in_room_client")
	var fake: SFFakeTransportScript = client.transport
	var errors: Array[String] = _track_protocol_errors(client)
	var v3_info: Dictionary = _runner.call("_protocol_info")
	v3_info["protocol_version"] = 3
	fake.inject_server_message({"type": "ProtocolInfo", "data": v3_info})
	var generation := "40000000-0000-0000-0000-000000000001"
	var payload: Dictionary = {"Offer": "v=0"}

	_inject_session_plan(fake, "")
	var legacy_before: int = fake.sent_text.size()
	_assert_equal(OK, client.send_signal(PLAYER_B, "", payload), "legacy generation sent")
	_assert_equal(
		SFMessagesScript.encode(SFMessagesScript.peer_signal(PLAYER_B, "", payload)),
		fake.sent_text[legacy_before],
		"legacy signal omits generation"
	)
	_assert_equal(
		ERR_INVALID_PARAMETER,
		client.send_signal(PLAYER_B, generation, payload),
		"real generation refused on a legacy plan"
	)

	_inject_session_plan(fake, generation)
	_assert_equal(
		ERR_INVALID_PARAMETER,
		client.send_signal(PLAYER_B, "", payload),
		"legacy generation goes stale on a re-plan"
	)
	_assert_equal(OK, client.send_signal(PLAYER_B, generation, payload), "re-plan re-arms the gate")

	# Every authoritative baseline disarms the gate (rust `set_room` parity):
	# a duplicate RoomJoined must not let the previous plan keep sending.
	fake.inject_server_message({"type": "RoomJoined", "data": _runner.call("_room_joined_data")})
	_assert_equal(
		ERR_UNAVAILABLE,
		client.send_signal(PLAYER_B, generation, payload),
		"duplicate baseline disarms the gate"
	)
	_inject_session_plan(fake, generation)
	_assert_equal(OK, client.send_signal(PLAYER_B, generation, payload), "next plan re-arms")

	fake.inject_server_message({"type": "RoomLeft"})
	_assert_equal(
		ERR_UNAVAILABLE,
		client.send_signal(PLAYER_B, generation, payload),
		"room left ends the plan gate"
	)
	# A plan only reaches room members, so re-arming rides the next baseline.
	fake.inject_server_message({"type": "RoomJoined", "data": _runner.call("_room_joined_data")})
	_inject_session_plan(fake, generation)
	_assert_equal(OK, client.send_signal(PLAYER_B, generation, payload), "next baseline re-arms")
	_assert_equal(4, errors.size(), "every identity refusal explains itself")
	client.free()
	_done()


func _inject_session_plan(fake: SFFakeTransportScript, generation: String) -> void:
	fake.inject_server_message(
		{"type": "SessionPlan", "data": ClientFixtures.session_plan_data(generation)}
	)


func _test_connect_token_reaches_wire() -> void:
	# Credential rides Authenticate as the upstream connect_token field (rust SDK 0.14.0, issue #33).
	var config := _make_config()
	config.credential = "sfct_v1.tenant-secret"
	var credentialed := _connect_new_client(config)
	var credentialed_fake: SFFakeTransportScript = credentialed.transport
	credentialed_fake.inject_open()
	var expected := SFMessagesScript.encode(
		SFMessagesScript.authenticate(
			"test-app", "0.1.0", "linux", "json", null, null, null, null, "sfct_v1.tenant-secret"
		)
	)
	_assert_equal([expected], credentialed_fake.sent_text, "credential rides connect_token")
	credentialed.free()

	var anonymous := _connect_new_client(_make_config())
	var anonymous_fake: SFFakeTransportScript = anonymous.transport
	anonymous_fake.inject_open()
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.authenticate("test-app", "0.1.0", "linux", "json")
			)
		],
		anonymous_fake.sent_text,
		"unset credential keeps authenticate bytes unchanged"
	)
	anonymous.free()

	var wrong_type := SFMessagesScript.authenticate(
		"a", null, null, null, null, null, null, null, 5
	)
	_assert_equal(false, SFMessagesScript.is_valid_message(wrong_type), "non-string token refused")
	_assert_string_contains(
		SFMessagesScript.validation_error(wrong_type), "connect_token", "error names the field"
	)
	_done()


## Issue #76: the encode boundary is the last-resort JSON-shape net. A
## payload that skips the builder whitelist (ConnectionInfo.custom.data)
## must surface as ERR_INVALID_DATA + protocol_error with nothing on the
## wire — never as an empty text frame.


func _test_encode_boundary_refuses_unserializable_payload() -> void:
	var client := _make_authenticated_client()
	var fake: SFFakeTransportScript = client.transport
	var errors: Array[String] = _track_protocol_errors(client)
	var info: SFTypesScript.ConnectionInfo = SFTypesScript.ConnectionInfo.new(
		{"type": "custom", "data": {"deep": Vector2(1, 2)}}
	)
	var baseline: int = fake.sent_text.size()
	_assert_equal(
		ERR_INVALID_DATA, client.provide_connection_info(info), "unserializable custom data refused"
	)
	_assert_equal(baseline, fake.sent_text.size(), "refused payload sends nothing")
	_assert_equal(1, errors.size(), "boundary refusal emits one protocol_error")
	_assert_string_contains(
		str(errors[0]), "not losslessly JSON-representable", "protocol_error names the cause"
	)
	var stringy := SFTypesScript.ConnectionInfo.new({"type": "custom", "data": {"deep": "ok"}})
	_assert_equal(OK, client.provide_connection_info(stringy), "JSON custom data accepted")
	_assert_equal(baseline + 1, fake.sent_text.size(), "accepted payload sends exactly one frame")
	client.free()
	_done()


func _assert_string_contains(actual: String, expected_substring: String, label: String) -> bool:
	if actual.find(expected_substring) == -1:
		_failures.append(
			(
				"%s: expected %s to contain %s"
				% [label, var_to_str(actual), var_to_str(expected_substring)]
			)
		)
		return false
	return true


func _promotion_client(requested: bool, echoed: bool, version: int) -> SignalFishClientScript:
	var config := _make_config()
	config.protocol_version = 3
	if requested:
		config.requested_capabilities = PackedStringArray(["room_operation_ids"])
	var client := _connect_new_client(config)
	var fake: SFFakeTransportScript = client.transport
	fake.inject_open()
	var protocol := ClientFixtures.protocol_info()
	protocol["protocol_version"] = version
	protocol["capabilities"] = ["room_operation_ids"] if echoed else []
	fake.inject_server_message({"type": "ProtocolInfo", "data": protocol})
	fake.inject_server_message(
		{"type": "Authenticated", "data": ClientFixtures.authenticated_data()}
	)
	return client


func _promotion_room(fake: SFFakeTransportScript, state := "finalized") -> void:
	var room := ClientFixtures.room_joined_data({"lobby_state": state})
	fake.inject_server_message({"type": "RoomJoined", "data": room})


func _promotion_relay_plan(fake: SFFakeTransportScript) -> void:
	(
		fake
		. inject_server_message(
			{
				"type": "SessionPlan",
				"data":
				{
					"generation": "40000000-0000-0000-0000-000000000001",
					"topology": "relay",
					"transport": "relay",
					"peers": [],
					"fallback": "relay",
				},
			}
		)
	)


func _promotion_reply(
	fake: SFFakeTransportScript, operation_id: String, result_type: String, payload: Dictionary
) -> void:
	(
		fake
		. inject_server_message(
			{
				"type": "RoomOperationResult",
				"data":
				{
					"operation_id": operation_id,
					"result": {"type": result_type, "data": payload},
				},
			}
		)
	)


func _promotion_request_id(fake: SFFakeTransportScript) -> String:
	if fake.sent_text.is_empty():
		_failures.append("no promotion request on transport")
		return ""
	var wire: String = fake.sent_text.back()
	var request: Dictionary = JSON.parse_string(wire)
	var request_data: Dictionary = request.get("data", {})
	var operation_id: String = request_data.get("operation_id", "")
	_assert_equal(
		(
			'{"type":"RoomOperation","data":{"operation_id":"%s","operation":{"type":"PromoteToMesh"}}}'
			% operation_id
		),
		wire,
		"promotion uses the server's exact v3 wire request"
	)
	return operation_id


func _test_mesh_promotion() -> void:
	for settings: Array in [[false, true, 3], [true, false, 3], [true, true, 2]]:
		var requested: bool = settings[0]
		var echoed: bool = settings[1]
		var version: int = settings[2]
		var refused_client := _promotion_client(requested, echoed, version)
		var refused_fake: SFFakeTransportScript = refused_client.transport
		_promotion_room(refused_fake)
		_promotion_relay_plan(refused_fake)
		_assert_equal(ERR_UNAVAILABLE, refused_client.promote_to_mesh(), "requires negotiation")
		_assert_equal(1, refused_fake.sent_text.size(), "unnegotiated promotion is unsent")
		refused_client.free()

	var client := _promotion_client(true, true, 3)
	var fake: SFFakeTransportScript = client.transport
	var results: Array[SFSessionTypesScript.RoomOperationResultInfo] = []
	var generic: Array[String] = []
	var events: Array[String] = []
	var errors := _track_protocol_errors(client)
	client.server_error.connect(func(message: String, _code: int) -> void: errors.append(message))
	client.room_operation_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			generic.append(result.operation_id)
	)
	client.mesh_promotion_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			events.append("result")
			results.append(result)
	)
	client.session_plan.connect(
		func(_plan: SFSessionTypesScript.SessionPlanInfo) -> void: events.append("plan")
	)

	_assert_equal(ERR_UNAVAILABLE, client.promote_to_mesh(), "requires player room")
	_promotion_room(fake, "lobby")
	_promotion_relay_plan(fake)
	_assert_equal(ERR_UNAVAILABLE, client.promote_to_mesh(), "requires finalization")
	_promotion_room(fake)
	_assert_equal(ERR_UNAVAILABLE, client.promote_to_mesh(), "requires live relay plan")
	_promotion_relay_plan(fake)
	events.clear()

	fake.buffered_amount = 200_000_000
	_assert_equal(ERR_BUSY, client.promote_to_mesh(), "client send cap reaches caller")
	fake.buffered_amount = 0
	fake.busy_on_send = true
	_assert_equal(ERR_BUSY, client.promote_to_mesh(), "transport backpressure reaches caller")
	_assert_equal(1, fake.sent_text.size(), "preconditions and backpressure send no frame")
	fake.busy_on_send = false
	_assert_equal(OK, client.promote_to_mesh(), "backpressure releases pending slot")
	var first_id := _promotion_request_id(fake)
	_assert_equal(ERR_BUSY, client.promote_to_mesh(), "one pending promotion per room")
	_assert_equal(2, fake.sent_text.size(), "duplicate request is unsent")

	var refusal := {
		"reason": "seat does not support mesh", "error_code": "ROOM_SESSION_INCOMPATIBLE"
	}
	var foreign_id := "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
	_promotion_reply(fake, foreign_id, "OperationFailed", refusal)
	_promotion_reply(fake, first_id, "PlayerBanned", {"player_id": PLAYER_B})
	_assert_equal([], results, "foreign id and mismatched variant leave pending request")
	_promotion_reply(fake, first_id, "OperationFailed", refusal)
	_promotion_reply(fake, first_id, "OperationFailed", refusal)
	if _assert_equal(1, results.size(), "matching refusal delivered once"):
		_assert_equal("OperationFailed", results[0].result_type, "typed refusal variant")
		_assert_equal(refusal, results[0].data, "refusal reason and code preserved")
	_assert_equal(
		[foreign_id, first_id, first_id, first_id], generic, "generic result signal preserved"
	)
	_assert_equal([], errors, "server refusal uses typed result only")
	_assert_equal(["result"], events, "refusal does not publish a plan")

	_assert_equal(OK, client.promote_to_mesh(), "refusal releases pending slot")
	var second_id := _promotion_request_id(fake)
	_assert_equal(false, first_id == second_id, "retry uses a fresh operation id")
	var mesh_generation := "40000000-0000-0000-0000-000000000002"
	fake.inject_server_message(
		{"type": "SessionPlan", "data": ClientFixtures.session_plan_data(mesh_generation)}
	)
	_promotion_reply(fake, second_id, "SessionPromoted", {"generation": mesh_generation})
	if _assert_equal(2, results.size(), "matching success delivered once"):
		_assert_equal("SessionPromoted", results[1].result_type, "typed success variant")
		_assert_equal(mesh_generation, results[1].data.get("generation"), "result generation")
	_assert_equal(["result", "plan", "result"], events, "wire order and single plan publication")
	_assert_equal(ERR_UNAVAILABLE, client.promote_to_mesh(), "mesh plan refuses another promotion")
	client.free()
	_done()


func _test_mesh_promotion_lifetime() -> void:
	var client := _promotion_client(true, true, 3)
	var fake: SFFakeTransportScript = client.transport
	var results: Array[String] = []
	var nested_requests: Array[int] = []
	client.mesh_promotion_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			results.append(result.operation_id)
			nested_requests.append(client.promote_to_mesh())
	)
	_promotion_room(fake)
	_promotion_relay_plan(fake)
	_assert_equal(OK, client.promote_to_mesh(), "original room submits promotion")
	var departed_id := _promotion_request_id(fake)
	fake.inject_server_message({"type": "RoomLeft"})
	_promotion_room(fake)
	_promotion_relay_plan(fake)
	_assert_equal(OK, client.promote_to_mesh(), "new room submits promotion")
	var current_id := _promotion_request_id(fake)
	var refusal := {"reason": "not eligible", "error_code": "INVALID_ROOM_STATE"}
	_promotion_reply(fake, departed_id, "OperationFailed", refusal)
	_assert_equal([], results, "departed room outcome cannot complete new request")
	_promotion_reply(fake, current_id, "OperationFailed", refusal)
	_assert_equal([current_id], results, "current room gets its result")
	_assert_equal([OK], nested_requests, "callback can submit immediately")
	var old_socket_id := _promotion_request_id(fake)

	client.close()
	var new_fake := SFFakeTransportScript.new()
	client.transport = new_fake
	_assert_equal(
		OK, client.connect_to_server("ws://example.test/socket"), "new physical connection"
	)
	new_fake.inject_open()
	new_fake.inject_server_message(
		{"type": "Authenticated", "data": ClientFixtures.authenticated_data()}
	)
	_promotion_room(new_fake)
	_promotion_relay_plan(new_fake)
	_assert_equal(ERR_UNAVAILABLE, client.promote_to_mesh(), "negotiation reset on redial")
	var protocol := ClientFixtures.protocol_info()
	protocol["protocol_version"] = 3
	protocol["capabilities"] = ["room_operation_ids"]
	new_fake.inject_server_message({"type": "ProtocolInfo", "data": protocol})
	_assert_equal(OK, client.promote_to_mesh(), "new socket submits after negotiation")
	var new_socket_id := _promotion_request_id(new_fake)
	_assert_equal(false, old_socket_id == new_socket_id, "redial does not reuse operation id")
	_promotion_reply(new_fake, old_socket_id, "OperationFailed", refusal)
	_assert_equal([current_id], results, "old socket outcome cannot complete new request")
	_promotion_reply(new_fake, new_socket_id, "OperationFailed", refusal)
	_assert_equal([current_id, new_socket_id], results, "new socket outcome completes")
	client.free()
	_done()


func _test_mesh_promotion_reentrant_result_order() -> void:
	var client := _promotion_client(true, true, 3)
	var fake: SFFakeTransportScript = client.transport
	var generic_ids: Array[String] = []
	var scoped_ids: Array[String] = []
	var refusal := {"reason": "not eligible", "error_code": "INVALID_ROOM_STATE"}
	client.room_operation_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			generic_ids.append(result.operation_id)
	)
	client.mesh_promotion_result.connect(
		func(result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			scoped_ids.append(result.operation_id)
			if scoped_ids.size() == 1:
				_assert_equal(OK, client.promote_to_mesh(), "reentrant promotion accepted")
				_promotion_reply(fake, _promotion_request_id(fake), "OperationFailed", refusal)
	)
	_promotion_room(fake)
	_promotion_relay_plan(fake)
	_assert_equal(OK, client.promote_to_mesh(), "initial promotion accepted")
	var first_id := _promotion_request_id(fake)
	_promotion_reply(fake, first_id, "OperationFailed", refusal)
	var nested_id := _promotion_request_id(fake)
	_assert_equal([first_id, nested_id], scoped_ids, "scoped replies keep received order")
	_assert_equal([first_id, nested_id], generic_ids, "generic replies keep received order")

	client.room_operation_result.connect(
		func(_result: SFSessionTypesScript.RoomOperationResultInfo) -> void:
			fake.inject_server_message({"type": "RoomLeft"}),
		CONNECT_ONE_SHOT
	)
	_assert_equal(OK, client.promote_to_mesh(), "final promotion accepted")
	_promotion_reply(fake, _promotion_request_id(fake), "OperationFailed", refusal)
	_assert_equal(
		[first_id, nested_id], scoped_ids, "room exit during generic callback retires reply"
	)
	client.free()
	_done()

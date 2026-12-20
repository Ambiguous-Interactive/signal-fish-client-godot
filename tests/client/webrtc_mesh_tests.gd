extends RefCounted

## WebRTC mesh glue tests (PLAN P3, issue #32). Deterministic: the mesh's
## peer-connection and multiplayer-peer factories are injected fakes, so no
## real WebRTC runs in fast gates (PLAN §8). Receives the client runner
## instance so connect/auth fakes stay defined in one place.

const SFFakeTransportScript = preload("res://tests/transport/sf_fake_transport.gd")
const SFLogScript = preload("res://addons/signal_fish/protocol/sf_log.gd")
const SFMessagesScript = preload("res://addons/signal_fish/protocol/sf_messages.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const SFTypeUtils = preload("res://addons/signal_fish/protocol/sf_type_utils.gd")
const SFErrorCodesScript = preload("res://addons/signal_fish/protocol/sf_error_codes.gd")
const SFWebRTCMeshScript = preload("res://addons/signal_fish/webrtc/sf_webrtc_mesh.gd")
const SignalFishClientScript = preload("res://addons/signal_fish/signal_fish_client.gd")
const SignalFishConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const ClientFixtures = preload("res://tests/client/client_fixtures.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")
const MeshIncarnationTests = preload("res://tests/client/mesh_incarnation_tests.gd")
const MeshChannelTests = preload("res://tests/client/mesh_channel_tests.gd")
const MeshRPCPeerTests = preload("res://tests/client/mesh_rpc_peer_tests.gd")
const MeshPacketTests = preload("res://tests/client/mesh_packet_tests.gd")
const MeshSetupTests = preload("res://tests/client/mesh_setup_tests.gd")
const SessionPlanAcceptanceTests = preload("res://tests/client/session_plan_acceptance_tests.gd")

const PLAYER_A := "10000000-0000-0000-0000-000000000001"
const PLAYER_B := "10000000-0000-0000-0000-000000000002"
const PLAYER_C := "10000000-0000-0000-0000-000000000003"
const PLAYER_D := "10000000-0000-0000-0000-000000000004"
# Pinned FNV-1a vectors: must stay stable across versions/platforms (peers
# derive ids independently); valid range 2..2^31-1 (1 = reserved server id).
const PLAYER_A_PEER_ID := 1186410739
const PLAYER_B_PEER_ID := 1186411174

const STUN := {"urls": ["stun:stun.example:3478"]}
const TURN := {"urls": ["turn:turn.example:3478"], "username": "alice", "credential": "turn-secret"}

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
		_test_engine_api_parity,
		_test_uuid_mapping_is_deterministic,
		_test_attach_and_detach_guards,
		_test_plan_opens_peers_and_reports_boundaries,
		_test_plan_before_room_baseline_is_ignored,
		_test_plan_replaces_fully,
		_test_host_webrtc_plan_links_only_the_host,
		_test_plan_peer_count_stays_bounded,
		_test_plan_flip_never_doubles_past_cap,
		_test_relay_queue_stays_bounded,
		_test_ice_replace_and_clear,
		_test_signal_gates,
		_test_new_peer_event_obey_flag,
		_test_new_peer_stream_stays_bounded,
		_test_mesh_diagnostics_are_pinned,
		_test_closing_window_suppresses_sends,
		_test_transport_status_boundary_survives_backpressure,
		_test_refused_relays_recover,
		_test_rate_limit_healing_stays_bounded,
		_test_teardown_paths,
		_test_dropped_peer_connections_are_freed,
		_test_out_of_tree_free_does_not_leak,
		_test_mesh_survives_engine_hostility,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)
	_failures.append_array(SessionPlanAcceptanceTests.run(self))
	_failures.append_array(MeshChannelTests.run(self))
	_failures.append_array(MeshPacketTests.run(self))
	_failures.append_array(MeshRPCPeerTests.run(self))
	_failures.append_array(MeshSetupTests.run(self))
	_failures.append_array(MeshIncarnationTests.run(self))


func _test_engine_api_parity() -> void:
	# Fakes duck-type the engine classes: a renamed engine method would silently
	# false-pass, so fail loudly if the API the mesh calls drifts.
	for method: String in [
		"create_mesh", "add_peer", "remove_peer", "has_peer", "get_peer", "close"
	]:
		_assert(
			ClassDB.class_has_method("WebRTCMultiplayerPeer", method),
			"WebRTCMultiplayerPeer.%s exists" % method
		)
	for method: String in [
		"initialize",
		"create_offer",
		"set_local_description",
		"set_remote_description",
		"add_ice_candidate",
		"poll",
		"close",
		"get_connection_state",
	]:
		_assert(
			ClassDB.class_has_method("WebRTCPeerConnection", method),
			"WebRTCPeerConnection.%s exists" % method
		)
	_done()


func _make_mesh() -> SFWebRTCMeshScript:
	var mesh := SFWebRTCMeshScript.new()
	var created: Array[FakePeerConnection] = []
	mesh.peer_connection_factory = func() -> Variant:
		var pc := FakePeerConnection.new()
		created.append(pc)
		return pc
	var multiplayer := FakeMultiplayerPeer.new()
	mesh.multiplayer_peer_factory = func() -> Variant: return multiplayer
	mesh.set_meta("created", created)
	mesh.set_meta("multiplayer", multiplayer)
	return mesh


func _mesh_peers(mesh: SFWebRTCMeshScript) -> Array[FakePeerConnection]:
	return mesh.get_meta("created")


func _mesh_multiplayer(mesh: SFWebRTCMeshScript) -> Variant:
	return mesh.get_meta("multiplayer")


func _attach(mesh: SFWebRTCMeshScript, client: SignalFishClientScript) -> void:
	_assert_equal(OK, mesh.attach(client), "mesh attach")


func _make_in_room_client() -> SignalFishClientScript:
	return _runner.call("_make_in_room_client")


func _make_reconnect_dial_client() -> SignalFishClientScript:
	var client := SignalFishClientScript.new()
	var errors := _track_protocol_errors(client)
	var config: SignalFishConfigScript = _runner.call("_make_config")
	config.endpoint_url = "ws://example.test/socket"
	_assert_equal(OK, client.configure(config), "configure")
	client.transport = SFFakeTransportScript.new()
	_assert_equal(
		OK,
		client.reconnect(PLAYER_A, "20000000-0000-0000-0000-000000000001", "dial-token-not-secret"),
		"reconnect dial"
	)
	var transport: SFFakeTransportScript = client.transport
	transport.inject_open()
	_assert_equal([], errors, "reconnect dial is error-free")
	return client


func _track_protocol_errors(client: SignalFishClientScript) -> Array[String]:
	return _runner.call("_track_protocol_errors", client)


func _inject_plan(
	client: SignalFishClientScript,
	peers: Array[Dictionary],
	generation: String = "40000000-0000-0000-0000-000000000001",
	transport: String = "webrtc",
	ice_servers: Variant = null,
	topology: String = "mesh",
	host: String = ""
) -> void:
	var data: Dictionary = {
		"generation": generation,
		"topology": topology,
		"transport": transport,
		"peers": peers,
		"fallback": "relay",
	}
	if ice_servers != null:
		data["ice_servers"] = ice_servers
	if not host.is_empty():
		data["host"] = host
	var fake_transport: SFFakeTransportScript = client.transport
	# The mesh relays through send_signal/send_transport_status, both gated on
	# the v3 negotiation. Duplicate ProtocolInfo stays a silent no-op (issue
	# #82), so re-injecting per plan is idempotent.
	var info := ClientFixtures.protocol_info()
	info["protocol_version"] = 3
	fake_transport.inject_server_message({"type": "ProtocolInfo", "data": info})
	fake_transport.inject_server_message({"type": "SessionPlan", "data": data})


func _peer(player_id: String, initiate: bool) -> Dictionary:
	return {
		"player_id": player_id,
		"player_name": "P",
		"is_authority": false,
		"initiate": initiate,
	}


func _sent_after(client: SignalFishClientScript, before: int) -> Array[String]:
	var fake_transport: SFFakeTransportScript = client.transport
	return fake_transport.sent_text.slice(before)


func _test_uuid_mapping_is_deterministic() -> void:
	_assert_equal(
		PLAYER_A_PEER_ID, SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_A), "pinned player A vector"
	)
	_assert_equal(PLAYER_B_PEER_ID, SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_B), "pinned B vector")
	_assert_equal(
		SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_A),
		SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_A),
		"mapping is pure"
	)
	_assert_not_equal(
		SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_A),
		SFWebRTCMeshScript.uuid_to_peer_id(PLAYER_B),
		"distinct uuids map apart"
	)
	for uuid: String in [PLAYER_A, PLAYER_B, PLAYER_C, PLAYER_D, ""]:
		var id: int = SFWebRTCMeshScript.uuid_to_peer_id(uuid)
		_assert(id >= 2 and id < 2147483648, "id in the valid non-server range for %s" % uuid)
	_done()


func _test_attach_and_detach_guards() -> void:
	var mesh := _make_mesh()
	_assert_equal(ERR_INVALID_PARAMETER, mesh.attach(null), "null client rejected")
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	_attach(mesh, client)
	_assert_equal(ERR_BUSY, mesh.attach(client), "double attach rejected")
	_assert_equal(0, errors.size(), "attach is silent")
	mesh.free()
	client.free()

	var second := _make_mesh()
	var second_client := _make_in_room_client()
	_attach(second, second_client)
	second.detach()
	_inject_plan(second_client, [_peer(PLAYER_B, true)])
	_assert_equal(0, second.get_peer_count(), "detached mesh ignores plans")
	_assert_equal(null, second.get_multiplayer_peer(), "detached mesh releases the peer")
	_attach(second, second_client)
	second.free()
	second_client.free()
	_done()


func _test_plan_opens_peers_and_reports_boundaries() -> void:
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)
	var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)

	_inject_plan(
		client,
		[_peer(PLAYER_B, true)],
		"40000000-0000-0000-0000-000000000001",
		"webrtc",
		[STUN, TURN]
	)
	var peers := _mesh_peers(mesh)
	_assert_equal(1, peers.size(), "plan opens one peer connection")
	var pc: FakePeerConnection = peers[0]
	_assert_equal(
		{"iceServers": [STUN, TURN]}, pc.initialize_config, "ice config carries the plan list"
	)
	_assert_equal([[pc, PLAYER_B_PEER_ID]], multiplayer.added, "mesh peer added with mapped id")
	_assert_equal(
		PLAYER_A_PEER_ID, multiplayer.mesh_id, "multiplayer id derives from the local uuid"
	)
	_assert_equal(1, pc.create_offer_calls, "initiate flag drives the offer")

	var fake_transport: SFFakeTransportScript = client.transport
	var before: int = fake_transport.sent_text.size()
	pc.emit_session_description_created("offer", "v=0")
	_assert_equal(["offer", "v=0"], pc.local_description, "local description set")
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.peer_signal(
					PLAYER_B, "40000000-0000-0000-0000-000000000001", {"Offer": "v=0"}
				)
			)
		],
		_sent_after(client, before),
		"offer relayed to the peer"
	)

	pc.emit_ice_candidate_created("legacy-data", 2, "cand:1")
	pc.emit_ice_candidate_created("", 0, "")
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.peer_signal(
					PLAYER_B, "40000000-0000-0000-0000-000000000001", {"IceCandidate": "cand:1"}
				)
			)
		],
		_sent_after(client, before + 1),
		"candidate relayed, end marker skipped"
	)
	(
		fake_transport
		. inject_server_message(
			{
				"type": "Signal",
				"data":
				{
					"from": PLAYER_B,
					"generation": "40000000-0000-0000-0000-000000000001",
					"signal": {"IceCandidate": "cand:2"},
				}
			}
		)
	)
	_assert_equal([["", 0, "cand:2"]], pc.added_candidates, "inbound candidate applied")

	(
		fake_transport
		. inject_server_message(
			{
				"type": "Signal",
				"data":
				{
					"from": PLAYER_B,
					"generation": "40000000-0000-0000-0000-000000000001",
					"signal": {"Answer": "v=1"}
				},
			}
		)
	)
	_assert_equal(["answer", "v=1"], pc.remote_description, "answer applied")

	pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
	mesh.poll()
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true)
			)
		],
		_sent_after(client, before + 2),
		"connected boundary reported once"
	)
	pc.poll_calls = 0
	mesh.poll()
	_assert_equal(1, pc.poll_calls, "poll pumps the connection")
	_assert_equal(before + 3, fake_transport.sent_text.size(), "no duplicate status")
	pc.state = 4  # WebRTCPeerConnection.STATE_FAILED
	mesh.poll()
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.transport_status(SFSessionTypesScript.TransportKind.WEBRTC, false)
			)
		],
		_sent_after(client, before + 3),
		"disconnected boundary reported once"
	)
	_assert_equal(0, errors.size(), "happy path emits no protocol errors")
	mesh.free()
	client.free()
	_done()


func _test_plan_before_room_baseline_is_ignored() -> void:
	var client: SignalFishClientScript = _runner.call("_make_authenticated_client")
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	_assert_equal(0, _mesh_peers(mesh).size(), "a pre-baseline plan opens no peer connections")
	var fake_transport: SFFakeTransportScript = client.transport
	_assert_equal([], fake_transport.sent_text.slice(1), "a pre-baseline plan relays no offers")
	fake_transport.inject_server_message(
		{"type": "RoomJoined", "data": _runner.call("_room_joined_data")}
	)
	_inject_plan(client, [_peer(PLAYER_B, true)], "40000000-0000-0000-0000-000000000002")
	_assert_equal(1, _mesh_peers(mesh).size(), "the baseline re-arms the mesh for the next plan")
	_assert_equal([], errors, "no spurious protocol_error")
	var mesh_witness: WeakRef = weakref(mesh)
	mesh.detach()
	mesh.free()
	_assert(mesh_witness.get_ref() == null, "the baseline test releases its mesh node")
	client.free()
	_done()


func _test_plan_replaces_fully() -> void:
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)

	_inject_plan(client, [_peer(PLAYER_B, true), _peer(PLAYER_C, false)])
	var peers := _mesh_peers(mesh)
	_assert_equal(2, peers.size(), "two peers opened")
	_assert_equal(1, peers[0].create_offer_calls, "B offers (server flag)")
	_assert_equal(0, peers[1].create_offer_calls, "C answers, never offers")
	var b_pc: FakePeerConnection = peers[0]
	var c_pc: FakePeerConnection = peers[1]
	_assert_equal(
		[[b_pc, PLAYER_B_PEER_ID]], multiplayer.added.slice(0, 1), "mesh peers added in plan order"
	)

	_inject_plan(client, [_peer(PLAYER_B, true), _peer(PLAYER_C, false)])
	_assert_equal(2, _mesh_peers(mesh).size(), "no extra connections")
	var retained: FakePeerConnection = _mesh_peers(mesh)[0]
	_assert(retained == b_pc, "B retained verbatim")
	_assert(not b_pc.closed, "retained peer untouched")

	_inject_plan(
		client,
		[_peer(PLAYER_B, true), _peer(PLAYER_C, true), _peer(PLAYER_D, false)],
		"40000000-0000-0000-0000-000000000002"
	)
	_assert_equal(5, _mesh_peers(mesh).size(), "both retained peers rebuilt, D added")
	_assert(b_pc.closed, "B rebuilt on generation change")
	_assert(c_pc.closed, "C rebuilt on role flip")
	var rebuilt := _mesh_peers(mesh).slice(2)
	_assert_equal(1, rebuilt[0].create_offer_calls, "rebuilt B offers again")
	_assert_equal(1, rebuilt[1].create_offer_calls, "rebuilt C now offers")
	_assert_equal(0, rebuilt[2].create_offer_calls, "D still answers")
	_assert_equal(5, multiplayer.added.size(), "3 opens + 2 rebuilds added")
	_assert_equal(2, multiplayer.removed.size(), "both stale peers removed on rebuild")

	_inject_plan(client, [_peer(PLAYER_B, true)], "40000000-0000-0000-0000-000000000002")
	_assert_equal(1, mesh.get_peer_count(), "absent peers dropped")
	var rebuilt_c: FakePeerConnection = rebuilt[1]
	var rebuilt_d: FakePeerConnection = rebuilt[2]
	_assert(rebuilt_c.closed, "C closed when dropped")
	_assert(rebuilt_d.closed, "D closed when dropped")
	_assert_equal(4, multiplayer.removed.size(), "C and D removed from the mesh roster")

	_inject_plan(client, [], "40000000-0000-0000-0000-000000000003", "relay")
	_assert_equal(0, mesh.get_peer_count(), "relay plan empties the mesh")
	var rebuilt_b: FakePeerConnection = rebuilt[0]
	_assert(rebuilt_b.closed, "B closed on relay reset")
	_assert(not multiplayer.closed, "multiplayer peer survives plan churn until teardown")

	# A host+direct plan carries peers but no WebRTC data path: the mesh must
	# not open connections whose signals would be gated away.
	_inject_plan(
		client,
		[_peer(PLAYER_C, true)],
		"40000000-0000-0000-0000-000000000004",
		"direct",
		null,
		"host"
	)
	_assert_equal(0, mesh.get_peer_count(), "non-webrtc plan with peers stays empty")
	_assert_equal(5, multiplayer.added.size(), "no peer opened for the direct plan")
	mesh.free()
	client.free()
	_done()


## Issue #613: a host plan over WebRTC lists only the host for a client, and
## every client for the host (server docs/architecture/handoff-and-topologies.md).
## The mesh opens one link per listed peer, so a client holds one link and only
## the host's links grow with the room. The mesh-guide room-size advice relies on it.
func _test_host_webrtc_plan_links_only_the_host() -> void:
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(
		client,
		[_peer(PLAYER_B, true)],
		"40000000-0000-0000-0000-000000000001",
		"webrtc",
		null,
		"host",
		PLAYER_B
	)
	var client_links := _mesh_peers(mesh)
	_assert_equal(1, client_links.size(), "a client opens one link, to the host")
	_assert_equal(1, client_links[0].create_offer_calls, "the client offers to the host")
	_assert_equal(1, mesh.get_peer_count(), "the client's mesh holds only the host")
	mesh.free()
	client.free()

	var host_client := _make_in_room_client()
	var host_mesh := _make_mesh()
	_attach(host_mesh, host_client)
	_inject_plan(
		host_client,
		[_peer(PLAYER_B, false), _peer(PLAYER_C, false), _peer(PLAYER_D, false)],
		"40000000-0000-0000-0000-000000000001",
		"webrtc",
		null,
		"host",
		PLAYER_A
	)
	var host_links := _mesh_peers(host_mesh)
	_assert_equal(3, host_links.size(), "the host opens one link per client")
	for link: FakePeerConnection in host_links:
		_assert_equal(0, link.create_offer_calls, "the host answers every client")
	_assert_equal(3, host_mesh.get_peer_count(), "the host's mesh holds every client")
	host_mesh.free()
	host_client.free()
	_done()


## Issue #274: a hostile plan must not open an unbounded number of peer
## connections (precedent: `MAX_MISSED_EVENTS` — cap plus one diagnostic).


func _test_plan_peer_count_stays_bounded() -> void:
	var cap := SFTypeUtils.MAX_TRACKED_PEERS
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)
	var peers: Array[Dictionary] = []
	for index: int in cap + 1:
		peers.append(_peer("000000bb-0000-0000-0000-%012d" % index, index % 2 == 0))
	_inject_plan(client, peers)
	_assert_equal(cap, mesh.get_peer_count(), "over-cap plan opens only the cap")
	_assert_equal(cap, _mesh_peers(mesh).size(), "one connection per retained peer")
	_assert_equal(cap, multiplayer.added.size(), "retained peers join the multiplayer roster")
	mesh.free()
	client.free()
	_done()


## Issue #335: a full-roster plan flip drops the old generation before
## opening the new one, so live peer connections never exceed the cap.


func _test_plan_flip_never_doubles_past_cap() -> void:
	var cap := SFTypeUtils.MAX_TRACKED_PEERS
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	var created: Array[FakePeerConnection] = mesh.get_meta("created")
	mesh.peer_connection_factory = func() -> Variant:
		var pc := FakePeerConnection.new()
		var live := 1
		for connection: FakePeerConnection in created:
			if not connection.closed:
				live += 1
		pc.live_at_creation = live
		created.append(pc)
		return pc
	var first: Array[Dictionary] = []
	var second: Array[Dictionary] = []
	for index: int in cap:
		first.append(_peer("000000ee-0000-0000-0000-%012d" % index, index % 2 == 0))
		second.append(_peer("000000ff-0000-0000-0000-%012d" % index, index % 2 == 0))
	_inject_plan(client, first)
	_assert_equal(cap, mesh.get_peer_count(), "the first generation fills the cap")
	_inject_plan(client, second, "40000000-0000-0000-0000-000000000002")
	_assert_equal(cap, mesh.get_peer_count(), "the flip lands at the cap")
	var peak := 0
	for connection: FakePeerConnection in created:
		peak = maxi(peak, connection.live_at_creation)
	_assert(peak <= cap, "live connections never exceed the cap (peak %d)" % peak)
	mesh.free()
	client.free()
	_done()


## Issue #335: the per-peer relay queue stays bounded even when the retry
## budget never fires (no consecutive refusals); overflow refuses the newest
## signal, so the Offer-first order survives.


func _test_relay_queue_stays_bounded() -> void:
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)
	var fake_transport: SFFakeTransportScript = client.transport
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var pc: FakePeerConnection = _mesh_peers(mesh)[0]
	fake_transport.buffered_amount = 262145
	var lines: Array[String] = _captured_log_lines(
		func() -> void:
			pc.emit_session_description_created("offer", "v=0")
			for index: int in SFWebRTCMeshScript.MAX_PENDING_RELAYS + 1:
				pc.emit_ice_candidate_created("", index, "cand:%d" % index)
	)
	var entry: SFWebRTCMeshScript._MeshPeer = mesh._peers[PLAYER_B]
	_assert_equal(
		SFWebRTCMeshScript.MAX_PENDING_RELAYS,
		entry.pending_signals.size(),
		"the relay queue clamps to the cap"
	)
	_assert_equal({"Offer": "v=0"}, entry.pending_signals[0], "the offer keeps the queue head")
	_assert_equal(2, lines.size(), "each refused signal logs exactly once")
	for line: String in lines:
		_assert(line.contains("relay queue"), "the refusal names the queue: %s" % line)
	_assert_equal(1, errors.size(), "only the direct refusal is a protocol error")
	# The last refused candidate became last_relayed without entering the
	# queue; the healing re-queue must not push past the cap either.
	_inject_server_error(client, "SIGNAL_RATE_LIMITED")
	_assert_equal(
		SFWebRTCMeshScript.MAX_PENDING_RELAYS,
		entry.pending_signals.size(),
		"the healing re-queue respects the cap"
	)
	mesh.free()
	client.free()
	_done()


func _test_ice_replace_and_clear() -> void:
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	# RoomJoined pre-gather seeds ICE until the first plan lands.
	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.inject_server_message(
		{"type": "RoomJoined", "data": _runner.call("_room_joined_data", {"ice_servers": [TURN]})}
	)
	_inject_plan(
		client, [_peer(PLAYER_B, false)], "40000000-0000-0000-0000-000000000001", "webrtc", []
	)
	_assert_equal([], _mesh_peers(mesh)[0].initialize_config["iceServers"], "empty plan clears ICE")
	var clear_pc: FakePeerConnection = _mesh_peers(mesh)[0]

	_inject_plan(
		client, [_peer(PLAYER_C, false)], "40000000-0000-0000-0000-000000000002", "webrtc", [STUN]
	)
	_assert_equal([STUN], _mesh_peers(mesh)[1].initialize_config["iceServers"], "plan ICE applied")
	_assert(clear_pc.closed, "previous-generation peer rebuilt")
	mesh.free()
	client.free()
	_done()


func _test_signal_gates() -> void:
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)

	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.inject_server_message(
		{
			"type": "Signal",
			"data":
			{"from": PLAYER_B, "generation": "40000000-0000-0000-0000-000000000001", "signal": {}}
		}
	)
	_assert_equal(0, mesh.get_peer_count(), "no peers without a plan")

	_inject_plan(client, [_peer(PLAYER_B, false)])
	var pc: FakePeerConnection = _mesh_peers(mesh)[0]
	var discards := [
		[
			"wrong generation",
			{
				"from": PLAYER_B,
				"generation": "40000000-0000-0000-0000-000000000009",
				"signal": {"Answer": "x"}
			}
		],
		[
			"unknown sender",
			{
				"from": PLAYER_C,
				"generation": "40000000-0000-0000-0000-000000000001",
				"signal": {"Answer": "x"}
			}
		],
		[
			"non-dictionary payload",
			{"from": PLAYER_B, "generation": "40000000-0000-0000-0000-000000000001", "signal": "x"}
		],
		[
			"opaque payload",
			{
				"from": PLAYER_B,
				"generation": "40000000-0000-0000-0000-000000000001",
				"signal": {"Zorp": 1}
			}
		],
	]
	for discard: Array in discards:
		fake_transport.inject_server_message({"type": "Signal", "data": discard[1]})
		_assert_equal([], pc.remote_description, "%s discarded" % discard[0])
	_assert_equal(0, errors.size(), "discards stay silent")
	_assert_equal(1, mesh.get_peer_count(), "signals never invent or remove peers")

	_inject_plan(client, [], "40000000-0000-0000-0000-000000000002", "relay")
	(
		fake_transport
		. inject_server_message(
			{
				"type": "Signal",
				"data":
				{
					"from": PLAYER_B,
					"generation": "40000000-0000-0000-0000-000000000002",
					"signal": {"Answer": "x"}
				},
			}
		)
	)
	_assert_equal(0, mesh.get_peer_count(), "relay gate holds")
	mesh.free()
	client.free()
	_done()


func _test_new_peer_event_obey_flag() -> void:
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [], "40000000-0000-0000-0000-000000000001")

	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.inject_server_message(
		{"type": "NewPeer", "data": {"peer_id": PLAYER_B, "you_initiate": true}}
	)
	_assert_equal(1, mesh.get_peer_count(), "new peer opened")
	_assert_equal(1, _mesh_peers(mesh)[0].create_offer_calls, "you_initiate drives the offer")

	fake_transport.inject_server_message(
		{"type": "NewPeer", "data": {"peer_id": PLAYER_B, "you_initiate": false}}
	)
	_assert_equal(1, mesh.get_peer_count(), "duplicate new_peer ignored")
	_assert_equal(1, _mesh_peers(mesh)[0].create_offer_calls, "role never flipped locally")

	_inject_plan(client, [], "40000000-0000-0000-0000-000000000002", "relay")
	fake_transport.inject_server_message(
		{"type": "NewPeer", "data": {"peer_id": PLAYER_C, "you_initiate": true}}
	)
	_assert_equal(0, mesh.get_peer_count(), "relay plan gates new_peer")
	mesh.free()
	client.free()
	_done()


## Issue #274: NewPeer is additive membership, so a hostile stream between
## plans must not open unbounded peer connections (log-only diagnostic by
## mesh design; the state bound is the pinned contract here).


func _test_new_peer_stream_stays_bounded() -> void:
	var cap := SFTypeUtils.MAX_TRACKED_PEERS
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [], "40000000-0000-0000-0000-000000000001")
	var fake_transport: SFFakeTransportScript = client.transport
	for index: int in cap + 1:
		(
			fake_transport
			. inject_server_message(
				{
					"type": "NewPeer",
					"data":
					{
						"peer_id": "000000cc-0000-0000-0000-%012d" % index,
						"you_initiate": index % 2 == 0,
					}
				}
			)
		)
	_assert_equal(cap, mesh.get_peer_count(), "NewPeer stream opens at most the cap")
	mesh.free()
	client.free()
	_done()


func _captured_log_lines(drive: Callable) -> Array[String]:
	var lines: Array[String] = []
	SFLogScript.sink = func(line: String) -> void: lines.append(line)
	drive.call()
	SFLogScript.sink = Callable()
	return lines


# Issue #277: every mesh refusal surfaces exactly one diagnostic naming the
# cap or cause; the SFLog capture sink pins the rendered lines without
# touching stdout.
func _test_mesh_diagnostics_are_pinned() -> void:
	var cap := SFTypeUtils.MAX_TRACKED_PEERS
	var over_cap_plan := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := _make_mesh()
			_attach(mesh, client)
			var peers: Array[Dictionary] = []
			for index: int in cap + 1:
				peers.append(_peer("000000dd-0000-0000-0000-%012d" % index, false))
			_inject_plan(client, peers)
			mesh.free()
			client.free()
	)
	_assert_equal(
		["[signal_fish] mesh: plan exceeds %d peers; dropped 1" % cap],
		over_cap_plan,
		"over-cap plan names the cap and the drop count"
	)

	var over_cap_new_peer := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := _make_mesh()
			_attach(mesh, client)
			_inject_plan(client, [], "40000000-0000-0000-0000-000000000001")
			var fake_transport: SFFakeTransportScript = client.transport
			for index: int in cap:
				var hostile_peer := "000000ee-0000-0000-0000-%012d" % index
				fake_transport.inject_server_message(
					{"type": "NewPeer", "data": {"peer_id": hostile_peer, "you_initiate": false}}
				)
			fake_transport.inject_server_message(
				{"type": "NewPeer", "data": {"peer_id": PLAYER_B, "you_initiate": false}}
			)
			mesh.free()
			client.free()
	)
	_assert_equal(
		["[signal_fish] mesh: peer count is at cap %d; NewPeer not tracked" % cap],
		over_cap_new_peer,
		"a NewPeer at the cap names the cap"
	)

	var refused_initialize := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := SFWebRTCMeshScript.new()
			mesh.peer_connection_factory = func() -> Variant:
				var pc := FakePeerConnection.new()
				pc.initialize_result = ERR_UNAVAILABLE
				return pc
			mesh.multiplayer_peer_factory = func() -> Variant: return FakeMultiplayerPeer.new()
			_attach(mesh, client)
			_inject_plan(client, [_peer(PLAYER_B, true)])
			mesh.free()
			client.free()
	)
	_assert_equal(
		["[signal_fish] mesh: peer connection refused (%d)" % ERR_UNAVAILABLE],
		refused_initialize,
		"an initialize refusal names the engine error"
	)

	var refused_add_peer := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := _make_mesh()
			var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)
			multiplayer.add_peer_result = ERR_UNAVAILABLE
			_attach(mesh, client)
			_inject_plan(client, [_peer(PLAYER_B, true)])
			mesh.free()
			client.free()
	)
	_assert_equal(
		["[signal_fish] mesh: add_peer refused (%d)" % ERR_UNAVAILABLE],
		refused_add_peer,
		"an add_peer refusal names the engine error"
	)

	var exhausted_relay := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := _make_mesh()
			mesh.signal_retry_msec = 0
			mesh.signal_retry_budget = 2
			_attach(mesh, client)
			_inject_plan(client, [_peer(PLAYER_B, true)])
			var fake_transport: SFFakeTransportScript = client.transport
			fake_transport.buffered_amount = 262145  # over the client's 256 KiB cap
			var pc: FakePeerConnection = _mesh_peers(mesh)[0]
			pc.emit_session_description_created("offer", "v=0")
			mesh.poll()
			mesh.free()
			client.free()
	)
	_assert_equal(
		[
			(
				"[signal_fish] mesh: signal relay to %s dropped after %d refused attempts"
				% [PLAYER_B, 2]
			)
		],
		exhausted_relay,
		"an exhausted relay queue drops loudly once"
	)

	var refused_create_mesh := _captured_log_lines(
		func() -> void:
			var client := _make_in_room_client()
			var mesh := _make_mesh()
			var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)
			multiplayer.create_mesh_result = ERR_UNAVAILABLE
			_attach(mesh, client)
			_inject_plan(client, [_peer(PLAYER_B, true)])
			mesh.free()
			client.free()
	)
	_assert_equal(
		["[signal_fish] mesh: create_mesh refused (%d)" % ERR_UNAVAILABLE],
		refused_create_mesh,
		"a create_mesh refusal names the engine error"
	)
	_done()


func _test_closing_window_suppresses_sends() -> void:
	# Issue #73: with a user close() in flight the mesh still ticks, but its
	# sends would be refused with a spurious protocol_error; they stay silent
	# and teardown resolves the boundary instead.
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var pc: FakePeerConnection = _mesh_peers(mesh)[0]
	pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
	mesh.poll()
	var fake_transport: SFFakeTransportScript = client.transport
	var baseline: int = fake_transport.sent_text.size()
	_assert(baseline > 0, "connected boundary reported before the close")

	# CLOSING: the close frame has not been observed, so the mesh is attached
	# and its callbacks can still fire.
	client._connection_state = SignalFishClientScript.ConnectionState.CLOSING
	pc.state = 4  # WebRTCPeerConnection.STATE_FAILED
	mesh.poll()
	pc.emit_session_description_created("answer", "v=late")
	pc.emit_ice_candidate_created("", 0, "cand:late")
	_assert_equal(baseline, fake_transport.sent_text.size(), "closing window sends nothing")
	_assert_equal(0, errors.size(), "closing window emits no spurious protocol errors")
	mesh.free()
	client.free()
	_done()


## Issue #102: a boundary report refused under backpressure must stay armed —
## it retries (throttled to one attempt per interval, like the heartbeat's
## backpressured beats) instead of the edge being consumed and the report
## lost for the session.


func _test_transport_status_boundary_survives_backpressure() -> void:
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	mesh.transport_status_retry_msec = 0
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var pc: FakePeerConnection = _mesh_peers(mesh)[0]
	var fake_transport: SFFakeTransportScript = client.transport
	var baseline: int = fake_transport.sent_text.size()
	var status_true := SFMessagesScript.encode(
		SFMessagesScript.transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true)
	)

	pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
	fake_transport.buffered_amount = 262145  # over the client's 256 KiB cap
	mesh.poll()
	_assert_equal(baseline, fake_transport.sent_text.size(), "backpressured report not sent")
	_assert_equal(1, errors.size(), "backpressure surfaces loudly")

	fake_transport.buffered_amount = 0
	mesh.poll()
	_assert_equal([status_true], _sent_after(client, baseline), "report rides the next update")
	mesh.poll()
	_assert_equal(baseline + 1, fake_transport.sent_text.size(), "no duplicate after success")
	_assert_equal([], errors.slice(1), "no further errors")

	# The disconnect edge re-arms the same way (issue #102).
	var status_false := SFMessagesScript.encode(
		SFMessagesScript.transport_status(SFSessionTypesScript.TransportKind.WEBRTC, false)
	)
	pc.state = 4  # WebRTCPeerConnection.STATE_FAILED
	fake_transport.buffered_amount = 262145
	mesh.poll()
	_assert_equal(
		baseline + 1, fake_transport.sent_text.size(), "backpressured disconnect report not sent"
	)
	fake_transport.buffered_amount = 0
	mesh.poll()
	_assert_equal([status_false], _sent_after(client, baseline + 1), "disconnect report retried")
	mesh.free()
	client.free()

	# A refused retry waits out its interval instead of erroring per frame.
	var throttled_client := _make_in_room_client()
	var throttled_errors := _track_protocol_errors(throttled_client)
	var throttled_mesh := _make_mesh()
	throttled_mesh.transport_status_retry_msec = 60000
	_attach(throttled_mesh, throttled_client)
	_inject_plan(throttled_client, [_peer(PLAYER_B, true)])
	var throttled_pc: FakePeerConnection = _mesh_peers(throttled_mesh)[0]
	var throttled_transport: SFFakeTransportScript = throttled_client.transport
	var throttled_baseline: int = throttled_transport.sent_text.size()
	throttled_pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
	throttled_transport.buffered_amount = 262145
	throttled_mesh.poll()
	throttled_mesh.poll()
	throttled_mesh.poll()
	_assert_equal(
		throttled_baseline,
		throttled_transport.sent_text.size(),
		"throttled report stays silent for the interval"
	)
	_assert_equal(1, throttled_errors.size(), "throttle surfaces one error per interval")
	throttled_mesh.free()
	throttled_client.free()

	# A flap that resolves the edge drops the leftover retry deadline, so the
	# next genuine edge reports immediately instead of waiting out the
	# interval.
	var flap_client := _make_in_room_client()
	var flap_errors := _track_protocol_errors(flap_client)
	var flap_mesh := _make_mesh()
	flap_mesh.transport_status_retry_msec = 60000
	_attach(flap_mesh, flap_client)
	_inject_plan(flap_client, [_peer(PLAYER_B, true)])
	var flap_pc: FakePeerConnection = _mesh_peers(flap_mesh)[0]
	var flap_transport: SFFakeTransportScript = flap_client.transport
	var flap_baseline: int = flap_transport.sent_text.size()
	flap_pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
	flap_transport.buffered_amount = 262145
	flap_mesh.poll()
	_assert_equal(1, flap_errors.size(), "flap: first report refused")
	flap_pc.state = 0  # back to NEW: the edge resolves itself
	flap_mesh.poll()
	flap_pc.state = 2
	flap_transport.buffered_amount = 0
	flap_mesh.poll()
	_assert_equal(
		[
			SFMessagesScript.encode(
				SFMessagesScript.transport_status(SFSessionTypesScript.TransportKind.WEBRTC, true)
			)
		],
		_sent_after(flap_client, flap_baseline),
		"flap: fresh edge reports immediately"
	)
	flap_mesh.free()
	flap_client.free()
	_done()


## Issue #127: a relay refused locally (backpressure) or dropped remotely
## (server `SIGNAL_RATE_LIMITED`) used to vanish, stalling negotiation
## silently; each peer now keeps an ordered pending queue redelivered by
## the throttled drain, with a budget-capped loud drop.


func _relay_mesh(signal_retry_msec: int) -> Array:
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	mesh.signal_retry_msec = signal_retry_msec
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var pc: FakePeerConnection = _mesh_peers(mesh)[0]
	return [client, errors, mesh, pc]


func _inject_server_error(client: SignalFishClientScript, code: String) -> void:
	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.inject_server_message(
		{"type": "Error", "data": {"message": "refused", "error_code": code}}
	)


func _offer_signal() -> String:
	return SFMessagesScript.encode(
		SFMessagesScript.peer_signal(
			PLAYER_B, "40000000-0000-0000-0000-000000000001", {"Offer": "v=0"}
		)
	)


func _candidate_signal(candidate: String) -> String:
	return SFMessagesScript.encode(
		SFMessagesScript.peer_signal(
			PLAYER_B, "40000000-0000-0000-0000-000000000001", {"IceCandidate": candidate}
		)
	)


func _answer_signal() -> String:
	return SFMessagesScript.encode(
		SFMessagesScript.peer_signal(
			PLAYER_C, "40000000-0000-0000-0000-000000000001", {"Answer": "v=1"}
		)
	)


func _test_refused_relays_recover() -> void:
	# A refused offer queues with its followers (no per-payload error spam)
	# and redelivers in order once the link drains.
	var recovered := _relay_mesh(0)
	var client: SignalFishClientScript = recovered[0]
	var errors: Array[String] = recovered[1]
	var mesh: SFWebRTCMeshScript = recovered[2]
	var pc: FakePeerConnection = recovered[3]
	var fake_transport: SFFakeTransportScript = client.transport
	var baseline: int = fake_transport.sent_text.size()
	fake_transport.buffered_amount = 262145  # over the client's 256 KiB cap
	pc.emit_session_description_created("offer", "v=0")
	pc.emit_ice_candidate_created("", 0, "cand:1")
	_assert_equal(baseline, fake_transport.sent_text.size(), "refused relays are not lost")
	_assert_equal(1, errors.size(), "only the direct refusal surfaces an error")
	mesh.poll()
	_assert_equal(baseline, fake_transport.sent_text.size(), "a saturated link stays quiet")
	_assert_equal(2, errors.size(), "the drain retries the head once per interval")
	fake_transport.buffered_amount = 0
	mesh.poll()
	_assert_equal(
		[_offer_signal(), _candidate_signal("cand:1")],
		_sent_after(client, baseline),
		"the drained link redelivers the backlog in order"
	)
	mesh.poll()
	_assert_equal(baseline + 2, fake_transport.sent_text.size(), "no duplicate redelivery")
	mesh.free()
	client.free()

	# A retry interval far in the future keeps the drain quiet instead of
	# erroring per poll.
	var throttled := _relay_mesh(60000)
	var throttled_client: SignalFishClientScript = throttled[0]
	var throttled_errors: Array[String] = throttled[1]
	var throttled_mesh: SFWebRTCMeshScript = throttled[2]
	var throttled_pc: FakePeerConnection = throttled[3]
	var throttled_transport: SFFakeTransportScript = throttled_client.transport
	var throttled_baseline: int = throttled_transport.sent_text.size()
	throttled_transport.buffered_amount = 262145
	throttled_pc.emit_session_description_created("offer", "v=0")
	throttled_mesh.poll()
	throttled_mesh.poll()
	_assert_equal(
		throttled_baseline,
		throttled_transport.sent_text.size(),
		"throttled relay stays silent for the interval"
	)
	_assert_equal(1, throttled_errors.size(), "throttle surfaces one error per interval")
	throttled_mesh.free()
	throttled_client.free()

	# The budget bounds a permanently refused queue: after the cap, the
	# queue drops loudly, stays dropped even through a later rate-limit
	# error, and a fresh relay re-arms healing.
	var exhausted := _relay_mesh(0)
	var exhausted_client: SignalFishClientScript = exhausted[0]
	var exhausted_errors: Array[String] = exhausted[1]
	var exhausted_mesh: SFWebRTCMeshScript = exhausted[2]
	var exhausted_pc: FakePeerConnection = exhausted[3]
	var exhausted_transport: SFFakeTransportScript = exhausted_client.transport
	var exhausted_baseline: int = exhausted_transport.sent_text.size()
	exhausted_mesh.signal_retry_budget = 2
	exhausted_transport.buffered_amount = 262145
	exhausted_pc.emit_session_description_created("offer", "v=0")
	_assert_equal(1, exhausted_errors.size(), "the initial refusal consumes budget")
	exhausted_mesh.poll()
	_assert_equal(2, exhausted_errors.size(), "the budget drops the queue on the next retry")
	exhausted_transport.buffered_amount = 0
	exhausted_mesh.poll()
	_inject_server_error(exhausted_client, "SIGNAL_RATE_LIMITED")
	exhausted_mesh.poll()
	_assert_equal(
		exhausted_baseline,
		exhausted_transport.sent_text.size(),
		"an exhausted queue drops instead of resurrecting"
	)
	exhausted_pc.emit_ice_candidate_created("", 0, "cand:1")
	_assert_equal(
		[_candidate_signal("cand:1")],
		_sent_after(exhausted_client, exhausted_baseline),
		"a fresh relay rides the drained link"
	)
	_inject_server_error(exhausted_client, "SIGNAL_RATE_LIMITED")
	exhausted_mesh.poll()
	_assert_equal(
		[_candidate_signal("cand:1"), _candidate_signal("cand:1")],
		_sent_after(exhausted_client, exhausted_baseline),
		"a fresh relay re-arms rate-limit healing"
	)
	exhausted_mesh.free()
	exhausted_client.free()

	# A server-side SIGNAL_RATE_LIMITED refused a relay that already
	# returned OK locally: the last payload is re-queued behind the same
	# throttle as any refused relay and redelivered once the interval
	# passes.
	var waiting := _relay_mesh(60000)
	var waiting_client: SignalFishClientScript = waiting[0]
	var waiting_mesh: SFWebRTCMeshScript = waiting[2]
	var waiting_pc: FakePeerConnection = waiting[3]
	var waiting_transport: SFFakeTransportScript = waiting_client.transport
	var waiting_baseline: int = waiting_transport.sent_text.size()
	waiting_pc.emit_session_description_created("offer", "v=0")
	_inject_server_error(waiting_client, "SIGNAL_RATE_LIMITED")
	# The queued healing relay must not double-queue on the next error
	# (issue #339): dedupe skips a payload that is already pending.
	_inject_server_error(waiting_client, "SIGNAL_RATE_LIMITED")
	var waiting_entry: SFWebRTCMeshScript._MeshPeer = waiting_mesh._peers[PLAYER_B]
	_assert_equal(
		1, waiting_entry.pending_signals.size(), "a queued healing relay is not double-queued"
	)
	waiting_mesh.poll()
	_assert_equal(
		waiting_baseline + 1,
		waiting_transport.sent_text.size(),
		"rate-limit healing waits out the interval"
	)
	waiting_mesh.free()
	waiting_client.free()

	var limited := _relay_mesh(0)
	var limited_client: SignalFishClientScript = limited[0]
	var limited_mesh: SFWebRTCMeshScript = limited[2]
	var limited_pc: FakePeerConnection = limited[3]
	var limited_transport: SFFakeTransportScript = limited_client.transport
	var limited_baseline: int = limited_transport.sent_text.size()
	_inject_server_error(limited_client, "SIGNAL_RATE_LIMITED")
	limited_mesh.poll()
	_assert_equal(
		limited_baseline,
		limited_transport.sent_text.size(),
		"rate-limit error before a relay sends nothing"
	)
	limited_pc.emit_session_description_created("offer", "v=0")
	_assert_equal([_offer_signal()], _sent_after(limited_client, limited_baseline), "offer sent")
	_inject_server_error(limited_client, "SIGNAL_RATE_LIMITED")
	limited_mesh.poll()
	_assert_equal(
		[_offer_signal(), _offer_signal()],
		_sent_after(limited_client, limited_baseline),
		"a rate-limited relay redelivers the last payload"
	)
	_inject_server_error(limited_client, "RATE_LIMIT_EXCEEDED")
	limited_mesh.poll()
	_assert_equal(
		2, limited_transport.sent_text.size() - limited_baseline, "other errors heal nothing"
	)
	limited_mesh.free()
	limited_client.free()

	# The wire Error carries no target peer, so one rate-limit error
	# re-queues every peer's last relay, each in its own order.
	var pair_client := _make_in_room_client()
	var pair_mesh := _make_mesh()
	pair_mesh.signal_retry_msec = 0
	_attach(pair_mesh, pair_client)
	_inject_plan(pair_client, [_peer(PLAYER_B, true), _peer(PLAYER_C, false)])
	var pair_pcs: Array[FakePeerConnection] = _mesh_peers(pair_mesh)
	var pair_pc_b: FakePeerConnection = pair_pcs[0]
	var pair_pc_c: FakePeerConnection = pair_pcs[1]
	var pair_transport: SFFakeTransportScript = pair_client.transport
	var pair_baseline: int = pair_transport.sent_text.size()
	pair_pc_b.emit_session_description_created("offer", "v=0")
	pair_pc_c.emit_session_description_created("answer", "v=1")
	_assert_equal(2, pair_transport.sent_text.size() - pair_baseline, "both relays sent")
	_inject_server_error(pair_client, "SIGNAL_RATE_LIMITED")
	pair_mesh.poll()
	_assert_equal(
		[_offer_signal(), _answer_signal(), _offer_signal(), _answer_signal()],
		_sent_after(pair_client, pair_baseline),
		"one rate-limit error heals both peers in order"
	)
	pair_mesh.free()
	pair_client.free()
	_done()


## Issue #339: rate-limited healing used to deep-compare every queued relay
## payload per server-error event (peers x queue depth x payload bytes).
## Dedupe is now a per-entry flag, so one hostile volley over a maxed roster
## stays far below the pin. Measured on the session-188 machine: the volley
## cost ~1300-1400ms with the deep-compare dedupe, ~13ms with the flag; the
## 250ms bound keeps ~19x headroom over the fixed cost and trips ~5x below
## the regression it guards against.


func _test_rate_limit_healing_stays_bounded() -> void:
	var cap := SFTypeUtils.MAX_TRACKED_PEERS
	var client := _make_in_room_client()
	var errors := _track_protocol_errors(client)
	var mesh := _make_mesh()
	_attach(mesh, client)
	var roster: Array[Dictionary] = []
	for index: int in cap:
		roster.append(_peer("000000bb-0000-0000-0000-%012d" % index, index % 2 == 0))
	_inject_plan(client, roster)
	_assert_equal(cap, mesh.get_peer_count(), "the hostile roster fills the cap")
	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.buffered_amount = 262145  # over the client's 256 KiB cap
	var depth := SFWebRTCMeshScript.MAX_PENDING_RELAYS
	for pc: FakePeerConnection in _mesh_peers(mesh):
		pc.emit_session_description_created("offer", "v=0")
		for index: int in depth - 1:
			# Distinct payloads force the old dedupe to walk the whole queue:
			# an early content match would hide the scan.
			pc.emit_ice_candidate_created("", index, "cand-%s-%d" % ["x".repeat(4096), index])
	var volleys := 32
	var start := Time.get_ticks_msec()
	for _volley: int in volleys:
		_inject_server_error(client, "SIGNAL_RATE_LIMITED")
	var elapsed := Time.get_ticks_msec() - start
	for uuid: String in mesh._peers:
		var entry: SFWebRTCMeshScript._MeshPeer = mesh._peers[uuid]
		_assert_equal(depth, entry.pending_signals.size(), "healing dedupes at the cap")
	_assert_equal(cap, errors.size(), "healing adds no error beyond the direct refusals")
	_assert(
		elapsed <= 250,
		(
			"%d healing events over %d x %d queued relays took %dms (bound 250ms)"
			% [volleys, cap, depth, elapsed]
		)
	)
	mesh.free()
	client.free()
	_done()


func _test_teardown_paths() -> void:
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true), _peer(PLAYER_C, false)])
	var peers := _mesh_peers(mesh)
	var fake_transport: SFFakeTransportScript = client.transport
	fake_transport.inject_server_message({"type": "PlayerLeft", "data": {"player_id": PLAYER_C}})
	_assert_equal(1, mesh.get_peer_count(), "only the leaver dropped")
	var leaver: FakePeerConnection = peers[1]
	var survivor: FakePeerConnection = peers[0]
	_assert(leaver.closed, "leaver connection closed")
	_assert(not survivor.closed, "other peers untouched")
	mesh.free()
	client.free()

	for teardown: String in [
		"room_left",
		"disconnected",
		"connection_failed",
		"reconnected",
		"fresh room_joined",
	]:
		# Upstream only sends `Reconnected` in response to the directed
		# handshake (issue #82), so that case drives a real reconnect dial
		# instead of injecting the event into a normal session.
		var teardown_client := (
			_make_reconnect_dial_client() if teardown == "reconnected" else _make_in_room_client()
		)
		var teardown_mesh := _make_mesh()
		_attach(teardown_mesh, teardown_client)
		var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(teardown_mesh)
		# A reconnect dial is roomless until its Reconnected baseline lands
		# (issue #120 gate), so it has no live mesh to tear down; the plan in
		# its replay must simply stay inert. Every other branch drives a
		# roomed session whose live plan-opened peer must die.
		var pc: FakePeerConnection = null
		if teardown != "reconnected":
			_inject_plan(teardown_client, [_peer(PLAYER_B, true)])
			pc = _mesh_peers(teardown_mesh)[0]
			pc.state = 2  # WebRTCPeerConnection.STATE_CONNECTED
			teardown_mesh.poll()
		var teardown_fake: SFFakeTransportScript = teardown_client.transport
		match teardown:
			"room_left":
				teardown_fake.inject_server_message({"type": "RoomLeft"})
			"disconnected":
				teardown_fake.inject_close(1000, "bye")
			"connection_failed":
				teardown_fake.inject_failure("socket dropped")
			"reconnected":
				teardown_fake.inject_server_message(
					{"type": "Authenticated", "data": _runner.call("_authenticated_data")}
				)
				var reconnected_data: Dictionary = _runner.call("_room_joined_data")
				# Real replay shape carries full events incl. plans: none may revive the torn-down mesh.
				reconnected_data["missed_events"] = [
					{
						"type": "SessionPlan",
						"data":
						{
							"generation": "stale",
							"topology": "mesh",
							"transport": "webrtc",
							"peers": [_peer(PLAYER_C, true)],
							"fallback": "relay",
						},
					},
				]
				teardown_fake.inject_server_message(
					{"type": "Reconnected", "data": reconnected_data}
				)
			"fresh room_joined":
				teardown_fake.inject_server_message(
					{"type": "RoomJoined", "data": _runner.call("_room_joined_data")}
				)
		_assert_equal(0, teardown_mesh.get_peer_count(), "%s empties the mesh" % teardown)
		if pc != null:
			_assert(pc.closed, "%s closes connections" % teardown)
			_assert(multiplayer.closed, "%s closes the multiplayer peer" % teardown)
		_assert_equal(null, teardown_mesh.get_multiplayer_peer(), "%s releases the peer" % teardown)
		# Stale signaling after teardown must stay inert (only teardowns that keep
		# the link, e.g. room_left, still have a transport).
		if teardown_client.transport != null:
			var late_fake: SFFakeTransportScript = teardown_client.transport
			(
				late_fake
				. inject_server_message(
					{
						"type": "Signal",
						"data":
						{
							"from": PLAYER_B,
							"generation": "40000000-0000-0000-0000-000000000001",
							"signal": {"Answer": "late"}
						},
					}
				)
			)
		_assert_equal(0, teardown_mesh.get_peer_count(), "%s keeps the gate shut" % teardown)
		teardown_mesh.free()
		teardown_client.free()

	var exit_client := _make_in_room_client()
	var exit_mesh := _make_mesh()
	_attach(exit_mesh, exit_client)
	_inject_plan(exit_client, [_peer(PLAYER_B, false)])
	exit_mesh._exit_tree()
	_assert_equal(0, exit_mesh.get_peer_count(), "exit tree tears down")
	_inject_plan(exit_client, [_peer(PLAYER_C, false)])
	_assert_equal(0, exit_mesh.get_peer_count(), "detached mesh ignores later plans")
	exit_mesh.free()
	exit_client.free()
	_done()


## Issue #86: the signal lambdas capture the mesh entry and the entry holds
## the connection, so an undisconnected signal is a RefCounted cycle — every
## rebuilt peer used to leak its WebRTCPeerConnection. Godot frees RefCounted
## at zero refs, so a weakref must go dead immediately after the drop.


func _test_dropped_peer_connections_are_freed() -> void:
	var mesh := _make_mesh()
	var client := _make_in_room_client()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var created: Array[FakePeerConnection] = _mesh_peers(mesh)
	_assert_equal(1, created.size(), "the leak check opens one peer")
	var connection: FakePeerConnection = created[0]
	var witness: WeakRef = weakref(connection)
	_inject_plan(client, [])
	_assert_equal(0, mesh.get_peer_count(), "the empty plan drops the peer")
	# Release every harness-held reference: the factory's creation log and
	# the fake multiplayer peer's add log both hold strong references.
	created.clear()
	mesh.set_meta("created", [])
	var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)
	multiplayer.added.clear()
	connection = null
	_assert(witness.get_ref() == null, "the dropped peer connection is freed")
	mesh.free()
	client.free()
	_done()


## The #86 cycle must also die when a mesh holding live peers is discarded
## without a teardown path: freed while outside the tree, so `_exit_tree`
## never runs and only `NOTIFICATION_PREDELETE` can reset the mesh.


func _test_out_of_tree_free_does_not_leak() -> void:
	var mesh := _make_mesh()
	var client := _make_in_room_client()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, true)])
	var created: Array[FakePeerConnection] = _mesh_peers(mesh)
	_assert_equal(1, created.size(), "the discard check opens one peer")
	var connection: FakePeerConnection = created[0]
	var witness: WeakRef = weakref(connection)
	created.clear()
	mesh.set_meta("created", [])
	var multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(mesh)
	multiplayer.added.clear()
	connection = null
	mesh.free()
	_assert(witness.get_ref() == null, "an out-of-tree free releases the peer cluster")
	client.free()
	_done()


func _test_mesh_survives_engine_hostility() -> void:
	# A freed client (legal: independent nodes) must not leave the mesh poking
	# a dangling reference from _process.
	var client := _make_in_room_client()
	var mesh := _make_mesh()
	_attach(mesh, client)
	_inject_plan(client, [_peer(PLAYER_B, false)])
	_assert_equal(1, mesh.get_peer_count(), "peer opened before client free")
	client.free()
	mesh._process(0.016)
	_assert_equal(0, mesh.get_peer_count(), "freed client tears the mesh down")
	_assert_equal(null, mesh.get_multiplayer_peer(), "freed client releases the peer")
	mesh.free()

	var refused := _make_mesh()
	var refused_multiplayer: FakeMultiplayerPeer = _mesh_multiplayer(refused)
	refused_multiplayer.create_mesh_result = ERR_UNAVAILABLE
	var refused_client := _make_in_room_client()
	var refused_errors := _track_protocol_errors(refused_client)
	_attach(refused, refused_client)
	_inject_plan(refused_client, [_peer(PLAYER_B, true)])
	_assert_equal(0, refused.get_peer_count(), "refused mesh opens no peers")
	_assert_equal(null, refused.get_multiplayer_peer(), "refused mesh releases the peer")
	_assert_equal(1, _mesh_peers(refused).size(), "one connection was attempted")
	var attempted: FakePeerConnection = _mesh_peers(refused)[0]
	_assert(attempted.closed, "attempted connection closed")
	_assert_equal(0, refused_errors.size(), "refusal is quiet, not a protocol error")
	refused.free()
	refused_client.free()

	# A zombie mesh (client freed without a poll since) resolves on re-attach
	# instead of carrying stale peers onto the fresh client.
	var zombie_client := _make_in_room_client()
	var zombie_mesh := _make_mesh()
	_attach(zombie_mesh, zombie_client)
	_inject_plan(zombie_client, [_peer(PLAYER_B, false)])
	zombie_client.free()
	var fresh_client := _make_in_room_client()
	_attach(zombie_mesh, fresh_client)
	_assert_equal(0, zombie_mesh.get_peer_count(), "re-attach starts clean")
	_inject_plan(fresh_client, [_peer(PLAYER_C, true)])
	_assert_equal(1, zombie_mesh.get_peer_count(), "fresh client drives the mesh")
	zombie_mesh.free()
	fresh_client.free()
	_done()


func _assert(condition: bool, label: String) -> bool:
	if not condition:
		_failures.append("%s: expected condition to be true" % label)
		return false
	return true


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true


func _assert_not_equal(unexpected: Variant, actual: Variant, label: String) -> bool:
	if unexpected == actual:
		_failures.append(
			"%s: expected values to differ, both were %s" % [label, var_to_str(actual)]
		)
		return false
	return true


class FakePeerConnection:
	extends RefCounted
	## Duck-typed WebRTCPeerConnection double: records calls, never networks.

	signal session_description_created(type: String, sdp: String)
	signal ice_candidate_created(media: String, index: int, name: String)

	var state: int = 0  # WebRTCPeerConnection.STATE_NEW
	var initialize_config: Variant = null
	var initialize_hook: Callable
	var initialize_result: Error = OK
	var refused_operation := ""
	var create_offer_calls := 0
	var local_description_calls := 0
	var local_description: Array[String] = []
	var local_description_hook: Callable
	var remote_description: Array[String] = []
	var remote_description_hook: Callable
	var added_candidates: Array[Array] = []
	var poll_calls := 0
	var poll_hook: Callable
	var close_hook: Callable
	var closed := false
	var live_at_creation := 0
	var channels: Array[FakeDataChannel] = [
		FakeDataChannel.new(), FakeDataChannel.new(), FakeDataChannel.new()
	]

	func initialize(configuration: Variant) -> Error:
		initialize_config = configuration
		if initialize_hook.is_valid():
			initialize_hook.call()
		return initialize_result

	func create_offer() -> Error:
		create_offer_calls += 1
		return ERR_CANT_CREATE if refused_operation == "create_offer" else OK

	func set_local_description(type: String, sdp: String) -> Error:
		local_description_calls += 1
		local_description = [type, sdp]
		if local_description_hook.is_valid():
			var hook := local_description_hook
			local_description_hook = Callable()
			hook.call()
		return ERR_CANT_CREATE if refused_operation == "set_local_description" else OK

	func set_remote_description(type: String, sdp: String) -> Error:
		remote_description = [type, sdp]
		if remote_description_hook.is_valid():
			remote_description_hook.call()
		return ERR_CANT_CREATE if refused_operation == "set_remote_description" else OK

	func add_ice_candidate(media: String, index: int, name: String) -> Error:
		added_candidates.append([media, index, name])
		return ERR_CANT_CREATE if refused_operation == "add_ice_candidate" else OK

	func get_connection_state() -> int:
		return state

	func poll() -> Error:
		poll_calls += 1
		if poll_hook.is_valid():
			var hook := poll_hook
			poll_hook = Callable()
			hook.call()
		return ERR_CANT_CREATE if refused_operation == "poll" else OK

	func close() -> void:
		closed = true
		if close_hook.is_valid():
			var hook := close_hook
			close_hook = Callable()
			hook.call()

	func emit_session_description_created(type: String, sdp: String) -> void:
		session_description_created.emit(type, sdp)

	func emit_ice_candidate_created(media: String, index: int, name: String) -> void:
		ice_candidate_created.emit(media, index, name)


class FakeDataChannel:
	extends RefCounted
	var state: int = WebRTCDataChannel.STATE_OPEN
	var packets: Array[PackedByteArray] = []
	var packet_error: Error = OK

	func get_available_packet_count() -> int:
		return packets.size()

	func get_packet() -> PackedByteArray:
		return packets.pop_front()

	func get_packet_error() -> Error:
		return packet_error

	func get_ready_state() -> int:
		return state


class FakeMultiplayerPeer:
	extends RefCounted
	## Duck-typed WebRTCMultiplayerPeer double.

	var mesh_id := 0
	var transfer_mode: int = MultiplayerPeer.TRANSFER_MODE_RELIABLE
	var transfer_channel := 0
	var refuse_new_connections := false
	var target := 0
	var sent: Array[PackedByteArray] = []

	var create_mesh_result: Error = OK
	var add_peer_result: Error = OK
	var added: Array[Array] = []
	var removed: Array[int] = []
	var peers: Dictionary = {}
	var closed := false

	func poll() -> void:
		pass

	func get_peers() -> Dictionary:
		var result: Dictionary = {}
		for id: int in peers:
			result[id] = get_peer(id)
		return result

	func get_connection_status() -> int:
		return (
			MultiplayerPeer.CONNECTION_DISCONNECTED
			if closed
			else MultiplayerPeer.CONNECTION_CONNECTED
		)

	func get_unique_id() -> int:
		return mesh_id

	func set_target_peer(id: int) -> void:
		target = id

	func put_packet(data: PackedByteArray) -> Error:
		sent.append(data)
		return OK

	func create_mesh(unique_id: int) -> Error:
		if create_mesh_result == OK:
			mesh_id = unique_id
		return create_mesh_result

	func add_peer(connection: Variant, unique_id: int) -> Error:
		added.append([connection, unique_id])
		if add_peer_result == OK:
			peers[unique_id] = connection
		return add_peer_result

	func remove_peer(unique_id: int) -> void:
		removed.append(unique_id)
		peers.erase(unique_id)

	func has_peer(unique_id: int) -> bool:
		return peers.has(unique_id)

	func get_peer(unique_id: int) -> Dictionary:
		var connection: FakePeerConnection = peers[unique_id]
		return {
			"connection": connection,
			"channels": connection.channels,
			"connected": connection.state == WebRTCPeerConnection.STATE_CONNECTED
		}

	func close() -> void:
		closed = true
		peers.clear()

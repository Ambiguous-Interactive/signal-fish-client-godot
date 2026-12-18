# Changelog

User-facing changes only. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning: [SemVer](https://semver.org/) - `vMAJOR.MINOR.PATCH`, pre-1.0 while the API stabilizes.
CI, tests, and internal tooling are not listed.
List new features under Added. Use Changed and Fixed for differences from a
released version.

## [Unreleased]

### Added

- Each GitHub release has `signal-fish-godot-native-vX.Y.Z.zip` and its
  sha256: the optional `zstd_stream` extension, built for every platform
  that it supports. Extract it in your project folder. The Asset Library
  download stays GDScript only (#610).

- Compact game-data frames. With `protocol_version` 3 or higher, the client
  requests them by default. When the server accepts them, game data uses
  short binary frames, and the game-data signals do not change. A server
  that does not accept them keeps v3 frames. Set
  `SignalFishConfig.compact_game_data = false` to turn them off. The
  configuration refuses the `compact_game_data` token in
  `requested_capabilities` (#600, #607).

- `send_game_data_binary` takes an optional `SFSessionTypes.DeliveryClass`
  and a `key`. LATEST and VOLATILE sends need compact frames (#600).

- The compact request also requests `game_data_codecs`, and a compact
  connection compresses binary game data with `zstd` when every other room
  member decodes it.
  A received body may decode to at most `max_outbound_message_size`
  (8 MiB when absent, and never above 64 MiB). Set
  `SignalFishConfig.game_data_codecs = false` to opt out (#601).

- Optional batching of binary game data: `SignalFishConfig.game_data_batching`
  (`OFF` by default, `PER_TICK` or `WINDOW`), `flush_game_data()`, and a
  `flush` argument on the binary sends. A batch frame is at most 65,534
  bytes. When the transport is busy, the batch stays held and the client
  tries again at the next poll, tick or flush (#601).

- Optional native `zstd_stream`: a Rust GDExtension in `native/` adds the
  `SignalFishZstdStream` class. With it installed, reliable broadcasts use
  `zstd_stream` when every other room member decodes it. A stream payload
  has the same size limit as a batch. A held stream frame that the
  transport refuses as busy goes again as it is. The addon works as before
  without it (#601).

- Request Mesh + WebRTC for a finalized relay room and observe success or refusal.

- Send binary game data to one seated peer on compatible servers.

- Add opt-in `SFWebRTCMesh.pair_recovery_enabled` to rebuild a closed WebRTC
  pair inside the current room and plan. Both peers must enable it before the
  plan starts. The game manages relay fallback (#585).

- `JoinRoomParams.join_only` lets stale room links return `ROOM_NOT_FOUND` (#509).

- WebRTC assessments show startup, snapshot and control backlogs beside
  rejected arrivals and heartbeat reads.

- `SFWebRTCMesh.get_safe_multiplayer_peer()` keeps RPC packet bytes and
  transfer modes together during mixed WebRTC traffic (#403).

- `SFWebRTCMesh.receive_packet()` keeps raw WebRTC bytes and transfer modes
  together when reliable and unreliable traffic overlap (#403).

- Optional `SFWebSocketTransport.max_buffered_bytes` send cap for direct
  transport users: with the engine buffering more than the cap, sends drop
  with `ERR_BUSY` and the session stays live instead of an engine send
  failure ending it. Default `0` disables the cap; leave it at `0` when
  driving through `SignalFishClient`, which frames its own cap.
- `max_outbound_frame_bytes` config (64 KiB default, the upstream server
  default): one outbound text or binary frame over the cap is refused
  locally with `protocol_error` and `ERR_INVALID_DATA`, and nothing is
  queued. Upstream drops an oversized text frame as `MessageTooLarge` and
  the action is lost; a binary frame it cannot verify ends the session.
  Raise the knob when the deployment raises its server limit.
- Optional `SFSteamIdentityBootstrap`: puts Steam P2P relay traffic on a
  Signal Fish room. The room is the membership fence; the bootstrap exchanges
  role-scoped SteamId64s on the game-data lane, fences the host's Steam
  accepts behind that exchange, and hands established sessions to the game.
  The lane is fenced too: the host id is only consumed from the room's
  authority (a room without one fails the coordination up front), an
  advertisement leaves with the member that published it, and hostile
  requesters burn out instead of holding fence slots forever
  (issue #338). Requires the GodotSteam GDExtension; the relay-only client
  stays unchanged.
- Three new v3 signals: `going_away` (graceful server-drain advisory),
  `delivery_report` (per-class delivery counters plus omission gaps), and
  `room_operation_result` (surfaced verbatim).

### Fixed

- Godot's default receive buffer of 65,535 bytes refused larger messages,
  such as relayed game data near the server's default 64 KiB payload limit.
  The connection then closed with `1009`, or on Godot 4.3 stopped receiving.
  The client now sets the buffer from `SignalFishConfig.max_inbound_frame_bytes`
  (256 KiB by default) before it connects. The value must be 1 to 67,108,864.
  For larger frames, raise it up to the server's `max_outbound_message_size`
  (#605).

- Direct session plans now reject unspecified, multicast, limited-broadcast,
  and numeric alias endpoints, including IPv4-mapped IPv6 forms, matching the
  server's host-election boundary. Valid DNS and unicast targets keep their
  spelling (#579).

- Native WebSocket send pressure returns `ERR_BUSY` and preserves the connection (#510).

- Web sends during shutdown preserve the server close code and reason (#482).

- Fix game-start listeners reading an outdated lobby state. Seated clients now
  report finalized state before the callback; spectators keep their read-only role (#468).

- Web builds hosted on HTTP localhost can connect to local WebSocket services (#428).

- Safe WebRTC RPC peers skip closed links and avoid duplicate lifecycle
  events when game callbacks change links or poll again (#413).

- WebRTC mesh accepts reference-client ICE candidate envelopes and preserves
  their media and line index (#405).

- Dead WebRTC links release their channels and allow replacement plans (#393).
- Fresh rooms and plans report mesh status without old retry delays (#394).
- Room session loss stops WebRTC links and unfinished Steam setup (#395).

- Steam coordination stops on room transport errors (#389).
- Refused Steam handshake replies can retry without false connect signals (#390).
- WebRTC setup errors release failed links and report the engine error (#391).

- Reconnect attempts time out when the room response never arrives (#385).
- Fresh connections clear the previous room's automatic retry context (#386).
- WebSocket redials emit `opened` before delivering new packets (#387).

- Reconnecting peers restore cached player names, readiness and authority
  before callbacks on supported servers. Duplicate and older lifecycle
  updates preserve current roster state (#374).
- Player readiness in cached rosters now updates before lobby signals (#376).

- Spectator joins clear the previous player identity and mesh. Player
  commands now return `ERR_UNAUTHORIZED` while viewing (#368).
- A non-positive `SFWebSocketTransport.max_packets_per_poll` no longer
  silently disables the drain forever. Direct transport users now get a
  one-per-instance warning and a clamp to one packet per poll, so queued
  frames still deliver and a closed session still reaches `closed`
  (issue #343).
- Switching back to a hidden browser tab no longer kills the session.
  Frames the server already delivered now drain before the silence
  watchdog runs (auto-poll, the default), so a refocus frame no longer
  judges the link dead while the answer sits in the socket (issue #341).
- A dial that never completes now fails past `pong_timeout_sec`
  (`heartbeat dial timeout`) instead of wedging the client in CONNECTING
  forever. Auto-reconnect counts it as a failed attempt and redials
  (issue #341).
- Room and spectator baselines are now refused with `protocol_error` unless
  the dial holds an authenticated session (issues #340, #342). Upstream only
  sends a baseline after authentication, so nothing legitimate changes; a
  hostile relay can no longer forge in-room state before `Authenticated` or
  after a mid-session `AuthenticationError`, and the error itself now clears
  the room (ids, rosters, lobby cache, and the v3 signal-plan gate) instead
  of leaving the client reporting a room it can no longer be in.

- The AUTHENTICATING and CLOSING silence deadlines (issues #121, #126) now
  run even when the optional heartbeat is off (the default). A link that
  accepts and then sends nothing, or a close handshake the peer never
  completes, fails as a transport failure past `pong_timeout_sec` so
  auto-reconnect can engage; previously it wedged with every recovery entry
  refusing `ERR_BUSY`. Only the ping cycle stays opt-in, and
  `pong_timeout_sec` is now validated unconditionally. A `close()` abort
  that races the engine into the closed state keeps the caller's reason,
  and a re-entrant close from a packet handler no longer recurses per
  queued packet.
- The same silence deadline now covers a mid-session `AuthenticationError`
  on a link the peer keeps open (issue #346). The client used to sit
  CONNECTED with every recovery entry refusing; the link now fails past
  `pong_timeout_sec` so auto-reconnect can engage.
- Hostile input can no longer grow client memory without a bound (issue
  #335). The Steam bootstrap caps its fence set and pending requests, and
  drains at most 64 handshake packets per `poll` (`max_packets_per_poll`);
  the mesh caps each peer's signal-relay queue at 64 and drops the old
  peer generation before opening a new one; the redaction list caps
  distinct room passwords at 16, and the live credential re-pins on every
  dial so it is always redacted while in use.

### Changed

- WebRTC packet reads reuse peer lists to reduce work in larger rooms (#161).

- MessagePack encoding reuses short map-key bytes for gameplay snapshots (#161).

- JSON byte-array gameplay payloads decode faster.
- MessagePack snapshots with short field names decode faster.
- Gameplay floats that change each frame encode faster.
- JSON gameplay sends reuse escaped short field names to reduce repeated encoding work.

## [v0.1.1] - 2026-10-01

### Changed

- Sharper Asset Library description with a link to
  [signalfish.network](https://signalfish.network).
- README and docs mention the hosted service next to the self-hosted server
  and link the live Asset Library listing.

## [v0.1.0] - 2026-09-27

### Added

- Pure-GDScript Signal Fish client for Godot 4, including connection,
  authentication, rooms, game data, authority, spectators, and reconnection
  with missed-event replay.
- Typed client methods, signals, and payloads for protocol v2 and v3. Game
  data supports JSON and MessagePack; binary frames are available as bytes.
- Optional auto-reconnect, dead-link heartbeat, and WebRTC peer mesh.
- Configurable frame-size and send-backpressure limits, with logging that
  redacts credentials and other secrets.
- Runnable demos for room messaging and WebRTC peer chat, plus a Web export
  preset.
- Godot editor plugin and Asset Library package.
- Documentation site with a quick start, API reference, guides, and release
  instructions.

---
description: "JSON and binary game data: send, receive, MessagePack decode, raw-byte pass-through, and strict frame rules."
---

# Game Data

Game data is your application payload. The protocol is open-ended: the
client never inspects or wraps it.

## JSON game data

`send_game_data(data)` sends your payload as the JSON `GameData`
message:

```gdscript
client.send_game_data({"action": "move", "x": 30, "y": 40})
```

Receive it on `game_data_received(from_player, data)`.

### Outbound payload rules

The client serializes your payload to JSON exactly as given: floats are
written with full round-trip precision, and JSON `null` passes through
verbatim. Values that cannot be represented losslessly are refused with
`protocol_error` (and nothing is sent) rather than corrupted:

- Engine-only Variants (`Vector2`, `Color`, objects, ...) - including
  the Godot conveniences `StringName` and `Packed*Array` values.
  Convert them to plain JSON data at the call site.
- Non-finite floats (`nan`, `inf`) - no JSON parser accepts them.
- Floats the engine's own JSON formatters cannot round-trip (observed
  only for very small magnitudes, which come back re-rounded or
  flattened rather than preserved).

A payload nested more than 14 levels deep is also refused, mirroring
the inbound decode bound measured from the message envelope.

## Binary game data

The `game_data_format` config field negotiates the format with the server.
Accepted values are `""` (JSON), `json`, `message_pack`, and the opaque
`rkyv`/`protobuf` pass-through encodings.

`send_game_data_binary(bytes)` broadcasts one binary frame:

```gdscript
client.send_game_data_binary(payload_bytes)
```

- There is no per-send `encoding` parameter. The server tags inbound binary
  with the negotiated format.
- On a `json`-negotiated connection the client refuses the send locally
  with `ERR_UNAVAILABLE`. The server drops binary frames on JSON
  connections anyway.

## Addressed binary game data

Add `SignalFishClient.ADDRESSED_BINARY_GAME_DATA_CAPABILITY` to
`config.requested_capabilities` before connecting. Wait for `protocol_info`
and check `client.has_addressed_binary_game_data()`.

```gdscript
if client.has_addressed_binary_game_data():
    client.send_game_data_binary_to(peer_uuid, payload_bytes)
```

The server accepts a target seated in the same room when the target also
negotiated the capability and the same binary format. The sender's API
reports local send status. The receiver uses the regular game-data signals.

Older servers retain the existing broadcast behavior.
`send_game_data_binary_to` returns `ERR_UNAVAILABLE` when the server lacks
support. A capability request keeps binary sends pending with `ERR_BUSY`
until `protocol_info` arrives.

## Compact game data

Compact frames carry game data in a short binary header. The server needs
`protocol.enable_compact_game_data`, and the connection needs protocol v3.

The client requests compact frames by default when `protocol_version` is 3
or higher. After `protocol_info`, `client.has_compact_game_data()` tells
you if the server accepted them.

```gdscript
config.protocol_version = 3
config.game_data_format = "message_pack"
```

- A server with the switch off, or a server that is older than the
  capability, does not accept the request. The client then keeps v3 frames
  and reports no error.
- To send no compact request, set `config.compact_game_data = false`. Then
  the client also sends no codec request. Do not add the
  `compact_game_data` token to `requested_capabilities` yourself: the
  configuration refuses it.
- Until `protocol_info` arrives, binary sends return `ERR_BUSY`.

The application API does not change:

- Compact frames arrive on `game_data_received` and
  `game_data_binary_received`, with the same sender and payload values as
  before. A frame with a JSON payload arrives on `game_data_received`, also
  on a `json` connection.
- `send_game_data_binary` and `send_game_data_binary_to` send compact
  frames.
- `send_game_data` still sends a text `GameData` message.

`send_game_data_binary` takes an optional delivery class from
`SFSessionTypes.DeliveryClass`:

```gdscript
client.send_game_data_binary(bytes)  # RELIABLE
client.send_game_data_binary(bytes, SFSessionTypes.DeliveryClass.LATEST, key)
client.send_game_data_binary(bytes, SFSessionTypes.DeliveryClass.VOLATILE)
```

- LATEST keeps only the newest payload for each u32 `key`. The server can
  drop older payloads.
- VOLATILE payloads can drop under load.
- LATEST and VOLATILE need compact frames. Without them the send returns
  `ERR_UNAVAILABLE`.
- `DeliveryReport` names the dropped ranges.

With `addressed_binary_game_data` too, a compact connection receives
addressed data in every format, JSON included. A `json` connection still
refuses binary sends, so it cannot send addressed data.

The client checks the server strictly:

- The server must echo the capability only on v3 and only when the client
  requested it. Every `protocol_info`, a repeat too, is checked. A repeat
  cannot switch compact frames on or off.
- Each room snapshot, `PlayerJoined` and `PlayerReconnected` must give a
  valid sender index. A frame from an unknown index is refused.
- A refusal emits `protocol_error` and drops the message or frame. The
  diagnostic never contains the payload.

## Game-data codecs

A compact connection also compresses binary game data. The server needs
`protocol.enable_game_data_codecs` too. You do not change your code.

- With the compact request, the client also requests
  `game_data_codecs`. It offers `zstd` (codec id 0). With the
  optional native extension it also offers `zstd_stream` (codec id 1).
  See [Native zstd_stream](#native-zstd_stream).
- To send no codec request, set `config.game_data_codecs = false`. Do not
  add the `game_data_codecs` token yourself: the configuration refuses it.
- The client uses codecs only after `protocol_info` accepts them.

Outbound, a reliable broadcast uses `zstd_stream` when the extension is
present and every other player and spectator lists it and uses the same
game-data format (see [Native zstd_stream](#native-zstd_stream)).
Otherwise the client compresses a binary send with `zstd` when all of
these are true:

- Every other player and spectator in the room lists `zstd` and uses the
  same game-data format. For `send_game_data_binary_to`, only the
  recipient counts.
- The payload is 64 bytes or more, and 1 MiB or less.
- The compressed body is smaller than the payload.

Otherwise the send is a plain compact frame. A room with no other member
gets plain frames.

Inbound, codec frames arrive on the usual signals, one event for each
message, with the sender of the frame. The client refuses a body that
decodes above `ProtocolInfo.max_outbound_message_size` (8 MiB when absent;
a value above 64 MiB counts as 64 MiB, the protocol maximum) and a batch of
more than 4,096 messages. A refused frame emits
`protocol_error` without the payload.

Limits:

- GDScript has no zstd stream API. Without the native extension the
  client does not offer `zstd_stream`. The server then sends it no stream
  frame, and other SDKs in its room use `zstd` for all senders.
- `PackedByteArray.compress` uses the one-shot zstd API. The
  `compression/formats/zstd/*` project settings for long-distance matching
  and the window log do not change its frames. Only the compression level
  applies. The 1 MiB payload limit keeps each frame window at 1 MiB or less.
- On a codec connection an `UNSUPPORTED_GAME_DATA_FORMAT` error tells of a
  frame that the server withheld from this client. The client then keeps
  its game-data format.
- Without the extension the client ignores
  `GameDataCodecResyncRequested`. The server sends it only to a
  `zstd_stream` sender.

### Native zstd_stream

`zstd_stream` keeps one zstd stream for each sender, so a frame can refer
to the frames before it. Repeated game state then compresses to a few
bytes. GDScript cannot do this, so an optional Rust GDExtension adds it.
The addon stays pure GDScript and works the same without it.

Install:

1. Download `signal-fish-godot-native-vX.Y.Z.zip` and its `.sha256` file
   from the [GitHub release](https://github.com/Ambiguous-Interactive/signal-fish-client-godot/releases)
   with the same version as your addon. The Asset Library download has
   only the GDScript addon.
2. Check the archive: `sha256sum -c signal-fish-godot-native-vX.Y.Z.zip.sha256`.
3. Extract it in your project folder. It adds
   `addons/signal_fish_native/` next to `addons/signal_fish/`, with the
   `.gdextension` file, the libraries in `bin/`, the license and the
   third-party notices.

The addon finds the `SignalFishZstdStream` class at run time. It needs
Godot 4.3 or later. Without the folder the addon uses `zstd` only.

| Platform | Library                                          |
| -------- | ------------------------------------------------ |
| Linux    | x86_64, arm64                                    |
| Windows  | x86_64                                           |
| macOS    | universal (x86_64 and arm64)                     |
| Android  | arm64, x86_64                                    |
| iOS      | arm64                                            |
| Web      | none: the addon uses `zstd` only (see the notes) |

To build the library for your own platform (Rust 1.94 or later):

```sh
cargo build --release --manifest-path native/Cargo.toml
```

Then copy it from `native/target/release/` to the `bin` folder under the
name for your platform, for example
`libsignal_fish_native.linux.x86_64.so`.

With the extension:

- A reliable broadcast uses `zstd_stream` when every other member lists
  it and uses the same format. `latest`, `volatile` and addressed sends
  use `zstd` as before.
- A payload below 16 bytes goes plain. A payload above the batch limit
  (see [Batching](#batching)) goes as `zstd` or plain: by default that is
  65,139 bytes, and a larger frame cap or payload cap does not raise it.
  Once encoded, a stream body always goes out, also when it does not
  shrink.
- A batch on the stream is always one frame.
- When the transport is busy, a held stream frame waits and goes again
  as it is: its body is already in the stream. When the frame cannot go
  as it is (a member joins or changes, a reset is due, or a send with
  `flush = true` is refused), the client drops it, and the held messages
  go in a new frame that resets the stream. A send that the client does
  not hold returns `ERR_BUSY`, and the stream resets.
- The stream resets after your join, after a member with codecs joins or
  reconnects, after a resync request, after any server error, after a
  send that fails, and after a reliable broadcast that could not use the
  stream. A reset names the highest room index that the client knows.
- A stream body from a sender that does not decode, or an
  `unsupported_format` gap from a sender whose stream the client holds,
  starts a recovery: the client drops that sender's stream, ignores its
  stream frames until its next reset, and sends `GameDataCodecResync`
  every second until the reset comes. A sender that left starts no
  recovery.
- A stream frame with a `seq` that the client already has is refused with
  `protocol_error`, and the stream stays intact.

Notes:

- Web: the extension has no web library yet. A web export with the
  folder present completes with a warning. Add
  `addons/signal_fish_native/*` to the web preset's exclude filter.
- `run-runtime-godot.py native-ext LIBRARY` runs the test suites with a
  built library.

### Batching

Batching puts several binary sends into one frame and one compressed body.
It is off by default. Set `config.game_data_batching`:

| Mode       | Behavior                                                                                                                  |
| ---------- | ------------------------------------------------------------------------------------------------------------------------- |
| `OFF`      | Each send is a frame.                                                                                                     |
| `PER_TICK` | Sends wait until the engine flushes its deferred calls (after the physics step or the process step), or until a flush.    |
| `WINDOW`   | Sends wait until the oldest is `batch_max_delay_sec` old, or the batch reaches `batch_max_bytes` or `batch_max_messages`. |

```gdscript
config.game_data_batching = SignalFishConfig.GameDataBatching.PER_TICK
client.send_game_data_binary(position_bytes)
client.send_game_data_binary(input_bytes, SFSessionTypes.DeliveryClass.RELIABLE, 0, true)  # flush now
client.flush_game_data()  # send what waits
```

Use `PER_TICK` if your game can let a message wait until the end of its
frame. A server benchmark replayed captured browser play (about 1.6 to 1.9
messages per tick, with `zstd_stream`). With per-tick batches, the server
sent 41% to 53% fewer bytes per room and received 43% to 46% fewer, and a
t4g.micro sustained up to twice the games. No measured cell had fewer
games
([server #2050 result](https://github.com/Ambiguous-Interactive/signal-fish-server/issues/2050#issuecomment-7834761973)).

- A batch holds sends of one class, key and recipient. A send with
  another class, key or recipient sends the batch first.
- Any other message (`send_game_data`, `ping`, `leave_room` and the rest)
  and `close` send the batch first, so the server gets your calls in order.
- The client batches only when the room selects a codec. Otherwise each
  send goes at once.
- The batch limit is the server's payload cap for the format (64 KiB when
  `ProtocolInfo` names none), at most 65,522 bytes, less a margin of 1/256
  and 128 bytes: 65,139 bytes by default. A batch stays within it, below
  1 MiB, and at 4,096 messages or fewer. When the limit is 0 or less, the
  client does not batch.
- A batch frame is at most 65,534 bytes, also when you raise
  `max_outbound_frame_bytes`. Godot's `WebSocketPeer` keeps a 65,535-byte
  outbound buffer by default, so it cannot send a larger frame.
- When a `zstd` batch frame is not smaller on the wire than the single
  frames, the client sends the single frames.
- `WINDOW` ages the batch in the client's `_process`, so a batch waits
  for the first frame at or after the delay. Keep the client in the scene
  tree, or call `flush_game_data()` yourself.
- When the transport is busy, a batch stays held and keeps its order. The
  client tries again at the next `poll()`, tick or flush, and
  `flush_game_data()` returns `ERR_BUSY`. While it waits, a send that must
  send the batch first, a send with `flush = true` and any other message
  return `ERR_BUSY`, as when batching is off.
- When the room or the connection ends, a batch that waits is dropped. When
  the client drops a held message for another reason (for example, its
  recipient left), it emits `protocol_error` with the number of messages.

## Raw-byte pass-through

For opaque bytes your game already encodes, keep the default decode off
(`decode_msgpack_payloads = false`) and use `message_pack`: the payload
crosses the envelope untouched and the frame still carries `from_player`,
so the recipient gets the exact bytes plus a sender identity.

## Receiving

Two signals cover inbound game data:

| Signal                                                      | Payload                                                                       |
| ----------------------------------------------------------- | ----------------------------------------------------------------------------- |
| `game_data_received(from_player, data)`                     | Decoded JSON, or decoded MessagePack with opt-in decode on.                   |
| `game_data_binary_received(from_player, encoding, payload)` | Envelope payload bytes plus the `encoding` enum (`SFTypes.GameDataEncoding`). |

## MessagePack decode

MessagePack payload decoding is opt-in through
`config.decode_msgpack_payloads` (default `false`):

- Default: `game_data_binary_received` exposes the payload bytes as
  `PackedByteArray` with the `encoding` enum. No transcoding happens.
- Opt-in: decoded values surface through `game_data_received`.
- An undecodable payload falls back to the bytes path and adds a
  `protocol_error` diagnostic.
- Duplicate map keys in a decoded payload are rejected with
  `protocol_error` (raw bytes still surface).

## Opaque encodings (rkyv, protobuf)

`rkyv` and `protobuf` are opaque pass-through encodings: the server relays
their payloads as raw bytes and never decodes them. Deployments negotiate
them only with the opt-in `enable_rkyv_game_data` /
`enable_protobuf_game_data` knobs on (server issue #627).

Request one with `game_data_format = "rkyv"` or `"protobuf"`:

- Binary sends carry your encoded bytes; received frames surface through
  `game_data_binary_received` with the frame's `encoding` label.
- The opaque wire shapes are v3-only (a v2 negotiation has no sender
  attribution). The client falls back to JSON - logged at WARN - when the
  server does not advertise the requested format or negotiates v2.
- The server cannot convert between formats: delivering opaque bytes to a
  recipient on another format reports `unsupported_format` upstream, so
  every peer needs the same negotiated encoding.

For raw bytes without a deployment knob, use `message_pack` with
`decode_msgpack_payloads = false` (see
[Raw-byte pass-through](#raw-byte-pass-through)). A v3 frame whose envelope
`encoding` token is an opaque format still decodes - the payload surfaces
as bytes with the sender identity attached.

## Strict binary-frame decode

`sf_binary_frames.gd` decodes binary game-data frames strictly, pinned to
the server's `websocket/sending.rs`:

- Map keys must be strings.
- Duplicate and unknown fields are rejected.
- No trailing bytes are allowed.

A malformed frame emits `protocol_error` and keeps the connection alive.

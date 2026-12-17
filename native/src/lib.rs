//! Optional native `zstd_stream` for the Signal Fish Godot addon
//! (signal-fish-server #2051, client issue #601).
//!
//! GDScript has no zstd stream API. This GDExtension adds one class,
//! `SignalFishZstdStream`. The addon finds it with `ClassDB` and then
//! requests codec id 1 (`zstd_stream`) next to id 0 (`zstd`). Without the
//! extension the addon works as before, with `zstd` only.

use godot::prelude::*;

mod stream;

/// The entry point that Godot calls. gdext needs an unsafe impl here.
#[allow(unsafe_code)]
mod entry {
    use godot::prelude::{gdextension, ExtensionLibrary};

    struct SignalFishNative;

    #[gdextension]
    unsafe impl ExtensionLibrary for SignalFishNative {}
}

/// One `zstd_stream` state of the server's "Game-data codecs": the encoder
/// of this client, or the decoder of one sender incarnation. A state takes
/// its role at its first [`encode`](Self::encode) or
/// [`decode`](Self::decode) call.
///
/// Both calls return a `PackedByteArray` on success. On failure they return
/// a `String` that starts with the error kind of the decode goldens (for
/// example `no_stream:`), and the stream ends: the next body must be a
/// reset.
#[derive(GodotClass)]
#[class(base = RefCounted, init)]
pub struct SignalFishZstdStream {
    stream: stream::Stream,
}

#[godot_api]
impl SignalFishZstdStream {
    /// The version of this API. The addon uses the class only when it
    /// knows the version.
    #[func]
    fn api_version() -> i64 {
        1
    }

    /// The body of the next outbound frame: level 6 and a 128 KiB window,
    /// flushed. With `reset`, the body starts a new zstd frame.
    #[func]
    fn encode(&mut self, payload: PackedByteArray, reset: bool) -> Variant {
        result(self.stream.encode(payload.as_slice(), reset))
    }

    /// The payload of the next inbound body, at most `max_len` bytes. With
    /// `reset`, the body starts a new zstd frame.
    #[func]
    fn decode(&mut self, body: PackedByteArray, reset: bool, max_len: i64) -> Variant {
        result(self.stream.decode(body.as_slice(), reset, max_len))
    }

    /// Whether the state holds a stream: the next body can continue it.
    #[func]
    fn has_stream(&self) -> bool {
        self.stream.has_stream()
    }

    /// Drops the stream and the role. The next body must be a reset.
    #[func]
    fn clear(&mut self) {
        self.stream.clear();
    }
}

fn result(outcome: Result<Vec<u8>, String>) -> Variant {
    match outcome {
        Ok(bytes) => PackedByteArray::from(bytes).to_variant(),
        Err(error) => GString::from(error.as_str()).to_variant(),
    }
}

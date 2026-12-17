//! One `zstd_stream` state (codec id 1): the encoder of this client, or the
//! decoder of one sender incarnation. `signal-fish-codec` does the work;
//! this module only fixes the role of a state and maps its errors to text.

use signal_fish_codec::{CodecError, StreamDecoder, StreamEncoder};

/// What one state does. A state takes its role at its first call.
#[derive(Debug, Default)]
enum Role {
    #[default]
    Unused,
    Encoder(StreamEncoder),
    Decoder(StreamDecoder),
}

/// One `zstd_stream` encoder or decoder.
#[derive(Debug, Default)]
pub(crate) struct Stream {
    role: Role,
}

impl Stream {
    /// The body of the next outbound frame. A failed call ends the stream:
    /// the next body must be a reset.
    pub(crate) fn encode(&mut self, payload: &[u8], reset: bool) -> Result<Vec<u8>, String> {
        if matches!(self.role, Role::Unused) {
            self.role = Role::Encoder(StreamEncoder::new().map_err(|error| text(&error))?);
        }
        match &mut self.role {
            Role::Encoder(encoder) => encoder.encode(payload, reset).map_err(|error| text(&error)),
            _ => Err(role_error("decodes")),
        }
    }

    /// The payload of the next inbound body, at most `max_len` bytes. A
    /// failed call ends the stream: the next body must be a reset.
    pub(crate) fn decode(
        &mut self,
        body: &[u8],
        reset: bool,
        max_len: i64,
    ) -> Result<Vec<u8>, String> {
        let Ok(max_len) = usize::try_from(max_len) else {
            return Err("invalid_setting: max_len is negative".into());
        };
        if matches!(self.role, Role::Unused) {
            self.role = Role::Decoder(StreamDecoder::new().map_err(|error| text(&error))?);
        }
        match &mut self.role {
            Role::Decoder(decoder) => decoder
                .decode(body, reset, max_len)
                .map_err(|error| text(&error)),
            _ => Err(role_error("encodes")),
        }
    }

    /// Whether the state holds a stream: the next body can continue it.
    pub(crate) fn has_stream(&self) -> bool {
        match &self.role {
            Role::Unused => false,
            Role::Encoder(encoder) => encoder.has_stream(),
            Role::Decoder(decoder) => decoder.has_stream(),
        }
    }

    /// Drops the stream and the role. The next body must be a reset.
    pub(crate) fn clear(&mut self) {
        self.role = Role::Unused;
    }
}

/// The error text: the stable kind of the decode goldens, a colon, and the
/// description.
fn text(error: &CodecError) -> String {
    format!("{}: {error}", error.kind())
}

fn role_error(role: &str) -> String {
    format!("invalid_setting: this stream {role}; use a new stream")
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects
)]
mod tests {
    use super::Stream;
    use serde_json::Value;

    fn unhex(text: &str) -> Vec<u8> {
        (0..text.len())
            .step_by(2)
            .map(|at| u8::from_str_radix(&text[at..at + 2], 16).unwrap())
            .collect()
    }

    fn payload(tick: u32) -> Vec<u8> {
        format!(r#"{{"tick":{tick},"ents":[{{"id":1,"x":10.5,"y":-3.25,"hp":100}}]}}"#)
            .repeat(4)
            .into_bytes()
    }

    #[test]
    fn bodies_round_trip_across_resets() {
        let mut encoder = Stream::default();
        let mut decoder = Stream::default();
        for tick in 0..20u32 {
            let reset = tick % 7 == 0;
            let sent = payload(tick);
            let body = encoder.encode(&sent, reset).unwrap();
            assert_eq!(decoder.decode(&body, reset, 4096).unwrap(), sent);
            if !reset {
                assert!(
                    body.len() < sent.len() / 4,
                    "tick {tick}: {} bytes",
                    body.len()
                );
            }
        }
        assert!(encoder.has_stream());
        assert!(decoder.has_stream());
    }

    #[test]
    fn the_first_body_must_be_a_reset() {
        let mut encoder = Stream::default();
        let error = encoder.encode(b"payload", false).unwrap_err();
        assert!(error.starts_with("no_stream: "), "{error}");
        assert!(!encoder.has_stream());
        let body = encoder.encode(b"payload", true).unwrap();
        let mut decoder = Stream::default();
        let error = decoder.decode(&body, false, 64).unwrap_err();
        assert!(error.starts_with("no_stream: "), "{error}");
        assert_eq!(decoder.decode(&body, true, 64).unwrap(), b"payload");
    }

    #[test]
    fn a_state_keeps_its_role() {
        let mut encoder = Stream::default();
        let body = encoder.encode(b"payload", true).unwrap();
        let error = encoder.decode(&body, true, 64).unwrap_err();
        assert!(error.contains("this stream encodes"), "{error}");
        let mut decoder = Stream::default();
        decoder.decode(&body, true, 64).unwrap();
        let error = decoder.encode(b"payload", true).unwrap_err();
        assert!(error.contains("this stream decodes"), "{error}");
        decoder.clear();
        assert!(!decoder.has_stream());
        decoder.encode(b"payload", true).unwrap();
        assert!(decoder.has_stream());
    }

    #[test]
    fn clear_ends_the_stream() {
        let mut encoder = Stream::default();
        let mut decoder = Stream::default();
        let first = encoder.encode(&payload(1), true).unwrap();
        decoder.decode(&first, true, 4096).unwrap();
        let second = encoder.encode(&payload(2), false).unwrap();
        decoder.clear();
        let error = decoder.decode(&second, false, 4096).unwrap_err();
        assert!(error.starts_with("no_stream: "), "{error}");
        encoder.clear();
        assert!(encoder.encode(&payload(3), false).is_err());
    }

    #[test]
    fn a_failed_body_poisons_the_decoder() {
        let mut encoder = Stream::default();
        let mut decoder = Stream::default();
        let first = encoder.encode(&payload(1), true).unwrap();
        decoder.decode(&first, true, 4096).unwrap();
        let error = decoder.decode(&payload(2), false, 4096).unwrap_err();
        assert!(!error.is_empty());
        assert!(!decoder.has_stream());
        let next = encoder.encode(&payload(3), false).unwrap();
        assert!(decoder.decode(&next, false, 4096).is_err());
    }

    #[test]
    fn the_decode_cap_applies() {
        let mut encoder = Stream::default();
        let mut decoder = Stream::default();
        let body = encoder.encode(&payload(1), true).unwrap();
        let length = i64::try_from(payload(1).len()).unwrap();
        let error = decoder.decode(&body, true, length - 1).unwrap_err();
        assert!(error.starts_with("length_above_limit: "), "{error}");
        assert_eq!(decoder.decode(&body, true, length).unwrap(), payload(1));
        let error = decoder.decode(&body, true, -1).unwrap_err();
        assert!(error.starts_with("invalid_setting: "), "{error}");
    }

    /// The `zstd_stream` vectors of `tests/fixtures/codec_goldens.json`,
    /// vendored byte for byte from signal-fish-client-rust.
    #[test]
    fn the_stream_goldens_decode() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../tests/fixtures/codec_goldens.json"
        );
        let goldens: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let mut steps = 0;
        for vector in goldens["zstd_stream"].as_array().unwrap() {
            let name = vector["name"].as_str().unwrap();
            let mut decoder = Stream::default();
            for (index, step) in vector["steps"].as_array().unwrap().iter().enumerate() {
                let body = unhex(step["body"].as_str().unwrap());
                let reset = step["reset"].as_bool().unwrap();
                let max_len = step["max_len"].as_i64().unwrap();
                let result = decoder.decode(&body, reset, max_len);
                match (&result, step.get("error")) {
                    (Ok(payload), None) => {
                        assert_eq!(*payload, unhex(step["payload"].as_str().unwrap()), "{name}");
                    }
                    (Err(error), Some(kind)) => {
                        let prefix = format!("{}: ", kind.as_str().unwrap());
                        assert!(error.starts_with(&prefix), "{name} step {index}: {error}");
                    }
                    _ => panic!("{name} step {index}: got {result:?}, expected {step}"),
                }
                steps += 1;
            }
        }
        assert_eq!(steps, 33);
    }
}

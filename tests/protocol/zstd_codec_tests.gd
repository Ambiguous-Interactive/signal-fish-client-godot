extends RefCounted

## `zstd` codec bodies and batch bodies (issue #601). The decode goldens are
## the Rust SDK's `crates/signal-fish-codec/tests/vectors/codec_goldens.json`
## (signal-fish-client-rust #324), vendored as
## `tests/fixtures/codec_goldens.json`. The encoder is checked by round
## trip: another zstd build may write other bytes.

const Codec = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const GOLDENS := "res://tests/fixtures/codec_goldens.json"
const ZSTD_VECTORS := 19
const BATCH_VECTORS := 11
const STREAM_VECTORS := 12

var _failures: Array[String] = []
var _test_done := false


func _done() -> void:
	_test_done = true


static func run() -> Array[String]:
	var tests := new()
	tests.run_all()
	return tests._failures


func run_all() -> void:
	var cases: Array[Callable] = [
		_test_zstd_goldens,
		_test_batch_goldens,
		_test_stream_goldens_are_present,
		_test_round_trip,
		_test_empty_payload_has_no_body,
		_test_length_cap_is_inclusive,
		_test_corrupt_frames_are_refused,
		_test_skippable_frames_are_refused,
		_test_a_short_buffer_is_a_mismatch,
		_test_errors_never_quote_the_body,
		_test_batch_message_limit,
		_test_batch_round_trip,
		_test_framed_length_matches_the_batch_body,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_zstd_goldens() -> void:
	var vectors: Array = _goldens().get("zstd", [])
	_assert_equal(ZSTD_VECTORS, vectors.size(), "zstd vector count")
	for vector: Dictionary in vectors:
		var name: String = vector["name"]
		var body := _hex(vector["body"])
		var max_len := _int(vector["max_len"])
		var decoded := Codec.decode_body(body, max_len)
		_assert_outcome(vector, decoded, "payload", "zstd " + name)
	_done()


func _test_batch_goldens() -> void:
	var vectors: Array = _goldens().get("batch", [])
	_assert_equal(BATCH_VECTORS, vectors.size(), "batch vector count")
	for vector: Dictionary in vectors:
		var name: String = vector["name"]
		var decoded := Codec.decode_batch(_hex(vector["body"]), 4096)
		_assert_outcome(vector, decoded, "messages", "batch " + name)
	_done()


## This client has no zstd_stream decoder (slice B), so the stream vectors
## only have to stay in the vendored file for it.
func _test_stream_goldens_are_present() -> void:
	var goldens := _goldens()
	var streams: Array = goldens.get("zstd_stream", [])
	_assert_equal(STREAM_VECTORS, streams.size(), "zstd_stream vector count")
	_assert_equal(1, _int(goldens.get("version", 0)), "golden file version")
	_done()


func _test_round_trip() -> void:
	var random := RandomNumberGenerator.new()
	random.seed = 601
	var payloads: Array[PackedByteArray] = [
		PackedByteArray([7]),
		"a".repeat(64).to_utf8_buffer(),
		'{"tick":42,"ents":[{"id":1,"x":0.5}]}'.repeat(30).to_utf8_buffer(),
		_random_bytes(random, 4096),
		_random_bytes(random, 200000),
	]
	for payload: PackedByteArray in payloads:
		var body := Codec.encode_body(payload)
		var label := "round trip of %d bytes" % payload.size()
		var decoded := Codec.decode_body(body, payload.size())
		_assert_equal(true, decoded.get("ok"), label)
		_assert_equal(payload, decoded.get("payload"), label + " payload")
	_done()


func _test_empty_payload_has_no_body() -> void:
	_assert_equal(PackedByteArray(), Codec.encode_body(PackedByteArray()), "empty payload")
	_done()


func _test_length_cap_is_inclusive() -> void:
	var payload := "x".repeat(300).to_utf8_buffer()
	var body := Codec.encode_body(payload)
	_assert_equal(true, Codec.decode_body(body, 300).get("ok"), "cap equal to the length")
	var refused := Codec.decode_body(body, 299)
	_assert_kind(Codec.LENGTH_ABOVE_LIMIT, refused, "cap one below the length")
	_done()


## Godot writes frames without a checksum, so a flipped literal still
## decodes. Every accepted body keeps its length, and a broken frame header
## is refused.
func _test_corrupt_frames_are_refused() -> void:
	var payload := '{"tick":1,"pos":[1.5,2.5,3.5]}'.repeat(10).to_utf8_buffer()
	var body := Codec.encode_body(payload)
	var refused := 0
	for index: int in range(1, body.size()):
		for mask: int in [0x01, 0x80]:
			var corrupt := body.duplicate()
			corrupt[index] ^= mask
			var decoded := Codec.decode_body(corrupt, 4096)
			if not decoded["ok"]:
				refused += 1
				continue
			var output: PackedByteArray = decoded["payload"]
			_assert_equal(payload.size(), output.size(), "accepted corrupt length at %d" % index)
			_assert_equal(true, index > 6, "a corrupt frame header at %d is refused" % index)
	_assert_equal(true, refused > 10, "corrupt frames are refused")
	var truncated := body.slice(0, body.size() - 1)
	_assert_equal(false, Codec.decode_body(truncated, 4096)["ok"], "a truncated frame")
	_done()


## zstd skips skippable frames and decodes a second frame. A body must hold
## exactly one frame, so both are refused.
func _test_skippable_frames_are_refused() -> void:
	var payload := "skippable".repeat(20).to_utf8_buffer()
	var body := Codec.encode_body(payload)
	var length_prefix := body.slice(0, 2)
	var frame := body.slice(2)
	var skippable := _hex("502a4d18 02000000 abcd")
	var leading := length_prefix.duplicate()
	leading.append_array(skippable)
	leading.append_array(frame)
	_assert_kind(Codec.ZSTD_ERROR, Codec.decode_body(leading, 4096), "a leading skippable frame")
	var trailing := body.duplicate()
	trailing.append_array(skippable)
	_assert_kind(
		Codec.TRAILING_BYTES, Codec.decode_body(trailing, 4096), "a trailing skippable frame"
	)
	_done()


## A frame that decodes to more than its length prefix overruns the output
## buffer; Godot then returns an empty array.
func _test_a_short_buffer_is_a_mismatch() -> void:
	var payload := "abcdefgh".repeat(64).to_utf8_buffer()
	var body := Codec.encode_body(payload)
	var claim := PackedByteArray()
	Codec.append_varint(claim, payload.size() - 100)
	claim.append_array(body.slice(2))
	var short := Codec.decode_body(claim, 4096)
	_assert_equal(false, short["ok"], "a short length prefix")
	var long := PackedByteArray()
	Codec.append_varint(long, payload.size() + 1)
	long.append_array(body.slice(2))
	_assert_kind(Codec.LENGTH_MISMATCH, Codec.decode_body(long, 4096), "a long length prefix")
	_done()


func _test_errors_never_quote_the_body() -> void:
	var secret := "SECRET-PAYLOAD-".repeat(8).to_utf8_buffer()
	var body := Codec.encode_body(secret)
	body.append(0x00)
	var refused := Codec.decode_body(body, 4096)
	var text: String = refused.get("error", "")
	_assert_equal(false, text.is_empty(), "the refusal has a text")
	_assert_equal(false, text.contains("SECRET"), "the refusal quotes no payload")
	_assert_equal(false, text.contains(body.hex_encode()), "the refusal quotes no body")
	_done()


func _test_batch_message_limit() -> void:
	var messages: Array[PackedByteArray] = []
	for index: int in 4096:
		messages.append(PackedByteArray([index & 0xFF]))
	var body := Codec.batch_body(messages)
	var decoded := Codec.decode_batch(body, 4096)
	var split: Array = decoded.get("messages", [])
	_assert_equal(4096, split.size(), "4,096 messages")
	body.append_array(PackedByteArray([1, 0]))
	var over := Codec.decode_batch(body, 4096)
	_assert_kind(Codec.TOO_MANY_MESSAGES, over, "4,097 messages")
	_assert_equal(true, str(over.get("error")).contains("4096"), "the limit text")
	_done()


func _test_batch_round_trip() -> void:
	var messages: Array[PackedByteArray] = [
		PackedByteArray(), "x".repeat(200).to_utf8_buffer(), PackedByteArray([1, 2, 3])
	]
	var body := Codec.batch_body(messages)
	var compressed := Codec.encode_body(body)
	var decoded := Codec.decode_body(compressed, body.size())
	var payload: PackedByteArray = decoded.get("payload", PackedByteArray())
	var split := Codec.decode_batch(payload, 4096)
	_assert_equal(messages, split.get("messages"), "batch round trip")
	_done()


func _test_framed_length_matches_the_batch_body() -> void:
	for length: int in [0, 1, 127, 128, 16383, 16384, 70000]:
		var message := PackedByteArray()
		message.resize(length)
		var one: Array[PackedByteArray] = [message]
		var size := Codec.batch_body(one).size()
		_assert_equal(size, Codec.framed_length(length), "framed length of %d" % length)
	_done()


func _assert_outcome(vector: Dictionary, decoded: Dictionary, field: String, label: String) -> void:
	if vector.has("error"):
		_assert_kind(str(vector["error"]), decoded, label)
		return
	if not _assert_equal(true, decoded.get("ok"), label + " decodes"):
		_failures.append("%s: %s" % [label, decoded.get("error")])
		return
	if field == "payload":
		var payload: PackedByteArray = decoded["payload"]
		_assert_equal(vector["payload"], payload.hex_encode(), label + " payload")
		return
	var want: Array = vector["messages"]
	var got: Array = []
	for message: PackedByteArray in decoded["messages"]:
		got.append(message.hex_encode())
	_assert_equal(want, got, label + " messages")


func _assert_kind(kind: String, decoded: Dictionary, label: String) -> void:
	_assert_equal([false, kind], [decoded.get("ok"), decoded.get("kind")], label + " refusal")


func _goldens() -> Dictionary:
	var text := FileAccess.get_file_as_string(GOLDENS)
	var parsed: Variant = JSON.parse_string(text)
	if not parsed is Dictionary:
		_failures.append("cannot read %s" % GOLDENS)
		return {}
	var goldens: Dictionary = parsed
	return goldens


func _int(value: Variant) -> int:
	var number: float = value
	return int(number)


func _random_bytes(random: RandomNumberGenerator, length: int) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(length)
	for index: int in length:
		bytes[index] = random.randi_range(0, 255)
	return bytes


func _hex(text: Variant) -> PackedByteArray:
	return str(text).replace(" ", "").hex_decode()


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		if expected_text.length() > 400:
			expected_text = expected_text.left(400) + "..."
		if actual_text.length() > 400:
			actual_text = actual_text.left(400) + "..."
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true

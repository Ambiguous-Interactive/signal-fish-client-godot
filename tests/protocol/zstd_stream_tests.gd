extends RefCounted

## `zstd_stream` bodies through the optional native extension (issue #601).
## The decode goldens are the `zstd_stream` vectors of
## `tests/fixtures/codec_goldens.json`, vendored from the Rust SDK. Without
## the extension these cases check only that the addon does not offer the
## stream. The native-ext lane sets SF_EXPECT_NATIVE=1, so a library that
## does not load fails instead of skipping.

const Codec = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")
const Codecs = preload("res://addons/signal_fish/protocol/sf_game_data_codecs.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const GOLDENS := "res://tests/fixtures/codec_goldens.json"
const STREAM_STEPS := 33

var _failures: Array[String] = []
var _test_done := false
var _native := Codecs.has_native_stream()


func _done() -> void:
	_test_done = true


static func run() -> Array[String]:
	var tests := new()
	tests.run_all()
	return tests._failures


func run_all() -> void:
	var cases: Array[Callable] = [
		_test_native_presence,
		_test_stream_goldens,
		_test_round_trip_across_resets,
		_test_continuations_shrink,
		_test_errors_name_their_kind,
		_test_a_state_keeps_its_role,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_native_presence() -> void:
	if OS.get_environment("SF_EXPECT_NATIVE") == "1":
		_assert_equal(true, _native, "SF_EXPECT_NATIVE=1 needs SignalFishZstdStream")
	var expected: Array[int] = [0]
	if _native:
		expected.append(1)
	_assert_equal(expected, Codecs.local_codec_ids(), "local codec ids")
	_done()


func _test_stream_goldens() -> void:
	var vectors: Array = _goldens().get("zstd_stream", [])
	_assert_equal(12, vectors.size(), "zstd_stream vector count")
	if not _native:
		_done()
		return
	var steps := 0
	for vector: Dictionary in vectors:
		var name: String = vector["name"]
		var decoder := _stream()
		var rows: Array = vector["steps"]
		for index: int in rows.size():
			var step: Dictionary = rows[index]
			var label := "%s, step %d" % [name, index]
			var max_len := _int(step["max_len"])
			var result: Variant = decoder.call(
				&"decode", _hex(step["body"]), step["reset"], max_len
			)
			if step.has("error"):
				var kind: String = step["error"]
				var text := str(result)
				_assert_equal(true, result is String and text.begins_with(kind + ": "), label)
			else:
				_assert_equal(_hex(step["payload"]), result, label)
				if step.has("messages") and result is PackedByteArray:
					var payload: PackedByteArray = result
					var split := Codec.decode_batch(payload, 4096)
					var expected: Array[PackedByteArray] = []
					for message: Variant in step["messages"]:
						expected.append(_hex(message))
					_assert_equal(expected, split.get("messages"), label + " messages")
			steps += 1
	_assert_equal(STREAM_STEPS, steps, "zstd_stream steps")
	_done()


func _test_round_trip_across_resets() -> void:
	if not _native:
		_done()
		return
	var encoder := _stream()
	var decoder := _stream()
	for tick: int in 30:
		var payload := _state(tick)
		var reset := tick % 9 == 0
		var body: Variant = encoder.call(&"encode", payload, reset)
		_assert_equal(true, body is PackedByteArray, "tick %d body" % tick)
		_assert_equal(payload, decoder.call(&"decode", body, reset, 4096), "tick %d" % tick)
	_assert_equal(true, encoder.call(&"has_stream"), "encoder holds a stream")
	_assert_equal(true, decoder.call(&"has_stream"), "decoder holds a stream")
	_done()


## The point of the stream: a continuation refers to earlier ticks.
func _test_continuations_shrink() -> void:
	if not _native:
		_done()
		return
	var encoder := _stream()
	encoder.call(&"encode", _state(0), true)
	var body: PackedByteArray = encoder.call(&"encode", _state(1), false)
	var single := Codec.encode_body(_state(1))
	_assert_equal(true, body.size() * 3 < single.size(), "continuation %d B" % body.size())
	_done()


func _test_errors_name_their_kind() -> void:
	if not _native:
		_done()
		return
	var encoder := _stream()
	var refused: Variant = encoder.call(&"encode", _state(0), false)
	_assert_equal(true, str(refused).begins_with("no_stream: "), "a first body without reset")
	var body: Variant = encoder.call(&"encode", _state(0), true)
	var decoder := _stream()
	var capped: Variant = decoder.call(&"decode", body, true, 10)
	_assert_equal(true, str(capped).begins_with("length_above_limit: "), "above the cap")
	_assert_equal(false, decoder.call(&"has_stream"), "an error ends the stream")
	var negative: Variant = decoder.call(&"decode", body, true, -1)
	_assert_equal(true, str(negative).begins_with("invalid_setting: "), "a negative cap")
	_assert_equal(_state(0), decoder.call(&"decode", body, true, 4096), "the reset decodes")
	_done()


func _test_a_state_keeps_its_role() -> void:
	if not _native:
		_done()
		return
	var encoder := _stream()
	var body: Variant = encoder.call(&"encode", _state(0), true)
	var refused: Variant = encoder.call(&"decode", body, true, 4096)
	_assert_equal(true, str(refused).contains("this stream encodes"), "an encoder")
	encoder.call(&"clear")
	_assert_equal(false, encoder.call(&"has_stream"), "clear drops the stream")
	_assert_equal(_state(0), encoder.call(&"decode", body, true, 4096), "a cleared state")
	_done()


func _stream() -> Object:
	var stream: Object = ClassDB.instantiate(Codecs.NATIVE_STREAM_CLASS)
	return stream


func _state(tick: int) -> PackedByteArray:
	var text := '{"tick":%d,"ents":[{"id":1,"x":10.5,"y":-3.25,"hp":100}]}' % tick
	return text.repeat(4).to_utf8_buffer()


func _goldens() -> Dictionary:
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(GOLDENS))
	if not parsed is Dictionary:
		_failures.append("cannot read %s" % GOLDENS)
		return {}
	var goldens: Dictionary = parsed
	return goldens


func _int(value: Variant) -> int:
	var number: float = value
	return int(number)


func _hex(text: Variant) -> PackedByteArray:
	return str(text).hex_decode()


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append(
			"%s: expected %s, got %s" % [label, expected_text.left(300), actual_text.left(300)]
		)
		return false
	return true

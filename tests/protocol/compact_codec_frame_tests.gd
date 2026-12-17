extends RefCounted

## The codec section of compact frames (issue #601). Every golden and
## refusal is pinned to signal-fish-server `tests/v3_compact_wire_golden.rs`
## at d77fdf6b ("Codec section goldens (#2057)"). The decoders read the
## section only when the connection negotiated `game_data_codecs`.

const Frames = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const JSON_ENC := SFTypesScript.GameDataEncoding.JSON
const MSGPACK_ENC := SFTypesScript.GameDataEncoding.MESSAGE_PACK
const RKYV_ENC := SFTypesScript.GameDataEncoding.RKYV
const RELIABLE := 0
const LATEST := 1
const VOLATILE := 2
const BROADCAST := Frames.Kind.BROADCAST
const ADDRESSED := Frames.Kind.ADDRESSED
const NONE := Frames.NO_CODEC
const ZSTD := Frames.ZSTD
const STREAM := Frames.ZSTD_STREAM
## The server's opaque codec body.
const BODY := "28b52ffd0001"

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
		_test_server_codec_goldens,
		_test_client_codec_goldens,
		_test_codec_section_adds_at_most_six_bytes,
		_test_x_bit_needs_a_codec_section,
		_test_codec_byte_with_reserved_bits_is_refused,
		_test_reserved_codec_ids_are_refused,
		_test_reset_of_a_stateless_codec_is_refused,
		_test_reset_basis_varint_rules_apply,
		_test_stateful_codec_needs_a_reliable_broadcast,
		_test_codec_refusals_apply_in_order,
		_test_x_bit_is_reserved_without_codecs,
		_test_encoder_refuses_a_bare_basis_or_batch,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_server_codec_goldens() -> void:
	# [kind, enc, class, key, index, seq, codec, basis, batch, payload, wire]
	var goldens := [
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 3, 43, ZSTD, -1, false, BODY, "84 03 2b 00 " + BODY],
		[BROADCAST, MSGPACK_ENC, LATEST, 7, 3, 43, ZSTD, -1, false, BODY, "85 03 2b 07 00 " + BODY],
		[BROADCAST, JSON_ENC, VOLATILE, 0, 3, 43, ZSTD, -1, false, BODY, "82 03 2b 00 " + BODY],
		[
			BROADCAST,
			MSGPACK_ENC,
			RELIABLE,
			0,
			3,
			44,
			STREAM,
			5,
			false,
			BODY,
			"84 03 2c 30 05 " + BODY
		],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 3, 45, STREAM, -1, false, "0102", "84 03 2d 20 0102"],
		[BROADCAST, JSON_ENC, RELIABLE, 0, 3, 46, STREAM, 300, false, "", "80 03 2e 30 ac02"],
		[ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 3, 9, ZSTD, -1, false, BODY, "94 03 09 00 " + BODY],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 3, 43, ZSTD, -1, true, BODY, "84 03 2b 08 " + BODY],
		[
			BROADCAST,
			MSGPACK_ENC,
			RELIABLE,
			0,
			3,
			44,
			STREAM,
			5,
			true,
			BODY,
			"84 03 2c 38 05 " + BODY
		],
	]
	for golden: Array in goldens:
		var row := _Row.new(golden)
		var wire_hex: String = golden[10]
		var label := "server codec golden %s" % wire_hex
		var encoded := Frames.encode_server(
			row.kind,
			row.encoding,
			row.delivery_class,
			row.key,
			row.index,
			row.sequence,
			row.payload,
			row.codec,
			row.basis,
			row.batch
		)
		_assert_equal(_hex(wire_hex).hex_encode(), _bytes(encoded).hex_encode(), label + " encodes")
		var decoded := Frames.decode_server(_hex(wire_hex), true)
		_assert_equal(row.decoded(), decoded, label + " decodes")
	_done()


func _test_client_codec_goldens() -> void:
	# [kind, enc, class, key, index, codec, basis, batch, payload, wire]
	var goldens := [
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, STREAM, -1, true, "0102", "84 28 0102"],
		[ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 2, ZSTD, -1, true, BODY, "94 02 08 " + BODY],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, ZSTD, -1, false, BODY, "84 00 " + BODY],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, STREAM, 300, false, BODY, "84 30 ac02 " + BODY],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, STREAM, -1, false, "0102", "84 20 0102"],
		[BROADCAST, RKYV_ENC, LATEST, 7, 0, ZSTD, -1, false, BODY, "89 07 00 " + BODY],
		[ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 2, ZSTD, -1, false, BODY, "94 02 00 " + BODY],
		[BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, STREAM, 0, false, "", "84 30 00"],
	]
	for golden: Array in goldens:
		var row := _Row.new(golden.slice(0, 5) + [0] + golden.slice(5))
		var wire_hex: String = golden[9]
		var label := "client codec golden %s" % wire_hex
		var encoded := Frames.encode_client(
			row.kind,
			row.encoding,
			row.delivery_class,
			row.key,
			row.index,
			row.payload,
			row.codec,
			row.basis,
			row.batch
		)
		_assert_equal(_hex(wire_hex).hex_encode(), _bytes(encoded).hex_encode(), label + " encodes")
		var decoded := Frames.decode_client(_hex(wire_hex), true)
		_assert_equal(row.decoded(), decoded, label + " decodes")
	_done()


func _test_codec_section_adds_at_most_six_bytes() -> void:
	var empty := PackedByteArray()
	var u32_max := Frames.U32_MAX
	var server := Frames.encode_server(
		BROADCAST, MSGPACK_ENC, RELIABLE, 0, u32_max, -1, empty, STREAM, u32_max
	)
	var want := Frames.SERVER_ENVELOPE_MAX_LEN - 5 + Frames.CODEC_SECTION_MAX_LEN
	_assert_equal(want, _bytes(server).size(), "server maximum")
	var client := Frames.encode_client(
		BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, empty, STREAM, u32_max
	)
	_assert_equal(1 + Frames.CODEC_SECTION_MAX_LEN, _bytes(client).size(), "client maximum")
	_done()


func _test_x_bit_needs_a_codec_section() -> void:
	for header: int in [0x80, 0x84, 0x88, 0x8C]:
		var server := Frames.decode_server(PackedByteArray([header, 0x03, 0x2B]), true)
		var client := Frames.decode_client(PackedByteArray([header]), true)
		var label := "%02x" % header
		_assert_refusal(server, Frames.Refusal.MISSING, Frames.Field.CODEC, "server " + label)
		_assert_refusal(client, Frames.Refusal.MISSING, Frames.Field.CODEC, "client " + label)
	var reserved := Frames.decode_client(PackedByteArray([0x80, 0x07]), true)
	_assert_refusal(reserved, Frames.Refusal.CODEC_RESERVED_BITS, 0, "80 07")
	var kind := Frames.decode_server(PackedByteArray([0xFF]), true)
	_assert_refusal(kind, Frames.Refusal.RESERVED_KIND, 0, "header rules first: ff")
	var class_11 := Frames.decode_client(PackedByteArray([0x83, 0x00]), true)
	_assert_refusal(class_11, Frames.Refusal.RESERVED_CLASS, 0, "header rules first: 83 00")
	_done()


func _test_codec_byte_with_reserved_bits_is_refused() -> void:
	for low: int in range(0x01, 0x10):
		if low & 0x07 == 0:
			continue
		for codec: int in [0x00, 0x20, 0x30]:
			var byte := codec | low
			var label := "codec byte %02x" % byte
			var server := Frames.decode_server(
				PackedByteArray([0x84, 0x03, 0x2B, byte, 0x05]), true
			)
			var client := Frames.decode_client(PackedByteArray([0x84, byte, 0x05]), true)
			_assert_refusal(server, Frames.Refusal.CODEC_RESERVED_BITS, 0, "server " + label)
			_assert_refusal(client, Frames.Refusal.CODEC_RESERVED_BITS, 0, "client " + label)
	_done()


func _test_reserved_codec_ids_are_refused() -> void:
	for id: int in range(2, 8):
		for reset: int in [0x00, 0x10]:
			var byte := (id << 5) | reset
			var label := "codec byte %02x" % byte
			var server := Frames.decode_server(
				PackedByteArray([0x84, 0x03, 0x2B, byte, 0x05]), true
			)
			var client := Frames.decode_client(PackedByteArray([0x84, byte, 0x05]), true)
			_assert_refusal(server, Frames.Refusal.RESERVED_CODEC, 0, "server " + label)
			_assert_refusal(client, Frames.Refusal.RESERVED_CODEC, 0, "client " + label)
			var text: String = client.get("error", "")
			_assert_equal(true, text.contains("id %d" % id), label + " names the id")
	_done()


func _test_reset_of_a_stateless_codec_is_refused() -> void:
	var refusal := Frames.Refusal.RESET_ON_STATELESS_CODEC
	_assert_refusal(Frames.decode_server(_hex("84 03 2b 10 05"), true), refusal, 0, "server")
	_assert_refusal(Frames.decode_client(_hex("84 10 05"), true), refusal, 0, "client")
	var encoded := Frames.encode_client(BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, _hex(BODY), ZSTD, 5)
	_assert_refusal(encoded, refusal, 0, "encode")
	_assert_equal(false, encoded.has("bytes"), "a refused frame writes nothing")
	_done()


func _test_reset_basis_varint_rules_apply() -> void:
	var basis := Frames.Field.BASIS
	var cases := [
		[Frames.decode_server(_hex("84 03 2b 30"), true), Frames.Refusal.MISSING, "server 30"],
		[Frames.decode_client(_hex("84 30"), true), Frames.Refusal.MISSING, "30"],
		[Frames.decode_client(_hex("84 30 80"), true), Frames.Refusal.TRUNCATED, "30 80"],
		[Frames.decode_client(_hex("84 30 8000"), true), Frames.Refusal.NON_MINIMAL, "30 8000"],
		[Frames.decode_client(_hex("84 30 ffffffff10"), true), Frames.Refusal.OVERFLOW, "30 ff"],
	]
	for row: Array in cases:
		var result: Dictionary = row[0]
		var refusal: int = row[1]
		var label: String = row[2]
		_assert_refusal(result, refusal, basis, "basis " + label)
	var too_large := Frames.encode_client(
		BROADCAST, MSGPACK_ENC, RELIABLE, 0, 0, PackedByteArray(), STREAM, Frames.U32_MAX + 1
	)
	_assert_refusal(too_large, Frames.Refusal.INVALID_ARGUMENT, 0, "encode basis above u32")
	_done()


func _test_stateful_codec_needs_a_reliable_broadcast() -> void:
	var refusal := Frames.Refusal.STATEFUL_CODEC_NOT_RELIABLE_BROADCAST
	for section: String in ["20", "30 05"]:
		var server_wires := ["85 03 2b 07 ", "86 03 2b ", "94 03 09 "]
		for prefix: String in server_wires:
			var wire: String = prefix + section
			_assert_refusal(Frames.decode_server(_hex(wire), true), refusal, 0, "server " + wire)
		for prefix: String in ["85 07 ", "86 ", "94 02 "]:
			var wire: String = prefix + section
			_assert_refusal(Frames.decode_client(_hex(wire), true), refusal, 0, "client " + wire)
	var latest := Frames.encode_server(BROADCAST, MSGPACK_ENC, LATEST, 7, 3, 43, _hex(BODY), STREAM)
	_assert_refusal(latest, refusal, 0, "encode latest")
	var addressed := Frames.encode_client(
		ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 2, _hex(BODY), STREAM, 5
	)
	_assert_refusal(addressed, refusal, 0, "encode addressed")
	_done()


func _test_codec_refusals_apply_in_order() -> void:
	var cases := [
		["84 41", Frames.Refusal.CODEC_RESERVED_BITS, 0],
		["84 50", Frames.Refusal.RESERVED_CODEC, 0],
		["86 10 05", Frames.Refusal.RESET_ON_STATELESS_CODEC, 0],
		["86 30", Frames.Refusal.MISSING, Frames.Field.BASIS],
	]
	for row: Array in cases:
		var wire: String = row[0]
		var refusal: int = row[1]
		var field: int = row[2]
		_assert_refusal(Frames.decode_client(_hex(wire), true), refusal, field, "order " + wire)
	_done()


func _test_x_bit_is_reserved_without_codecs() -> void:
	for wire: String in ["84 03 2b 00 " + BODY, "94 03 09 00 " + BODY]:
		var result := Frames.decode_server(_hex(wire))
		_assert_refusal(result, Frames.Refusal.RESERVED_BIT, 0, "no codecs: " + wire)
	_done()


func _test_encoder_refuses_a_bare_basis_or_batch() -> void:
	var empty := PackedByteArray()
	var invalid := Frames.Refusal.INVALID_ARGUMENT
	var cases := [
		["basis without codec", Frames.encode_client(0, MSGPACK_ENC, 0, 0, 0, empty, NONE, 5)],
		[
			"batch without codec",
			Frames.encode_client(0, MSGPACK_ENC, 0, 0, 0, empty, NONE, -1, true)
		],
		["unknown codec", Frames.encode_client(0, MSGPACK_ENC, 0, 0, 0, empty, 2)],
	]
	for row: Array in cases:
		var label: String = row[0]
		var result: Dictionary = row[1]
		_assert_refusal(result, invalid, 0, label)
	_done()


func _assert_refusal(result: Dictionary, refusal: int, field: int, label: String) -> void:
	var got := [result.get("ok"), result.get("refusal"), result.get("field")]
	_assert_equal([false, refusal, field], got, label + " refusal")
	var error: String = result.get("error", "")
	_assert_equal(false, error.is_empty(), label + " refusal text")


func _bytes(result: Dictionary) -> PackedByteArray:
	if not result.get("ok", false):
		_failures.append("encode refused: %s" % result.get("error"))
		return PackedByteArray()
	var bytes: PackedByteArray = result["bytes"]
	return bytes


func _hex(text: Variant) -> PackedByteArray:
	return str(text).replace(" ", "").hex_decode()


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true


## One golden row in the server layout: [kind, enc, class, key, index, seq,
## codec, basis, batch, payload hex].
class _Row:
	var kind: int
	var encoding: int
	var delivery_class: int
	var key: int
	var index: int
	var sequence: int
	var codec: int
	var basis: int
	var batch: bool
	var payload: PackedByteArray

	func _init(golden: Array) -> void:
		kind = golden[0]
		encoding = golden[1]
		delivery_class = golden[2]
		key = golden[3]
		index = golden[4]
		sequence = golden[5]
		codec = golden[6]
		basis = golden[7]
		batch = golden[8]
		var payload_hex: String = golden[9]
		payload = payload_hex.hex_decode()

	func decoded() -> Dictionary:
		return {
			"ok": true,
			"kind": kind,
			"encoding": encoding,
			"delivery_class": delivery_class,
			"key": key,
			"index": index,
			"sequence": sequence,
			"codec": codec,
			"reset": basis >= 0,
			"basis": basis,
			"batch": batch,
			"payload": payload,
		}

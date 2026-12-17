extends RefCounted

## Compact game-data frame codec (issue #600). Every golden and refusal is
## pinned to signal-fish-server `tests/v3_compact_wire_golden.rs` at
## 389e1f69. X = 1 frames name a codec section there. Without negotiated
## `game_data_codecs`, the decoder refuses them as a reserved bit; the codec
## section itself is in `compact_codec_frame_tests.gd` (#601).

const Frames = preload("res://addons/signal_fish/protocol/sf_compact_frames.gd")
const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const JSON_ENC := SFTypesScript.GameDataEncoding.JSON
const MSGPACK_ENC := SFTypesScript.GameDataEncoding.MESSAGE_PACK
const RKYV_ENC := SFTypesScript.GameDataEncoding.RKYV
const PROTOBUF_ENC := SFTypesScript.GameDataEncoding.PROTOBUF
const RELIABLE := 0
const LATEST := 1
const VOLATILE := 2
const BROADCAST := Frames.Kind.BROADCAST
const ADDRESSED := Frames.Kind.ADDRESSED
const PAYLOAD_JSON := "7b 22 78 22 3a 31 7d"
const PAYLOAD_MSGPACK := "81 a1 78 01"
const U64_MAX := -1
const U32_BOUNDARIES := [
	[0, "00"],
	[127, "7f"],
	[128, "80 01"],
	[16383, "ff 7f"],
	[16384, "80 80 01"],
	[2097151, "ff ff 7f"],
	[2097152, "80 80 80 01"],
	[4294967295, "ff ff ff ff 0f"],
]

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
		_test_server_goldens,
		_test_server_maximum_golden_is_262_bytes,
		_test_client_goldens,
		_test_header_byte_matrix,
		_test_envelope_maximums,
		_test_payload_is_the_frame_tail,
		_test_empty_payload_is_accepted,
		_test_u32_varint_boundaries,
		_test_u64_varint_boundaries,
		_test_non_minimal_varints_are_refused,
		_test_overlong_varints_are_refused,
		_test_truncated_varints_are_refused,
		_test_missing_fields_are_refused,
		_test_empty_frame_is_refused,
		_test_x_bit_is_refused_after_header_rules,
		_test_reserved_kinds_are_refused,
		_test_class_11_is_refused,
		_test_addressed_frames_must_be_reliable,
		_test_zero_seq_and_receipt_are_refused,
		_test_encoder_refuses_out_of_range_fields,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


func _test_server_goldens() -> void:
	var goldens := [
		[BROADCAST, JSON_ENC, RELIABLE, 0, 3, 43, PAYLOAD_JSON, "00 03 2b " + PAYLOAD_JSON],
		[
			BROADCAST,
			MSGPACK_ENC,
			LATEST,
			7,
			130,
			300,
			PAYLOAD_MSGPACK,
			"05 82 01 ac 02 07 " + PAYLOAD_MSGPACK
		],
		[BROADCAST, RKYV_ENC, VOLATILE, 0, 0, 1, "de ad", "0a 00 01 de ad"],
		[BROADCAST, PROTOBUF_ENC, VOLATILE, 0, 0, 1, "08 01", "0e 00 01 08 01"],
		[ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 3, 9, PAYLOAD_MSGPACK, "14 03 09 " + PAYLOAD_MSGPACK],
	]
	for golden: Array in goldens:
		_assert_server_golden(golden)
	_done()


func _test_server_maximum_golden_is_262_bytes() -> void:
	var payload := ('{"p":"' + "a".repeat(248) + '"}').to_utf8_buffer()
	_assert_equal(256, payload.size(), "maximum payload size")
	var encoded := Frames.encode_server(BROADCAST, JSON_ENC, LATEST, 127, 127, 2097151, payload)
	var wire: PackedByteArray = encoded["bytes"]
	_assert_equal(262, wire.size(), "maximum frame size")
	_assert_equal("017fffff7f7f", wire.slice(0, 6).hex_encode(), "maximum envelope golden")
	var decoded := Frames.decode_server(wire)
	_assert_equal(true, decoded["ok"], "maximum decodes")
	_assert_equal(127, decoded["key"], "maximum key")
	_assert_equal(2097151, decoded["sequence"], "maximum seq")
	_assert_equal(payload, decoded["payload"], "maximum payload")
	_done()


func _test_client_goldens() -> void:
	var goldens := [
		[BROADCAST, JSON_ENC, RELIABLE, 0, 0, PAYLOAD_JSON, "00 " + PAYLOAD_JSON],
		[BROADCAST, MSGPACK_ENC, LATEST, 7, 0, PAYLOAD_MSGPACK, "05 07 " + PAYLOAD_MSGPACK],
		[ADDRESSED, MSGPACK_ENC, RELIABLE, 0, 130, PAYLOAD_MSGPACK, "14 82 01 " + PAYLOAD_MSGPACK],
	]
	for golden: Array in goldens:
		_assert_client_golden(golden)
	_done()


func _test_header_byte_matrix() -> void:
	for encoding: int in [JSON_ENC, MSGPACK_ENC, RKYV_ENC, PROTOBUF_ENC]:
		for delivery_class: int in [RELIABLE, LATEST, VOLATILE]:
			var server := Frames.encode_server(
				BROADCAST, encoding, delivery_class, 0, 0, 1, PackedByteArray()
			)
			var client := Frames.encode_client(
				BROADCAST, encoding, delivery_class, 0, 0, PackedByteArray()
			)
			var want := (encoding << 2) | delivery_class
			var label := "broadcast enc %d class %d" % [encoding, delivery_class]
			_assert_equal(want, _first_byte(server), label + " server header")
			_assert_equal(want, _first_byte(client), label + " client header")
		var addressed := Frames.encode_server(
			ADDRESSED, encoding, RELIABLE, 0, 0, 1, PackedByteArray()
		)
		var addressed_client := Frames.encode_client(
			ADDRESSED, encoding, RELIABLE, 0, 0, PackedByteArray()
		)
		var addressed_want := 0x10 | (encoding << 2)
		_assert_equal(addressed_want, _first_byte(addressed), "addressed server header")
		_assert_equal(addressed_want, _first_byte(addressed_client), "addressed client header")
	_done()


func _test_envelope_maximums() -> void:
	_assert_equal(21, Frames.SERVER_ENVELOPE_MAX_LEN, "server envelope constant")
	_assert_equal(6, Frames.CLIENT_ENVELOPE_MAX_LEN, "client envelope constant")
	var empty := PackedByteArray()
	var server := Frames.encode_server(
		BROADCAST, JSON_ENC, LATEST, 4294967295, 4294967295, U64_MAX, empty
	)
	_assert_equal(21, _size(server), "server latest envelope maximum")
	var addressed := Frames.encode_server(ADDRESSED, JSON_ENC, RELIABLE, 0, 4294967295, -1, empty)
	_assert_equal(true, _size(addressed) <= 21, "server addressed envelope within maximum")
	var latest := Frames.encode_client(BROADCAST, JSON_ENC, LATEST, 4294967295, 0, empty)
	_assert_equal(6, _size(latest), "client latest envelope maximum")
	var target := Frames.encode_client(ADDRESSED, JSON_ENC, RELIABLE, 0, 4294967295, empty)
	_assert_equal(6, _size(target), "client addressed envelope maximum")
	_done()


func _test_payload_is_the_frame_tail() -> void:
	# The codec never reads payload bytes: arbitrary bytes pass through.
	var wire := _hex("00 03 2b " + PAYLOAD_JSON)
	var server := Frames.decode_server(wire)
	_assert_equal(wire.slice(3), server["payload"], "server payload is the frame tail")
	var client_wire := _hex("05 07 " + PAYLOAD_MSGPACK)
	var client := Frames.decode_client(client_wire)
	_assert_equal(client_wire.slice(2), client["payload"], "client payload is the frame tail")
	var opaque := _hex("00 03 2b ff 00 80 c1")
	var opaque_frame := Frames.decode_server(opaque)
	_assert_equal(true, opaque_frame["ok"], "opaque payload bytes are not read")
	_assert_equal(_hex("ff 00 80 c1"), opaque_frame["payload"], "opaque payload kept")
	_done()


func _test_empty_payload_is_accepted() -> void:
	var client := Frames.decode_client(PackedByteArray([0x00]))
	_assert_equal(true, client["ok"], "header-only client broadcast")
	_assert_equal(JSON_ENC, client["encoding"], "header-only encoding")
	_assert_equal(RELIABLE, client["delivery_class"], "header-only class")
	_assert_equal(PackedByteArray(), client["payload"], "header-only payload")
	var server := Frames.decode_server(PackedByteArray([0x00, 0x00, 0x01]))
	_assert_equal(true, server["ok"], "server frame without payload")
	_assert_equal(PackedByteArray(), server["payload"], "server empty payload")
	_done()


func _test_u32_varint_boundaries() -> void:
	for boundary: Array in U32_BOUNDARIES:
		var value: int = boundary[0]
		var varint: String = boundary[1]
		_assert_server_golden([BROADCAST, JSON_ENC, RELIABLE, 0, value, 1, "", "00 %s 01" % varint])
		_assert_client_golden([BROADCAST, JSON_ENC, LATEST, value, 0, "", "01 " + varint])
		_assert_client_golden([ADDRESSED, JSON_ENC, RELIABLE, 0, value, "", "10 " + varint])
	_done()


func _test_u64_varint_boundaries() -> void:
	var boundaries := [
		[1, "01"],
		[127, "7f"],
		[128, "80 01"],
		[16383, "ff 7f"],
		[16384, "80 80 01"],
		[2097151, "ff ff 7f"],
		[2097152, "80 80 80 01"],
		[4294967295, "ff ff ff ff 0f"],
		[9223372036854775807, "ff ff ff ff ff ff ff ff 7f"],
		[-9223372036854775807 - 1, "80 80 80 80 80 80 80 80 80 01"],
		[U64_MAX, "ff ff ff ff ff ff ff ff ff 01"],
	]
	for boundary: Array in boundaries:
		var value: int = boundary[0]
		var varint: String = boundary[1]
		_assert_server_golden([BROADCAST, JSON_ENC, RELIABLE, 0, 0, value, "", "00 00 " + varint])
		_assert_server_golden([ADDRESSED, JSON_ENC, RELIABLE, 0, 0, value, "", "10 00 " + varint])
		_assert_equal(_hex(varint).size(), Frames.varint_length(value), "varint length %s" % varint)
	_done()


func _test_non_minimal_varints_are_refused() -> void:
	var server_cases := [
		["00 80 00 01", Frames.Field.SENDER_INDEX],
		["00 ff 00 01", Frames.Field.SENDER_INDEX],
		["00 80 80 00 01", Frames.Field.SENDER_INDEX],
		["00 80 80 80 80 00 01", Frames.Field.SENDER_INDEX],
		["00 03 81 00", Frames.Field.SEQ],
		["00 03 ac 82 00", Frames.Field.SEQ],
		["01 03 2b 87 00", Frames.Field.KEY],
	]
	_assert_server_refusals(server_cases, Frames.Refusal.NON_MINIMAL)
	var client_cases := [["01 87 00", Frames.Field.KEY], ["10 82 81 00", Frames.Field.TARGET_INDEX]]
	_assert_client_refusals(client_cases, Frames.Refusal.NON_MINIMAL)
	_done()


func _test_overlong_varints_are_refused() -> void:
	var server_cases := [
		["00 80 80 80 80 10 01", Frames.Field.SENDER_INDEX],
		["00 ff ff ff ff 1f 01", Frames.Field.SENDER_INDEX],
		["00 80 80 80 80 81 01 01", Frames.Field.SENDER_INDEX],
		["00 00 80 80 80 80 80 80 80 80 80 02", Frames.Field.SEQ],
		["00 00 ff ff ff ff ff ff ff ff ff 7f", Frames.Field.SEQ],
		["00 00 80 80 80 80 80 80 80 80 80 81 01", Frames.Field.SEQ],
		["10 00 ff ff ff ff ff ff ff ff ff 03", Frames.Field.RECEIPT],
		["01 00 01 80 80 80 80 10", Frames.Field.KEY],
	]
	_assert_server_refusals(server_cases, Frames.Refusal.OVERFLOW)
	var client_cases := [
		["01 ff ff ff ff 1f", Frames.Field.KEY],
		["10 80 80 80 80 10", Frames.Field.TARGET_INDEX],
	]
	_assert_client_refusals(client_cases, Frames.Refusal.OVERFLOW)
	_done()


func _test_truncated_varints_are_refused() -> void:
	var server_cases := [
		["00 80", Frames.Field.SENDER_INDEX],
		["00 ff ff ff ff", Frames.Field.SENDER_INDEX],
		["00 03 ac", Frames.Field.SEQ],
		["00 03 ff ff ff ff ff ff ff ff ff", Frames.Field.SEQ],
		["01 03 2b 87", Frames.Field.KEY],
		["10 03 89", Frames.Field.RECEIPT],
	]
	_assert_server_refusals(server_cases, Frames.Refusal.TRUNCATED)
	var client_cases := [["01 80", Frames.Field.KEY], ["10 82", Frames.Field.TARGET_INDEX]]
	_assert_client_refusals(client_cases, Frames.Refusal.TRUNCATED)
	_done()


func _test_missing_fields_are_refused() -> void:
	var server_cases := [
		["00", Frames.Field.SENDER_INDEX],
		["00 03", Frames.Field.SEQ],
		["01 03 2b", Frames.Field.KEY],
		["10", Frames.Field.SENDER_INDEX],
		["10 03", Frames.Field.RECEIPT],
	]
	_assert_server_refusals(server_cases, Frames.Refusal.MISSING)
	var client_cases := [
		["01", Frames.Field.KEY],
		["05", Frames.Field.KEY],
		["10", Frames.Field.TARGET_INDEX],
	]
	_assert_client_refusals(client_cases, Frames.Refusal.MISSING)
	_done()


func _test_empty_frame_is_refused() -> void:
	_assert_refusal(Frames.decode_server(PackedByteArray()), Frames.Refusal.EMPTY, 0, "server")
	_assert_refusal(Frames.decode_client(PackedByteArray()), Frames.Refusal.EMPTY, 0, "client")
	_done()


func _test_x_bit_is_refused_after_header_rules() -> void:
	var server_codec_frames := [
		"80 03 2b",
		"84 03 2b",
		"88 03 2b",
		"8c 03 2b",
		"84 03 2b 00 28b52ffd0001",
		"85 03 2b 07 00 28b52ffd0001",
		"82 03 2b 00 28b52ffd0001",
		"84 03 2c 30 05 28b52ffd0001",
		"84 03 2d 20 0102",
		"80 03 2e 30 ac02",
		"84 03 2b 08 28b52ffd0001",
		"84 03 2c 38 05 28b52ffd0001",
		"84 03 2b 01 05",
		"84 03 2b 50 05",
		"84 03 2b 10 05",
		"84 03 2b 30",
		"85 03 2b 07 20",
		"86 03 2b 30 05",
		"94 03 09 00 28b52ffd0001",
	]
	for wire: String in server_codec_frames:
		_assert_refusal(
			Frames.decode_server(_hex(wire)), Frames.Refusal.RESERVED_BIT, 0, "server " + wire
		)
	var client_codec_frames := [
		"80",
		"84",
		"88",
		"8c",
		"80 07",
		"84 28 0102",
		"84 00 28b52ffd0001",
		"84 30 ac02 28b52ffd0001",
		"84 20 0102",
		"89 07 00 28b52ffd0001",
		"84 41",
		"84 50",
		"84 10 05",
		"84 30",
		"84 30 80",
		"84 30 8000",
		"84 30 ffffffff10",
		"84 30 00",
		"85 07 30 05",
		"86 20",
		"86 10 05",
		"94 02 00 28b52ffd0001",
		"94 02 08 28b52ffd0001",
	]
	for wire: String in client_codec_frames:
		_assert_refusal(
			Frames.decode_client(_hex(wire)), Frames.Refusal.RESERVED_BIT, 0, "client " + wire
		)
	var reserved_kind := Frames.decode_server(PackedByteArray([0xff]))
	_assert_refusal(reserved_kind, Frames.Refusal.RESERVED_KIND, 0, "0xff")
	_assert_equal("compact frame kind 0b111 is reserved", reserved_kind["error"], "0xff text")
	_assert_refusal(Frames.decode_client(_hex("83 00")), Frames.Refusal.RESERVED_CLASS, 0, "83 00")
	_assert_refusal(
		Frames.decode_server(_hex("91 03 09")), Frames.Refusal.ADDRESSED_NOT_RELIABLE, 0, "91"
	)
	_done()


func _test_reserved_kinds_are_refused() -> void:
	for kind: int in range(0b010, 0b1000):
		var header := kind << 4
		var server := Frames.decode_server(PackedByteArray([header, 0x03, 0x2b]))
		var client := Frames.decode_client(PackedByteArray([header, 0x07]))
		_assert_refusal(server, Frames.Refusal.RESERVED_KIND, 0, "server kind %d" % kind)
		_assert_refusal(client, Frames.Refusal.RESERVED_KIND, 0, "client kind %d" % kind)
	_done()


func _test_class_11_is_refused() -> void:
	for header: int in [0x03, 0x07, 0x0b, 0x0f, 0x13]:
		var server := Frames.decode_server(PackedByteArray([header, 0x03, 0x2b]))
		var client := Frames.decode_client(PackedByteArray([header, 0x07]))
		_assert_refusal(server, Frames.Refusal.RESERVED_CLASS, 0, "server %02x" % header)
		_assert_refusal(client, Frames.Refusal.RESERVED_CLASS, 0, "client %02x" % header)
	_done()


func _test_addressed_frames_must_be_reliable() -> void:
	for header: int in [0x11, 0x12, 0x15, 0x1e]:
		var server := Frames.decode_server(PackedByteArray([header, 0x03, 0x09]))
		var client := Frames.decode_client(PackedByteArray([header, 0x02]))
		var refusal := Frames.Refusal.ADDRESSED_NOT_RELIABLE
		_assert_refusal(server, refusal, 0, "server %02x" % header)
		_assert_refusal(client, refusal, 0, "client %02x" % header)
	_done()


func _test_zero_seq_and_receipt_are_refused() -> void:
	var seq := Frames.decode_server(_hex("00 03 00 7b 7d"))
	_assert_refusal(seq, Frames.Refusal.ZERO, Frames.Field.SEQ, "zero seq")
	var receipt := Frames.decode_server(_hex("10 03 00 7b 7d"))
	_assert_refusal(receipt, Frames.Refusal.ZERO, Frames.Field.RECEIPT, "zero receipt")
	var payload := _hex(PAYLOAD_JSON)
	var broadcast := Frames.encode_server(BROADCAST, JSON_ENC, RELIABLE, 0, 3, 0, payload)
	_assert_refusal(broadcast, Frames.Refusal.ZERO, Frames.Field.SEQ, "encode zero seq")
	_assert_equal(false, broadcast.has("bytes"), "a refused seq writes nothing")
	var addressed := Frames.encode_server(ADDRESSED, JSON_ENC, RELIABLE, 0, 3, 0, payload)
	_assert_refusal(addressed, Frames.Refusal.ZERO, Frames.Field.RECEIPT, "encode zero receipt")
	_assert_equal(false, addressed.has("bytes"), "a refused receipt writes nothing")
	_done()


func _test_encoder_refuses_out_of_range_fields() -> void:
	var empty := PackedByteArray()
	var invalid := Frames.Refusal.INVALID_ARGUMENT
	var cases := [
		["class 11", Frames.encode_client(BROADCAST, JSON_ENC, 3, 0, 0, empty)],
		["addressed latest", Frames.encode_client(ADDRESSED, JSON_ENC, LATEST, 0, 1, empty)],
		["reserved kind", Frames.encode_client(2, JSON_ENC, RELIABLE, 0, 0, empty)],
		["unknown encoding", Frames.encode_client(BROADCAST, -1, RELIABLE, 0, 0, empty)],
		["key above u32", Frames.encode_client(BROADCAST, JSON_ENC, LATEST, 1 << 32, 0, empty)],
		["negative target", Frames.encode_client(ADDRESSED, JSON_ENC, RELIABLE, 0, -1, empty)],
		["index above u32", Frames.encode_server(BROADCAST, JSON_ENC, 0, 0, 1 << 32, 1, empty)],
	]
	for row: Array in cases:
		var label: String = row[0]
		var result: Dictionary = row[1]
		_assert_refusal(result, invalid, 0, label)
	_done()


func _assert_server_golden(golden: Array) -> void:
	var kind: int = golden[0]
	var encoding: int = golden[1]
	var delivery_class: int = golden[2]
	var key: int = golden[3]
	var index: int = golden[4]
	var sequence: int = golden[5]
	var payload_hex: String = golden[6]
	var wire_hex: String = golden[7]
	var payload := _hex(payload_hex)
	var wire := _hex(wire_hex)
	var label := "server golden %s" % wire_hex
	var encoded := Frames.encode_server(
		kind, encoding, delivery_class, key, index, sequence, payload
	)
	_assert_equal(wire.hex_encode(), _bytes(encoded).hex_encode(), label + " encodes")
	var decoded := Frames.decode_server(wire)
	var want := {
		"ok": true,
		"kind": kind,
		"encoding": encoding,
		"delivery_class": delivery_class,
		"key": key,
		"index": index,
		"sequence": sequence,
		"codec": Frames.NO_CODEC,
		"reset": false,
		"basis": -1,
		"batch": false,
		"payload": payload,
	}
	_assert_equal(want, decoded, label + " decodes")


func _assert_client_golden(golden: Array) -> void:
	var kind: int = golden[0]
	var encoding: int = golden[1]
	var delivery_class: int = golden[2]
	var key: int = golden[3]
	var index: int = golden[4]
	var payload_hex: String = golden[5]
	var wire_hex: String = golden[6]
	var payload := _hex(payload_hex)
	var wire := _hex(wire_hex)
	var label := "client golden %s" % wire_hex
	var encoded := Frames.encode_client(kind, encoding, delivery_class, key, index, payload)
	_assert_equal(wire.hex_encode(), _bytes(encoded).hex_encode(), label + " encodes")
	var decoded := Frames.decode_client(wire)
	var want := {
		"ok": true,
		"kind": kind,
		"encoding": encoding,
		"delivery_class": delivery_class,
		"key": key,
		"index": index,
		"sequence": 0,
		"codec": Frames.NO_CODEC,
		"reset": false,
		"basis": -1,
		"batch": false,
		"payload": payload,
	}
	_assert_equal(want, decoded, label + " decodes")


func _assert_server_refusals(cases: Array, refusal: int) -> void:
	for row: Array in cases:
		var wire: String = row[0]
		var field: int = row[1]
		_assert_refusal(Frames.decode_server(_hex(wire)), refusal, field, "server " + wire)


func _assert_client_refusals(cases: Array, refusal: int) -> void:
	for row: Array in cases:
		var wire: String = row[0]
		var field: int = row[1]
		_assert_refusal(Frames.decode_client(_hex(wire)), refusal, field, "client " + wire)


func _assert_refusal(result: Dictionary, refusal: int, field: int, label: String) -> void:
	var got := [result.get("ok"), result.get("refusal"), result.get("field")]
	_assert_equal([false, refusal, field], got, label + " refusal")
	var error: String = result.get("error", "")
	_assert_equal(false, error.is_empty(), label + " refusal text")


func _first_byte(result: Dictionary) -> int:
	var bytes := _bytes(result)
	return -1 if bytes.is_empty() else bytes[0]


func _size(result: Dictionary) -> int:
	return _bytes(result).size()


func _bytes(result: Dictionary) -> PackedByteArray:
	if not result.get("ok", false):
		_failures.append("encode refused: %s" % result.get("error"))
		return PackedByteArray()
	var bytes: PackedByteArray = result["bytes"]
	return bytes


func _hex(text: String) -> PackedByteArray:
	return text.replace(" ", "").hex_decode()


func _assert_equal(expected: Variant, actual: Variant, label: String) -> bool:
	if expected != actual:
		var expected_text := "%s (%s)" % [var_to_str(expected), type_string(typeof(expected))]
		var actual_text := "%s (%s)" % [var_to_str(actual), type_string(typeof(actual))]
		_failures.append("%s: expected %s, got %s" % [label, expected_text, actual_text])
		return false
	return true

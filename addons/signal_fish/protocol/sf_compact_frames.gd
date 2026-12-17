class_name SFCompactFrames
extends RefCounted

## Compact game-data frame codec (signal-fish-server #2049). Layout and
## goldens: server `docs/protocol.md`, "Compact game data", and
## `tests/v3_compact_wire_golden.rs` at 389e1f69.
##
## The header byte is `X(1) kind(3) enc(2) class(2)`, most significant bit
## first. Each field is an unsigned LEB128 varint in its shortest form. A
## server frame carries `sender_index` and `seq` (broadcast) or `receipt`
## (addressed). A client frame carries `key` (latest) or `target_index`
## (addressed). The payload is the rest of the frame and is never read.
## X = 1 names a codec section, which needs `game_data_codecs`. This client
## never requests codecs, so X is refused as a reserved bit, after the kind
## and class rules.
##
## `enc` uses the [enum SFTypes.GameDataEncoding] values and `class` uses the
## [enum SFSessionTypes.DeliveryClass] values. `seq` and `receipt` are u64:
## an int keeps their bit pattern, so values from 2^63 read as negative.

enum Kind { BROADCAST, ADDRESSED }
enum Refusal {
	NONE,
	EMPTY,
	RESERVED_KIND,
	RESERVED_CLASS,
	ADDRESSED_NOT_RELIABLE,
	RESERVED_BIT,
	MISSING,
	TRUNCATED,
	NON_MINIMAL,
	OVERFLOW,
	ZERO,
	INVALID_ARGUMENT,
}
enum Field { NONE, SENDER_INDEX, SEQ, KEY, RECEIPT, TARGET_INDEX }

const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")

## Header, two u32 varints and one u64 varint.
const SERVER_ENVELOPE_MAX_LEN := 21
## Header and one u32 varint.
const CLIENT_ENVELOPE_MAX_LEN := 6
const U32_MAX := 4294967295

const _RESERVED_BIT := 0x80
const _CLASS_LATEST := 1
const _CLASS_RESERVED := 3
const _ENCODING_MAX := 3
const _U32_MAX_LENGTH := 5
const _U32_LAST_BYTE_MAX := 0x0F
const _U64_MAX_LENGTH := 10
const _U64_LAST_BYTE_MAX := 0x01
const _INT64_MAX := 9223372036854775807
const _FIELD_NAMES := {
	Field.SENDER_INDEX: "sender_index",
	Field.SEQ: "seq",
	Field.KEY: "key",
	Field.RECEIPT: "receipt",
	Field.TARGET_INDEX: "target_index",
}


## Decodes one server-to-client frame. Returns [code]{ok, kind, encoding,
## delivery_class, key, index, sequence, payload}[/code]: [code]index[/code]
## is the [code]sender_index[/code], and [code]sequence[/code] is the
## [code]seq[/code] or the [code]receipt[/code]. A refusal returns
## [code]{ok: false, refusal, field, error}[/code]. This checks the framing
## only.
static func decode_server(wire: PackedByteArray) -> Dictionary:
	var result := _read_header(wire)
	if not result["ok"]:
		return result
	var cursor := _Cursor.new(wire)
	var index := cursor.read(Field.SENDER_INDEX, _U32_MAX_LENGTH, _U32_LAST_BYTE_MAX)
	var addressed: bool = result["kind"] == Kind.ADDRESSED
	var sequence_field := Field.RECEIPT if addressed else Field.SEQ
	var sequence := 0
	if cursor.refusal == Refusal.NONE:
		sequence = cursor.read(sequence_field, _U64_MAX_LENGTH, _U64_LAST_BYTE_MAX)
	if cursor.refusal == Refusal.NONE and sequence == 0:
		return _failure(Refusal.ZERO, sequence_field)
	var key := 0
	if cursor.refusal == Refusal.NONE and result["delivery_class"] == _CLASS_LATEST:
		key = cursor.read(Field.KEY, _U32_MAX_LENGTH, _U32_LAST_BYTE_MAX)
	if cursor.refusal != Refusal.NONE:
		return _failure(cursor.refusal, cursor.field)
	result["index"] = index
	result["sequence"] = sequence
	result["key"] = key
	result["payload"] = wire.slice(cursor.position)
	return result


## Decodes one client-to-server frame (the golden and fuzz direction).
## Returns the [method decode_server] shape: [code]index[/code] is the
## [code]target_index[/code], and [code]sequence[/code] is 0.
static func decode_client(wire: PackedByteArray) -> Dictionary:
	var result := _read_header(wire)
	if not result["ok"]:
		return result
	var cursor := _Cursor.new(wire)
	if result["kind"] == Kind.ADDRESSED:
		result["index"] = cursor.read(Field.TARGET_INDEX, _U32_MAX_LENGTH, _U32_LAST_BYTE_MAX)
	elif result["delivery_class"] == _CLASS_LATEST:
		result["key"] = cursor.read(Field.KEY, _U32_MAX_LENGTH, _U32_LAST_BYTE_MAX)
	if cursor.refusal != Refusal.NONE:
		return _failure(cursor.refusal, cursor.field)
	result["payload"] = wire.slice(cursor.position)
	return result


## Encodes one server-to-client frame. A [param sequence] of 0 is refused,
## and no bytes are written. Returns [code]{ok, bytes}[/code] or the
## refusal shape of [method decode_server].
static func encode_server(
	kind: int,
	encoding: int,
	delivery_class: int,
	key: int,
	index: int,
	sequence: int,
	payload: PackedByteArray
) -> Dictionary:
	if sequence == 0:
		return _failure(Refusal.ZERO, Field.RECEIPT if kind == Kind.ADDRESSED else Field.SEQ)
	var header := _header_byte(kind, encoding, delivery_class)
	var keyed := _has_key(kind, delivery_class)
	if header < 0 or not _is_u32(index) or (keyed and not _is_u32(key)):
		return _failure(Refusal.INVALID_ARGUMENT, Field.NONE)
	var bytes := PackedByteArray([header])
	_append_varint(bytes, index)
	_append_varint(bytes, sequence)
	if keyed:
		_append_varint(bytes, key)
	bytes.append_array(payload)
	return {"ok": true, "bytes": bytes}


## Encodes one client-to-server frame. A broadcast carries [param key] for
## the latest class. An addressed frame carries [param index] as its
## [code]target_index[/code]. Returns [code]{ok, bytes}[/code].
static func encode_client(
	kind: int, encoding: int, delivery_class: int, key: int, index: int, payload: PackedByteArray
) -> Dictionary:
	var header := _header_byte(kind, encoding, delivery_class)
	var addressed := kind == Kind.ADDRESSED
	var keyed := _has_key(kind, delivery_class)
	if header < 0 or (addressed and not _is_u32(index)) or (keyed and not _is_u32(key)):
		return _failure(Refusal.INVALID_ARGUMENT, Field.NONE)
	var bytes := PackedByteArray([header])
	if addressed:
		_append_varint(bytes, index)
	elif keyed:
		_append_varint(bytes, key)
	bytes.append_array(payload)
	return {"ok": true, "bytes": bytes}


## The shortest unsigned LEB128 byte count (1-10) of a u64 bit pattern.
static func varint_length(value: int) -> int:
	if value < 0:
		return _U64_MAX_LENGTH
	var length := 1
	var rest := value >> 7
	while rest != 0:
		length += 1
		rest >>= 7
	return length


## The refusal text of the server's reference codec.
static func refusal_text(refusal: int, field: int, reserved_kind := 0) -> String:
	var field_name: String = _FIELD_NAMES.get(field, "field")
	match refusal:
		Refusal.EMPTY:
			return "compact frame is empty"
		Refusal.RESERVED_KIND:
			return (
				"compact frame kind 0b%d%d%d is reserved"
				% [(reserved_kind >> 2) & 1, (reserved_kind >> 1) & 1, reserved_kind & 1]
			)
		Refusal.RESERVED_CLASS:
			return "compact frame class 11 is refused"
		Refusal.ADDRESSED_NOT_RELIABLE:
			return "addressed compact frame must use the reliable class"
		Refusal.RESERVED_BIT:
			return "compact frame header has the reserved bit set"
		Refusal.MISSING:
			return "compact frame has no %s" % field_name
		Refusal.TRUNCATED:
			return "compact frame %s varint is truncated" % field_name
		Refusal.NON_MINIMAL:
			return "compact frame %s varint is not in its shortest form" % field_name
		Refusal.OVERFLOW:
			return "compact frame %s varint is out of range" % field_name
		Refusal.ZERO:
			return "compact frame %s must be at least 1" % field_name
		Refusal.INVALID_ARGUMENT:
			return "compact frame fields are out of range"
	return "compact frame accepted"


## Checks every header rule in the reference order: a reserved kind wins
## over class 11, class 11 over the addressed rule, and every header rule
## over the X bit.
static func _read_header(wire: PackedByteArray) -> Dictionary:
	if wire.is_empty():
		return _failure(Refusal.EMPTY, Field.NONE)
	var header := wire[0]
	var kind_bits := (header >> 4) & 0b111
	var class_bits := header & 0b11
	if kind_bits > Kind.ADDRESSED:
		return _failure(Refusal.RESERVED_KIND, Field.NONE, kind_bits)
	if class_bits == _CLASS_RESERVED:
		return _failure(Refusal.RESERVED_CLASS, Field.NONE)
	if kind_bits == Kind.ADDRESSED and class_bits != 0:
		return _failure(Refusal.ADDRESSED_NOT_RELIABLE, Field.NONE)
	if header & _RESERVED_BIT != 0:
		return _failure(Refusal.RESERVED_BIT, Field.NONE)
	return {
		"ok": true,
		"kind": kind_bits,
		"encoding": (header >> 2) & 0b11,
		"delivery_class": class_bits,
		"key": 0,
		"index": 0,
		"sequence": 0,
		"payload": PackedByteArray(),
	}


static func _failure(refusal: int, field: int, reserved_kind := 0) -> Dictionary:
	return {
		"ok": false,
		"refusal": refusal,
		"field": field,
		"error": refusal_text(refusal, field, reserved_kind),
	}


static func _header_byte(kind: int, encoding: int, delivery_class: int) -> int:
	if kind != Kind.BROADCAST and kind != Kind.ADDRESSED:
		return -1
	if encoding < 0 or encoding > _ENCODING_MAX:
		return -1
	if delivery_class < 0 or delivery_class >= _CLASS_RESERVED:
		return -1
	if kind == Kind.ADDRESSED and delivery_class != 0:
		return -1
	return (kind << 4) | (encoding << 2) | delivery_class


static func _has_key(kind: int, delivery_class: int) -> bool:
	return kind == Kind.BROADCAST and delivery_class == _CLASS_LATEST


static func _is_u32(value: int) -> bool:
	return value >= 0 and value <= U32_MAX


## Appends the shortest varint of a u64 bit pattern. Bit 63 is split off
## first, because the engine refuses to shift a negative int.
static func _append_varint(bytes: PackedByteArray, value: int) -> void:
	var high := value < 0
	var rest := value & _INT64_MAX
	var groups := 0
	while rest >= 0x80 or (high and groups < _U64_MAX_LENGTH - 1):
		bytes.append((rest & 0x7F) | 0x80)
		rest >>= 7
		groups += 1
	if high:
		rest |= _U64_LAST_BYTE_MAX
	bytes.append(rest)


## One read position over a frame. A refused read records its rule and
## field, and the frame is refused as a whole.
class _Cursor:
	extends RefCounted

	const _U64_LAST_INDEX := 9
	const _INT64_MIN := -9223372036854775807 - 1

	var wire: PackedByteArray
	var position := 1
	var refusal := 0
	var field := 0

	func _init(bytes: PackedByteArray) -> void:
		wire = bytes

	## Reads one shortest-form varint of at most [param max_length] bytes
	## whose last byte is at most [param last_max], so the value always fits
	## the field. A terminal zero byte after the first byte is a longer form
	## of a shorter value.
	func read(read_field: int, max_length: int, last_max: int) -> int:
		var start := position
		if start >= wire.size():
			return _refuse(Refusal.MISSING, read_field)
		var value := 0
		var index := 0
		while index < max_length and start + index < wire.size():
			var current := wire[start + index]
			if index + 1 == max_length and current > last_max:
				return _refuse(Refusal.OVERFLOW, read_field)
			if index == _U64_LAST_INDEX:
				if current != 0:
					value |= _INT64_MIN
			else:
				value |= (current & 0x7F) << (7 * index)
			if current & 0x80 == 0:
				if current == 0 and index > 0:
					return _refuse(Refusal.NON_MINIMAL, read_field)
				position = start + index + 1
				return value
			index += 1
		return _refuse(Refusal.TRUNCATED, read_field)

	func _refuse(rule: int, read_field: int) -> int:
		refusal = rule
		field = read_field
		return 0

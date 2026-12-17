class_name SFZstdCodec
extends RefCounted

## Stateless `zstd` codec bodies (codec id 0) and batch bodies of game-data
## codec frames (signal-fish-server #2057 and #2050). Layout: server
## `docs/protocol.md`, "Game-data codecs". Decode goldens: the Rust SDK's
## `crates/signal-fish-codec/tests/vectors/codec_goldens.json`.
##
## A `zstd` body is a u32 varint, the decoded length, then one complete zstd
## frame. A batch body is one or more messages, each a u32 varint length and
## then the message. Varints are unsigned LEB128 in their shortest form.
##
## [method PackedByteArray.decompress] reports no error code: a failed
## decode returns an empty array. So the decoder appends a sentinel frame
## that decodes to one known byte. The result has the length prefix plus one
## byte only when the body's frame decodes to exactly its length. The
## decoder walks the frame itself, because zstd skips skippable frames and
## decodes a second frame.
##
## [method PackedByteArray.compress] uses zstd's one-shot API, so the project
## settings for long-distance matching and the window log have no effect on
## the frames. The frame window is at most the payload size.

## Error kinds of the decode goldens.
const EMPTY_BATCH := "empty_batch"
const LENGTH_ABOVE_LIMIT := "length_above_limit"
const LENGTH_MISMATCH := "length_mismatch"
const LENGTH_OVERFLOW := "length_overflow"
const NON_MINIMAL_VARINT := "non_minimal_varint"
const TOO_MANY_MESSAGES := "too_many_messages"
const TRAILING_BYTES := "trailing_bytes"
const TRUNCATED_MESSAGE := "truncated_message"
const TRUNCATED_VARINT := "truncated_varint"
const ZSTD_ERROR := "zstd"

const ZSTD_MAGIC := [0x28, 0xB5, 0x2F, 0xFD]

## A raw zstd frame that decodes to the one byte 0x5A.
const _SENTINEL_FRAME := [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x01, 0x09, 0x00, 0x00, 0x5A]
const _SENTINEL_BYTE := 0x5A
const _VARINT_MAX_LENGTH := 5
const _VARINT_LAST_BYTE_MAX := 0x0F
const _FRAME_HEADER_LENGTH := 5
const _BLOCK_HEADER_LENGTH := 3
const _CHECKSUM_LENGTH := 4
const _BLOCK_RLE := 1
const _BLOCK_COMPRESSED := 2
const _BLOCK_RESERVED := 3
const _DESCRIPTOR_RESERVED_BIT := 0x08
const _DICTIONARY_ID_LENGTHS := [0, 1, 2, 4]
const _CONTENT_SIZE_LENGTHS := [0, 2, 4, 8]
const _ERROR_TEXT := {
	EMPTY_BATCH: "batch body has no message",
	LENGTH_ABOVE_LIMIT: "decoded length is above the %d-byte cap",
	LENGTH_MISMATCH: "zstd frame does not decode to its length prefix",
	LENGTH_OVERFLOW: "length varint is above u32",
	NON_MINIMAL_VARINT: "length varint is not in its shortest form",
	TOO_MANY_MESSAGES: "batch holds more than %d messages",
	TRAILING_BYTES: "zstd body has bytes after its frame",
	TRUNCATED_MESSAGE: "batch message runs past the end of the body",
	TRUNCATED_VARINT: "length varint is truncated",
	ZSTD_ERROR: "zstd body is not one valid zstd frame",
}


## The `zstd` body of [param payload]. Returns an empty array when zstd
## cannot compress it (an empty payload has no frame).
static func encode_body(payload: PackedByteArray) -> PackedByteArray:
	var frame := payload.compress(FileAccess.COMPRESSION_ZSTD)
	if frame.is_empty():
		return frame
	var body := PackedByteArray()
	append_varint(body, payload.size())
	body.append_array(frame)
	return body


## Decodes one `zstd` body whose decoded length is at most [param max_len].
## The length is checked before any allocation. Returns [code]{ok, payload}
## [/code] or [code]{ok: false, kind, error}[/code]. A refusal never quotes
## the body.
static func decode_body(body: PackedByteArray, max_len: int) -> Dictionary:
	var length := _read_varint(body, 0)
	if not length["ok"]:
		return length
	var declared: int = length["value"]
	if declared > max_len:
		return _failure(LENGTH_ABOVE_LIMIT, max_len)
	var start: int = length["next"]
	var frame := _walk_frame(body, start)
	if frame.is_empty():
		return _failure(ZSTD_ERROR)
	if start + frame[0] != body.size():
		return _failure(TRAILING_BYTES)
	if frame[1] > declared:
		return _failure(LENGTH_MISMATCH)
	var input := body.slice(start)
	input.append_array(PackedByteArray(_SENTINEL_FRAME))
	var output := input.decompress(declared + 2, FileAccess.COMPRESSION_ZSTD)
	if output.is_empty():
		return _failure(ZSTD_ERROR)
	if output.size() != declared + 1 or output[declared] != _SENTINEL_BYTE:
		return _failure(LENGTH_MISMATCH)
	output.resize(declared)
	return {"ok": true, "payload": output}


## The batch body of [param messages], in order.
static func batch_body(messages: Array[PackedByteArray]) -> PackedByteArray:
	var body := PackedByteArray()
	for message: PackedByteArray in messages:
		append_varint(body, message.size())
		body.append_array(message)
	return body


## Splits one decoded batch body into at most [param max_messages] messages.
## Every byte belongs to one message, and a message may be empty. Returns
## [code]{ok, messages}[/code] or [code]{ok: false, kind, error}[/code].
static func decode_batch(body: PackedByteArray, max_messages: int) -> Dictionary:
	if body.is_empty():
		return _failure(EMPTY_BATCH)
	var messages: Array[PackedByteArray] = []
	var position := 0
	while position < body.size():
		if messages.size() >= max_messages:
			return _failure(TOO_MANY_MESSAGES, max_messages)
		var length := _read_varint(body, position)
		if not length["ok"]:
			return length
		var start: int = length["next"]
		var message_length: int = length["value"]
		if message_length > body.size() - start:
			return _failure(TRUNCATED_MESSAGE)
		messages.append(body.slice(start, start + message_length))
		position = start + message_length
	return {"ok": true, "messages": messages}


## Bytes of one message in a batch body: its varint length and itself.
static func framed_length(length: int) -> int:
	var varint := 1
	var rest := length >> 7
	while rest != 0:
		varint += 1
		rest >>= 7
	return length + varint


## Appends the shortest LEB128 varint of a non-negative u32.
static func append_varint(bytes: PackedByteArray, value: int) -> void:
	var rest := value
	while rest >= 0x80:
		bytes.append((rest & 0x7F) | 0x80)
		rest >>= 7
	bytes.append(rest)


static func _read_varint(bytes: PackedByteArray, start: int) -> Dictionary:
	var value := 0
	var index := 0
	while start + index < bytes.size():
		var current := bytes[start + index]
		if index == _VARINT_MAX_LENGTH - 1 and current > _VARINT_LAST_BYTE_MAX:
			return _failure(LENGTH_OVERFLOW)
		value |= (current & 0x7F) << (7 * index)
		if current & 0x80 == 0:
			if current == 0 and index > 0:
				return _failure(NON_MINIMAL_VARINT)
			return {"ok": true, "value": value, "next": start + index + 1}
		index += 1
	return _failure(TRUNCATED_VARINT)


## Walks the zstd frame at [param start] (RFC 8878). Returns its byte length
## and the decoded bytes of its raw and RLE blocks, or an empty array when
## the bytes there are not one complete zstd frame.
static func _walk_frame(bytes: PackedByteArray, start: int) -> PackedInt64Array:
	var invalid := PackedInt64Array()
	if bytes.size() - start < _FRAME_HEADER_LENGTH + _BLOCK_HEADER_LENGTH:
		return invalid
	for index: int in ZSTD_MAGIC.size():
		if bytes[start + index] != ZSTD_MAGIC[index]:
			return invalid
	var descriptor := bytes[start + 4]
	if descriptor & _DESCRIPTOR_RESERVED_BIT != 0:
		return invalid
	var single_segment := (descriptor >> 5) & 1
	var content_size_length: int = _CONTENT_SIZE_LENGTHS[descriptor >> 6]
	if content_size_length == 0:
		content_size_length = single_segment
	var position: int = (
		start
		+ _FRAME_HEADER_LENGTH
		+ (1 - single_segment)
		+ _DICTIONARY_ID_LENGTHS[descriptor & 0b11]
		+ content_size_length
	)
	var known := 0
	var last := false
	while not last:
		if position + _BLOCK_HEADER_LENGTH > bytes.size():
			return invalid
		var header := bytes[position] | (bytes[position + 1] << 8) | (bytes[position + 2] << 16)
		last = header & 1 == 1
		var block_type := (header >> 1) & 0b11
		var block_size := header >> 3
		if block_type == _BLOCK_RESERVED:
			return invalid
		if block_type != _BLOCK_COMPRESSED:
			known += block_size
		position += _BLOCK_HEADER_LENGTH + (1 if block_type == _BLOCK_RLE else block_size)
	if (descriptor >> 2) & 1 == 1:
		position += _CHECKSUM_LENGTH
	if position > bytes.size():
		return invalid
	return PackedInt64Array([position - start, known])


static func _failure(kind: String, limit := 0) -> Dictionary:
	var text: String = _ERROR_TEXT[kind]
	if kind == LENGTH_ABOVE_LIMIT or kind == TOO_MANY_MESSAGES:
		text = text % limit
	return {"ok": false, "kind": kind, "error": text}

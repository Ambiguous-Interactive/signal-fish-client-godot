class_name SFGameDataBatch
extends RefCounted

## Binary game-data messages held for one batch frame (signal-fish-server
## #2050). [member SignalFishConfig.game_data_batching] sets the mode. A
## batch holds messages of one encoding, delivery class, key and target, in
## send order. A message stays held until the transport takes its frame.

const SignalFishConfigScript = preload("res://addons/signal_fish/signal_fish_config.gd")
const SFZstdCodecScript = preload("res://addons/signal_fish/protocol/sf_zstd_codec.gd")

var mode: int = SignalFishConfigScript.GameDataBatching.OFF
var max_delay_sec := 0.0
var max_bytes := 0
var max_messages := 0
var messages: Array[PackedByteArray] = []
var encoding := 0
var delivery_class := 0
var key := 0
var target := ""
## The decoded batch body size: each message and its varint length.
var body_length := 0
## Seconds since the first held message, counted by [method tick].
var age_sec := 0.0


func configure(config: SignalFishConfigScript) -> void:
	mode = config.game_data_batching
	max_delay_sec = config.batch_max_delay_sec
	max_bytes = config.batch_max_bytes
	max_messages = config.batch_max_messages
	clear()


func is_empty() -> bool:
	return messages.is_empty()


## Whether a message of [param framed_length] batch bytes can join the held
## messages without a flush first.
func accepts(
	send_encoding: int,
	send_class: int,
	send_key: int,
	send_target: String,
	framed_length: int,
	limits: Dictionary
) -> bool:
	if messages.is_empty():
		return true
	var max_body: int = limits["max_body"]
	var limit_messages: int = limits["max_messages"]
	return (
		send_encoding == encoding
		and send_class == delivery_class
		and send_key == key
		and send_target == target
		and body_length + framed_length <= max_body
		and messages.size() < limit_messages
	)


func add(
	bytes: PackedByteArray,
	framed_length: int,
	send_encoding: int,
	send_class: int,
	send_key: int,
	send_target: String
) -> void:
	if messages.is_empty():
		encoding = send_encoding
		delivery_class = send_class
		key = send_key
		target = send_target
		age_sec = 0.0
	# Godot passes a packed array by reference. A copy keeps the held message
	# when the caller changes its buffer before the flush.
	messages.append(bytes.duplicate())
	body_length += framed_length


## Whether the held messages reach a limit and must flush now.
func is_full(limit_messages: int, max_body: int) -> bool:
	return messages.size() >= limit_messages or body_length >= max_body


## Ages the held messages in window mode. Returns true when they are due.
func tick(delta: float) -> bool:
	if mode != SignalFishConfigScript.GameDataBatching.WINDOW or messages.is_empty():
		return false
	age_sec += delta
	return age_sec >= max_delay_sec


## Removes [param count] messages from the head: the transport took their
## frame, or they failed.
func release(count: int) -> void:
	for _index: int in mini(count, messages.size()):
		var message: PackedByteArray = messages.pop_front()
		body_length -= SFZstdCodecScript.framed_length(message.size())
	if messages.is_empty():
		take()


## Removes the last held message.
func drop_last() -> void:
	if messages.is_empty():
		return
	var message: PackedByteArray = messages.pop_back()
	body_length -= SFZstdCodecScript.framed_length(message.size())
	if messages.is_empty():
		take()


## Takes the held messages. The batch is empty after.
func take() -> Array[PackedByteArray]:
	var held := messages
	messages = []
	body_length = 0
	age_sec = 0.0
	return held


func clear() -> void:
	take()

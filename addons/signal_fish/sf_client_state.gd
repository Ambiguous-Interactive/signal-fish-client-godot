extends Node

## Connection and room state exposed by SignalFishClient.

enum ConnectionState {
	DISCONNECTED,  # idle, no transport
	CONNECTING,  # transport dialing
	CONNECTED,  # transport open
	CLOSING,  # close requested; polling until the close frame arrives
	CLOSED,  # a transport close frame was observed
	FAILED,  # client abstraction for unrecoverable open/send/protocol errors
}

enum SessionState {
	UNAUTHENTICATED,
	AUTHENTICATING,
	AUTHENTICATED,
	IN_ROOM_WAITING,
	IN_ROOM_LOBBY,
	IN_ROOM_FINALIZED,
	SPECTATING,
}

const SFTypesScript = preload("res://addons/signal_fish/protocol/sf_types.gd")
const SFCompactGameDataScript = preload("res://addons/signal_fish/protocol/sf_compact_game_data.gd")

var _connection_state: ConnectionState = ConnectionState.DISCONNECTED
var _session_state: SessionState = SessionState.UNAUTHENTICATED
var _player_id := ""
var _room_id := ""
var _room_code := ""
var _supports_authority := false
var _lobby_state: int = SFTypesScript.LobbyState.UNKNOWN
var _players: Array[SFTypesScript.PlayerInfo] = []
var _spectators: Array[SFTypesScript.SpectatorInfo] = []
var _addressed_binary_negotiated := false
var _compact := SFCompactGameDataScript.new()


func is_connected_to_server() -> bool:
	return _connection_state == ConnectionState.CONNECTED


func is_authenticated() -> bool:
	return not _session_state in [SessionState.UNAUTHENTICATED, SessionState.AUTHENTICATING]


## Whether the current connection negotiated addressed binary game data.
func has_addressed_binary_game_data() -> bool:
	return _connection_state == ConnectionState.CONNECTED and _addressed_binary_negotiated


## Whether the current connection negotiated compact game-data frames.
func has_compact_game_data() -> bool:
	return _connection_state == ConnectionState.CONNECTED and _compact.negotiated


func get_connection_state() -> ConnectionState:
	return _connection_state


func get_session_state() -> SessionState:
	return _session_state


func get_player_id() -> String:
	return _player_id


func get_room_id() -> String:
	return _room_id


func get_room_code() -> String:
	return _room_code


func get_lobby_state() -> int:
	return _lobby_state


## Returns a roster snapshot. Later authority changes replace entries, so
## earlier snapshots keep their values (issues #87 and #147).
func get_players() -> Array[SFTypesScript.PlayerInfo]:
	return _players.duplicate()


func get_spectators() -> Array[SFTypesScript.SpectatorInfo]:
	return _spectators.duplicate()


## Current authority player id, or "" while no player holds authority.
## Derived from the cached roster (issue #147), so it stays in step with
## [signal authority_changed] exactly like [method get_players] does.
func get_authority_player() -> String:
	for player: SFTypesScript.PlayerInfo in _players:
		if player.is_authority:
			return player.id
	return ""


## Whether the latest room baseline reports an authority holder slot
## (issue #338). False while no room is joined; stays in step with
## [signal room_joined] exactly like [method get_players] does.
func get_supports_authority() -> bool:
	return _supports_authority

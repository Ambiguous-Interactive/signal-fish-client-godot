extends RefCounted

## Server #1658/#1663 compatibility (issue #579): a Direct SessionPlan host
## must not be an unspecified, multicast, limited-broadcast, or numeric alias
## spelling. Valid DNS names and unicast literals keep their exact spelling.

const SFDirectHostScript = preload("res://addons/signal_fish/protocol/sf_direct_host.gd")
const SFEventsScript = preload("res://addons/signal_fish/protocol/sf_events.gd")
const SFSessionTypesScript = preload("res://addons/signal_fish/protocol/sf_session_types.gd")
const CompletionGuard = preload("res://tests/completion_guard.gd")

const PLAYER_ID := "10000000-0000-0000-0000-000000000001"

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
		_test_host_boundary_matrix,
		_test_session_plan_rejects_unusable_hosts,
	]
	CompletionGuard.drive(self, cases, _failures)
	CompletionGuard.check_registration(self, cases, _failures)


## Every numeric zero spelling in every one-to-four-component alias, with and
## without the DNS root dot, matching server #1658. Mixed, IPv6, multicast,
## and limited-broadcast forms follow. The accepted set pins that valid DNS
## and unicast spellings are not narrowed.
func _test_host_boundary_matrix() -> void:
	for components: int in range(1, 5):
		for zero: String in ["0", "00", "000", "0x0", "0X000"]:
			var parts: Array[String] = []
			for _index: int in components:
				parts.append(zero)
			var host := ".".join(parts)
			_assert_rejected(host, "zero alias")
			_assert_rejected(host + ".", "zero alias with root dot")
	for host: String in [
		"0x0.00.0.0X0",
		"0.0x0",
		"0x0.0.0.0",
		"::",
		"::0000",
		"::ffff:0.0.0.0",
		"::ffff:0:0",
		"0:0:0:0:0:ffff:0:0",
		"::0.0.0.0",
		"192.0.2.1::",
		"192.0.2.1:0::",
		"224.0.0.1",
		"239.255.255.255",
		"255.255.255.255",
		"ff02::1",
		"ff0e::1",
		"::ffff:224.0.0.1",
		"::ffff:255.255.255.255",
		"224.1",
		"239.65535",
		"4009754625",
		"4294967295",
		"0xef000001",
		"0XFFFFFFFF",
		"0357.0.0.1",
		"037777777777",
		"0xef.0.1",
		"255.0xffffff",
		"239.1.",
		"10.0.0.1.",
	]:
		_assert_rejected(host, "server-excluded Direct host")
	for host: String in [
		"223.255.255.255",
		"240.0.0.1",
		"4026531841",
		"192.0.2.255",
		"127.1",
		"0x7f000001",
		"2130706433",
		"0100.0.0.1",
		"010.0.0.1.",
		"0x0a.0.0.1.",
		"::1",
		"2001:db8::1",
		"::ffff:192.0.2.1",
		"::ffff:c000:20a",
		"::192.0.2.10",
		"host.example",
		"host.example.",
		"0.example",
		"host.0",
		"0x0.example",
		"0.0.0.0.example",
		"0.0.0.0.0",
		"0x",
		"0X",
		"0x.0",
		"0XHost",
		"123abc",
	]:
		_assert(SFDirectHostScript.is_usable(host), "usable Direct host %s" % host)
	_done()


## A stale or buggy server can still send an alias as a Direct endpoint. The
## plan decoder must reject it atomically instead of installing an unreachable
## target; valid DNS and unicast endpoints still decode.
func _test_session_plan_rejects_unusable_hosts() -> void:
	for host: String in ["0", "0x0.0", "0.0.0.0", "224.0.0.1", "255.255.255.255", "::", "ff02::1"]:
		var plan := _plan_data(host)
		_assert(
			not SFSessionTypesScript.validate_session_plan_info(plan).is_empty(),
			"Direct plan rejects %s" % host
		)
	for host: String in ["192.0.2.10", "relay.example.test", "::1"]:
		var plan := _plan_data(host)
		_assert_equal(
			"",
			SFSessionTypesScript.validate_session_plan_info(plan),
			"Direct plan accepts %s" % host
		)
	var encoded := _plan_data("0")
	var decoded := SFEventsScript.decode_envelope({"type": "SessionPlan", "data": encoded})
	_assert_equal(
		"protocol_error", String(decoded.signal_name), "wire alias Direct plan is a protocol error"
	)
	_done()


func _plan_data(host: String) -> Dictionary:
	return {
		"generation": "40000000-0000-0000-0000-000000000001",
		"topology": "host",
		"transport": "direct",
		"host": PLAYER_ID,
		"direct_endpoint": {"host": host, "port": 7777},
		"peers":
		[
			{
				"player_id": PLAYER_ID,
				"player_name": "Alice",
				"is_authority": true,
				"initiate": true,
			}
		],
		"fallback": "relay",
	}


func _assert_rejected(host: String, label: String) -> void:
	_assert(not SFDirectHostScript.is_usable(host), "%s %s must be rejected" % [label, host])


func _assert(condition: bool, label: String) -> void:
	if not condition:
		_failures.append(label)


func _assert_equal(expected: Variant, actual: Variant, label: String) -> void:
	if expected != actual:
		_failures.append(
			"%s: expected %s, got %s" % [label, var_to_str(expected), var_to_str(actual)]
		)

extends RefCounted

## Direct-endpoint host boundary shared with the server's host election
## (server #1658/#1663). Numeric aliases resolve before DNS validation, so
## unspecified, multicast, and limited-broadcast spellings cannot reach an
## application as a Direct target. Valid DNS names and unicast literals keep
## their exact spelling.

const MAX_IPV4: int = 4_294_967_295


static func is_usable(host: String) -> bool:
	if host.is_empty() or host != host.strip_edges() or host.contains("%"):
		return false
	var hostname := host
	if host.ends_with("."):
		hostname = host.substr(0, host.length() - 1)
	if hostname.is_empty():
		return false
	if hostname.contains(":"):
		var groups := _parse_ipv6(hostname)
		if groups.is_empty():
			return false
		# A trailing root dot is DNS syntax, not IP-literal syntax.
		return hostname == host and not _is_unusable_ipv6(groups)
	if hostname.is_valid_ip_address():
		var address := _parse_ipv4_literal(hostname)
		if address >= 0:
			return hostname == host and not _is_unusable_ipv4(address)
	var alias := _parse_ipv4_alias(hostname)
	if alias >= 0:
		return not _is_unusable_ipv4(alias)
	return _is_dns_name(hostname)


static func _is_unusable_ipv4(address: int) -> bool:
	if address == 0:
		return true
	var first_octet := address >> 24
	if first_octet >= 224 and first_octet <= 239:
		return true
	return address == MAX_IPV4


static func _is_unusable_ipv6(groups: Array[int]) -> bool:
	var all_zero := true
	for group: int in groups:
		if group != 0:
			all_zero = false
			break
	if all_zero:
		return true
	if groups[0] >= 0xFF00:
		return true
	var mapped := true
	for index: int in 5:
		if groups[index] != 0:
			mapped = false
			break
	if mapped and groups[5] == 0xFFFF:
		var address := (groups[6] << 16) | groups[7]
		return _is_unusable_ipv4(address)
	return false


static func _parse_ipv4_literal(hostname: String) -> int:
	var parts: PackedStringArray = hostname.split(".")
	if parts.size() != 4:
		return -1
	var address := 0
	for part: String in parts:
		if part.is_empty() or part.length() > 3 or (part.length() > 1 and part.begins_with("0")):
			return -1
		var value := _parse_decimal(part)
		if value < 0 or value > 255:
			return -1
		address = (address << 8) | value
	return address


static func _parse_ipv4_alias(hostname: String) -> int:
	var parts: PackedStringArray = hostname.split(".")
	if parts.size() < 1 or parts.size() > 4:
		return -1
	var numbers: Array[int] = []
	for part: String in parts:
		var number := _parse_ipv4_number(part)
		if number < 0:
			return -1
		numbers.append(number)
	var last_limit := 0
	match numbers.size():
		1:
			last_limit = MAX_IPV4
		2:
			last_limit = 0x00FF_FFFF
		3:
			last_limit = 0x0000_FFFF
		4:
			last_limit = 0x0000_00FF
	if numbers[numbers.size() - 1] > last_limit:
		return -1
	for index: int in numbers.size() - 1:
		if numbers[index] > 255:
			return -1
	var address := numbers[numbers.size() - 1]
	for index: int in numbers.size() - 1:
		address += numbers[index] << ((3 - index) * 8)
	if address > MAX_IPV4:
		return -1
	return address


## Parse one WHATWG numeric IPv4 component: decimal, `0x` hexadecimal, or a
## leading-zero octal form. Empty digit runs and digits outside the radix are
## not numeric aliases, so the caller falls back to DNS syntax.
static func _parse_ipv4_number(part: String) -> int:
	var digits := part
	var radix := 10
	if part.begins_with("0x") or part.begins_with("0X"):
		digits = part.substr(2)
		radix = 16
	elif part.length() > 1 and part.begins_with("0"):
		digits = part.substr(1)
		radix = 8
	if digits.is_empty():
		return -1
	var value := 0
	for index: int in digits.length():
		var digit := _digit_value(digits.unicode_at(index), radix)
		if digit < 0:
			return -1
		value = value * radix + digit
		if value > MAX_IPV4:
			return -1
	return value


static func _parse_decimal(part: String) -> int:
	var value := 0
	for index: int in part.length():
		var digit := _digit_value(part.unicode_at(index), 10)
		if digit < 0:
			return -1
		value = value * 10 + digit
	return value


static func _parse_hex(part: String) -> int:
	if part.is_empty() or part.length() > 4:
		return -1
	var value := 0
	for index: int in part.length():
		var digit := _digit_value(part.unicode_at(index), 16)
		if digit < 0:
			return -1
		value = value * 16 + digit
	return value


static func _digit_value(code: int, radix: int) -> int:
	var digit := -1
	if code >= 48 and code <= 57:
		digit = code - 48
	elif code >= 65 and code <= 70:
		digit = code - 65 + 10
	elif code >= 97 and code <= 102:
		digit = code - 97 + 10
	if digit < 0 or digit >= radix:
		return -1
	return digit


static func _parse_ipv6(address: String) -> Array[int]:
	var empty: Array[int] = []
	var compressed_at := address.find("::")
	if compressed_at >= 0 and address.find("::", compressed_at + 2) >= 0:
		return empty
	var left_text := address
	var right_text := ""
	if compressed_at >= 0:
		left_text = address.substr(0, compressed_at)
		right_text = address.substr(compressed_at + 2)
		# A dotted IPv4 component must occupy the final 32 bits. Compression
		# after a dotted left side would move it away from that position.
		if left_text.contains("."):
			return empty
	var left := _parse_ipv6_side(left_text)
	if not left["ok"]:
		return empty
	if compressed_at < 0:
		var whole: Array[int] = left["groups"]
		if whole.size() != 8:
			return empty
		return whole
	var right := _parse_ipv6_side(right_text)
	if not right["ok"]:
		return empty
	var left_groups: Array[int] = left["groups"]
	var right_groups: Array[int] = right["groups"]
	var total := left_groups.size() + right_groups.size()
	if total > 7:
		return empty
	var combined: Array[int] = left_groups.duplicate()
	for _index: int in 8 - total:
		combined.append(0)
	combined.append_array(right_groups)
	return combined


static func _parse_ipv6_side(text: String) -> Dictionary:
	var groups: Array[int] = []
	if text.is_empty():
		return {"ok": true, "groups": groups}
	var parts: PackedStringArray = text.split(":")
	for index: int in parts.size():
		var part: String = parts[index]
		if part.is_empty():
			return {"ok": false, "groups": groups}
		if part.contains("."):
			if index != parts.size() - 1:
				return {"ok": false, "groups": groups}
			var address := _parse_ipv4_literal(part)
			if address < 0:
				return {"ok": false, "groups": groups}
			groups.append(address >> 16)
			groups.append(address & 0xFFFF)
			continue
		var group := _parse_hex(part)
		if group < 0:
			return {"ok": false, "groups": groups}
		groups.append(group)
	return {"ok": true, "groups": groups}


static func _is_dns_name(hostname: String) -> bool:
	if hostname.length() > 253:
		return false
	var labels: PackedStringArray = hostname.split(".")
	for label: String in labels:
		if label.is_empty() or label.length() > 63:
			return false
		var first := label.unicode_at(0)
		var last := label.unicode_at(label.length() - 1)
		if not _is_ascii_alphanumeric(first) or not _is_ascii_alphanumeric(last):
			return false
		for index: int in label.length():
			var code := label.unicode_at(index)
			if not _is_ascii_alphanumeric(code) and code != 45:
				return false
	return true


static func _is_ascii_alphanumeric(code: int) -> bool:
	return (
		(code >= 48 and code <= 57) or (code >= 65 and code <= 90) or (code >= 97 and code <= 122)
	)

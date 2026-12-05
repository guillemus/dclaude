package claude

import "core:encoding/json"
import "core:strconv"
import "core:strings"

// Walks nested objects: field(value, "message", "content"). Returns nil when a key is missing.
field :: proc(value: json.Value, keys: ..string) -> json.Value {
	current := value
	for key in keys {
		object, is_object := current.(json.Object)
		if !is_object do return nil

		current = object[key]
	}
	return current
}

field_string :: proc(value: json.Value, keys: ..string) -> string {
	text, _ := field(value, ..keys).(json.String)
	return string(text)
}

field_bool :: proc(value: json.Value, keys: ..string) -> bool {
	flag, _ := field(value, ..keys).(json.Boolean)
	return bool(flag)
}

field_f64 :: proc(value: json.Value, keys: ..string) -> f64 {
	#partial switch number in field(value, ..keys) {
	case json.Float:
		return f64(number)
	case json.Integer:
		return f64(number)
	}
	return 0
}

field_int :: proc(value: json.Value, keys: ..string) -> int {
	#partial switch number in field(value, ..keys) {
	case json.Integer:
		return int(number)
	case json.Float:
		return int(number)
	}
	return 0
}

field_array :: proc(value: json.Value, keys: ..string) -> json.Array {
	array, _ := field(value, ..keys).(json.Array)
	return array
}

// Serializes a json.Value.
to_json :: proc(value: json.Value, allocator := context.allocator) -> string {
	builder := strings.builder_make(allocator)
	write_json_value(&builder, value)
	return strings.to_string(builder)
}

@(private)
write_json_string :: proc(builder: ^strings.Builder, text: string) {
	hex_digits := "0123456789abcdef"

	strings.write_byte(builder, '"')
	for i in 0 ..< len(text) {
		char := text[i]
		switch char {
		case '"':
			strings.write_string(builder, `\"`)
		case '\\':
			strings.write_string(builder, `\\`)
		case '\n':
			strings.write_string(builder, `\n`)
		case '\r':
			strings.write_string(builder, `\r`)
		case '\t':
			strings.write_string(builder, `\t`)
		case 0 ..< 0x20:
			strings.write_string(builder, `\u00`)
			strings.write_byte(builder, hex_digits[char >> 4])
			strings.write_byte(builder, hex_digits[char & 0xf])
		case:
			strings.write_byte(builder, char)
		}
	}
	strings.write_byte(builder, '"')
}

@(private)
write_json_value :: proc(builder: ^strings.Builder, value: json.Value) {
	switch v in value {
	case nil, json.Null:
		strings.write_string(builder, "null")
	case json.Integer:
		strings.write_i64(builder, i64(v))
	case json.Float:
		buffer: [64]byte
		strings.write_string(builder, strconv.write_float(buffer[:], f64(v), 'g', -1, 64))
	case json.Boolean:
		write_json_bool(builder, bool(v))
	case json.String:
		write_json_string(builder, string(v))
	case json.Array:
		strings.write_byte(builder, '[')
		for item, i in v {
			if i > 0 do strings.write_byte(builder, ',')
			write_json_value(builder, item)
		}
		strings.write_byte(builder, ']')
	case json.Object:
		strings.write_byte(builder, '{')
		first := true
		for key, item in v {
			if !first do strings.write_byte(builder, ',')
			first = false
			write_json_string(builder, key)
			strings.write_byte(builder, ':')
			write_json_value(builder, item)
		}
		strings.write_byte(builder, '}')
	}
}

@(private)
write_json_bool :: proc(builder: ^strings.Builder, flag: bool) {
	if flag {
		strings.write_string(builder, "true")
	} else {
		strings.write_string(builder, "false")
	}
}

// Writes one JSON object field by field.
@(private)
Object_Writer :: struct {
	builder: ^strings.Builder,
	first:   bool,
}

@(private)
object_begin :: proc(builder: ^strings.Builder) -> Object_Writer {
	strings.write_byte(builder, '{')
	return Object_Writer{builder, true}
}

@(private)
object_key :: proc(object: ^Object_Writer, key: string) {
	if !object.first do strings.write_byte(object.builder, ',')
	object.first = false
	write_json_string(object.builder, key)
	strings.write_byte(object.builder, ':')
}

@(private)
object_string :: proc(object: ^Object_Writer, key, text: string) {
	object_key(object, key)
	write_json_string(object.builder, text)
}

@(private)
object_bool :: proc(object: ^Object_Writer, key: string, flag: bool) {
	object_key(object, key)
	write_json_bool(object.builder, flag)
}

@(private)
object_raw :: proc(object: ^Object_Writer, key, raw_json: string) {
	object_key(object, key)
	strings.write_string(object.builder, raw_json)
}

@(private)
object_value :: proc(object: ^Object_Writer, key: string, value: json.Value) {
	object_key(object, key)
	write_json_value(object.builder, value)
}

@(private)
object_end :: proc(object: ^Object_Writer) {
	strings.write_byte(object.builder, '}')
}

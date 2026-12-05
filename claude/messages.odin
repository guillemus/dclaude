package claude

import "core:encoding/json"
import "core:strings"

// One line of output from Claude Code. Every message keeps the full decoded
// line in `raw`, for fields this package doesn't model.
Message :: union {
	System,
	Assistant,
	User,
	Result,
	Stream_Event,
	Other,
}

// `subtype` is "init" at the start of each turn. Other subtypes exist
// (hook_started, thinking_tokens, ...) and only fill `subtype`, `session_id` and `raw`.
System :: struct {
	subtype:         string,
	session_id:      string,
	model:           string,
	cwd:             string,
	permission_mode: string,
	tools:           []string,
	raw:             json.Value,
}

Assistant :: struct {
	content:            []Block,
	model:              string,
	message_id:         string,
	// Set when the message comes from a subagent.
	parent_tool_use_id: string,
	session_id:         string,
	// API error kind, e.g. "rate_limit", when the request failed.
	error:              string,
	raw:                json.Value,
}

// Mostly tool results being fed back to the model.
User :: struct {
	content:            []Block,
	parent_tool_use_id: string,
	session_id:         string,
	raw:                json.Value,
}

// The last message of every turn.
Result :: struct {
	// "success", "error_max_turns", "error_max_budget_usd", "error_during_execution", ...
	subtype:           string,
	is_error:          bool,
	// The final answer text.
	text:              string,
	session_id:        string,
	num_turns:         int,
	duration_ms:       int,
	duration_api_ms:   int,
	total_cost_usd:    f64,
	stop_reason:       string,
	usage:             json.Value,
	// Set when Options.output_schema was given.
	structured_output: json.Value,
	raw:               json.Value,
}

// Raw API stream events, only sent with Options.partial_messages.
// Use `delta_text` to get text as it is generated.
Stream_Event :: struct {
	event:              json.Value,
	parent_tool_use_id: string,
	session_id:         string,
	raw:                json.Value,
}

// Lines this package doesn't model, e.g. "rate_limit_event".
Other :: struct {
	type: string,
	raw:  json.Value,
}

Block :: union {
	Text,
	Thinking,
	Tool_Use,
	Tool_Result,
	Other_Block,
}

Text :: struct {
	text: string,
}

// `thinking` can be empty when only the signature is sent.
Thinking :: struct {
	thinking:  string,
	signature: string,
}

Tool_Use :: struct {
	id:    string,
	name:  string,
	input: json.Value,
}

// `content` is a string or an array of content blocks. See `result_text`.
Tool_Result :: struct {
	tool_use_id: string,
	content:     json.Value,
	is_error:    bool,
}

Other_Block :: struct {
	type: string,
	raw:  json.Value,
}

// Builds a Message from one decoded output line. Strings point into `value`.
decode :: proc(value: json.Value, allocator := context.allocator) -> Message {
	context.allocator = allocator

	switch field_string(value, "type") {
	case "system":
		system := System {
			subtype         = field_string(value, "subtype"),
			session_id      = field_string(value, "session_id"),
			model           = field_string(value, "model"),
			cwd             = field_string(value, "cwd"),
			permission_mode = field_string(value, "permissionMode"),
			raw             = value,
		}

		tool_names := field_array(value, "tools")
		if len(tool_names) > 0 {
			system.tools = make([]string, len(tool_names))
			for tool_name, i in tool_names {
				system.tools[i], _ = tool_name.(json.String)
			}
		}

		return system

	case "assistant":
		return Assistant {
			content            = decode_blocks(field(value, "message", "content")),
			model              = field_string(value, "message", "model"),
			message_id         = field_string(value, "message", "id"),
			parent_tool_use_id = field_string(value, "parent_tool_use_id"),
			session_id         = field_string(value, "session_id"),
			error              = field_string(value, "error"),
			raw                = value,
		}

	case "user":
		return User {
			content            = decode_blocks(field(value, "message", "content")),
			parent_tool_use_id = field_string(value, "parent_tool_use_id"),
			session_id         = field_string(value, "session_id"),
			raw                = value,
		}

	case "result":
		return Result {
			subtype           = field_string(value, "subtype"),
			is_error          = field_bool(value, "is_error"),
			text              = field_string(value, "result"),
			session_id        = field_string(value, "session_id"),
			num_turns         = field_int(value, "num_turns"),
			duration_ms       = field_int(value, "duration_ms"),
			duration_api_ms   = field_int(value, "duration_api_ms"),
			total_cost_usd    = field_f64(value, "total_cost_usd"),
			stop_reason       = field_string(value, "stop_reason"),
			usage             = field(value, "usage"),
			structured_output = field(value, "structured_output"),
			raw               = value,
		}

	case "stream_event":
		return Stream_Event {
			event              = field(value, "event"),
			parent_tool_use_id = field_string(value, "parent_tool_use_id"),
			session_id         = field_string(value, "session_id"),
			raw                = value,
		}
	}

	return Other{type = field_string(value, "type"), raw = value}
}

@(private)
decode_blocks :: proc(content: json.Value) -> []Block {
	#partial switch items in content {
	case json.String:
		blocks := make([]Block, 1)
		blocks[0] = Text{string(items)}
		return blocks

	case json.Array:
		blocks := make([]Block, len(items))
		for item, i in items {
			blocks[i] = decode_block(item)
		}
		return blocks
	}

	return nil
}

@(private)
decode_block :: proc(block: json.Value) -> Block {
	switch field_string(block, "type") {
	case "text":
		return Text{text = field_string(block, "text")}
	case "thinking":
		return Thinking {
			thinking  = field_string(block, "thinking"),
			signature = field_string(block, "signature"),
		}
	case "tool_use":
		return Tool_Use {
			id    = field_string(block, "id"),
			name  = field_string(block, "name"),
			input = field(block, "input"),
		}
	case "tool_result":
		return Tool_Result {
			tool_use_id = field_string(block, "tool_use_id"),
			content     = field(block, "content"),
			is_error    = field_bool(block, "is_error"),
		}
	}

	return Other_Block{type = field_string(block, "type"), raw = block}
}

// The text blocks of an Assistant or User message joined together, or a Result's text.
text :: proc(message: Message, allocator := context.temp_allocator) -> string {
	content: []Block
	#partial switch m in message {
	case Assistant:
		content = m.content
	case User:
		content = m.content
	case Result:
		return m.text
	}

	builder := strings.builder_make(allocator)
	for block in content {
		text_block := block.(Text) or_continue
		strings.write_string(&builder, text_block.text)
	}

	return strings.to_string(builder)
}

// The text of a tool result, whether it came as a string or as text blocks.
result_text :: proc(tool_result: Tool_Result, allocator := context.temp_allocator) -> string {
	#partial switch content in tool_result.content {
	case json.String:
		return string(content)

	case json.Array:
		builder := strings.builder_make(allocator)
		for item in content {
			strings.write_string(&builder, field_string(item, "text"))
		}
		return strings.to_string(builder)
	}

	return ""
}

// The text added by a partial-message stream event, if it adds any.
delta_text :: proc(event: Stream_Event) -> (string, bool) {
	if field_string(event.event, "type") != "content_block_delta" do return "", false
	if field_string(event.event, "delta", "type") != "text_delta" do return "", false

	return field_string(event.event, "delta", "text"), true
}

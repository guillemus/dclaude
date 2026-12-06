package claude

import "core:encoding/json"
import "core:strings"

// One line of output from Claude Code. Free-form JSON (tool inputs, structured
// output, the whole line in `raw`) comes as JSON text: read it into your own
// struct with json.unmarshal_string.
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
	// The whole line.
	raw:             string,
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
	raw:                string,
}

// Mostly tool results being fed back to the model.
User :: struct {
	content:            []Block,
	parent_tool_use_id: string,
	session_id:         string,
	raw:                string,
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
	// Token counts as JSON.
	usage:             string,
	// JSON matching Options.output_schema, when it was given.
	structured_output: string,
	raw:               string,
}

// Raw API stream events, only sent with Options.partial_messages.
Stream_Event :: struct {
	// The text this event adds, if it is a text delta.
	text:               string,
	// The API event as JSON.
	event:              string,
	parent_tool_use_id: string,
	session_id:         string,
	raw:                string,
}

// Lines this package doesn't model, e.g. "rate_limit_event", or lines whose shape it didn't expect.
Other :: struct {
	type: string,
	raw:  string,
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
	// The tool's input as JSON.
	input: string,
}

Tool_Result :: struct {
	tool_use_id: string,
	// The text parts of the result joined together.
	text:        string,
	is_error:    bool,
}

// Blocks like images or web search results. `raw` is the block as JSON.
Other_Block :: struct {
	type: string,
	raw:  string,
}

// The text of a message: an Assistant or User message's text blocks joined
// together, a Result's answer, or what a Stream_Event adds.
text :: proc(message: Message, allocator := context.temp_allocator) -> string {
	content: []Block
	#partial switch m in message {
	case Assistant:
		content = m.content
	case User:
		content = m.content
	case Result:
		return m.text
	case Stream_Event:
		return m.text
	}

	builder := strings.builder_make(allocator)
	for block in content {
		text_block := block.(Text) or_continue
		strings.write_string(&builder, text_block.text)
	}

	return strings.to_string(builder)
}

// Builds a Message from one output line. Lines of an unexpected shape become Other.
@(private)
decode :: proc(line: string, type: string) -> Message {
	switch type {
	case "system":
		wire: Wire_System
		json.unmarshal_string(line, &wire) or_break

		return System {
			subtype = wire.subtype,
			session_id = wire.session_id,
			model = wire.model,
			cwd = wire.cwd,
			permission_mode = wire.permission_mode,
			tools = wire.tools,
			raw = line,
		}

	case "assistant":
		wire: Wire_Chat
		json.unmarshal_string(line, &wire) or_break

		return Assistant {
			content = decode_content(wire.message.content),
			model = wire.message.model,
			message_id = wire.message.id,
			parent_tool_use_id = wire.parent_tool_use_id,
			session_id = wire.session_id,
			error = wire.error,
			raw = line,
		}

	case "user":
		wire: Wire_Chat
		json.unmarshal_string(line, &wire) or_break

		return User {
			content = decode_content(wire.message.content),
			parent_tool_use_id = wire.parent_tool_use_id,
			session_id = wire.session_id,
			raw = line,
		}

	case "result":
		wire: Wire_Result
		json.unmarshal_string(line, &wire) or_break

		return Result {
			subtype = wire.subtype,
			is_error = wire.is_error,
			text = wire.result,
			session_id = wire.session_id,
			num_turns = wire.num_turns,
			duration_ms = wire.duration_ms,
			duration_api_ms = wire.duration_api_ms,
			total_cost_usd = wire.total_cost_usd,
			stop_reason = wire.stop_reason,
			usage = json_text(wire.usage),
			structured_output = json_text(wire.structured_output),
			raw = line,
		}

	case "stream_event":
		wire: Wire_Stream_Event
		json.unmarshal_string(line, &wire) or_break

		event := Stream_Event {
			event              = json_text(wire.event),
			parent_tool_use_id = wire.parent_tool_use_id,
			session_id         = wire.session_id,
			raw                = line,
		}

		delta: Wire_Text_Delta
		if json.unmarshal_string(line, &delta) == nil && delta.event.delta.type == "text_delta" {
			event.text = delta.event.delta.text
		}

		return event
	}

	return Other{type = type, raw = line}
}

@(private)
decode_content :: proc(content: Wire_Content) -> []Block {
	switch items in content {
	case string:
		blocks := make([]Block, 1)
		blocks[0] = Text {
			text = items,
		}
		return blocks

	case []json.Value:
		blocks := make([]Block, len(items))
		for item, i in items {
			blocks[i] = decode_block(item)
		}
		return blocks
	}

	return nil
}

@(private)
decode_block :: proc(item: json.Value) -> Block {
	raw := json_text(item)

	wire: Wire_Block
	if json.unmarshal_string(raw, &wire) != nil {
		head: Wire_Head
		_ = json.unmarshal_string(raw, &head)
		return Other_Block{type = head.type, raw = raw}
	}

	switch wire.type {
	case "text":
		return Text{text = wire.text}

	case "thinking":
		return Thinking{thinking = wire.thinking, signature = wire.signature}

	case "tool_use":
		return Tool_Use{id = wire.id, name = wire.name, input = json_text(wire.input)}

	case "tool_result":
		return Tool_Result {
			tool_use_id = wire.tool_use_id,
			text = content_text(wire.content),
			is_error = wire.is_error,
		}
	}

	return Other_Block{type = wire.type, raw = raw}
}

@(private)
content_text :: proc(content: Wire_Tool_Content) -> string {
	switch items in content {
	case string:
		return items

	case []Wire_Text_Block:
		builder := strings.builder_make()
		for item in items {
			strings.write_string(&builder, item.text)
		}
		return strings.to_string(builder)
	}

	return ""
}

package claude

import "core:encoding/json"
import "core:strconv"
import "core:strings"

// Callbacks run on the thread that calls `next`, with context.allocator set to
// the session's turn arena, so anything they allocate is freed with the turn.

Permission_Request :: struct {
	tool_name:   string,
	input:       json.Value,
	tool_use_id: string,
	// Short summary from Claude Code, e.g. the file name for Write.
	description: string,
	raw:         json.Value,
}

Permission :: struct {
	allow:         bool,
	// Allow only: replaces the tool input. nil keeps it.
	updated_input: json.Value,
	// Deny only: told to Claude.
	message:       string,
	// Deny only: also stop the turn.
	interrupt:     bool,
}

Can_Use_Tool_Proc :: #type proc(req: Permission_Request, user_data: rawptr) -> Permission

allow :: proc(updated_input: json.Value = nil) -> Permission {
	return {allow = true, updated_input = updated_input}
}

deny :: proc(message := "Denied by the user.", interrupt := false) -> Permission {
	return {message = message, interrupt = interrupt}
}

Hook_Event :: enum {
	Pre_Tool_Use,
	Post_Tool_Use,
	Post_Tool_Use_Failure,
	User_Prompt_Submit,
	Stop,
	Subagent_Start,
	Subagent_Stop,
	Pre_Compact,
	Notification,
	Session_Start,
	Session_End,
	Permission_Request,
}

@(private)
hook_event_names := [Hook_Event]string {
	.Pre_Tool_Use          = "PreToolUse",
	.Post_Tool_Use         = "PostToolUse",
	.Post_Tool_Use_Failure = "PostToolUseFailure",
	.User_Prompt_Submit    = "UserPromptSubmit",
	.Stop                  = "Stop",
	.Subagent_Start        = "SubagentStart",
	.Subagent_Stop         = "SubagentStop",
	.Pre_Compact           = "PreCompact",
	.Notification          = "Notification",
	.Session_Start         = "SessionStart",
	.Session_End           = "SessionEnd",
	.Permission_Request    = "PermissionRequest",
}

Hook :: struct {
	event:    Hook_Event,
	// Tool name pattern for tool events, e.g. "Bash" or "Write|Edit". Empty matches everything.
	matcher:  string,
	callback: Hook_Proc,
}

Hook_Input :: struct {
	event:       Hook_Event,
	// Tool events only.
	tool_name:   string,
	tool_input:  json.Value,
	tool_use_id: string,
	// The full hook input, including fields like "prompt" or "tool_response".
	raw:         json.Value,
}

Hook_Decision :: enum {
	None,
	Allow,
	Deny,
	Ask,
}

// The zero value lets things continue unchanged.
Hook_Output :: struct {
	// Pre_Tool_Use: decide the permission for this call.
	decision:           Hook_Decision,
	// Why. Told to Claude for Deny, shown to the user otherwise.
	reason:             string,
	// Block the action. For Stop hooks this makes Claude keep going, using `reason` as feedback.
	block:              bool,
	// Stop the whole turn.
	stop:               bool,
	stop_reason:        string,
	// Shown to the user.
	system_message:     string,
	// Added to Claude's context (User_Prompt_Submit, Post_Tool_Use, Session_Start, ...).
	additional_context: string,
}

Hook_Proc :: #type proc(input: Hook_Input, user_data: rawptr) -> Hook_Output

Tool :: struct {
	name:         string,
	description:  string,
	// JSON Schema for the input object. Empty means no parameters.
	input_schema: string,
	handler:      Tool_Proc,
}

Tool_Output :: struct {
	text:     string,
	is_error: bool,
}

Tool_Proc :: #type proc(input: json.Value, user_data: rawptr) -> Tool_Output

@(private)
handle_control_request :: proc(session: ^Session, line: json.Value) {
	context.allocator = session.turn_allocator

	request_id := field_string(line, "request_id")
	request := field(line, "request")

	builder := strings.builder_make()
	switch field_string(request, "subtype") {
	case "can_use_tool":
		answer_permission(session, &builder, request)
	case "hook_callback":
		answer_hook(session, &builder, request)
	case "mcp_message":
		answer_mcp(session, &builder, request)
	case:
		send_control_error(session, request_id, "unsupported control request")
		return
	}

	send_control_success(session, request_id, strings.to_string(builder))
}

@(private)
send_control_success :: proc(session: ^Session, request_id, response_json: string) {
	builder := strings.builder_make(context.temp_allocator)

	line := object_begin(&builder)
	object_string(&line, "type", "control_response")
	object_key(&line, "response")

	response := object_begin(&builder)
	object_string(&response, "subtype", "success")
	object_string(&response, "request_id", request_id)
	object_raw(&response, "response", response_json)
	object_end(&response)

	object_end(&line)
	strings.write_byte(&builder, '\n')

	_ = process_write(&session.process, builder.buf[:])
}

@(private)
send_control_error :: proc(session: ^Session, request_id, message: string) {
	builder := strings.builder_make(context.temp_allocator)

	line := object_begin(&builder)
	object_string(&line, "type", "control_response")
	object_key(&line, "response")

	response := object_begin(&builder)
	object_string(&response, "subtype", "error")
	object_string(&response, "request_id", request_id)
	object_string(&response, "error", message)
	object_end(&response)

	object_end(&line)
	strings.write_byte(&builder, '\n')

	_ = process_write(&session.process, builder.buf[:])
}

@(private)
answer_permission :: proc(session: ^Session, builder: ^strings.Builder, request: json.Value) {
	input := field(request, "input")

	permission := deny("No permission handler.")
	if session.opts.can_use_tool != nil {
		permission_request := Permission_Request {
			tool_name   = field_string(request, "tool_name"),
			input       = input,
			tool_use_id = field_string(request, "tool_use_id"),
			description = field_string(request, "description"),
			raw         = request,
		}
		permission = session.opts.can_use_tool(permission_request, session.opts.user_data)
	}

	answer := object_begin(builder)
	if permission.allow {
		updated_input := input
		if permission.updated_input != nil {
			updated_input = permission.updated_input
		}

		object_string(&answer, "behavior", "allow")
		object_value(&answer, "updatedInput", updated_input)
	} else {
		message := "Denied by the user."
		if permission.message != "" do message = permission.message

		object_string(&answer, "behavior", "deny")
		object_string(&answer, "message", message)
		if permission.interrupt do object_bool(&answer, "interrupt", true)
	}
	object_end(&answer)
}

@(private)
answer_hook :: proc(session: ^Session, builder: ^strings.Builder, request: json.Value) {
	callback_id := field_string(request, "callback_id")
	hook_idx, parsed := strconv.parse_int(strings.trim_prefix(callback_id, "hook_"))
	known_hook := parsed && hook_idx >= 0 && hook_idx < len(session.opts.hooks)

	output: Hook_Output
	event := Hook_Event.Pre_Tool_Use
	if known_hook {
		hook := session.opts.hooks[hook_idx]
		input := field(request, "input")
		hook_input := Hook_Input {
			event       = hook.event,
			tool_name   = field_string(input, "tool_name"),
			tool_input  = field(input, "tool_input"),
			tool_use_id = field_string(request, "tool_use_id"),
			raw         = input,
		}
		event = hook.event
		output = hook.callback(hook_input, session.opts.user_data)
	}

	answer := object_begin(builder)

	if output.stop {
		object_bool(&answer, "continue", false)
		if output.stop_reason != "" {
			object_string(&answer, "stopReason", output.stop_reason)
		}
	}
	if output.block {
		object_string(&answer, "decision", "block")
		if output.reason != "" {
			object_string(&answer, "reason", output.reason)
		}
	}
	if output.system_message != "" {
		object_string(&answer, "systemMessage", output.system_message)
	}

	if output.decision != .None || output.additional_context != "" {
		object_key(&answer, "hookSpecificOutput")
		specific := object_begin(builder)
		object_string(&specific, "hookEventName", hook_event_names[event])

		switch output.decision {
		case .None:
		case .Allow:
			object_string(&specific, "permissionDecision", "allow")
		case .Deny:
			object_string(&specific, "permissionDecision", "deny")
		case .Ask:
			object_string(&specific, "permissionDecision", "ask")
		}

		if output.decision != .None && output.reason != "" {
			object_string(&specific, "permissionDecisionReason", output.reason)
		}
		if output.additional_context != "" {
			object_string(&specific, "additionalContext", output.additional_context)
		}
		object_end(&specific)
	}

	object_end(&answer)
}

// Serves the in-process "odin" MCP server. Its JSON-RPC messages come wrapped in control requests.
@(private)
answer_mcp :: proc(session: ^Session, builder: ^strings.Builder, request: json.Value) {
	message := field(request, "message")
	method := field_string(message, "method")

	answer := object_begin(builder)
	object_key(&answer, "mcp_response")

	reply := object_begin(builder)
	object_string(&reply, "jsonrpc", "2.0")
	message_id := field(message, "id")
	if message_id != nil do object_value(&reply, "id", message_id)

	switch method {
	case "initialize":
		protocol_version := field_string(message, "params", "protocolVersion")
		if protocol_version == "" do protocol_version = "2024-11-05"

		object_key(&reply, "result")
		result := object_begin(builder)
		object_string(&result, "protocolVersion", protocol_version)
		object_raw(&result, "capabilities", `{"tools":{}}`)
		object_raw(&result, "serverInfo", `{"name":"odin","version":"0.1.0"}`)
		object_end(&result)

	case "tools/list":
		object_key(&reply, "result")
		result := object_begin(builder)
		object_key(&result, "tools")
		strings.write_byte(builder, '[')
		for tool, i in session.opts.tools {
			if i > 0 do strings.write_byte(builder, ',')
			write_tool_definition(builder, tool)
		}
		strings.write_byte(builder, ']')
		object_end(&result)

	case "tools/call":
		tool_name := field_string(message, "params", "name")
		arguments := field(message, "params", "arguments")

		output := Tool_Output{text = "Unknown tool.", is_error = true}
		for tool in session.opts.tools {
			if tool.name != tool_name do continue

			output = tool.handler(arguments, session.opts.user_data)
			break
		}

		object_key(&reply, "result")
		result := object_begin(builder)
		object_key(&result, "content")
		strings.write_byte(builder, '[')
		content := object_begin(builder)
		object_string(&content, "type", "text")
		object_string(&content, "text", output.text)
		object_end(&content)
		strings.write_byte(builder, ']')
		if output.is_error do object_bool(&result, "isError", true)
		object_end(&result)

	case:
		if strings.has_prefix(method, "notifications/") {
			object_raw(&reply, "result", "{}")
		} else {
			object_raw(&reply, "error", `{"code":-32601,"message":"Method not found"}`)
		}
	}

	object_end(&reply)
	object_end(&answer)
}

@(private)
write_tool_definition :: proc(builder: ^strings.Builder, tool: Tool) {
	input_schema := `{"type":"object","properties":{}}`
	if tool.input_schema != "" do input_schema = tool.input_schema

	definition := object_begin(builder)
	object_string(&definition, "name", tool.name)
	object_string(&definition, "description", tool.description)
	object_raw(&definition, "inputSchema", input_schema)
	object_end(&definition)
}

// The hooks part of the initialize request. Callback IDs are "hook_<index into Options.hooks>".
@(private)
write_hooks_config :: proc(builder: ^strings.Builder, hooks: []Hook) {
	config := object_begin(builder)

	for event in Hook_Event {
		started := false
		for hook, hook_idx in hooks {
			if hook.event != event do continue

			if started {
				strings.write_byte(builder, ',')
			} else {
				object_key(&config, hook_event_names[event])
				strings.write_byte(builder, '[')
				started = true
			}

			matcher := object_begin(builder)
			if hook.matcher != "" {
				object_string(&matcher, "matcher", hook.matcher)
			}
			object_key(&matcher, "hookCallbackIds")
			strings.write_string(builder, `["hook_`)
			strings.write_int(builder, hook_idx)
			strings.write_string(builder, `"]`)
			object_end(&matcher)
		}
		if started do strings.write_byte(builder, ']')
	}

	object_end(&config)
}

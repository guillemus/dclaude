package claude

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"

// Callbacks run on the thread that calls `next`, with context.allocator set to
// the session's turn arena, so anything they allocate is freed with the turn.
// JSON arguments come as text: read them with json.unmarshal_string.

Permission_Request :: struct {
	tool_name:   string,
	// The tool's input as JSON.
	input:       string,
	tool_use_id: string,
	// Short summary from Claude Code, e.g. the file name for Write.
	description: string,
	// The whole control request as JSON.
	raw:         string,
}

Permission :: struct {
	allow:         bool,
	// Allow only: a JSON object that replaces the tool input. Empty keeps it.
	updated_input: string,
	// Deny only: told to Claude.
	message:       string,
	// Deny only: also stop the turn.
	interrupt:     bool,
}

Can_Use_Tool_Proc :: #type proc(req: Permission_Request, user_data: rawptr) -> Permission

allow :: proc(updated_input := "") -> Permission {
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
	// Tool events only: the tool's input as JSON.
	tool_input:  string,
	tool_use_id: string,
	// The full hook input as JSON, including fields like "prompt" or "tool_response".
	raw:         string,
}

Hook_Decision :: enum {
	None,
	Allow,
	Deny,
	Ask,
}

@(private)
hook_decision_names := [Hook_Decision]string {
	.None  = "",
	.Allow = "allow",
	.Deny  = "deny",
	.Ask   = "ask",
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

// `input` is the arguments as a JSON object.
Tool_Proc :: #type proc(input: string, user_data: rawptr) -> Tool_Output

@(private)
handle_control_request :: proc(session: ^Session, line: string) {
	context.allocator = session.turn_allocator

	// Without a request ID there is nothing to answer.
	head: Wire_Control_Head
	if json.unmarshal_string(line, &head) != nil do return

	switch head.request.subtype {
	case "can_use_tool":
		answer, error_message := answer_permission(session, line)
		reply(session, head.request_id, answer, error_message)

	case "hook_callback":
		answer, error_message := answer_hook(session, line)
		reply(session, head.request_id, answer, error_message)

	case "mcp_message":
		answer, error_message := answer_mcp(session, line)
		reply(session, head.request_id, answer, error_message)

	case:
		reply(session, head.request_id, Wire_Subtype{}, "unsupported control request")
	}
}

@(private)
reply :: proc(session: ^Session, request_id: string, answer: $Answer, error_message: string) {
	if error_message != "" {
		failure: Wire_Control_Error
		failure.type = "control_response"
		failure.response.subtype = "error"
		failure.response.request_id = request_id
		failure.response.error = error_message
		_ = write_line(session, failure)
		return
	}

	success: Wire_Control_Success(Answer)
	success.type = "control_response"
	success.response.subtype = "success"
	success.response.request_id = request_id
	success.response.response = answer
	_ = write_line(session, success)
}

@(private)
answer_permission :: proc(
	session: ^Session,
	line: string,
) -> (
	answer: Wire_Permission_Answer,
	error_message: string,
) {
	wire: Wire_Permission_Line
	if json.unmarshal_string(line, &wire) != nil do return {}, "malformed can_use_tool request"

	request := wire.request

	permission := deny("No permission handler.")
	if session.opts.can_use_tool != nil {
		permission_request := Permission_Request {
			tool_name   = request.tool_name,
			input       = json_text(request.input),
			tool_use_id = request.tool_use_id,
			description = request.description,
			raw         = line,
		}
		permission = session.opts.can_use_tool(permission_request, session.opts.user_data)
	}

	if !permission.allow {
		message := "Denied by the user."
		if permission.message != "" do message = permission.message

		return {behavior = "deny", message = message, interrupt = permission.interrupt}, ""
	}

	updated_input := request.input
	if permission.updated_input != "" {
		parsed, parse_err := json.parse_string(permission.updated_input, parse_integers = true)
		if parse_err != nil do return {}, "updated_input is not valid JSON"

		updated_input = parsed
	}

	return {behavior = "allow", updated_input = updated_input}, ""
}

@(private)
answer_hook :: proc(
	session: ^Session,
	line: string,
) -> (
	answer: Wire_Hook_Answer,
	error_message: string,
) {
	wire: Wire_Hook_Line
	if json.unmarshal_string(line, &wire) != nil do return {}, "malformed hook_callback request"

	request := wire.request
	hook_idx, parsed := strconv.parse_int(strings.trim_prefix(request.callback_id, "hook_"))
	known_hook := parsed && hook_idx >= 0 && hook_idx < len(session.opts.hooks)

	output: Hook_Output
	event := Hook_Event.Pre_Tool_Use
	if known_hook {
		hook := session.opts.hooks[hook_idx]
		raw_input := json_text(request.input)

		// Not every event has tool fields, and a mismatch only loses those.
		tool: Wire_Hook_Tool
		_ = json.unmarshal_string(raw_input, &tool)

		hook_input := Hook_Input {
			event       = hook.event,
			tool_name   = tool.tool_name,
			tool_input  = json_text(tool.tool_input),
			tool_use_id = request.tool_use_id,
			raw         = raw_input,
		}
		event = hook.event
		output = hook.callback(hook_input, session.opts.user_data)
	}

	return hook_answer(output, event), ""
}

@(private)
hook_answer :: proc(output: Hook_Output, event: Hook_Event) -> Wire_Hook_Answer {
	answer := Wire_Hook_Answer {
		continue_turn  = !output.stop,
		system_message = output.system_message,
	}

	if output.stop {
		answer.stop_reason = output.stop_reason
	}
	if output.block {
		answer.decision = "block"
		answer.reason = output.reason
	}

	if output.decision == .None && output.additional_context == "" do return answer

	specific := Wire_Hook_Specific {
		hook_event_name     = hook_event_names[event],
		permission_decision = hook_decision_names[output.decision],
		additional_context  = output.additional_context,
	}
	if output.decision != .None {
		specific.permission_decision_reason = output.reason
	}
	answer.hook_specific_output = specific

	return answer
}

// Serves the in-process "odin" MCP server. Its JSON-RPC messages come wrapped in control requests.
@(private)
answer_mcp :: proc(
	session: ^Session,
	line: string,
) -> (
	answer: Wire_Mcp_Answer,
	error_message: string,
) {
	wire: Wire_Mcp_Line
	if json.unmarshal_string(line, &wire) != nil do return {}, "malformed mcp_message request"

	message := wire.request.message
	mcp_reply := Wire_Mcp_Reply {
		jsonrpc = "2.0",
		id      = message.id,
	}

	switch message.method {
	case "initialize":
		initialize_result: Wire_Mcp_Initialize
		initialize_result.protocol_version = message.params.protocol_version
		if initialize_result.protocol_version == "" {
			initialize_result.protocol_version = "2024-11-05"
		}
		initialize_result.server_info.name = TOOLS_SERVER
		initialize_result.server_info.version = "0.1.0"

		mcp_reply.result = initialize_result

	case "tools/list":
		tools := make([]Wire_Mcp_Tool, len(session.opts.tools))
		for tool, i in session.opts.tools {
			tools[i] = {
				name         = tool.name,
				description  = tool.description,
				input_schema = tool_schema(tool),
			}
		}

		mcp_reply.result = Wire_Mcp_Tool_List {
			tools = tools,
		}

	case "tools/call":
		arguments := json_text(message.params.arguments)
		if arguments == "" do arguments = "{}"

		output := Tool_Output {
			text     = "Unknown tool.",
			is_error = true,
		}
		for tool in session.opts.tools {
			if tool.name != message.params.name do continue

			output = tool.handler(arguments, session.opts.user_data)
			break
		}

		content := make([]Wire_Text_Block, 1)
		content[0] = {
			type = "text",
			text = output.text,
		}
		mcp_reply.result = Wire_Mcp_Tool_Call {
			content  = content,
			is_error = output.is_error,
		}

	case:
		if strings.has_prefix(message.method, "notifications/") {
			mcp_reply.result = Wire_Mcp_Empty{}
		} else {
			mcp_reply.error = Wire_Mcp_Error {
				code    = -32601,
				message = "Method not found",
			}
		}
	}

	return {mcp_response = mcp_reply}, ""
}

// The tool's schema, already checked by `open`.
@(private)
tool_schema :: proc(tool: Tool) -> json.Value {
	schema_json := `{"type":"object","properties":{}}`
	if tool.input_schema != "" do schema_json = tool.input_schema

	schema, _ := json.parse_string(schema_json, parse_integers = true)
	return schema
}

// Callback IDs are "hook_<index into Options.hooks>".
@(private)
hooks_config :: proc(hooks: []Hook) -> map[string][dynamic]Wire_Hook_Matcher {
	config := make(map[string][dynamic]Wire_Hook_Matcher)

	for hook, hook_idx in hooks {
		callback_ids := make([]string, 1)
		callback_ids[0] = fmt.aprintf("hook_%d", hook_idx)

		event_name := hook_event_names[hook.event]
		matchers := config[event_name]
		append(
			&matchers,
			Wire_Hook_Matcher{matcher = hook.matcher, hook_callback_ids = callback_ids},
		)
		config[event_name] = matchers
	}

	return config
}

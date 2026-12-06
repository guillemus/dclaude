package claude

import "core:encoding/json"
import "core:strings"

// Claude Code's stream-json lines, read with json.unmarshal and written with json.marshal.
// Free-form parts stay json.Value here and reach users as JSON strings.

// The fields every line is routed by.
@(private)
Wire_Head :: struct {
	type:                string,
	session_id:          string,
	claude_code_version: string,
}

@(private)
Wire_System :: struct {
	subtype:         string,
	session_id:      string,
	model:           string,
	cwd:             string,
	permission_mode: string `json:"permissionMode"`,
	tools:           []string,
}

// An "assistant" or "user" line.
@(private)
Wire_Chat :: struct {
	message:            struct {
		id:      string,
		model:   string,
		content: Wire_Content,
	},
	parent_tool_use_id: string,
	session_id:         string,
	error:              string,
}

// Blocks are kept as values and decoded one by one, so an unknown block shape
// only affects that block.
@(private)
Wire_Content :: union {
	string,
	[]json.Value,
}

@(private)
Wire_Block :: struct {
	type:        string,
	text:        string,
	thinking:    string,
	signature:   string,
	id:          string,
	name:        string,
	input:       json.Value,
	tool_use_id: string,
	content:     Wire_Tool_Content,
	is_error:    bool,
}

@(private)
Wire_Tool_Content :: union {
	string,
	[]Wire_Text_Block,
}

@(private)
Wire_Text_Block :: struct {
	type: string,
	text: string,
}

@(private)
Wire_Result :: struct {
	subtype:           string,
	is_error:          bool,
	result:            string,
	session_id:        string,
	num_turns:         int,
	duration_ms:       int,
	duration_api_ms:   int,
	total_cost_usd:    f64,
	stop_reason:       string,
	usage:             json.Value,
	structured_output: json.Value,
}

@(private)
Wire_Stream_Event :: struct {
	event:              json.Value,
	parent_tool_use_id: string,
	session_id:         string,
}

@(private)
Wire_Text_Delta :: struct {
	event: struct {
		type:  string,
		delta: struct {
			type: string,
			text: string,
		},
	},
}

@(private)
Wire_User_Line :: struct {
	type:               string,
	message:            struct {
		role:    string,
		content: string,
	},
	// Always null.
	parent_tool_use_id: json.Value,
	session_id:         string,
}

@(private)
Wire_Control_Request_Line :: struct($Request: typeid) {
	type:       string,
	request_id: string,
	request:    Request,
}

@(private)
Wire_Subtype :: struct {
	subtype: string,
}

@(private)
Wire_Set_Model :: struct {
	subtype: string,
	model:   string,
}

@(private)
Wire_Set_Permission_Mode :: struct {
	subtype: string,
	mode:    string,
}

@(private)
Wire_Initialize :: struct {
	subtype: string,
	hooks:   map[string][dynamic]Wire_Hook_Matcher `json:"hooks,omitempty"`,
}

@(private)
Wire_Hook_Matcher :: struct {
	matcher:           string `json:"matcher,omitempty"`,
	hook_callback_ids: []string `json:"hookCallbackIds"`,
}

@(private)
Wire_Control_Response_Line :: struct {
	response: struct {
		subtype: string,
		error:   string,
	},
}

// What every control request from Claude Code has.
@(private)
Wire_Control_Head :: struct {
	request_id: string,
	request:    struct {
		subtype: string,
	},
}

@(private)
Wire_Control_Success :: struct($Answer: typeid) {
	type:     string,
	response: struct {
		subtype:    string,
		request_id: string,
		response:   Answer,
	},
}

@(private)
Wire_Control_Error :: struct {
	type:     string,
	response: struct {
		subtype:    string,
		request_id: string,
		error:      string,
	},
}

@(private)
Wire_Permission_Line :: struct {
	request: struct {
		tool_name:   string,
		input:       json.Value,
		tool_use_id: string,
		description: string,
	},
}

@(private)
Wire_Permission_Answer :: struct {
	behavior:      string,
	updated_input: json.Value `json:"updatedInput,omitempty"`,
	message:       string `json:"message,omitempty"`,
	interrupt:     bool,
}

@(private)
Wire_Hook_Line :: struct {
	request: struct {
		callback_id: string,
		tool_use_id: string,
		input:       json.Value,
	},
}

@(private)
Wire_Hook_Tool :: struct {
	tool_name:  string,
	tool_input: json.Value,
}

@(private)
Wire_Hook_Answer :: struct {
	continue_turn:        bool `json:"continue"`,
	stop_reason:          string `json:"stopReason,omitempty"`,
	decision:             string `json:"decision,omitempty"`,
	reason:               string `json:"reason,omitempty"`,
	system_message:       string `json:"systemMessage,omitempty"`,
	hook_specific_output: Maybe(Wire_Hook_Specific) `json:"hookSpecificOutput,omitempty"`,
}

@(private)
Wire_Hook_Specific :: struct {
	hook_event_name:            string `json:"hookEventName"`,
	permission_decision:        string `json:"permissionDecision,omitempty"`,
	permission_decision_reason: string `json:"permissionDecisionReason,omitempty"`,
	additional_context:         string `json:"additionalContext,omitempty"`,
}

@(private)
Wire_Mcp_Line :: struct {
	request: struct {
		message: struct {
			id:     json.Value,
			method: string,
			params: struct {
				protocol_version: string `json:"protocolVersion"`,
				name:             string,
				arguments:        json.Value,
			},
		},
	},
}

@(private)
Wire_Mcp_Answer :: struct {
	mcp_response: Wire_Mcp_Reply,
}

@(private)
Wire_Mcp_Reply :: struct {
	jsonrpc: string,
	// Absent on notifications.
	id:      json.Value `json:"id,omitempty"`,
	result:  Wire_Mcp_Result `json:"result,omitempty"`,
	error:   Maybe(Wire_Mcp_Error) `json:"error,omitempty"`,
}

@(private)
Wire_Mcp_Result :: union {
	Wire_Mcp_Initialize,
	Wire_Mcp_Tool_List,
	Wire_Mcp_Tool_Call,
	Wire_Mcp_Empty,
}

@(private)
Wire_Mcp_Initialize :: struct {
	protocol_version: string `json:"protocolVersion"`,
	capabilities:     struct {
		tools: struct{},
	},
	server_info:      struct {
		name:    string,
		version: string,
	} `json:"serverInfo"`,
}

@(private)
Wire_Mcp_Tool_List :: struct {
	tools: []Wire_Mcp_Tool,
}

@(private)
Wire_Mcp_Tool :: struct {
	name:         string,
	description:  string,
	input_schema: json.Value `json:"inputSchema"`,
}

@(private)
Wire_Mcp_Tool_Call :: struct {
	content:  []Wire_Text_Block,
	is_error: bool `json:"isError"`,
}

@(private)
Wire_Mcp_Empty :: struct {}

@(private)
Wire_Mcp_Error :: struct {
	code:    int,
	message: string,
}

// Marshals one line and writes it with its newline in a single write, so lines
// from other threads can't interleave.
@(private)
write_line :: proc(session: ^Session, line: any) -> Error {
	builder := strings.builder_make(context.temp_allocator)
	if json.marshal_to_builder(&builder, line) != nil do return .Write_Failed

	strings.write_byte(&builder, '\n')

	return process_write(&session.process, builder.buf[:])
}

// The value as JSON text, or "" when it is absent.
@(private)
json_text :: proc(value: json.Value, allocator := context.allocator) -> string {
	if value == nil do return ""

	data, marshal_err := json.marshal(value, allocator = allocator)
	if marshal_err != nil do return ""

	return string(data)
}

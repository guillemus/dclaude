package claude

import "core:encoding/json"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

WRITE_ALLOWED :: #load("../testdata/write_allowed.jsonl", string)
WRITE_DENIED :: #load("../testdata/write_denied.jsonl", string)

@(private = "file")
decode_fixture :: proc(t: ^testing.T, fixture: string) -> []Message {
	messages: [dynamic]Message
	lines := strings.split_lines(strings.trim_space(fixture))
	for line in lines {
		head: Wire_Head
		testing.expect_value(t, json.unmarshal_string(line, &head), nil)
		append(&messages, decode(line, head.type))
	}
	return messages[:]
}

@(private = "file")
marshal_string :: proc(value: any) -> string {
	data, _ := json.marshal(value)
	return string(data)
}

@(test)
test_decode_recorded_session :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	messages := decode_fixture(t, WRITE_ALLOWED)

	init := messages[0].(System)
	testing.expect_value(t, init.subtype, "init")
	testing.expect_value(t, init.model, "claude-haiku-5-5")
	testing.expect_value(t, init.permission_mode, "default")
	testing.expect(t, slice.contains(init.tools, "Write"))
	testing.expect(t, strings.has_prefix(init.raw, `{"type":"system"`))

	found_tool_use := false
	found_tool_result := false
	found_text := false
	found_other := false
	for message in messages {
		#partial switch m in message {
		case Assistant:
			for block in m.content {
				#partial switch b in block {
				case Tool_Use:
					found_tool_use = true
					testing.expect_value(t, b.name, "Write")

					Write_Input :: struct {
						file_path: string,
						content:   string,
					}
					input: Write_Input
					testing.expect_value(t, json.unmarshal_string(b.input, &input), nil)
					testing.expect_value(t, input.file_path, "/tmp/probe/x.txt")
				case Text:
					found_text = true
				}
			}
		case User:
			tool_result := m.content[0].(Tool_Result)
			found_tool_result = true
			testing.expect(t, !tool_result.is_error)
			testing.expect(t, strings.has_prefix(tool_result.text, "File created successfully"))
		case Other:
			found_other = true
		}
	}
	testing.expect(t, found_tool_use)
	testing.expect(t, found_tool_result)
	testing.expect(t, found_text)
	testing.expect(t, found_other)

	result := messages[len(messages) - 1].(Result)
	testing.expect_value(t, result.subtype, "success")
	testing.expect(t, !result.is_error)
	testing.expect_value(t, result.num_turns, 2)
	testing.expect(t, result.total_cost_usd > 0)
	testing.expect(t, strings.has_prefix(result.text, "I created `x.txt`"))
	testing.expect_value(t, text(Message(result)), result.text)
	testing.expect(t, strings.contains(result.usage, `"output_tokens"`))
	testing.expect_value(t, result.structured_output, "")
}

@(test)
test_decode_thinking_and_errors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	messages := decode_fixture(t, WRITE_DENIED)

	empty_thinking := false
	failed_results := 0
	for message in messages {
		#partial switch m in message {
		case Assistant:
			thinking, is_thinking := m.content[0].(Thinking)
			if is_thinking && thinking.thinking == "" && thinking.signature != "" {
				empty_thinking = true
			}
		case User:
			tool_result := m.content[0].(Tool_Result)
			if tool_result.is_error do failed_results += 1
		}
	}
	testing.expect(t, empty_thinking)
	testing.expect_value(t, failed_results, 2)
}

@(test)
test_decode_unexpected_shapes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// An unknown block, and a known block with an unexpected field type, only affect themselves.
	line := `{"type":"assistant","message":{"content":[{"type":"text","text":"hi"},{"type":"image","source":{"type":"base64"}},{"type":"tool_result","content":{"odd":true}}]}}`
	assistant := decode(line, "assistant").(Assistant)
	testing.expect_value(t, len(assistant.content), 3)
	testing.expect_value(t, assistant.content[0].(Text).text, "hi")
	testing.expect_value(t, assistant.content[1].(Other_Block).type, "image")
	testing.expect_value(t, assistant.content[2].(Other_Block).type, "tool_result")
	testing.expect_value(t, text(Message(assistant)), "hi")

	// A whole line of an unexpected shape becomes Other instead of failing the turn.
	odd_line := `{"type":"result","num_turns":"many"}`
	other := decode(odd_line, "result").(Other)
	testing.expect_value(t, other.type, "result")
	testing.expect_value(t, other.raw, odd_line)

	event_line := `{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Riv"}}}`
	event := decode(event_line, "stream_event").(Stream_Event)
	testing.expect_value(t, event.text, "Riv")
	testing.expect_value(t, text(Message(event)), "Riv")
	testing.expect(t, strings.contains(event.event, `"content_block_delta"`))

	structured_line := `{"type":"result","subtype":"success","structured_output":{"product":42}}`
	result := decode(structured_line, "result").(Result)
	testing.expect_value(t, result.structured_output, `{"product":42}`)
}

@(test)
test_written_lines :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	user_line := Wire_User_Line {
		type       = "user",
		session_id = "default",
	}
	user_line.message.role = "user"
	user_line.message.content = "say \"hi\"\n"
	testing.expect_value(
		t,
		marshal_string(user_line),
		`{"type":"user","message":{"role":"user","content":"say \"hi\"\n"},"parent_tool_use_id":null,"session_id":"default"}`,
	)

	request := Wire_Control_Request_Line(Wire_Set_Model) {
		type = "control_request",
		request_id = "req_1",
		request = {subtype = "set_model", model = "haiku"},
	}
	testing.expect_value(
		t,
		marshal_string(request),
		`{"type":"control_request","request_id":"req_1","request":{"subtype":"set_model","model":"haiku"}}`,
	)

	initialize_request := Wire_Initialize {
		subtype = "initialize",
	}
	testing.expect_value(t, marshal_string(initialize_request), `{"subtype":"initialize"}`)

	stop_answer := hook_answer({stop = true, stop_reason = "done"}, .Stop)
	testing.expect_value(t, marshal_string(stop_answer), `{"continue":false,"stopReason":"done"}`)

	empty_answer := hook_answer({}, .Stop)
	testing.expect_value(t, marshal_string(empty_answer), `{"continue":true}`)
}

@(test)
test_build_args :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	allow_all :: proc(request: Permission_Request, user_data: rawptr) -> Permission {
		return allow()
	}
	noop_tool :: proc(input: string, user_data: rawptr) -> Tool_Output {
		return {}
	}

	args := build_args(
		{
			model = "haiku",
			allowed_tools = {"Read", "Grep"},
			builtin_tools = []string{},
			permission_mode = .Accept_Edits,
			can_use_tool = allow_all,
			tools = {{name = "lookup", handler = noop_tool}},
			setting_sources = {.Project},
			max_turns = 3,
		},
	)
	joined := strings.join(args, " ")

	testing.expect_value(t, args[0], "claude")
	testing.expect(
		t,
		strings.contains(
			joined,
			"--input-format stream-json --output-format stream-json --verbose",
		),
	)
	testing.expect(t, strings.contains(joined, "--model haiku"))
	testing.expect(t, strings.contains(joined, "--allowedTools Read,Grep,mcp__odin__lookup"))
	testing.expect(t, strings.contains(joined, "--permission-mode acceptEdits"))
	testing.expect(t, strings.contains(joined, "--permission-prompt-tool stdio"))
	testing.expect(t, strings.contains(joined, `"odin":{"type":"sdk","name":"odin"}`))
	testing.expect(t, strings.contains(joined, "--setting-sources project"))
	testing.expect(t, strings.contains(joined, "--max-turns 3"))

	tools_idx, _ := slice.linear_search(args, "--tools")
	testing.expect_value(t, args[tools_idx + 1], "")

	default_args := build_args({})
	testing.expect(t, !slice.contains(default_args, "--tools"))
	testing.expect(t, !slice.contains(default_args, "--permission-prompt-tool"))
	sources_idx, _ := slice.linear_search(default_args, "--setting-sources")
	testing.expect_value(t, default_args[sources_idx + 1], "")
}

@(test)
test_permission_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	line := `{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"toolu_1"}}`

	session: Session
	answer, error_message := answer_permission(&session, line)
	testing.expect_value(t, error_message, "")
	testing.expect_value(t, answer.behavior, "deny")

	session.opts.can_use_tool = proc(
		request: Permission_Request,
		user_data: rawptr,
	) -> Permission {
		Bash_Input :: struct {
			command: string,
		}
		input: Bash_Input
		json.unmarshal_string(request.input, &input)

		if input.command == "ls" do return allow()
		return deny("no")
	}
	answer, _ = answer_permission(&session, line)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"behavior":"allow","updatedInput":{"command":"ls"},"interrupt":false}`,
	)

	session.opts.can_use_tool = proc(
		request: Permission_Request,
		user_data: rawptr,
	) -> Permission {
		return allow(`{"command":"ls -la"}`)
	}
	answer, _ = answer_permission(&session, line)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"behavior":"allow","updatedInput":{"command":"ls -la"},"interrupt":false}`,
	)

	session.opts.can_use_tool = proc(
		request: Permission_Request,
		user_data: rawptr,
	) -> Permission {
		return allow(`{"command":`)
	}
	_, error_message = answer_permission(&session, line)
	testing.expect(t, error_message != "")

	session.opts.can_use_tool = proc(
		request: Permission_Request,
		user_data: rawptr,
	) -> Permission {
		return deny("not today", interrupt = true)
	}
	answer, _ = answer_permission(&session, line)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"behavior":"deny","message":"not today","interrupt":true}`,
	)
}

@(test)
test_hook_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	block_rm :: proc(input: Hook_Input, user_data: rawptr) -> Hook_Output {
		if strings.contains(input.tool_input, "rm ") {
			return {decision = .Deny, reason = "no rm"}
		}
		return {}
	}
	add_context :: proc(input: Hook_Input, user_data: rawptr) -> Hook_Output {
		return {additional_context = "be brief"}
	}

	session: Session
	session.opts.hooks = {
		{event = .Pre_Tool_Use, matcher = "Bash", callback = block_rm},
		{event = .User_Prompt_Submit, callback = add_context},
	}

	config := hooks_config(session.opts.hooks)
	testing.expect_value(t, len(config), 2)
	testing.expect_value(
		t,
		marshal_string(config["PreToolUse"]),
		`[{"matcher":"Bash","hookCallbackIds":["hook_0"]}]`,
	)
	testing.expect_value(
		t,
		marshal_string(config["UserPromptSubmit"]),
		`[{"hookCallbackIds":["hook_1"]}]`,
	)

	line := `{"request_id":"r1","request":{"subtype":"hook_callback","callback_id":"hook_0","input":{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf x"}}}}`
	answer, error_message := answer_hook(&session, line)
	testing.expect_value(t, error_message, "")
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"continue":true,"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no rm"}}`,
	)

	line = `{"request_id":"r2","request":{"subtype":"hook_callback","callback_id":"hook_1","input":{"hook_event_name":"UserPromptSubmit","prompt":"hi"}}}`
	answer, _ = answer_hook(&session, line)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"continue":true,"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"be brief"}}`,
	)
}

@(test)
test_mcp_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	greet :: proc(input: string, user_data: rawptr) -> Tool_Output {
		Greet_Input :: struct {
			name: string,
		}
		args: Greet_Input
		if json.unmarshal_string(input, &args) != nil {
			return {text = "bad input", is_error = true}
		}

		return {text = strings.concatenate({"hello ", args.name})}
	}

	session: Session
	session.opts.tools = {
		{
			name = "greet",
			description = "Greets someone.",
			input_schema = `{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}`,
			handler = greet,
		},
	}

	mcp_line :: proc(message: string) -> string {
		return strings.concatenate(
			{
				`{"request_id":"r1","request":{"subtype":"mcp_message","server_name":"odin","message":`,
				message,
				"}}",
			},
		)
	}

	answer, error_message := answer_mcp(
		&session,
		mcp_line(
			`{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`,
		),
	)
	testing.expect_value(t, error_message, "")
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"mcp_response":{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"odin","version":"0.1.0"}}}}`,
	)

	answer, _ = answer_mcp(&session, mcp_line(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	tool_list := answer.mcp_response.result.(Wire_Mcp_Tool_List)
	testing.expect_value(t, len(tool_list.tools), 1)
	testing.expect_value(t, tool_list.tools[0].name, "greet")
	testing.expect(t, strings.contains(marshal_string(answer), `"inputSchema":{`))

	answer, _ = answer_mcp(
		&session,
		mcp_line(
			`{"jsonrpc":"2.0","id":"abc","method":"tools/call","params":{"name":"greet","arguments":{"name":"Ginger"}}}`,
		),
	)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"mcp_response":{"jsonrpc":"2.0","id":"abc","result":{"content":[{"type":"text","text":"hello Ginger"}],"isError":false}}}`,
	)

	answer, _ = answer_mcp(
		&session,
		mcp_line(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"nope"}}`),
	)
	testing.expect(t, answer.mcp_response.result.(Wire_Mcp_Tool_Call).is_error)

	answer, _ = answer_mcp(
		&session,
		mcp_line(`{"jsonrpc":"2.0","method":"notifications/initialized"}`),
	)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"mcp_response":{"jsonrpc":"2.0","result":{}}}`,
	)

	answer, _ = answer_mcp(
		&session,
		mcp_line(`{"jsonrpc":"2.0","id":3,"method":"resources/list"}`),
	)
	testing.expect_value(
		t,
		marshal_string(answer),
		`{"mcp_response":{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"Method not found"}}}`,
	)
}

@(test)
test_missing_binary :: proc(t: ^testing.T) {
	session, err := open({claude_path = "/nonexistent/claude"})
	testing.expect(t, session == nil)
	testing.expect_value(t, err, Error.Claude_Not_Found)
}

@(test)
test_bad_tool_schema :: proc(t: ^testing.T) {
	noop_tool :: proc(input: string, user_data: rawptr) -> Tool_Output {
		return {}
	}

	session, err := open({tools = {{name = "x", input_schema = "[1,2", handler = noop_tool}}})
	testing.expect(t, session == nil)
	testing.expect_value(t, err, Error.Bad_Tool_Schema)
}

// A session wired to pipes instead of a real claude process.
@(private = "file")
Fake :: struct {
	session:    ^Session,
	// What the test writes here, the session reads as claude's stdout.
	claude_out: ^os.File,
	claude_in:  ^os.File,
}

@(private = "file")
fake_open :: proc(opts: Options = {}) -> Fake {
	session := new(Session)
	session.opts = opts
	session.allocator = context.allocator
	_ = virtual.arena_init_growing(&session.turn_arena)
	session.turn_allocator = virtual.arena_allocator(&session.turn_arena)

	out_read, out_write, _ := os.pipe()
	in_read, in_write, _ := os.pipe()
	session.process.stdout = out_read
	session.process.stdin = in_write
	session.pending_turns = 1

	return {session, out_write, in_read}
}

// Not `close`: there is no process to wait for.
@(private = "file")
fake_close :: proc(fake: Fake) {
	os.close(fake.claude_out)
	os.close(fake.claude_in)
	os.close(fake.session.process.stdout)
	os.close(fake.session.process.stdin)
	delete(fake.session.process.read_buffer)
	virtual.arena_destroy(&fake.session.turn_arena)
	delete(fake.session.session_id)
	delete(fake.session.cli_version)
	free(fake.session)
}

@(test)
test_bad_output :: proc(t: ^testing.T) {
	fake := fake_open()
	defer fake_close(fake)

	os.write_string(fake.claude_out, "[SandboxDebug] not json\n")
	os.write_string(
		fake.claude_out,
		`{"type":"system","subtype":"init","session_id":"s1","claude_code_version":"2.1.337"}` +
		"\n",
	)
	os.write_string(fake.claude_out, `{"type":"assistant","message":` + "\n")

	message, ok := next(fake.session)
	testing.expect(t, ok)
	_, is_system := message.(System)
	testing.expect(t, is_system)
	testing.expect_value(t, fake.session.cli_version, "2.1.337")
	testing.expect_value(t, fake.session.session_id, "s1")

	_, ok = next(fake.session)
	testing.expect(t, !ok)
	testing.expect_value(t, fake.session.err, Error.Bad_Output)
	testing.expect_value(t, send(fake.session, "hi"), Error.Bad_Output)
}

@(test)
test_idle_timeout :: proc(t: ^testing.T) {
	fake := fake_open({idle_timeout = 50 * time.Millisecond})
	defer fake_close(fake)

	start := time.tick_now()
	_, ok := next(fake.session)
	testing.expect(t, !ok)
	testing.expect_value(t, fake.session.err, Error.Timed_Out)
	testing.expect(t, time.tick_since(start) < time.Second)
}

@(test)
test_cancel :: proc(t: ^testing.T) {
	fake := fake_open()
	defer fake_close(fake)

	canceller := thread.create_and_start_with_poly_data(fake.session, proc(session: ^Session) {
		time.sleep(50 * time.Millisecond)
		cancel(session)
	})
	defer thread.destroy(canceller)

	start := time.tick_now()
	_, ok := next(fake.session)
	thread.join(canceller)

	testing.expect(t, !ok)
	testing.expect_value(t, fake.session.err, Error.Cancelled)
	testing.expect(t, time.tick_since(start) < time.Second)
	testing.expect_value(t, send(fake.session, "hi"), Error.Cancelled)
}

@(test)
test_tools_are_copied :: proc(t: ^testing.T) {
	noop_tool :: proc(input: string, user_data: rawptr) -> Tool_Output {
		return {}
	}

	name := strings.clone("lookup")
	tools := []Tool{{name = name, description = "Looks up.", handler = noop_tool}}
	cloned := clone_tools(tools, context.allocator)
	defer delete_tools(cloned, context.allocator)
	delete(name)

	testing.expect_value(t, cloned[0].name, "lookup")
	testing.expect_value(t, cloned[0].description, "Looks up.")
	testing.expect(t, cloned[0].handler != nil)
}

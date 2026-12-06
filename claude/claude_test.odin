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
		value, parse_err := json.parse_string(line, parse_integers = true)
		testing.expect_value(t, parse_err, json.Error.None)
		append(&messages, decode(value))
	}
	return messages[:]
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
					testing.expect_value(t, field_string(b.input, "file_path"), "/tmp/probe/x.txt")
				case Text:
					found_text = true
				}
			}
		case User:
			tool_result := m.content[0].(Tool_Result)
			found_tool_result = true
			testing.expect(t, !tool_result.is_error)
			testing.expect(t, strings.has_prefix(result_text(tool_result), "File created successfully"))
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
test_json_writer_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	original := "quote \" backslash \\ newline \n tab \t bell \x07 unicode ñ 漢"
	builder := strings.builder_make()
	write_json_string(&builder, original)

	parsed, parse_err := json.parse_string(strings.to_string(builder))
	testing.expect_value(t, parse_err, json.Error.None)
	testing.expect_value(t, string(parsed.(json.String)), original)

	source := `{"a":[1,2.5,true,null,"x"],"b":{"c":-3}}`
	value, _ := json.parse_string(source, parse_integers = true)
	reparsed, _ := json.parse_string(to_json(value), parse_integers = true)
	testing.expect_value(t, field_int(reparsed, "b", "c"), -3)
	testing.expect_value(t, field_f64(field_array(reparsed, "a")[1]), 2.5)
	testing.expect_value(t, len(field_array(reparsed, "a")), 5)
}

@(test)
test_build_args :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	allow_all :: proc(request: Permission_Request, user_data: rawptr) -> Permission {
		return allow()
	}
	noop_tool :: proc(input: json.Value, user_data: rawptr) -> Tool_Output {
		return {}
	}

	args := build_args({
		model           = "haiku",
		allowed_tools   = {"Read", "Grep"},
		builtin_tools   = []string{},
		permission_mode = .Accept_Edits,
		can_use_tool    = allow_all,
		tools           = {{name = "lookup", handler = noop_tool}},
		setting_sources = {.Project},
		max_turns       = 3,
	})
	joined := strings.join(args, " ")

	testing.expect_value(t, args[0], "claude")
	testing.expect(t, strings.contains(joined, "--input-format stream-json --output-format stream-json --verbose"))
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

@(private = "file")
parse_answer :: proc(builder: strings.Builder) -> json.Value {
	value, _ := json.parse_string(strings.to_string(builder), parse_integers = true)
	return value
}

@(test)
test_permission_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	request, _ := json.parse_string(`{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"toolu_1"}`)

	session: Session
	builder := strings.builder_make()
	answer_permission(&session, &builder, request)
	answer := parse_answer(builder)
	testing.expect_value(t, field_string(answer, "behavior"), "deny")

	session.opts.can_use_tool = proc(request: Permission_Request, user_data: rawptr) -> Permission {
		if request.tool_name == "Bash" do return allow()
		return deny("no")
	}
	builder = strings.builder_make()
	answer_permission(&session, &builder, request)
	answer = parse_answer(builder)
	testing.expect_value(t, field_string(answer, "behavior"), "allow")
	testing.expect_value(t, field_string(answer, "updatedInput", "command"), "ls")

	session.opts.can_use_tool = proc(request: Permission_Request, user_data: rawptr) -> Permission {
		return deny("not today", interrupt = true)
	}
	builder = strings.builder_make()
	answer_permission(&session, &builder, request)
	answer = parse_answer(builder)
	testing.expect_value(t, field_string(answer, "behavior"), "deny")
	testing.expect_value(t, field_string(answer, "message"), "not today")
	testing.expect(t, field_bool(answer, "interrupt"))
}

@(test)
test_hook_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	block_rm :: proc(input: Hook_Input, user_data: rawptr) -> Hook_Output {
		if strings.contains(field_string(input.tool_input, "command"), "rm ") {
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

	builder := strings.builder_make()
	write_hooks_config(&builder, session.opts.hooks)
	config := parse_answer(builder)
	pre_tool_use := field_array(config, "PreToolUse")
	testing.expect_value(t, field_string(pre_tool_use[0], "matcher"), "Bash")
	testing.expect_value(t, string(field_array(pre_tool_use[0], "hookCallbackIds")[0].(json.String)), "hook_0")
	prompt_submit := field_array(config, "UserPromptSubmit")
	testing.expect_value(t, string(field_array(prompt_submit[0], "hookCallbackIds")[0].(json.String)), "hook_1")

	request, _ := json.parse_string(`{"subtype":"hook_callback","callback_id":"hook_0","input":{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf x"}}}`)
	builder = strings.builder_make()
	answer_hook(&session, &builder, request)
	answer := parse_answer(builder)
	testing.expect_value(t, field_string(answer, "hookSpecificOutput", "hookEventName"), "PreToolUse")
	testing.expect_value(t, field_string(answer, "hookSpecificOutput", "permissionDecision"), "deny")
	testing.expect_value(t, field_string(answer, "hookSpecificOutput", "permissionDecisionReason"), "no rm")

	request, _ = json.parse_string(`{"subtype":"hook_callback","callback_id":"hook_1","input":{"hook_event_name":"UserPromptSubmit","prompt":"hi"}}`)
	builder = strings.builder_make()
	answer_hook(&session, &builder, request)
	answer = parse_answer(builder)
	testing.expect_value(t, field_string(answer, "hookSpecificOutput", "hookEventName"), "UserPromptSubmit")
	testing.expect_value(t, field_string(answer, "hookSpecificOutput", "additionalContext"), "be brief")
	testing.expect(t, field(answer, "hookSpecificOutput", "permissionDecision") == nil)
}

@(test)
test_mcp_answers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	greet :: proc(input: json.Value, user_data: rawptr) -> Tool_Output {
		return {text = strings.concatenate({"hello ", field_string(input, "name")})}
	}

	session: Session
	session.opts.tools = {
		{
			name         = "greet",
			description  = "Greets someone.",
			input_schema = `{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}`,
			handler      = greet,
		},
	}

	mcp_request :: proc(message: string) -> json.Value {
		request_json := strings.concatenate({`{"subtype":"mcp_message","server_name":"odin","message":`, message, "}"})
		request, _ := json.parse_string(request_json, parse_integers = true)
		return request
	}

	builder := strings.builder_make()
	answer_mcp(&session, &builder, mcp_request(`{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`))
	answer := parse_answer(builder)
	testing.expect_value(t, field_int(answer, "mcp_response", "id"), 0)
	testing.expect_value(t, field_string(answer, "mcp_response", "result", "protocolVersion"), "2025-06-18")

	builder = strings.builder_make()
	answer_mcp(&session, &builder, mcp_request(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	answer = parse_answer(builder)
	tools := field_array(answer, "mcp_response", "result", "tools")
	testing.expect_value(t, len(tools), 1)
	testing.expect_value(t, field_string(tools[0], "name"), "greet")
	testing.expect_value(t, field_string(tools[0], "inputSchema", "properties", "name", "type"), "string")

	builder = strings.builder_make()
	answer_mcp(&session, &builder, mcp_request(`{"jsonrpc":"2.0","id":"abc","method":"tools/call","params":{"name":"greet","arguments":{"name":"Ginger"}}}`))
	answer = parse_answer(builder)
	testing.expect_value(t, field_string(answer, "mcp_response", "id"), "abc")
	content := field_array(answer, "mcp_response", "result", "content")
	testing.expect_value(t, field_string(content[0], "text"), "hello Ginger")
	testing.expect(t, !field_bool(answer, "mcp_response", "result", "isError"))

	builder = strings.builder_make()
	answer_mcp(&session, &builder, mcp_request(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"nope"}}`))
	answer = parse_answer(builder)
	testing.expect(t, field_bool(answer, "mcp_response", "result", "isError"))

	builder = strings.builder_make()
	answer_mcp(&session, &builder, mcp_request(`{"jsonrpc":"2.0","id":3,"method":"resources/list"}`))
	answer = parse_answer(builder)
	testing.expect_value(t, field_int(answer, "mcp_response", "error", "code"), -32601)
}

@(test)
test_missing_binary :: proc(t: ^testing.T) {
	session, err := open({claude_path = "/nonexistent/claude"})
	testing.expect(t, session == nil)
	testing.expect_value(t, err, Error.Claude_Not_Found)
}

@(test)
test_bad_tool_schema :: proc(t: ^testing.T) {
	noop_tool :: proc(input: json.Value, user_data: rawptr) -> Tool_Output {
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
	os.write_string(fake.claude_out, `{"type":"system","subtype":"init","session_id":"s1","claude_code_version":"2.1.337"}` + "\n")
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
	noop_tool :: proc(input: json.Value, user_data: rawptr) -> Tool_Output {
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

// End-to-end tests against the real `claude` binary, using Haiku.
//
// Model answers vary, so checks that depend on what the model says or does
// get up to ATTEMPTS tries. Checks on the protocol itself must pass every time.
package e2e_tests

import claude "../../claude"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

MODEL :: "haiku"
ATTEMPTS :: 3

// Tool and output shapes, read with json.unmarshal_string.
Bash_Input :: struct {
	command: string,
}

Vault_Input :: struct {
	vault: string,
}

Product_Answer :: struct {
	product: int,
	even:    bool,
}

Attempt_Proc :: #type proc(t: ^testing.T, data: rawptr) -> (passed: bool, why: string)

retry :: proc(t: ^testing.T, attempt: Attempt_Proc, data: rawptr = nil) {
	for attempt_number in 1 ..= ATTEMPTS {
		passed, why := attempt(t, data)
		if passed do return

		log.warnf("attempt %d/%d failed: %s", attempt_number, ATTEMPTS, why)
	}
	testing.fail_now(t, "every attempt failed")
}

base_options :: proc() -> claude.Options {
	return claude.Options{model = MODEL, no_persistence = true}
}

contains_fold :: proc(haystack, needle: string) -> bool {
	lower_haystack := strings.to_lower(haystack, context.temp_allocator)
	lower_needle := strings.to_lower(needle, context.temp_allocator)
	return strings.contains(lower_haystack, lower_needle)
}

// Reads one turn and returns its Result. Fails the test on protocol errors.
finish_turn :: proc(t: ^testing.T, session: ^claude.Session) -> claude.Result {
	result: claude.Result
	got_result := false
	for message in claude.next(session) {
		result = message.(claude.Result) or_continue
		got_result = true
	}

	testing.expectf(
		t,
		session.err == nil,
		"session error %v: %s",
		session.err,
		claude.stderr(session),
	)
	testing.expect(t, got_result, "turn ended without a Result")
	return result
}

make_temp_dir :: proc(t: ^testing.T) -> string {
	temp_root, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(temp_root, "dclaude-e2e-*", context.temp_allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(test)
test_ask :: proc(t: ^testing.T) {
	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
		answer, err := claude.ask("What is 17 + 25? Reply with just the number.", base_options(), context.temp_allocator)
		testing.expect_value(t, err, nil)

		if !strings.contains(answer, "42") do return false, answer

		return true, ""
	})
}

@(test)
test_message_shapes :: proc(t: ^testing.T) {
	session, err := claude.query("Say hello in three words.", base_options())
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	saw_init := false
	saw_assistant_text := false
	result: claude.Result
	for message in claude.next(session) {
		#partial switch m in message {
		case claude.System:
			if m.subtype != "init" do continue

			saw_init = true
			testing.expect(t, strings.contains(m.model, "haiku"), m.model)
			testing.expect(t, len(m.tools) > 0)
		case claude.Assistant:
			if claude.text(m) != "" do saw_assistant_text = true
		case claude.Result:
			result = m
		}
	}

	testing.expect_value(t, session.err, nil)
	testing.expect(t, saw_init)
	testing.expect(t, saw_assistant_text)
	testing.expect_value(t, result.subtype, "success")
	testing.expect(t, result.total_cost_usd > 0)
	testing.expect(t, result.session_id != "")
	testing.expect_value(t, session.session_id, result.session_id)

	// The turn is over: next yields nothing more until the next send.
	_, more := claude.next(session)
	testing.expect(t, !more)
}

@(test)
test_multi_turn :: proc(t: ^testing.T) {
	retry(
		t,
		proc(t: ^testing.T, _: rawptr) -> (bool, string) {
			session, err := claude.open(base_options())
			testing.expect_value(t, err, nil)
			if err != nil do return false, "open failed"

			defer claude.close(session)

			claude.send(session, "Remember this code word: pineapple. Reply with just OK.")
			first := finish_turn(t, session)
			testing.expect_value(t, first.subtype, "success")
			// `send` frees the previous turn's messages.
			first_session_id := strings.clone(first.session_id, context.temp_allocator)

			claude.send(session, "What was the code word? Reply with just the word.")
			second := finish_turn(t, session)
			testing.expect_value(t, second.subtype, "success")
			testing.expect_value(t, second.session_id, first_session_id)

			if !contains_fold(second.text, "pineapple") do return false, second.text

			return true, ""
		},
	)
}

Permission_Log :: struct {
	mu:       sync.Mutex,
	tools:    [dynamic]string,
	commands: [dynamic]string,
}

@(test)
test_permission_allow :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)

	retry(
		t,
		proc(t: ^testing.T, data: rawptr) -> (bool, string) {
			dir := (^string)(data)^
			log: Permission_Log
			log.tools.allocator = context.temp_allocator
			log.commands.allocator = context.temp_allocator

			opts := base_options()
			opts.cwd = dir
			opts.user_data = &log
			opts.can_use_tool = proc(
				request: claude.Permission_Request,
				user_data: rawptr,
			) -> claude.Permission {
				log := (^Permission_Log)(user_data)
				append(&log.tools, strings.clone(request.tool_name, context.temp_allocator))
				input: Bash_Input
				json.unmarshal_string(request.input, &input, allocator = context.temp_allocator)
				append(&log.commands, input.command)
				return claude.allow()
			}

			// Read-only commands like a plain echo run without asking, so this one writes a file.
			prompt := "Run this exact shell command with the Bash tool: echo odin-$((6*7)) > out.txt && cat out.txt . Then tell me what it printed."
			session, err := claude.query(prompt, opts)
			testing.expect_value(t, err, nil)
			if err != nil do return false, "query failed"

			defer claude.close(session)

			result := finish_turn(t, session)
			if len(log.tools) == 0 do return false, "permission callback never ran"

			testing.expect_value(t, log.tools[0], "Bash")
			if !strings.contains(log.commands[0], "echo") do return false, log.commands[0]
			if !strings.contains(result.text, "odin-42") do return false, result.text

			out_path, _ := filepath.join({dir, "out.txt"}, context.temp_allocator)
			testing.expect(
				t,
				os.exists(out_path),
				"the allowed command should have written out.txt",
			)

			return true, ""
		},
		&dir,
	)
}

@(test)
test_permission_deny :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)

	Deny_Context :: struct {
		asked: int,
	}

	deny_context: Deny_Context
	opts := base_options()
	opts.cwd = dir
	opts.user_data = &deny_context
	opts.can_use_tool = proc(
		request: claude.Permission_Request,
		user_data: rawptr,
	) -> claude.Permission {
		deny_context := (^Deny_Context)(user_data)
		deny_context.asked += 1
		return claude.deny("Writing files is not allowed in this test.", interrupt = true)
	}

	session, err := claude.query("Create a file named secret.txt containing the word hi.", opts)
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	finish_turn(t, session)

	file_path, _ := filepath.join({dir, "secret.txt"}, context.temp_allocator)
	testing.expect(t, !os.exists(file_path), "the file was written despite the deny")
	if deny_context.asked == 0 {
		log.warn("the model never tried to write; nothing to deny")
	}
}

@(test)
test_read_file_task :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)

	notes_path, _ := filepath.join({dir, "notes.txt"}, context.temp_allocator)
	write_err := os.write_entire_file(
		notes_path,
		"Shopping list.\nThe wifi password is tangerine-8812.\n",
	)
	testing.expect_value(t, write_err, nil)

	retry(t, proc(t: ^testing.T, data: rawptr) -> (bool, string) {
			opts := base_options()
			opts.cwd = (^string)(data)^
			opts.allowed_tools = {"Read", "Glob"}

			answer, err := claude.ask("Read notes.txt and tell me the wifi password.", opts, context.temp_allocator)
			testing.expect_value(t, err, nil)

			if !strings.contains(answer, "tangerine-8812") do return false, answer

			return true, ""
		}, &dir)
}

@(test)
test_odin_tool :: proc(t: ^testing.T) {
	Tool_Calls :: struct {
		names: [dynamic]string,
	}

	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
		calls: Tool_Calls
		calls.names.allocator = context.temp_allocator

		lookup_vault :: proc(input: string, user_data: rawptr) -> claude.Tool_Output {
			args: Vault_Input
			json.unmarshal_string(input, &args, allocator = context.temp_allocator)

			calls := (^Tool_Calls)(user_data)
			append(&calls.names, args.vault)

			if args.vault != "blue" do return {text = "No such vault.", is_error = true}

			return {text = "The code for the blue vault is 7391."}
		}

		opts := base_options()
		opts.user_data = &calls
		opts.tools = {{name = "lookup_vault", description = "Returns the access code of a vault.", input_schema = `{"type":"object","properties":{"vault":{"type":"string","description":"Vault color"}},"required":["vault"]}`, handler = lookup_vault}}

		answer, err := claude.ask("Use the lookup_vault tool to get the code of the blue vault, then tell me the code.", opts, context.temp_allocator)
		testing.expect_value(t, err, nil)

		if len(calls.names) == 0 do return false, "tool never called"

		testing.expect_value(t, calls.names[0], "blue")
		if !strings.contains(answer, "7391") do return false, answer

		return true, ""
	})
}

@(test)
test_hooks :: proc(t: ^testing.T) {
	Hook_Log :: struct {
		blocked:      int,
		prompts_seen: int,
	}

	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
		hook_log: Hook_Log

		block_bash :: proc(input: claude.Hook_Input, user_data: rawptr) -> claude.Hook_Output {
			hook_log := (^Hook_Log)(user_data)
			hook_log.blocked += 1
			return {decision = .Deny, reason = "Bash is disabled by a test hook."}
		}
		add_context :: proc(input: claude.Hook_Input, user_data: rawptr) -> claude.Hook_Output {
			hook_log := (^Hook_Log)(user_data)
			hook_log.prompts_seen += 1
			return {additional_context = "The secret color is teal."}
		}

		opts := base_options()
		opts.user_data = &hook_log
		opts.allowed_tools = {"Bash"}
		opts.hooks = {{event = .Pre_Tool_Use, matcher = "Bash", callback = block_bash}, {event = .User_Prompt_Submit, callback = add_context}}

		session, err := claude.query("Run `echo hello` with the Bash tool. Then tell me the secret color.", opts)
		testing.expect_value(t, err, nil)
		if err != nil do return false, "query failed"

		defer claude.close(session)

		bash_failed := false
		result: claude.Result
		for message in claude.next(session) {
			#partial switch m in message {
			case claude.User:
				for block in m.content {
					tool_result := block.(claude.Tool_Result) or_continue
					if tool_result.is_error do bash_failed = true
				}
			case claude.Result:
				result = m
			}
		}
		testing.expect_value(t, session.err, nil)
		testing.expect_value(t, hook_log.prompts_seen, 1)

		if hook_log.blocked == 0 do return false, "Bash was never attempted"

		testing.expect(t, bash_failed, "the blocked Bash call should come back as an error")
		if !contains_fold(result.text, "teal") do return false, result.text

		return true, ""
	})
}

@(test)
test_structured_output :: proc(t: ^testing.T) {
	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
		opts := base_options()
		opts.output_schema = `{"type":"object","properties":{"product":{"type":"integer"},"even":{"type":"boolean"}},"required":["product","even"]}`

		session, err := claude.query("What is 6 times 7, and is it even?", opts)
		testing.expect_value(t, err, nil)
		if err != nil do return false, "query failed"

		defer claude.close(session)

		result := finish_turn(t, session)
		if result.structured_output == "" do return false, "no structured_output"

		answer: Product_Answer
		unmarshal_err := json.unmarshal_string(result.structured_output, &answer)
		testing.expect_value(t, unmarshal_err, nil)
		if answer.product != 42 || !answer.even do return false, result.structured_output

		return true, ""
	})
}

@(test)
test_partial_messages :: proc(t: ^testing.T) {
	opts := base_options()
	opts.partial_messages = true

	session, err := claude.query("Write two sentences about rivers.", opts)
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	streamed := strings.builder_make(context.temp_allocator)
	delta_count := 0
	for message in claude.next(session) {
		event := message.(claude.Stream_Event) or_continue
		if event.text == "" do continue

		strings.write_string(&streamed, event.text)
		delta_count += 1
	}

	testing.expect_value(t, session.err, nil)
	testing.expect(t, delta_count > 1, "expected several text deltas")
	testing.expect(t, strings.builder_len(streamed) > 20)
}

@(test)
test_interrupt :: proc(t: ^testing.T) {
	opts := base_options()
	opts.partial_messages = true

	session, err := claude.query(
		"Write the numbers from 1 to 400, one per line, nothing else.",
		opts,
	)
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	interrupted := false
	got_result := false
	streamed := strings.builder_make(context.temp_allocator)
	for message in claude.next(session) {
		#partial switch m in message {
		case claude.Stream_Event:
			if m.text == "" do continue

			strings.write_string(&streamed, m.text)
			if !interrupted {
				testing.expect_value(t, claude.interrupt(session), nil)
				interrupted = true
			}
		case claude.Result:
			got_result = true
		}
	}

	testing.expect_value(t, session.err, nil)
	testing.expect(t, interrupted)
	testing.expect(t, got_result, "an interrupted turn still ends with a Result")
	testing.expect(
		t,
		!strings.contains(strings.to_string(streamed), "\n399\n"),
		"the turn ran to the end",
	)

	// The session keeps working after an interrupt.
	claude.send(session, "Reply with just the word: done")
	result := finish_turn(t, session)
	testing.expect_value(t, result.subtype, "success")
}

@(test)
test_max_turns :: proc(t: ^testing.T) {
	opts := base_options()
	opts.max_turns = 1
	opts.allowed_tools = {"Bash"}

	session, err := claude.query(
		"Run `echo one` with Bash, then run `echo two` with Bash, then summarize.",
		opts,
	)
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	result := finish_turn(t, session)
	if result.subtype == "success" {
		log.warn("the model answered without tools; max_turns had nothing to stop")
		return
	}
	testing.expect_value(t, result.subtype, "error_max_turns")
}

@(test)
test_resume :: proc(t: ^testing.T) {
	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
		opts := claude.Options {
			model = MODEL,
		}
		first, err := claude.query("Remember this code word: mango. Reply with just OK.", opts)
		testing.expect_value(t, err, nil)
		if err != nil do return false, "query failed"

		first_result := finish_turn(t, first)
		session_id := strings.clone(first_result.session_id, context.temp_allocator)
		claude.close(first)

		opts.resume = session_id
		answer, ask_err := claude.ask("What was the code word? Reply with just the word.", opts, context.temp_allocator)
		testing.expect_value(t, ask_err, nil)

		if !contains_fold(answer, "mango") do return false, answer

		return true, ""
	})
}

@(test)
test_set_model :: proc(t: ^testing.T) {
	session, err := claude.open(base_options())
	testing.expect_value(t, err, nil)
	if err != nil do return

	defer claude.close(session)

	testing.expect_value(t, claude.set_model(session, "sonnet"), nil)
	claude.send(session, "Reply with just: hi")

	models := strings.builder_make(context.temp_allocator)
	for message in claude.next(session) {
		assistant := message.(claude.Assistant) or_continue
		fmt.sbprint(&models, assistant.model, "")
	}

	testing.expect_value(t, session.err, nil)
	testing.expect(
		t,
		strings.contains(strings.to_string(models), "sonnet"),
		strings.to_string(models),
	)
}

@(test)
test_web_search :: proc(t: ^testing.T) {
	retry(t, proc(t: ^testing.T, _: rawptr) -> (bool, string) {
			opts := base_options()
			opts.allowed_tools = {"WebSearch"}

			session, err := claude.query("Use the WebSearch tool to find who created the Odin programming language. Answer in one sentence.", opts)
			testing.expect_value(t, err, nil)
			if err != nil do return false, "query failed"

			defer claude.close(session)

			searched := false
			result: claude.Result
			for message in claude.next(session) {
				#partial switch m in message {
				case claude.Assistant:
					for block in m.content {
						tool_use := block.(claude.Tool_Use) or_continue
						if tool_use.name == "WebSearch" do searched = true
					}
				case claude.Result:
					result = m
				}
			}
			testing.expect_value(t, session.err, nil)

			if !searched do return false, "no WebSearch call"
			if !contains_fold(result.text, "bill") do return false, result.text

			return true, ""
		})
}

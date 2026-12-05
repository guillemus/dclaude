// Gives Claude an Odin tool that fetches URLs with libcurl, and asks before
// any built-in tool runs.
package main

import claude "../../claude"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

MAX_BODY :: 20_000

fetch_url :: proc(input: json.Value, user_data: rawptr) -> claude.Tool_Output {
	url := claude.field_string(input, "url")
	fmt.printfln("\n[fetch_url %s]", url)

	body, status, ok := http_get(url)
	if !ok do return {text = body, is_error = true}

	if len(body) > MAX_BODY do body = body[:MAX_BODY]

	return {text = fmt.aprintf("HTTP %d\n\n%s", status, body)}
}

ask_permission :: proc(request: claude.Permission_Request, user_data: rawptr) -> claude.Permission {
	input_json := claude.to_json(request.input, context.temp_allocator)
	fmt.printf("\nAllow %s %s? [y/N] ", request.tool_name, input_json)

	buffer: [64]byte
	read_count, _ := os.read(os.stdin, buffer[:])
	reply := strings.trim_space(string(buffer[:read_count]))

	if reply == "y" do return claude.allow()

	return claude.deny("The user said no.")
}

main :: proc() {
	prompt := "What is the title of the page at https://odin-lang.org? Use the fetch_url tool."
	if len(os.args) > 1 do prompt = os.args[1]

	session, err := claude.query(prompt, {
		model          = "haiku",
		no_persistence = true,
		can_use_tool   = ask_permission,
		tools          = {
			{
				name         = "fetch_url",
				description  = "Fetches a URL with an HTTP GET and returns the status and body.",
				input_schema = `{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}`,
				handler      = fetch_url,
			},
		},
	})
	if err != nil {
		fmt.eprintln("could not start claude:", err)
		os.exit(1)
	}
	defer claude.close(session)

	for message in claude.next(session) {
		#partial switch m in message {
		case claude.Assistant:
			fmt.print(claude.text(m))
		case claude.Result:
			fmt.printfln("\n[%s, $%.4f]", m.subtype, m.total_cost_usd)
		}
	}

	if session.err != nil {
		fmt.eprintln("error:", session.err, claude.stderr(session))
		os.exit(1)
	}
}

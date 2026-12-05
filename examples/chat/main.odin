// A terminal chat with one long session. Text streams in as it is generated.
// "/model <name>" switches models, an empty line quits.
package main

import claude "../../claude"
import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"

main :: proc() {
	session, err := claude.open({
		model            = "haiku",
		allowed_tools    = {"Read", "Glob", "Grep", "WebSearch"},
		partial_messages = true,
		no_persistence   = true,
	})
	if err != nil {
		fmt.eprintln("could not start claude:", err)
		os.exit(1)
	}
	defer claude.close(session)

	reader: bufio.Reader
	bufio.reader_init(&reader, io.to_reader(os.to_stream(os.stdin)))
	defer bufio.reader_destroy(&reader)

	for {
		fmt.print("\n> ")
		line, read_err := bufio.reader_read_string(&reader, '\n', context.temp_allocator)
		prompt := strings.trim_space(line)
		if read_err != nil || prompt == "" do break

		if strings.has_prefix(prompt, "/model ") {
			model := strings.trim_space(prompt[len("/model "):])
			claude.set_model(session, model)
			fmt.println("model:", model)
			continue
		}

		claude.send(session, prompt)
		for message in claude.next(session) {
			#partial switch m in message {
			case claude.Stream_Event:
				delta := claude.delta_text(m) or_continue
				fmt.print(delta)
			case claude.Assistant:
				for block in m.content {
					tool_use := block.(claude.Tool_Use) or_continue
					fmt.printf("\n[%s]\n", tool_use.name)
				}
			case claude.Result:
				fmt.printf("\n[$%.4f]\n", m.total_cost_usd)
			}
		}

		if session.err != nil {
			fmt.eprintln("error:", session.err, claude.stderr(session))
			break
		}
		free_all(context.temp_allocator)
	}
}

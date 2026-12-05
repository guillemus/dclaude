package main

import claude "../../claude"
import "core:fmt"
import "core:os"

main :: proc() {
	session, err := claude.query("In one sentence: what is the Odin programming language?", {
		model          = "haiku",
		no_persistence = true,
	})
	if err != nil {
		fmt.eprintln("could not start claude:", err)
		os.exit(1)
	}
	defer claude.close(session)

	for message in claude.next(session) {
		#partial switch m in message {
		case claude.System:
			if m.subtype == "init" do fmt.printfln("[model %s]", m.model)
		case claude.Assistant:
			fmt.print(claude.text(m))
		case claude.Result:
			fmt.printfln("\n[%s, %d turns, $%.4f]", m.subtype, m.num_turns, m.total_cost_usd)
		}
	}

	if session.err != nil {
		fmt.eprintln("error:", session.err, claude.stderr(session))
		os.exit(1)
	}
}

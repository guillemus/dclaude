# dclaude

Use Claude Code from Odin. The `claude` package starts the `claude` CLI and talks to it over its stream-json protocol, like the official Agent SDKs do.

Needs the `claude` binary on `PATH` (logged in) and Odin `dev-2026-11` or newer. macOS and Linux.

## Quick start

Copy or submodule the `claude/` folder into your project, then:

```odin
import claude "claude"

answer, err := claude.ask("What is 17 + 25?", {model = "haiku"})
```

Stream a turn:

```odin
session, err := claude.query("Explain main.odin", {model = "haiku", allowed_tools = {"Read"}})
if err != nil do return
defer claude.close(session)

for message in claude.next(session) {
	#partial switch m in message {
	case claude.Assistant:
		fmt.print(claude.text(m))
	case claude.Result:
		fmt.println("\ncost:", m.total_cost_usd)
	}
}
if session.err != nil do fmt.eprintln(session.err, claude.stderr(session))
```

Keep a conversation going with `open` and `send`:

```odin
session, _ := claude.open({model = "haiku"})
defer claude.close(session)

claude.send(session, "Remember: pineapple.")
for message in claude.next(session) {}

claude.send(session, "What did I ask you to remember?")
for message in claude.next(session) {}
```

## API

| Procedure | What it does |
|---|---|
| `ask(prompt, opts)` | Runs one prompt and returns the final text. |
| `query(prompt, opts)` | `open` + `send`. |
| `open(opts)` | Starts Claude Code. |
| `send(session, prompt)` | Starts a turn. |
| `next(session)` | Iterator over the turn's messages. Ends after the `Result`. |
| `interrupt`, `set_model`, `set_permission_mode` | Control a running session. Safe from another thread. |
| `cancel(session)` | Gives up on a stuck session: `next` returns with `.Cancelled`. Safe from another thread. |
| `close(session)` | Stops Claude Code and frees everything. |
| `stderr(session)` | The tail of Claude Code's stderr, for error reports. |

Messages are a union: `System`, `Assistant`, `User`, `Result`, `Stream_Event`, `Other`. Content blocks are `Text`, `Thinking`, `Tool_Use`, `Tool_Result` and `Other_Block`. Free-form JSON comes as text: tool inputs, `Result.structured_output`, and `raw` (the whole line, for fields the package doesn't model). Read it into your own struct with `json.unmarshal_string`.

See `Options` in [claude/options.odin](claude/options.odin) for every option.

**Memory:** a turn's messages live in an arena that the next `send` or `close` frees. Clone anything you want to keep longer. `open` copies `tools` and `hooks`, so only `user_data` has to outlive the session.

**Errors:** when `next` stops early, `session.err` says why, and the session is done: `close` it. `open` gives up after `start_timeout` (60 seconds by default). Set `idle_timeout` to bound a turn, or call `cancel` from another thread.

**Claude Code versions:** there is no pin. Any recent `claude` works: unknown messages and messages of an unexpected shape come through as `Other`, unknown fields stay in `raw`, and output that breaks the protocol ends the turn with an error instead of hanging. `session.cli_version` tells you which version is running. Last tested with 2.1.337.

**Environment:** Claude Code inherits yours, and `env` adds to it or overrides it. With `clean_env = true` it gets only `env`, so pass what it needs, such as `HOME`, `PATH` and any auth variables.

**Signals:** `open` makes the whole process ignore `SIGPIPE`, so writing to an exited `claude` is an error instead of a crash.

**Settings:** by default no settings files are loaded, so your own permission rules, hooks and CLAUDE.md files don't change what a session does. Set `setting_sources = {.User, .Project}` to load them.

## Permissions, hooks and tools

Callbacks run on the thread that calls `next`. Each one gets `Options.user_data`. Anything they allocate with `context.allocator` is freed with the turn.

```odin
opts := claude.Options {
	can_use_tool = proc(req: claude.Permission_Request, user_data: rawptr) -> claude.Permission {
		if req.tool_name == "Bash" do return claude.deny("No shell.")
		return claude.allow()
	},
	hooks = {
		{event = .User_Prompt_Submit, callback = proc(input: claude.Hook_Input, user_data: rawptr) -> claude.Hook_Output {
			return {additional_context = "Answer in Spanish."}
		}},
	},
	tools = {
		{
			name         = "lookup_vault",
			description  = "Returns the code of a vault.",
			input_schema = `{"type":"object","properties":{"vault":{"type":"string"}},"required":["vault"]}`,
			handler      = lookup_vault,
		},
	},
}

Vault_Args :: struct {
	vault: string,
}

lookup_vault :: proc(input: string, user_data: rawptr) -> claude.Tool_Output {
	args: Vault_Args
	if json.unmarshal_string(input, &args) != nil do return {text = "Bad input.", is_error = true}

	return {text = "7391"}
}
```

Tools are served to Claude Code as an in-process MCP server called `odin`. They are allowed automatically.

## Examples

```sh
odin run examples/hello
odin run examples/chat        # streaming REPL, /model to switch
odin run examples/fetch_tool  # an Odin tool that fetches URLs with libcurl
```

## Tests

```sh
odin test claude      # unit tests, no network, needs nu
odin test tests/e2e   # runs the real claude with Haiku, costs a few cents
```

The end-to-end tests check the protocol strictly. Checks that depend on what the model says get up to three tries.

## License

MIT. See [LICENSE](LICENSE).

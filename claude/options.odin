package claude

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Everything is optional. Zero values leave Claude Code's defaults alone.
Options :: struct {
	model:                string,
	fallback_model:       string,
	// Replaces Claude Code's system prompt.
	system_prompt:        string,
	// Added to the end of the system prompt.
	append_system_prompt: string,
	// "low", "medium", "high", ...
	effort:               string,
	// Built-in tools available at all. nil keeps the default set, an empty slice removes them all.
	builtin_tools:        Maybe([]string),
	// Tools that run without asking, e.g. "Read", "Bash(git log:*)".
	allowed_tools:        []string,
	disallowed_tools:     []string,
	permission_mode:      Permission_Mode,
	// Called when a tool needs permission. Without it, tools that need permission are denied.
	can_use_tool:         Can_Use_Tool_Proc,
	hooks:                []Hook,
	// Odin procedures Claude can call, served as the "odin" MCP server.
	// They are allowed automatically and appear to Claude as "mcp__odin__<name>".
	tools:                []Tool,
	// Passed to every callback.
	user_data:            rawptr,
	// MCP server configs: JSON strings like `{"mcpServers": {...}}` or file paths.
	mcp_configs:          []string,
	// Ignore MCP servers configured anywhere else.
	strict_mcp_config:    bool,
	// Which settings files to load. Empty loads none, so your own settings,
	// CLAUDE.md files and hooks don't leak into the session.
	setting_sources:      Setting_Sources,
	// Settings file path or JSON string.
	settings:             string,
	// Resume a session by ID.
	resume:               string,
	// Continue the most recent session in `cwd`.
	continue_session:     bool,
	// With `resume`, start a new session ID instead of appending to the old one.
	fork_session:         bool,
	// Use this UUID as the session ID.
	session_id:           string,
	// Don't save the session to disk.
	no_persistence:       bool,
	max_turns:            int,
	max_budget_usd:       f64,
	// A JSON Schema. The final answer is then in Result.structured_output.
	output_schema:        string,
	// Yield Stream_Event messages while text is generated.
	partial_messages:     bool,
	add_dirs:             []string,
	cwd:                  string,
	// "KEY=VALUE" entries added to the inherited environment, replacing variables of the same name.
	env:                  []string,
	// Don't inherit our environment: claude gets only `env`. Pass what it needs,
	// such as HOME, PATH and any auth variables.
	clean_env:            bool,
	// Path to the claude binary. Defaults to "claude" on PATH.
	claude_path:          string,
	// Show claude's stderr in ours instead of capturing it.
	debug_stderr:         bool,
	extra_args:           []string,
	// How long `open` waits for Claude Code to answer. 0 means 60 seconds.
	start_timeout:        time.Duration,
	// Longest wait for the next line during a turn. 0 means no limit.
	// A long tool run can be silent, so set it above your slowest tool.
	idle_timeout:         time.Duration,
}

Permission_Mode :: enum {
	Default,
	Accept_Edits,
	Plan,
	Bypass_Permissions,
	Dont_Ask,
	Auto,
}

@(private)
permission_mode_names := [Permission_Mode]string {
	.Default            = "default",
	.Accept_Edits       = "acceptEdits",
	.Plan               = "plan",
	.Bypass_Permissions = "bypassPermissions",
	.Dont_Ask           = "dontAsk",
	.Auto               = "auto",
}

Setting_Source :: enum {
	User,
	Project,
	Local,
}
Setting_Sources :: bit_set[Setting_Source]

TOOLS_SERVER :: "odin"

@(private)
build_args :: proc(opts: Options, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator

	flag :: proc(args: ^[dynamic]string, name, value: string) {
		if value != "" do append(args, name, value)
	}

	args: [dynamic]string

	claude_path := "claude"
	if opts.claude_path != "" do claude_path = opts.claude_path
	append(&args, claude_path)
	append(
		&args,
		"-p",
		"--input-format",
		"stream-json",
		"--output-format",
		"stream-json",
		"--verbose",
	)

	flag(&args, "--model", opts.model)
	flag(&args, "--fallback-model", opts.fallback_model)
	flag(&args, "--system-prompt", opts.system_prompt)
	flag(&args, "--append-system-prompt", opts.append_system_prompt)
	flag(&args, "--effort", opts.effort)

	if builtin_tools, ok := opts.builtin_tools.?; ok {
		append(&args, "--tools", strings.join(builtin_tools, ","))
	}

	allowed: [dynamic]string
	append(&allowed, ..opts.allowed_tools)
	for tool in opts.tools {
		append(&allowed, fmt.aprintf("mcp__%s__%s", TOOLS_SERVER, tool.name))
	}
	if len(allowed) > 0 {
		append(&args, "--allowedTools", strings.join(allowed[:], ","))
	}
	if len(opts.disallowed_tools) > 0 {
		append(&args, "--disallowedTools", strings.join(opts.disallowed_tools, ","))
	}

	if opts.permission_mode != .Default {
		append(&args, "--permission-mode", permission_mode_names[opts.permission_mode])
	}
	if opts.can_use_tool != nil {
		append(&args, "--permission-prompt-tool", "stdio")
	}

	for config in opts.mcp_configs {
		append(&args, "--mcp-config", config)
	}
	if len(opts.tools) > 0 {
		tools_config := fmt.aprintf(
			`{{"mcpServers":{{"%s":{{"type":"sdk","name":"%s"}}}}}}`,
			TOOLS_SERVER,
			TOOLS_SERVER,
		)
		append(&args, "--mcp-config", tools_config)
	}
	if opts.strict_mcp_config do append(&args, "--strict-mcp-config")

	sources: [dynamic]string
	if .User in opts.setting_sources do append(&sources, "user")
	if .Project in opts.setting_sources do append(&sources, "project")
	if .Local in opts.setting_sources do append(&sources, "local")
	append(&args, "--setting-sources", strings.join(sources[:], ","))
	flag(&args, "--settings", opts.settings)

	flag(&args, "--resume", opts.resume)
	if opts.continue_session do append(&args, "--continue")
	if opts.fork_session do append(&args, "--fork-session")
	flag(&args, "--session-id", opts.session_id)
	if opts.no_persistence do append(&args, "--no-session-persistence")

	if opts.max_turns > 0 {
		append(&args, "--max-turns", fmt.aprint(opts.max_turns))
	}
	if opts.max_budget_usd > 0 {
		append(&args, "--max-budget-usd", fmt.aprint(opts.max_budget_usd))
	}
	flag(&args, "--json-schema", opts.output_schema)
	if opts.partial_messages do append(&args, "--include-partial-messages")

	for dir in opts.add_dirs {
		append(&args, "--add-dir", dir)
	}
	append(&args, ..opts.extra_args)

	return args[:]
}

// nil means "inherit unchanged", so a clean environment is never nil, even when empty.
@(private)
build_env :: proc(opts: Options, allocator := context.temp_allocator) -> []string {
	if len(opts.env) == 0 && !opts.clean_env do return nil

	inherited: []string
	if !opts.clean_env do inherited, _ = os.environ(allocator)

	// The extra slot keeps the slice from being nil when there are no entries.
	env := make([dynamic]string, 0, len(inherited) + len(opts.env) + 1, allocator)
	// A repeated name would leave the child with the first value, the inherited one.
	for entry in inherited {
		if !env_has_name(opts.env, env_name(entry)) do append(&env, entry)
	}
	append(&env, ..opts.env)

	return env[:]
}

@(private)
env_name :: proc(entry: string) -> string {
	name := entry
	if equals_idx := strings.index_byte(entry, '='); equals_idx >= 0 do name = entry[:equals_idx]
	return name
}

@(private)
env_has_name :: proc(entries: []string, name: string) -> bool {
	for entry in entries {
		if env_name(entry) == name do return true
	}
	return false
}

// Checks that every tool schema is a JSON object before starting.
@(private)
check_tools :: proc(tools: []Tool) -> Error {
	for tool in tools {
		if tool.input_schema == "" do continue

		schema, parse_err := json.parse_string(
			tool.input_schema,
			allocator = context.temp_allocator,
		)
		if parse_err != nil do return .Bad_Tool_Schema

		_, is_object := schema.(json.Object)
		if !is_object do return .Bad_Tool_Schema
	}

	return nil
}

@(private)
clone_tools :: proc(tools: []Tool, allocator: mem.Allocator) -> []Tool {
	cloned := slice.clone(tools, allocator)
	for &tool in cloned {
		tool.name = strings.clone(tool.name, allocator)
		tool.description = strings.clone(tool.description, allocator)
		tool.input_schema = strings.clone(tool.input_schema, allocator)
	}
	return cloned
}

@(private)
delete_tools :: proc(tools: []Tool, allocator: mem.Allocator) {
	for tool in tools {
		delete(tool.name, allocator)
		delete(tool.description, allocator)
		delete(tool.input_schema, allocator)
	}
	delete(tools, allocator)
}

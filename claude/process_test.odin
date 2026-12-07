package claude

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
FAKE_CLAUDE :: #directory + "../testdata/fake_claude.nu"

@(test)
test_messages_survive_across_turns :: proc(t: ^testing.T) {
	session, open_err := open({claude_path = FAKE_CLAUDE, start_timeout = 20 * time.Second})
	if !testing.expect_value(t, open_err, Error.None) do return
	defer close(session)

	for turn in 1 ..= 3 {
		testing.expect_value(t, send(session, "hi"), Error.None)

		intact_count := 0
		for message in next(session) {
			assistant := message.(Assistant) or_continue
			prefix := fmt.tprintf("turn%d-msg%d-", turn, intact_count)
			if strings.has_prefix(text(assistant), prefix) do intact_count += 1
		}

		testing.expect_value(t, intact_count, 20)
		testing.expect_value(t, session.err, Error.None)
	}

	testing.expect(t, strings.contains(stderr(session), "fake claude stderr"))
}

@(test)
test_close_with_stderr_held_open :: proc(t: ^testing.T) {
	session, open_err := open(
		{claude_path = FAKE_CLAUDE, env = {"FAKE_MODE=orphan"}, start_timeout = 20 * time.Second},
	)
	if !testing.expect_value(t, open_err, Error.None) do return

	start := time.tick_now()
	close(session)
	testing.expect(t, time.tick_since(start) < 3 * time.Second)
}

@(test)
test_env_replaces_inherited :: proc(t: ^testing.T) {
	env := build_env({env = {"PATH=/override"}})

	path_count := 0
	for entry in env {
		if strings.has_prefix(entry, "PATH=") do path_count += 1
	}

	testing.expect_value(t, path_count, 1)
	testing.expect(t, slice.contains(env, "PATH=/override"))
}

@(test)
test_clean_env_inherits_nothing :: proc(t: ^testing.T) {
	env := build_env({clean_env = true, env = {"FOO=1"}})
	testing.expect(t, slice.equal(env, []string{"FOO=1"}))

	empty := build_env({clean_env = true})
	testing.expect(t, empty != nil)
	testing.expect_value(t, len(empty), 0)
}

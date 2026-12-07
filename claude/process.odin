package claude

import "core:c"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private)
STDERR_KEEP :: 16 * 1024

@(private)
READ_CHUNK :: 64 * 1024

@(private)
STDERR_CHUNK :: 4 * 1024

// How often a waiting read checks for `cancel` or `close`.
@(private)
POLL_SLICE :: 100 * time.Millisecond

// How long `close` keeps reading stderr that is still arriving.
@(private)
STDERR_DRAIN :: 100 * time.Millisecond

@(private)
Read_Status :: enum {
	Ok,
	Closed,
	Timed_Out,
	Cancelled,
}

// Pipes get close-on-exec only after they are created, so a fork on another
// thread in between would leak them into the wrong child.
@(private)
spawn_mu: sync.Mutex

@(private)
Process :: struct {
	handle:        os.Process,
	stdin:         ^os.File,
	stdout:        ^os.File,
	stderr:        ^os.File,
	stderr_thread: ^thread.Thread,
	stderr_mu:     sync.Mutex,
	stderr_tail:   [dynamic]byte,
	stderr_stop:   bool,
	write_mu:      sync.Mutex,
	read_buffer:   [dynamic]byte,
	read_start:    int,
}

@(private)
process_spawn :: proc(
	process: ^Process,
	command: []string,
	cwd: string,
	env: []string,
	pass_stderr: bool,
	allocator: mem.Allocator,
) -> Error {
	// Writing to a pipe after claude exits would otherwise kill us with SIGPIPE.
	when ODIN_OS != .Windows {
		posix.sigignore(.SIGPIPE)
	}

	sync.guard(&spawn_mu)

	stdin_read, stdin_write, stdin_err := os.pipe()
	if stdin_err != nil do return .Start_Failed

	stdout_read, stdout_write, stdout_err := os.pipe()
	if stdout_err != nil {
		os.close(stdin_read)
		os.close(stdin_write)
		return .Start_Failed
	}

	stderr_read: ^os.File
	stderr_write := os.stderr
	if !pass_stderr {
		stderr_err: os.Error
		stderr_read, stderr_write, stderr_err = os.pipe()
		if stderr_err != nil {
			os.close(stdin_read)
			os.close(stdin_write)
			os.close(stdout_read)
			os.close(stdout_write)
			return .Start_Failed
		}
	}

	handle, start_err := os.process_start(
		{
			command = command,
			working_dir = cwd,
			env = env,
			stdin = stdin_read,
			stdout = stdout_write,
			stderr = stderr_write,
		},
	)

	// The child has its own copies of these ends now.
	os.close(stdin_read)
	os.close(stdout_write)
	if !pass_stderr do os.close(stderr_write)

	if start_err != nil {
		os.close(stdin_write)
		os.close(stdout_read)
		if stderr_read != nil do os.close(stderr_read)

		if start_err == .Not_Exist do return .Claude_Not_Found
		return .Start_Failed
	}

	process.handle = handle
	process.stdin = stdin_write
	process.stdout = stdout_read
	process.stderr = stderr_read
	// Set explicitly: reads happen while context.allocator is the turn arena.
	process.read_buffer = make([dynamic]byte, allocator)

	if stderr_read != nil {
		// Big enough that the stderr thread never allocates.
		process.stderr_tail = make([dynamic]byte, 0, 2 * STDERR_KEEP + STDERR_CHUNK, allocator)
		process.stderr_thread = thread.create_and_start_with_poly_data(
			process,
			drain_stderr,
			context,
		)
	}

	return nil
}

// Keeps the last STDERR_KEEP bytes or so of claude's stderr. Can't wait for EOF:
// processes that claude started may hold the pipe open after it exits.
@(private)
drain_stderr :: proc(process: ^Process) {
	buffer: [STDERR_CHUNK]byte
	stop_seen: Maybe(time.Tick)
	for {
		if stop_seen == nil && sync.atomic_load(&process.stderr_stop) {
			stop_seen = time.tick_now()
		}
		stopped_at, stopping := stop_seen.?
		if stopping && time.tick_since(stopped_at) > STDERR_DRAIN do return

		if !poll_readable(process.stderr, stopping ? 0 : POLL_SLICE) {
			if stopping do return
			continue
		}

		read_count, read_err := os.read(process.stderr, buffer[:])
		if read_count > 0 {
			sync.guard(&process.stderr_mu)
			append(&process.stderr_tail, ..buffer[:read_count])

			if len(process.stderr_tail) > 2 * STDERR_KEEP {
				drop_count := len(process.stderr_tail) - STDERR_KEEP
				copy(process.stderr_tail[:], process.stderr_tail[drop_count:])
				resize(&process.stderr_tail, STDERR_KEEP)
			}
		}

		if read_err != nil || read_count <= 0 do return
	}
}

// Whether a read won't block. Errors other than EINTR count, so the read reports them.
@(private)
poll_readable :: proc(file: ^os.File, wait: time.Duration) -> bool {
	fds := [1]posix.pollfd{{fd = posix.FD(os.fd(file)), events = {.IN}}}
	ready := posix.poll(&fds[0], 1, c.int(time.duration_milliseconds(wait)))

	return ready > 0 || (ready < 0 && posix.errno() != .EINTR)
}

// Returns the next line without its newline. The slice is valid until the next call.
// `timeout` (0 means none) limits the wait for a whole line.
@(private)
process_read_line :: proc(
	process: ^Process,
	timeout: time.Duration,
	cancelled: ^bool,
) -> (
	[]byte,
	Read_Status,
) {
	start := time.tick_now()
	for {
		unread := process.read_buffer[process.read_start:]
		if newline_idx, found := slice.linear_search(unread, '\n'); found {
			process.read_start += newline_idx + 1
			return unread[:newline_idx], .Ok
		}

		if process.read_start > 0 {
			kept_count := copy(process.read_buffer[:], unread)
			resize(&process.read_buffer, kept_count)
			process.read_start = 0
		}

		wait_status := wait_readable(process, start, timeout, cancelled)
		if wait_status != .Ok do return nil, wait_status

		old_len := len(process.read_buffer)
		resize(&process.read_buffer, old_len + READ_CHUNK)
		read_count, _ := os.read(process.stdout, process.read_buffer[old_len:])
		resize(&process.read_buffer, old_len + max(read_count, 0))

		if read_count <= 0 do return nil, .Closed
	}
}

// Waits in short slices so `cancel` from another thread is noticed.
@(private)
wait_readable :: proc(
	process: ^Process,
	start: time.Tick,
	timeout: time.Duration,
	cancelled: ^bool,
) -> Read_Status {
	for {
		if sync.atomic_load(cancelled) do return .Cancelled

		wait := POLL_SLICE
		if timeout > 0 {
			left := timeout - time.tick_since(start)
			if left <= 0 do return .Timed_Out
			wait = min(wait, left)
		}

		if poll_readable(process.stdout, max(wait, time.Millisecond)) do return .Ok
	}
}

@(private)
process_write :: proc(process: ^Process, data: []byte) -> Error {
	sync.guard(&process.write_mu)
	if process.stdin == nil do return .Closed

	written := 0
	for written < len(data) {
		write_count, write_err := os.write(process.stdin, data[written:])
		if write_err != nil || write_count <= 0 do return .Write_Failed

		written += write_count
	}

	return nil
}

@(private)
process_close_stdin :: proc(process: ^Process) {
	sync.guard(&process.write_mu)
	if process.stdin == nil do return

	os.close(process.stdin)
	process.stdin = nil
}

// Closes stdin and waits for claude to exit. Terminates it after `grace`, then kills it.
@(private)
process_close :: proc(process: ^Process, grace: time.Duration) {
	process_close_stdin(process)

	state, wait_err := os.process_wait(process.handle, grace)
	if wait_err != nil || !state.exited {
		_ = os.process_terminate(process.handle)

		terminated_state, terminate_wait_err := os.process_wait(process.handle, 2 * time.Second)
		if terminate_wait_err != nil || !terminated_state.exited {
			_ = os.process_kill(process.handle)
			_, _ = os.process_wait(process.handle)
		}
	}

	if process.stdout != nil do os.close(process.stdout)

	if process.stderr_thread != nil {
		sync.atomic_store(&process.stderr_stop, true)
		thread.join(process.stderr_thread)
		thread.destroy(process.stderr_thread)
	}
	if process.stderr != nil do os.close(process.stderr)

	delete(process.read_buffer)
	delete(process.stderr_tail)
}

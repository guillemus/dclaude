package main

import "base:runtime"
import "core:c"
import "core:strings"

// Just enough of libcurl for a GET, linked against the system library.
foreign import libcurl "system:curl"

CURLOPT_URL :: 10002
CURLOPT_USERAGENT :: 10018
CURLOPT_WRITEDATA :: 10001
CURLOPT_WRITEFUNCTION :: 20011
CURLOPT_FOLLOWLOCATION :: 52
CURLOPT_TIMEOUT :: 13
CURLINFO_RESPONSE_CODE :: 0x200002

@(default_calling_convention = "c")
foreign libcurl {
	curl_easy_init :: proc() -> rawptr ---
	curl_easy_cleanup :: proc(handle: rawptr) ---
	curl_easy_setopt :: proc(handle: rawptr, option: c.int, #c_vararg args: ..any) -> c.int ---
	curl_easy_perform :: proc(handle: rawptr) -> c.int ---
	curl_easy_getinfo :: proc(handle: rawptr, info: c.int, #c_vararg args: ..any) -> c.int ---
	curl_easy_strerror :: proc(code: c.int) -> cstring ---
}

// GETs `url` and returns the body. On failure the body is the error message.
http_get :: proc(
	url: string,
	allocator := context.allocator,
) -> (
	body: string,
	status: int,
	ok: bool,
) {
	handle := curl_easy_init()
	if handle == nil do return "curl_easy_init failed", 0, false

	defer curl_easy_cleanup(handle)

	Response :: struct {
		builder:      strings.Builder,
		odin_context: runtime.Context,
	}

	write_body :: proc "c" (data: [^]byte, size, count: c.size_t, user: rawptr) -> c.size_t {
		response := (^Response)(user)
		context = response.odin_context

		byte_count := int(size * count)
		append(&response.builder.buf, ..data[:byte_count])
		return c.size_t(byte_count)
	}

	response := Response {
		builder      = strings.builder_make(allocator),
		odin_context = context,
	}
	url_cstring := strings.clone_to_cstring(url, context.temp_allocator)

	curl_easy_setopt(handle, CURLOPT_URL, url_cstring)
	curl_easy_setopt(handle, CURLOPT_USERAGENT, cstring("dclaude-example/0.1"))
	curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, c.long(1))
	curl_easy_setopt(handle, CURLOPT_TIMEOUT, c.long(20))
	curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, write_body)
	curl_easy_setopt(handle, CURLOPT_WRITEDATA, &response)

	code := curl_easy_perform(handle)
	if code != 0 {
		strings.builder_destroy(&response.builder)
		message := strings.clone_from_cstring(curl_easy_strerror(code), allocator)
		return message, 0, false
	}

	response_code: c.long
	curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &response_code)

	return strings.to_string(response.builder), int(response_code), true
}

#+build linux, darwin

package poke

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sys/posix"

// Let write_line report a closed pipe even after a database commit.
@(init)
ignore_sigpipe :: proc "contextless" () {
	previous := posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	if rawptr(previous) == posix.SIG_ERR {
		context = runtime.default_context()
		fmt.eprintln("Error: Cannot configure broken pipe handling.")
		os.exit(1)
	}
}

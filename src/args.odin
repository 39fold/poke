package poke

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:unicode"

Options :: struct {
	db, org: string,
	help:    bool,
	args:    [dynamic]string,
}

parse_options :: proc(argv: []string) -> (options: Options, err: Error) {
	for i := 0; i < len(argv); i += 1 {
		arg := argv[i]
		// After the issue or task ID, all remaining words belong to the text.
		args := options.args[:]
		if len(args) == 3 && ((args[0] == "note" && args[1] == "set") ||
		   (args[0] == "task" && (args[1] == "add" || args[1] == "rename"))) {
			append(&options.args, ..argv[i:])
			return
		}
		key, sep, value := strings.partition(arg, "=")
		switch {
		case arg == "-h" || arg == "--help":
			options.help = true
		case arg == "--":
			append(&options.args, ..argv[i+1:])
			return
		case key == "--db" || key == "--org":
			if sep == "" {
				i += 1
				if i < len(argv) && !strings.has_prefix(argv[i], "-") {value = argv[i]}
			}
			if value == "" {return {}, fmt.aprintf("%s requires a value.", key)}
			if key == "--db" {options.db = value} else {options.org = value}
		case:
			append(&options.args, arg)
		}
	}
	return
}

env :: proc(key: string) -> string {
	return os.get_env(key, context.allocator)
}

default_path :: proc() -> (path: string, err: Error) {
	if override := env("POKE_DB_PATH"); override != "" {return override, nil}
	when ODIN_OS == .Windows {
		base := env("LOCALAPPDATA")
		if base == "" {base = env("USERPROFILE")}
		if base == "" {return "", "Unable to determine the local data directory."}
	} else {
		base := env("XDG_DATA_HOME")
		if !filepath.is_abs(base) {
			home := env("HOME")
			if !filepath.is_abs(home) {return "", "HOME must be an absolute path."}
			base, _ = filepath.join({home, ".local", "share"})
		}
	}
	path, _ = filepath.join({base, "poke", "poke.db"})
	return
}

decimal :: proc(s: string) -> (int, bool) {
	for c in s {
		if c < '0' || c > '9' {return 0, false}
	}
	return strconv.parse_int(s, 10)
}

positive_int :: proc(s, label: string) -> (value: int, err: Error) {
	value = decimal(s) or_else 0
	if value < 1 {return 0, fmt.aprintf("%s must be a positive integer.", label)}
	return
}

validate_org :: proc(org: string) -> Error {
	for c in org {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {
			return "Invalid organization name."
		}
	}
	return nil
}

valid_repository :: proc(s: string, allow_archive := false) -> bool {
	name_chars :: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"
	owner, _, repo := strings.partition(s, "/")
	if allow_archive {
		// Local archives append SQLite's hex(node_id) to the repository name.
		name, sep, suffix := strings.partition(repo, "@")
		if sep != "" && (suffix == "" || len(suffix)%2 != 0 ||
		   strings.trim(suffix, "0123456789abcdefABCDEF") != "") {return false}
		repo = name
	}
	return owner != "" && strings.trim(owner, name_chars) == "" &&
	       repo != "" && repo != "." && repo != ".." && strings.trim(repo, name_chars + ".") == ""
}

parse_reference :: proc(s: string) -> (repo: string, number: int, err: Error) {
	digits: string
	is_url := strings.has_prefix(s, "https://") || strings.has_prefix(s, "http://")
	if is_url {
		_, _, address := strings.partition(s, "://")
		host, _, path := strings.partition(address, "/")
		if i := strings.index_any(path, "?#"); i >= 0 {path = path[:i]}
		path = strings.trim_suffix(path, "/")
		parts, _ := strings.split_n(path, "/", 5)
		if strings.equal_fold(host, "github.com") && len(parts) == 4 && parts[2] == "issues" {
			repo = path[:len(parts[0])+1+len(parts[1])]
			digits = parts[3]
		}
	} else {
		repo, _, digits = strings.partition(s, "#")
	}
	number, err = positive_int(digits, "Issue number")
	if err != nil || !valid_repository(repo, allow_archive = !is_url) {
		return "", 0, fmt.aprintf("Invalid issue reference %q. Use owner/repo#123 or an issue URL.", s)
	}
	return
}

has_visible_text :: proc(s: string) -> bool {
	for c in s {
		if c != ' ' && unicode.is_print(c) {return true}
	}
	return false
}

EXTRA :: "Unexpected argument. Run poke help."
MISSING :: "Missing command argument. Run poke help."

Task_Action :: enum {add, done, reopen, rename, move, delete}

Command :: struct {
	kind: enum {Help, Sync, Issues, Next, Show, Note_Set, Note_Show, Task},
	db, org: string,
	list, all, stale: bool,
	repo: string,
	number: int,
	action: Task_Action,
	id, position: int,
	text: string,
}

parse_command :: proc(argv: []string) -> (cmd: Command, err: Error) {
	opts := parse_options(argv) or_return
	args := opts.args[:]
	cmd.db, cmd.org = opts.db, opts.org
	if opts.help {
		cmd.kind = .Help
		return
	}
	if len(args) == 0 {
		validate_org(cmd.org) or_return
		cmd.kind, cmd.list = .Sync, true
		return
	}
	if cmd.org != "" && args[0] != "sync" {
		return {}, "--org applies only to synchronization."
	}
	switch args[0] {
	case "help":
		if len(args) != 1 {return {}, EXTRA}
		cmd.kind = .Help
	case "sync":
		if len(args) != 1 {return {}, EXTRA}
		validate_org(cmd.org) or_return
		cmd.kind = .Sync
	case "issues":
		cmd.kind = .Issues
		for flag in args[1:] {
			switch flag {
			case "--all": cmd.all = true
			case "--stale": cmd.stale = true
			case: return {}, EXTRA
			}
		}
	case "next":
		if len(args) != 1 {return {}, EXTRA}
		cmd.kind = .Next
	case "show":
		if len(args) < 2 {return {}, MISSING}
		if len(args) > 2 {return {}, EXTRA}
		cmd.kind = .Show
		cmd.repo, cmd.number = parse_reference(args[1]) or_return
	case "note":
		if len(args) < 3 {return {}, MISSING}
		cmd.repo, cmd.number = parse_reference(args[2]) or_return
		switch args[1] {
		case "set":
			cmd.kind = .Note_Set
			cmd.text, _ = strings.join(args[3:], " ")
			if strings.trim_space(cmd.text) == "" {return {}, "Missing note."}
		case "show":
			if len(args) != 3 {return {}, EXTRA}
			cmd.kind = .Note_Show
		case:
			return {}, fmt.aprintf("Unknown note action %q. Run poke help.", args[1])
		}
	case "task":
		cmd.kind = .Task
		if len(args) < 3 {return {}, MISSING}
		action, ok := reflect.enum_from_name(Task_Action, args[1])
		if !ok {return {}, fmt.aprintf("Unknown task action %q. Run poke help.", args[1])}
		cmd.action = action
		if action != .add {cmd.id = positive_int(args[2], "task ID") or_return}
		switch action {
		case .add, .rename:
			if action == .add {cmd.repo, cmd.number = parse_reference(args[2]) or_return}
			title, _ := strings.join(args[3:], " ")
			cmd.text = strings.trim_space(title)
			if !has_visible_text(cmd.text) {return {}, "Task title must contain visible text."}
		case .move:
			if len(args) < 4 {return {}, MISSING}
			if len(args) > 4 {return {}, EXTRA}
			cmd.position = positive_int(args[3], "position") or_return
		case .done, .reopen, .delete:
			if len(args) != 3 {return {}, EXTRA}
		}
	case:
		// Preserve the original single-organization shorthand.
		if len(args) != 1 || args[0] == "" || strings.has_prefix(args[0], "-") {
			return {}, fmt.aprintf("Unknown command %q. Run poke help.", args[0])
		}
		validate_org(args[0]) or_return
		cmd.kind, cmd.org, cmd.list = .Sync, args[0], true
	}
	return
}

#+feature dynamic-literals

package poke

import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
references_and_options :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)

	for ref in ([]string{
		"octo/repo#42", "https://github.com/octo/repo/issues/42#issuecomment-1",
		"https://github.com/octo/repo/issues/42/?x=1#comment",
	}) {
		repo, number, err := parse_reference(ref)
		testing.expect(t, err == nil && repo == "octo/repo" && number == 42)
	}
	repository, id, url_err := parse_reference("https://github.com/octo/issues/issues/42?x=1")
	testing.expect(t, url_err == nil && repository == "octo/issues" && id == 42)
	repository, id, url_err = parse_reference("octo-org/.github_v2@4A6B#42")
	testing.expect(t, url_err == nil && repository == "octo-org/.github_v2@4A6B" && id == 42)
	testing.expect_value(t, display_repository(repository), repository)
	testing.expect_value(t, display_repository("octo/repo\x1b"), "[invalid repository]")
	for ref in ([]string{
		"a/b\x1b#1", "a\u0085/b#1", "a/b\u2028#1", "a/%2e%2e#1",
		"a/b@#1", "a/b@xyz#1", "a/b@A#1", "a/b@41@42#1", "a@41/b#1",
		"#42", "a/b#42x", "a/b#0", "a/b/c#2", "a/b#-1", "https://other.example/a/b/issues/1",
		"https://github.com/a/b/issues/42/../43", "https://github.com/a/b/issues/42/notes",
		"https://github.com/a/b/issues/42//", "https://github.com/a/b@41/issues/42",
		"https://github.com/a/../issues/42", "https://github.com/./b/issues/42",
	}) {
		_, _, err := parse_reference(ref)
		testing.expectf(t, err != nil, "Accepted %q", ref)
	}
	opts, err := parse_options({"sync", "--org=octo", "--db", "path"})
	testing.expect(t, err == nil && opts.db == "path" && opts.org == "octo" && len(opts.args) == 1)
	_, err = parse_options({"--db"})
	testing.expect(t, err != nil)
	_, err = parse_options({"issues", "--db", "--help"})
	testing.expect(t, err != nil)
	for action in ([]string{"add", "rename", "set"}) {
		command := action == "set" ? "note" : "task"
		opts, err = parse_options({command, action, "target", "Use", "--org", "test", "--db=x", "--help"})
		testing.expect(t, err == nil && len(opts.args) == 8 && !opts.help && opts.db == "" && opts.org == "")
		target := action == "rename" ? "1" : "octo/repo#42"
		cmd, parse_err := parse_command({command, action, target, "--", "--help"})
		testing.expect(t, parse_err == nil && cmd.text == "-- --help")
	}
	cmd, parse_err := parse_command({"note", "set", "--", "octo/repo#42", "--"})
	testing.expect(t, parse_err == nil && cmd.text == "--")
}

sample :: proc() -> Sync_Result {
	return {
		account = {"U", "octo"},
		complete = true,
		issues = {
			"A" = {
				node_id = "A", title = "First", repository = "octo/repo", number = 42,
				html_url = "https://github.com/octo/repo/issues/42", state = "open",
				updated_at = "2026", assignees = "[]",
			},
			"B" = {
				node_id = "B", title = "Second", repository = "other/repo", number = 5,
				html_url = "https://github.com/other/repo/issues/5", state = "open",
				updated_at = "2026", assignees = "[]",
			},
			"C" = {
				node_id = "C", title = "Closed", repository = "octo/repo", number = 6,
				html_url = "https://github.com/octo/repo/issues/6", state = "closed",
				updated_at = "2026", assignees = "[]",
			},
		},
	}
}

// Fixtures have no network fetch between reading the revision and committing.
apply_sync :: proc(db: DB, result: Sync_Result, org: string) -> Error {
	revision := sync_revision(db) or_return
	return commit_sync(db, result, org, revision)
}

@(test)
sqlite_text_and_identifiers :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	body :: "before\x00after ☃"
	testing.expect(t, set_note(db, "U", "A", body) == nil)
	testing.expect(t, execute(db, "UPDATE issues_cache SET url=? WHERE node_id='A'", "https://example.org/\n\x1b") == nil)
	issue, e := find_issue(db, "U", "Octo/Repo", 42)
	testing.expect(t, e == nil && issue.note == body)
	testing.expect_value(t, issue.url, "https://github.com/octo/repo/issues/42")

	// A malformed ID in an existing cache must never resolve to its prefix.
	testing.expect(t, execute(db, "UPDATE issues_cache SET node_id=? WHERE node_id='C'", "A\x00suffix") == nil)
	_, e = find_issue(db, "U", "octo/repo", 6)
	testing.expect(t, e != nil)
	testing.expect(t, execute(db, "INSERT INTO accounts VALUES (?, 'api.github.com', 'other', '2026')", "U\x00suffix") == nil)
	testing.expect(t, execute(db, "UPDATE sync_state SET account_node_id=? WHERE key='issues:active'", "U\x00suffix") == nil)
	_, e = last_account(db)
	testing.expect(t, e != nil)
}

@(test)
overlapping_sync :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, e := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, e == nil) {return}
	defer os.remove_all(dir)
	path, _ := filepath.join({dir, "poke.db"})
	db, err := open_db(path)
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	other, open_err := open_db(path)
	if !testing.expect(t, open_err == nil) {return}
	defer sqlite3_close(other)
	testing.expect(t, apply_sync(db, sample(), "") == nil)

	// Commit on another connection between the open and closed searches.
	context.user_ptr = &other
	get := proc(path, action: string) -> (res: Response, err: Error) {
		if path == "/user" {return fixture_get(path, action)}
		if strings.contains(path, "is:closed") {
			other := (^DB)(context.user_ptr)^
			if action == "sync" {
				apply_sync(other, sample(), "") or_return
			} else {
				set_note(other, "U", "A", "private") or_return
			}
			return fixture_get(path, action)
		}
		return {status = 200, body = `{"total_count":1,"incomplete_results":false,"items":[{
			"node_id":"A","number":42,"title":"Older","state":"open","updated_at":"2025",
			"assignees":[{"login":"octo"}],"html_url":"https://github.com/octo/repo/issues/42",
			"repository_url":"https://api.github.com/repos/octo/repo"}]}`}, nil
	}
	testing.expect(t, sync(db, {"sync", get}, "", false) != nil)
	revision, rev_err := sync_revision(db)
	testing.expect(t, rev_err == nil && revision == 2)
	a, lookup_err := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, lookup_err == nil && a.title == "First")
	b, b_err := find_issue(db, "U", "other/repo", 5)
	testing.expect(t, b_err == nil && !b.stale)

	testing.expect(t, sync(db, {"note", get}, "", false) == nil)
	a, lookup_err = find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, lookup_err == nil && a.note == "private")
}

@(test)
active_account_follows_successful_sync :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)

	// A legacy database has only UTC timestamps, with variable fractional precision.
	testing.expect(t, execute(db, `
		INSERT INTO accounts (node_id, host, login, synced_at) VALUES
		  ('U', 'api.github.com', 'octo', '2099-01-01T00:00:00.123Z'),
		  ('V', 'api.github.com', 'other', '2099-01-01T00:00:00.123456789Z')`) == nil)
	account, e := last_account(db)
	testing.expect(t, e == nil && account == "V")

	// A later sync wins even if the system clock moved backwards.
	data := sample()
	testing.expect(t, apply_sync(db, data, "") == nil)
	account, e = last_account(db)
	testing.expect(t, e == nil && account == "U")

	data.account = {"V", "other"}
	issue := data.issues["A"]
	issue.state = "invalid"
	data.issues["A"] = issue
	testing.expect(t, apply_sync(db, data, "") != nil)
	account, e = last_account(db)
	testing.expect(t, e == nil && account == "U")
	issue.state = "open"
	data.issues["A"] = issue
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, execute(db, "UPDATE accounts SET synced_at='2099-01-01T00:00:00Z' WHERE node_id='U'") == nil)
	account, e = last_account(db)
	testing.expect(t, e == nil && account == "V")
}

@(test)
sync_retains_annotations :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expectf(t, err == nil, "%v", err) {return}
	defer sqlite3_close(db)
	data := sample()
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, set_note(db, "U", "A", "private") == nil)
	for id in ([]string{"A", "B", "C"}) {
		_, add_err := add_task(db, "U", id, "work")
		testing.expect(t, add_err == nil)
	}
	empty := Sync_Result{account = data.account}
	testing.expect(t, apply_sync(db, empty, "") == nil)
	a, e := find_issue(db, "U", "Octo/Repo", 42)
	testing.expect(t, e == nil && !a.stale)

	empty.complete = true
	testing.expect(t, apply_sync(db, empty, "OCTO") == nil)
	a, e = find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, e == nil && a.stale && a.note == "private")
	testing.expect_value(t, a.url, data.issues["A"].html_url)
	stmt, query_err := query(db, NEXT_SQL, "U")
	if !testing.expect(t, query_err == nil) {return}
	defer sqlite3_finalize(stmt)
	found, step_err := step(db, stmt)
	testing.expect(t, step_err == nil && found && column(stmt, 2) == "other/repo")
	found, step_err = step(db, stmt)
	testing.expect(t, step_err == nil && !found)

	testing.expect(t, apply_sync(db, data, "") == nil)
	a, e = find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, e == nil && !a.stale && a.note == "private")
	testing.expect(t, set_task_completed(db, "different", 1, true) != nil)
	testing.expect(t, set_task_completed(db, "U", 1, true) == nil)

	bad := sample()
	invalid := bad.issues["A"]
	invalid.state = "invalid"
	bad.issues["A"] = invalid
	testing.expect(t, apply_sync(db, bad, "") != nil)
	a, e = find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, e == nil && !a.stale && a.note == "private")
}

@(test)
offline_commands :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, dir_err := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, dir_err == nil) {return}
	defer os.remove_all(dir)
	path, _ := filepath.join({dir, "nested", "poke.db"})
	db, err := open_db(path)
	if !testing.expectf(t, err == nil, "%v", err) {return}
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	sqlite3_close(db)
	when ODIN_OS != .Windows {
		parent, _ := os.split_path(path)
		folder, folder_err := os.stat(parent, context.allocator)
		file, file_err := os.stat(path, context.allocator)
		testing.expect(t, folder_err == nil && folder.mode == {.Read_User, .Write_User, .Execute_User})
		testing.expect(t, file_err == nil && file.mode == {.Read_User, .Write_User})
	}

	for args in ([][]string{
		{"note", "set", "octo/repo#42", "    O'Brien", "☃\n\tNext line\n"},
		{"task", "add", "octo/repo#42", "First"},
		{"task", "add", "octo/repo#42", "Second"},
		{"task", "add", "octo/repo#42", "Third"},
		{"task", "done", "1"}, {"task", "reopen", "1"},
		{"task", "rename", "2", "  Renamed  "}, {"task", "move", "3", "1"},
		{"task", "delete", "1"}, {"task", "move", "3", "999"},
	}) {
		e := run(args_with_db(path, args))
		testing.expectf(t, e == nil, "%v: %v", args, e)
	}
	db, err = open_db(path)
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	issue, e := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, e == nil && issue.note == "    O'Brien ☃\n\tNext line\n")
	for args in ([][]string{
		{"task", "delete", "2", "3"}, {"task", "done", "2", "3"},
		{"task", "reopen", "2", "3"}, {"task", "move", "2", "1", "3"},
		{"next", "extra"}, {"show", "octo/repo#42", "extra"}, {"issues", "--typo"},
	}) {
		testing.expectf(t, run(args_with_db(path, args)) != nil, "Accepted extra args %v", args)
	}
	stmt, q := query(db, "SELECT title, position FROM tasks ORDER BY position")
	if !testing.expect(t, q == nil) {return}
	defer sqlite3_finalize(stmt)
	for name, i in ([]string{"Renamed", "Third"}) {
		row, read_err := step(db, stmt)
		testing.expect(t, read_err == nil && row && column(stmt, 0) == name && integer(stmt, 1) == i+1)
	}
	row, read_err := step(db, stmt)
	testing.expect(t, read_err == nil && !row)
}

@(test)
reused_issue_reference :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	data := sample()
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, set_note(db, "U", "A", "private") == nil)
	_, err = add_task(db, "U", "A", "original task")
	testing.expect(t, err == nil)

	replacement := data.issues["A"]
	replacement.node_id = "D"
	delete_key(&data.issues, "A")
	data.complete = false
	replacement.state = "invalid"
	data.issues["D"] = replacement
	testing.expect(t, apply_sync(db, data, "") != nil)
	original, original_err := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, original_err == nil && original.id == "A" && !original.stale)
	replacement.state = "open"
	data.issues["D"] = replacement
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, apply_sync(db, data, "") == nil)
	current, e := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, e == nil && current.id == "D" && !current.stale && current.note == "")
	old, old_err := find_issue(db, "U", "octo/repo@41", 42)
	testing.expect(t, old_err == nil && old.id == "A" && old.stale && old.note == "private")
	testing.expect_value(t, old.url, "")
	testing.expect_value(t, current.url, replacement.html_url)
	stmt, q := query(db, NEXT_SQL, "U")
	if !testing.expect(t, q == nil) {return}
	defer sqlite3_finalize(stmt)
	found, read_err := step(db, stmt)
	testing.expect(t, read_err == nil && !found)
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	restored, restore_err := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, restore_err == nil && restored.id == "A" && restored.note == "private")
	testing.expect_value(t, restored.url, replacement.html_url)
	testing.expect(t, sqlite3_reset(stmt) == 0)
	found, read_err = step(db, stmt)
	testing.expect(t, read_err == nil && found && column(stmt, 1) == "original task")
}

args_with_db :: proc(path: string, args: []string) -> []string {
	argv := [dynamic]string{"--db", path}
	append(&argv, ..args)
	return argv[:]
}

@(test)
invalid_commands_leave_disk_untouched :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, e := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, e == nil) {return}
	defer os.remove_all(dir)
	parent, _ := filepath.join({dir, "missing"})
	path, _ := filepath.join({parent, "poke.db"})
	for args in ([][]string{
		{"task", "delete", "1", "2"}, {"task", "move", "1", "0"},
		{"task", "add", "octo/repo#42", "\x1b"}, {"task", "rename", "1", " \x07\t\u0085 "},
		{"task", "add", "octo/repo#42", "\u200b\u200d"}, {"task", "rename", "1", "\x01\u00a0\x02"},
		{"bogus", "command"}, {"note", "set", "octo/repo#42", " "},
		{"issues", "--org", "octo"}, {"show", "invalid"}, {"sync", "--org", "bad org"},
	}) {
		testing.expect(t, run(args_with_db(path, args)) != nil)
		testing.expectf(t, !os.exists(parent), "Created a directory for %v", args)
	}
}

@(test)
case_insensitive_issue_identity :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	data := sample()
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, set_note(db, "U", "A", "original") == nil)
	other := data.issues["A"]
	other.node_id = "D"
	other.repository = "Octo/Repo"
	data.issues["D"] = other
	testing.expect(t, apply_sync(db, data, "") != nil)
	original, e := find_issue(db, "U", "OCTO/REPO", 42)
	testing.expect(t, e == nil && original.id == "A" && original.note == "original")
	delete_key(&data.issues, "A")
	testing.expect(t, apply_sync(db, data, "") == nil)
	current, lookup_err := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, lookup_err == nil && current.id == "D" && current.note == "")
}

@(test)
printable_task_titles :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	for title in ([]string{"東京", "e\u0301", "☃", "42", "!", "one\ntwo"}) {
		cmd, err := parse_command({"task", "add", "octo/repo#42", title})
		testing.expectf(t, err == nil && cmd.text == title, "Rejected or changed %q", title)
	}
}

@(test)
single_line_titles :: proc(t: ^testing.T) {
	buf := strings.builder_make()
	defer strings.builder_destroy(&buf)
	for pair in ([][2]string{
		{"first\r\nsecond\tthird", "first second third"},
		{"a\x00b\x1bc\x7fd\u0085e", "a b c d e"},
		{"line\u2028break\u2029here", "line break here"},
		{"Café  東京", "Café  東京"},
		{"short", "short"},
	}) {
		title, err := display_title(&buf, pair[0])
		testing.expect(t, err == nil)
		testing.expect_value(t, title, pair[1])
	}
}

@(test)
checked_output :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, e := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, e == nil) {return}
	defer os.remove_all(dir)
	path, _ := filepath.join({dir, "output"})
	file, err := os.open(path, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if !testing.expect(t, err == nil) {return}
	before := arena.total_used
	testing.expect(t, write_line("%s", "100% ☃", file = file) == nil)
	testing.expect_value(t, arena.total_used, before)
	testing.expect(t, os.close(file) == nil)
	file, err = os.open(path, {.Read})
	if !testing.expect(t, err == nil) {return}
	defer os.close(file)
	testing.expect(t, write_line("unwritable", file = file) != nil)
	msg, ok := write_line("confirmation", file = file, saved = true).(string)
	testing.expect(t, ok && strings.contains(msg, "saved"))
	data, read_err := os.read_entire_file(path, context.allocator)
	testing.expect(t, read_err == nil && string(data) == "100% ☃\n")
}

@(test)
closed_output_pipe :: proc(t: ^testing.T) {
	reader, writer, err := os.pipe()
	if !testing.expect(t, err == nil) {return}
	defer os.close(writer)
	if !testing.expect(t, os.close(reader) == nil) {return}
	msg, ok := write_line("confirmation", file = writer, saved = true).(string)
	testing.expect(t, ok && strings.contains(msg, "saved"))
}

@(test)
reject_database_uri :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, e := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, e == nil) {return}
	defer os.remove_all(dir)
	uri := fmt.aprintf("file:%s.db", filepath.base(dir))
	if !testing.expect(t, !os.exists(uri)) {return}
	defer if os.exists(uri) {os.remove(uri)}
	db, err := open_db(uri)
	if db != nil {sqlite3_close(db)}
	testing.expect(t, db == nil && err != nil && !os.exists(uri))
}

@(test)
unrelated_database_untouched :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	dir, e := os.make_directory_temp(".", "poke-test-", context.allocator)
	if !testing.expect(t, e == nil) {return}
	defer os.remove_all(dir)
	path, _ := filepath.join({dir, "unrelated.db"})
	db: DB
	READWRITE_CREATE :: 2 | 4
	if !testing.expect(t, sqlite3_open_v2(strings.clone_to_cstring(path), &db, READWRITE_CREATE, nil) == 0) {return}
	testing.expect(t, execute(db, "CREATE TABLE unrelated (id INTEGER)") == nil)
	sqlite3_close(db)
	before, read_err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	other, err := open_db(path)
	if other != nil {sqlite3_close(other)}
	testing.expect(t, err != nil)
	after, after_err := os.read_entire_file(path, context.allocator)
	testing.expect(t, after_err == nil && string(before) == string(after))
}

@(test)
unsupported_database_versions :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	for pair in ([][2]int{{0x504F4B45, 7}, {0, 7}, {0, 1}, {0, -1}}) {
		db, err := open_db(":memory:")
		if !testing.expect(t, err == nil) {return}
		defer sqlite3_close(db)
		setup := fmt.caprintf("PRAGMA application_id = %d; PRAGMA user_version = %d;", pair[0], pair[1])
		if !testing.expect(t, sqlite3_exec(db, setup, nil, nil, nil) == 0) {return}
		testing.expectf(t, initialize_db(db) != nil, "Accepted database after %s", setup)
		stmt, e := query(db, "SELECT application_id, user_version FROM pragma_application_id, pragma_user_version")
		if !testing.expect(t, e == nil) {return}
		defer sqlite3_finalize(stmt)
		row, read_err := step(db, stmt)
		if !testing.expect(t, read_err == nil && row) {return}
		testing.expect_value(t, integer(stmt, 0), pair[0])
		testing.expect_value(t, integer(stmt, 1), pair[1])
	}
}

@(test)
incompatible_legacy_schema :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	for change in ([]cstring{
		`ALTER TABLE accounts RENAME COLUMN host TO "host,login";
		 ALTER TABLE accounts DROP COLUMN login;`,
		`ALTER TABLE accounts RENAME COLUMN login TO username;`,
		`ALTER TABLE accounts ADD COLUMN extra TEXT AS (login);`,
		`CREATE TABLE extra (id INTEGER);`,
		`DROP TABLE notes;
		 CREATE TABLE notes (account_node_id TEXT, issue_node_id TEXT, body INTEGER NOT NULL,
		                     created_at TEXT, updated_at TEXT,
		                     PRIMARY KEY (account_node_id, issue_node_id)) STRICT;`,
		`DROP TABLE tasks;
		 CREATE TABLE tasks (id INTEGER PRIMARY KEY, account_node_id TEXT, issue_node_id TEXT,
		                     title TEXT, completed INTEGER, position TEXT, created_at TEXT, updated_at TEXT) STRICT;`,
		`DROP TABLE notes;
		 CREATE TABLE notes (account_node_id TEXT, issue_node_id TEXT, body TEXT,
		                     created_at TEXT, updated_at TEXT);`,
		`DROP TABLE sync_state;
		 CREATE TABLE sync_state (account_node_id TEXT, key TEXT, value TEXT, updated_at TEXT,
		                          PRIMARY KEY (key, account_node_id));`,
		`DROP TABLE tasks;
		 CREATE TABLE tasks (id INT PRIMARY KEY, account_node_id, issue_node_id, title,
		                     completed, position, created_at, updated_at);`,
		`DROP TABLE tasks;
		 CREATE TABLE tasks (id INTEGER PRIMARY KEY DESC, account_node_id, issue_node_id, title,
		                     completed, position, created_at, updated_at);`,
		`DROP TABLE tasks;
		 CREATE TABLE tasks (id INTEGER PRIMARY KEY, account_node_id, issue_node_id, title,
		                     completed, position, created_at, updated_at) WITHOUT ROWID;`,
	}) {
		db, err := open_db(":memory:")
		if !testing.expect(t, err == nil) {return}
		defer sqlite3_close(db)
		testing.expect(t, execute(db, "PRAGMA application_id = 0") == nil)
		testing.expect(t, execute(db, "PRAGMA user_version = 0") == nil)
		if !testing.expect(t, sqlite3_exec(db, change, nil, nil, nil) == 0) {return}
		testing.expectf(t, initialize_db(db) != nil, "Accepted schema after %s", change)
		stmt, e := query(db, "PRAGMA application_id")
		if !testing.expect(t, e == nil) {return}
		defer sqlite3_finalize(stmt)
		row, read_err := step(db, stmt)
		testing.expect(t, read_err == nil && row && integer(stmt, 0) == 0)
	}
}

@(test)
bounded_lock_wait :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)
	stmt, e := query(db, "PRAGMA busy_timeout")
	if !testing.expect(t, e == nil) {return}
	defer sqlite3_finalize(stmt)
	row, read_err := step(db, stmt)
	testing.expect(t, read_err == nil && row && integer(stmt, 0) == 2000)
}

@(test)
legacy_task_order :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	for tagged in ([]bool{false, true}) {
		db, err := open_db(":memory:")
		if !testing.expect(t, err == nil) {return}
		defer sqlite3_close(db)
		if !testing.expect(t, apply_sync(db, sample(), "") == nil) {return}
		if !tagged {testing.expect(t, execute(db, "PRAGMA application_id = 0") == nil)}
		if !testing.expect(t, sqlite3_exec(db, `
			PRAGMA user_version = 0;
			DROP TABLE tasks;
			CREATE TABLE tasks (
			  id INTEGER PRIMARY KEY, account_node_id TEXT, issue_node_id TEXT, title TEXT,
			  completed INTEGER NOT NULL DEFAULT 1, position INTEGER, created_at TEXT, updated_at TEXT
			) STRICT;
			INSERT INTO tasks VALUES
			  (1,'U','A','first',0,1,'',''), (2,'U','A','second',0,1,'',''),
			  (3,'U','A','done',1,9,'',''), (4,'U','B','other',0,1,'',''),
			  (5,'V','A','other account',0,1,'','');`, nil, nil, nil) == 0) {return}
		if !testing.expect(t, initialize_db(db) == nil) {return}
		target, move_err := reorder_task(db, "U", 2, position = 1)
		testing.expect(t, move_err == nil && target == 1)
		id, add_err := add_task(db, "U", "A", "new")
		testing.expect(t, add_err == nil && id == 6)
		stmt, query_err := query(db, "SELECT position, completed FROM tasks ORDER BY id")
		if !testing.expect(t, query_err == nil) {return}
		defer sqlite3_finalize(stmt)
		for position, i in ([]int{2, 1, 3, 1, 1, 4}) {
			found, read_err := step(db, stmt)
			if !testing.expect(t, read_err == nil && found) {return}
			testing.expect_value(t, integer(stmt, 0), position)
			testing.expect_value(t, integer(stmt, 1), int(i == 2))
		}
	}
}

@(test)
legacy_case_collisions_keep_both_notes :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	db, err := open_db(":memory:")
	if !testing.expect(t, err == nil) {return}
	defer sqlite3_close(db)

	// Simulate the previous schema without an application ID or unique NOCASE index.
	testing.expect(t, execute(db, "PRAGMA application_id = 0") == nil)
	testing.expect(t, execute(db, "PRAGMA user_version = 0") == nil)
	testing.expect(t, execute(db, "DROP INDEX issues_reference") == nil)
	data := sample()
	other := data.issues["A"]
	other.node_id, other.repository = "D", "Octo/Repo"
	data.issues["D"] = other
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, set_note(db, "U", "A", "first") == nil)
	testing.expect(t, set_note(db, "U", "D", "second") == nil)

	if !testing.expect(t, initialize_db(db) == nil) {return}
	_, ambiguous := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, ambiguous != nil)
	a, e := find_issue(db, "U", "octo/repo@41", 42)
	testing.expect(t, e == nil && a.stale && a.note == "first")
	d, lookup_err := find_issue(db, "U", "octo/repo@44", 42)
	testing.expect(t, lookup_err == nil && d.stale && d.note == "second")
	testing.expect(t, a.url == "" && d.url == "")
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	current, current_err := find_issue(db, "U", "Octo/Repo", 42)
	testing.expect(t, current_err == nil && !current.stale && current.note == "first")
}

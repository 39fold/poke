package poke

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:time"

Error :: union {string, GitHub_Error}

@(require_results)
write_line :: proc(format: string, args: ..any, file := os.stdout, saved := false) -> Error {
	// The command arena cannot free individual lines.
	heap := runtime.heap_allocator()
	line := fmt.aprintfln(format, ..args, allocator = heap)
	defer delete(line, heap)
	n, err := os.write_string(file, line)
	if err != nil || n != len(line) {
		if saved {return "Changes were saved, but writing the output failed."}
		return "Could not write the complete output."
	}
	return nil
}

main :: proc() {
	os.exit(entry(os.args[1:]))
}

entry :: proc(argv: []string) -> int {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	switch err in run(argv) {
	case nil:
		return 0
	case string:
		fmt.eprintf("Error: %s\n", err)
	case GitHub_Error:
		fmt.eprintf("Error: GitHub API error %d.", err.status)
		if err.retry_after > 0 {
			fmt.eprintf(" Retry in %d seconds.", err.retry_after/time.Second)
		}
		fmt.eprintln()
	}
	return 1
}

run :: proc(argv: []string) -> Error {
	cmd := parse_command(argv) or_return
	if cmd.kind == .Help {return write_line("%s", HELP)}
	client: Client
	if cmd.kind == .Sync {
		client = {token = env("GITHUB_TOKEN"), get = github_get}
		validate_token(client.token) or_return
	}
	if cmd.db == "" {cmd.db = default_path() or_return}
	db := open_db(cmd.db) or_return
	defer sqlite3_close(db)

	account: string
	if cmd.kind != .Sync {account = last_account(db) or_return}
	switch cmd.kind {
	case .Help: unreachable()
	case .Sync:
		return sync(db, client, cmd.org, cmd.list)
	case .Issues:
		return print_issues(db, account, cmd.all, cmd.stale)
	case .Next:
		return print_next(db, account)
	case .Show, .Note_Set, .Note_Show:
		issue := find_issue(db, account, cmd.repo, cmd.number) or_return
		if cmd.kind == .Show {return print_issue(db, account, issue)}
		if cmd.kind == .Note_Set {
			set_note(db, account, issue.id, cmd.text) or_return
			return write_line("Saved note for %s.", issue.reference, saved = true)
		}
		write_line("%s", issue.note == "" ? "No note saved." : issue.note) or_return
	case .Task:
		return handle_task(db, account, cmd)
	}
	return nil
}

sync :: proc(db: DB, client: Client, org: string, list: bool) -> Error {
	revision := sync_revision(db) or_return
	result := fetch_assigned(client, org) or_return
	commit_sync(db, result, org, revision) or_return
	suffix := org == "" ? "" : fmt.aprintf(" in %s", org)
	write_line("Synced %d assigned issues for @%s%s.", len(result.issues), result.account.login, suffix, saved = true) or_return
	if !result.complete {
		write_line("GitHub returned a partial result. Some assigned issues may be missing.",
		           file = os.stderr, saved = true) or_return
	}
	if list {return print_issues(db, result.account.node_id, false, false, org)}
	return nil
}

handle_task :: proc(db: DB, account: string, cmd: Command) -> Error {
	id := cmd.id
	switch cmd.action {
	case .add:
		issue := find_issue(db, account, cmd.repo, cmd.number) or_return
		id = add_task(db, account, issue.id, cmd.text) or_return
		write_line("Added task %d to %s.", id, issue.reference, saved = true) or_return
	case .done, .reopen:
		set_task_completed(db, account, id, cmd.action == .done) or_return
		write_line("%s task %d.", cmd.action == .done ? "Completed" : "Reopened", id, saved = true) or_return
	case .rename:
		rename_task(db, account, id, cmd.text) or_return
		write_line("Renamed task %d.", id, saved = true) or_return
	case .move:
		target := reorder_task(db, account, id, position = cmd.position) or_return
		write_line("Moved task %d to position %d.", id, target, saved = true) or_return
	case .delete:
		_ = reorder_task(db, account, id, remove = true) or_return
		write_line("Deleted task %d.", id, saved = true) or_return
	}
	return nil
}

HELP :: `Poke: a local action layer for assigned GitHub issues

Usage:
  poke                              Sync and list open assigned issues
  poke ORG                          Sync and list issues for one organization
  poke sync [--org ORG]            Refresh the local issue cache
  poke issues [--all] [--stale]    List cached issues
  poke show OWNER/REPO#NUMBER       Show an issue, note, and tasks
  poke next                         Show the first open task per issue
  poke task add ISSUE TITLE         Add a local task
  poke task done ID                 Complete a task
  poke task reopen ID               Reopen a task
  poke task rename ID TITLE         Rename a task
  poke task move ID POSITION        Reorder a task
  poke task delete ID               Delete a task
  poke note set ISSUE TEXT          Save or replace a private note
  poke note show ISSUE              Print a private note

Global options:
  --db PATH                         Override the SQLite database path
  --org ORG                         Limit GitHub synchronization to an organization
  -h, --help                        Show this help

Place options before the issue or task ID when supplying a title or note.
ISSUE may be OWNER/REPO#NUMBER or a GitHub issue URL.`

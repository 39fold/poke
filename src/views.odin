package poke

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode"

// Reuse one buffer per view. Keep stored titles and multiline notes intact.
display_title :: proc(buf: ^strings.Builder, title: string) -> (string, Error) {
	strings.builder_reset(buf)
	previous_control := false
	for c in title {
		control := unicode.is_control(c) || c == '\u2028' || c == '\u2029'
		if control && previous_control {continue}
		previous_control = control
		if _, err := strings.write_rune(buf, control ? ' ' : c); err != nil {
			return "", "Cannot format title."
		}
	}
	return strings.to_string(buf^), nil
}

// Older caches could contain control characters in repository names.
display_repository :: proc(repo: string) -> string {
	return valid_repository(repo, allow_archive = true) ? repo : "[invalid repository]"
}

print_issues :: proc(db: DB, account: string, all, stale: bool, org := "") -> Error {
	stmt := query(db, `
		SELECT i.repository, i.number, i.title, i.state, i.stale, n.body, count(t.id)
		FROM issues_cache i
		LEFT JOIN notes n ON n.account_node_id=i.account_node_id AND n.issue_node_id=i.node_id
		LEFT JOIN tasks t ON t.account_node_id=i.account_node_id AND t.issue_node_id=i.node_id
		  AND t.completed=0
		WHERE i.account_node_id=?1 AND (?2 OR i.state='open') AND (?3 OR i.stale=0)
		  AND (?4 IS NULL OR ?4='' OR substr(i.repository,1,instr(i.repository,'/')-1)=?4 COLLATE NOCASE)
		GROUP BY i.node_id ORDER BY i.stale, i.updated_at DESC`, account, int(all), int(stale), org,
	) or_return
	defer sqlite3_finalize(stmt)
	empty := true
	count_buf: [32]u8
	buf := strings.builder_make(allocator = runtime.heap_allocator())
	defer strings.builder_destroy(&buf)
	for step(db, stmt) or_return {
		empty = false
		title := display_title(&buf, column(stmt, 2)) or_return
		count := integer(stmt, 6)
		tasks := count > 0 ? fmt.bprintf(count_buf[:], " | %d next", count) : ""
		note := column(stmt, 5) != "" ? " | note" : ""
		status := integer(stmt, 4) != 0 ? " | stale" : ""
		write_line("%s#%d %s [%s%s%s%s]", display_repository(column(stmt, 0)), integer(stmt, 1),
		           title, column(stmt, 3), tasks, note, status) or_return
	}
	if empty {return write_line("No matching cached issues.")}
	return nil
}

print_issue :: proc(db: DB, account: string, issue: Cached_Issue) -> Error {
	buf := strings.builder_make(allocator = runtime.heap_allocator())
	defer strings.builder_destroy(&buf)
	title := display_title(&buf, issue.title) or_return
	write_line("%s %s", issue.reference, title) or_return
	url := issue.url == "" ? "" : fmt.tprintf(" | %s", issue.url)
	write_line("%s%s%s", issue.state, issue.stale ? " | stale" : "", url) or_return
	write_line("\nNote:\n%s\n\nTasks:", issue.note == "" ? "(none)" : issue.note) or_return
	stmt := query(db, `
		SELECT completed, id, title FROM tasks
		WHERE account_node_id=? AND issue_node_id=? ORDER BY position, id`,
		account, issue.id,
	) or_return
	defer sqlite3_finalize(stmt)
	empty := true
	for step(db, stmt) or_return {
		empty = false
		mark := integer(stmt, 0) != 0 ? "x" : " "
		task := display_title(&buf, column(stmt, 2)) or_return
		write_line("[%s] %d: %s", mark, integer(stmt, 1), task) or_return
	}
	if empty {return write_line("(none)")}
	return nil
}

NEXT_SQL :: `
	SELECT t.id, t.title, i.repository, i.number FROM issues_cache i
	JOIN tasks t ON t.id=(
	  SELECT id FROM tasks WHERE account_node_id=i.account_node_id
	    AND issue_node_id=i.node_id AND completed=0 ORDER BY position, id LIMIT 1
	)
	WHERE i.account_node_id=? AND i.stale=0 AND i.state='open'
	ORDER BY t.position, i.updated_at DESC`

print_next :: proc(db: DB, account: string) -> Error {
	stmt := query(db, NEXT_SQL, account) or_return
	defer sqlite3_finalize(stmt)
	empty := true
	buf := strings.builder_make(allocator = runtime.heap_allocator())
	defer strings.builder_destroy(&buf)
	for step(db, stmt) or_return {
		empty = false
		title := display_title(&buf, column(stmt, 1)) or_return
		repo := display_repository(column(stmt, 2))
		write_line("%d: %s (%s#%d)", integer(stmt, 0), title, repo, integer(stmt, 3)) or_return
	}
	if empty {return write_line("No open local tasks.")}
	return nil
}

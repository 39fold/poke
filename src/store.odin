package poke

import "core:fmt"
import "core:strings"
import "core:time"

// The active marker doubles as a database-wide revision. Older markers contain "1".
sync_revision :: proc(db: DB) -> (revision: int, err: Error) {
	stmt := query(db, "SELECT value FROM sync_state WHERE key='issues:active'") or_return
	defer sqlite3_finalize(stmt)
	if step(db, stmt) or_return {revision = integer(stmt, 0)}
	return
}

commit_sync :: proc(db: DB, result: Sync_Result, org: string, expected_revision: int) -> (err: Error) {
	now, _ := time.time_to_rfc3339(time.now())
	account := result.account.node_id
	execute(db, "BEGIN IMMEDIATE") or_return
	defer if err != nil {execute(db, "ROLLBACK")}

	// Check under the write lock before changing any cached issue or account.
	revision := sync_revision(db) or_return
	if revision != expected_revision {
		return "Another sync completed during this request. Repeat the command to refresh."
	}

	execute(db, `
		INSERT INTO accounts (node_id, host, login, synced_at)
		VALUES (?, 'api.github.com', ?, ?)
		ON CONFLICT(node_id) DO UPDATE SET host=excluded.host,
		  login=excluded.login, synced_at=excluded.synced_at`,
		account, result.account.login, now,
	) or_return

	if result.complete {
		if org == "" {
			execute(db, "UPDATE issues_cache SET stale=1 WHERE account_node_id=?", account) or_return
		} else {
			execute(db, `
				UPDATE issues_cache SET stale=1 WHERE account_node_id=?
				AND substr(repository, 1, instr(repository, '/')-1)=? COLLATE NOCASE`,
				account, org,
			) or_return
		}
	}
	// A repository can be recreated under the same name. Give displaced issues
	// a local reference that cannot collide with a GitHub repository name.
	archive := prepare(db, `
		UPDATE issues_cache SET stale=1, repository=repository || '@' || hex(node_id)
		WHERE account_node_id=? AND repository=? COLLATE NOCASE AND number=? AND node_id<>?`,
	) or_return
	defer sqlite3_finalize(archive)
	upsert := prepare(db, `
		INSERT INTO issues_cache (account_node_id, node_id, number, title, url,
		  repository, state, assignees, updated_at, last_seen_at, stale)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
		ON CONFLICT(account_node_id, node_id) DO UPDATE SET
		  number=excluded.number, title=excluded.title, url=excluded.url,
		  repository=excluded.repository, state=excluded.state, assignees=excluded.assignees,
		  updated_at=excluded.updated_at, last_seen_at=excluded.last_seen_at, stale=0`,
	) or_return
	defer sqlite3_finalize(upsert)

	// Free every reused reference before writing new rows, including swaps.
	for _, issue in result.issues {
		execute_prepared(db, archive, account, issue.repository, issue.number, issue.node_id) or_return
	}
	for _, issue in result.issues {
		execute_prepared(db, upsert,
			account, issue.node_id, issue.number, issue.title, issue.html_url,
			issue.repository, issue.state, issue.assignees, issue.updated_at, now,
		) or_return
	}
	// Switch the active account atomically with the cache update.
	execute(db, "DELETE FROM sync_state WHERE key='issues:active'") or_return
	execute(db, `
		INSERT INTO sync_state (account_node_id, key, value, updated_at)
		VALUES (?1, 'issues:last_sync', ?2, ?2), (?1, 'issues:active', ?3, ?2)
		ON CONFLICT(account_node_id, key) DO UPDATE SET
		  value=excluded.value, updated_at=excluded.updated_at`, account, now, revision+1,
	) or_return
	return execute(db, "COMMIT")
}

last_account :: proc(db: DB) -> (account: string, err: Error) {
	// Older databases have no active marker. Strip the UTC suffix so a shorter
	// fractional prefix sorts before its longer, later counterpart.
	stmt := query(db, `
		SELECT a.node_id FROM accounts a
		LEFT JOIN sync_state s ON s.account_node_id=a.node_id AND s.key='issues:active'
		ORDER BY s.key IS NOT NULL DESC, rtrim(a.synced_at, 'Z') DESC, a.node_id LIMIT 1`,
	) or_return
	defer sqlite3_finalize(stmt)
	found := step(db, stmt) or_return
	if !found {return "", "No synced account. Run poke sync first."}
	account = strings.clone(column(stmt, 0))
	if !valid_github_id(account) {return "", "Invalid cached account ID."}
	return
}

Cached_Issue :: struct {
	id, reference, title, url, state, note: string,
	stale: bool,
}

find_issue :: proc(db: DB, account, repo: string, number: int) -> (issue: Cached_Issue, err: Error) {
	stmt := query(db, `
		SELECT i.node_id, i.repository, i.title, i.state, i.stale, n.body
		FROM issues_cache i LEFT JOIN notes n
		  ON n.account_node_id=i.account_node_id AND n.issue_node_id=i.node_id
		WHERE i.account_node_id=? AND i.repository=? COLLATE NOCASE AND i.number=?`,
		account, repo, number,
	) or_return
	defer sqlite3_finalize(stmt)
	found := step(db, stmt) or_return
	if !found {
		return {}, fmt.aprintf("%s#%d is not in the local cache. Run poke sync first.", repo, number)
	}
	id := column(stmt, 0)
	if !valid_github_id(id) {return {}, "Invalid cached issue ID."}
	repository := column(stmt, 1)
	if number < 1 || !valid_repository(repository, allow_archive = true) {
		return {}, "Invalid cached issue reference."
	}
	issue = {
		id        = strings.clone(id),
		reference = fmt.aprintf("%s#%d", repository, number),
		title     = strings.clone(column(stmt, 2)),
		state     = strings.clone(column(stmt, 3)),
		stale     = integer(stmt, 4) != 0,
		note      = strings.clone(column(stmt, 5)),
	}
	// A local archive reference can share its former URL with a different issue.
	if !strings.contains(repository, "@") {issue.url = github_issue_url(repository, number)}
	return
}

set_note :: proc(db: DB, account, issue, body: string) -> Error {
	now, _ := time.time_to_rfc3339(time.now())
	return execute(db, `
		INSERT INTO notes (account_node_id, issue_node_id, body, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(account_node_id, issue_node_id) DO UPDATE SET
		  body=excluded.body, updated_at=excluded.updated_at`, account, issue, body, now, now,
	)
}

add_task :: proc(db: DB, account, issue, title: string) -> (id: int, err: Error) {
	now, _ := time.time_to_rfc3339(time.now())
	execute(db, `
		INSERT INTO tasks (account_node_id, issue_node_id, title, completed, position, created_at, updated_at)
		SELECT ?1, ?2, ?3, 0, coalesce(max(position), 0)+1, ?4, ?4
		FROM tasks WHERE account_node_id=?1 AND issue_node_id=?2`,
		account, issue, title, now,
	) or_return
	return int(sqlite3_last_insert_rowid(db)), nil
}

rename_task :: proc(db: DB, account: string, id: int, title: string) -> Error {
	now, _ := time.time_to_rfc3339(time.now())
	execute(db, "UPDATE tasks SET title=?, updated_at=? WHERE account_node_id=? AND id=?",
	        title, now, account, id) or_return
	if sqlite3_changes(db) == 0 {return fmt.aprintf("Task %d was not found.", id)}
	return nil
}

set_task_completed :: proc(db: DB, account: string, id: int, completed: bool) -> Error {
	now, _ := time.time_to_rfc3339(time.now())
	execute(db, "UPDATE tasks SET completed=?, updated_at=? WHERE account_node_id=? AND id=?",
	        int(completed), now, account, id) or_return
	if sqlite3_changes(db) == 0 {return fmt.aprintf("Task %d was not found.", id)}
	return nil
}

// A deletion closes the same gap as a move to the end of the list.
reorder_task :: proc(db: DB, account: string, id: int, position := 0, remove := false) -> (target: int, err: Error) {
	if !remove && position < 1 {return 0, "Invalid task position."}
	execute(db, "BEGIN IMMEDIATE") or_return
	defer if err != nil {execute(db, "ROLLBACK")}

	issue: string
	old, count: int
	{
		stmt := query(db, `
			SELECT issue_node_id, position, (SELECT count(*) FROM tasks
			  WHERE account_node_id=t.account_node_id AND issue_node_id=t.issue_node_id)
			FROM tasks t WHERE account_node_id=? AND id=?`, account, id,
		) or_return
		defer sqlite3_finalize(stmt)
		found := step(db, stmt) or_return
		if !found {return 0, fmt.aprintf("Task %d was not found.", id)}
		issue = strings.clone(column(stmt, 0))
		old, count = integer(stmt, 1), integer(stmt, 2)
	}
	target = remove ? count : min(position, count)
	if target != old {
		delta := target < old ? 1 : -1
		execute(db, `
			UPDATE tasks SET position=position+?
			WHERE account_node_id=? AND issue_node_id=? AND id<>? AND position BETWEEN ? AND ?`,
			delta, account, issue, id, min(old, target), max(old, target),
		) or_return
	}
	if remove {
		execute(db, "DELETE FROM tasks WHERE account_node_id=? AND id=?", account, id) or_return
	} else {
		execute(db, "UPDATE tasks SET position=? WHERE account_node_id=? AND id=?",
		        target, account, id) or_return
	}
	err = execute(db, "COMMIT")
	return
}

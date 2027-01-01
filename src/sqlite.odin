package poke

import "core:fmt"
import "core:os"
import "core:strings"

when ODIN_OS == .Windows {
	foreign import sqlite "system:sqlite3.lib"
} else {
	foreign import sqlite "system:sqlite3"
}

DB :: distinct rawptr
Statement :: distinct rawptr
Param :: union {string, int}

foreign sqlite {
	sqlite3_open_v2           :: proc(path: cstring, db: ^DB, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close             :: proc(db: DB) -> i32 ---
	sqlite3_busy_timeout      :: proc(db: DB, milliseconds: i32) -> i32 ---
	sqlite3_errmsg            :: proc(db: DB) -> cstring ---
	sqlite3_exec              :: proc(db: DB, sql: cstring, callback, data, message: rawptr) -> i32 ---
	sqlite3_prepare_v2        :: proc(db: DB, sql: cstring, size: i32, stmt: ^Statement, tail: ^cstring) -> i32 ---
	sqlite3_bind_text         :: proc(stmt: Statement, index: i32, text: rawptr, size: i32, destroy: rawptr) -> i32 ---
	sqlite3_bind_int64        :: proc(stmt: Statement, index: i32, value: i64) -> i32 ---
	sqlite3_reset             :: proc(stmt: Statement) -> i32 ---
	sqlite3_step              :: proc(stmt: Statement) -> i32 ---
	sqlite3_finalize          :: proc(stmt: Statement) -> i32 ---
	sqlite3_column_text       :: proc(stmt: Statement, col: i32) -> [^]u8 ---
	sqlite3_column_bytes      :: proc(stmt: Statement, col: i32) -> i32 ---
	sqlite3_column_int64      :: proc(stmt: Statement, col: i32) -> i64 ---
	sqlite3_last_insert_rowid :: proc(db: DB) -> i64 ---
	sqlite3_changes           :: proc(db: DB) -> i32 ---
}

db_error :: proc(db: DB) -> Error {
	return fmt.aprintf("SQLite error: %s", sqlite3_errmsg(db))
}

open_db :: proc(path: string) -> (db: DB, err: Error) {
	// SQLite can interpret file: as a URI while the OS treats it as a literal path.
	if strings.has_prefix(path, "file:") {
		return nil, "Use a database path instead of a file: URI."
	}
	dir, _ := os.split_path(path)
	if dir != "" {
		e := os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
		if e != nil && e != os.General_Error.Exist {
			return nil, fmt.aprintf("Cannot create data directory %q (%v).", dir, e)
		}
	}
	// Create exclusively with private permissions. SQLite must only open the file.
	if path != ":memory:" {
		file, e := os.open(path, {.Create, .Excl, .Write}, {.Read_User, .Write_User})
		if e == nil {
			if os.close(file) != nil {return nil, "Cannot close new database file."}
		} else if e != os.General_Error.Exist {
			return nil, fmt.aprintf("Cannot create database %q (%v).", path, e)
		}
	}
	SQLITE_OPEN_READWRITE :: 2
	if sqlite3_open_v2(strings.clone_to_cstring(path), &db, SQLITE_OPEN_READWRITE, nil) != 0 {
		err = db_error(db)
	} else {
		err = initialize_db(db)
	}
	if err != nil {
		sqlite3_close(db)
		db = nil
	}
	return
}

initialize_db :: proc(db: DB) -> Error {
	if sqlite3_busy_timeout(db, 2000) != 0 {return db_error(db)}
	// Check ownership before executing any persistent PRAGMA or DDL.
	id, pages, version: int
	{
		stmt := prepare(db, `
			SELECT application_id, page_count, user_version
			FROM pragma_application_id, pragma_page_count, pragma_user_version`) or_return
		defer sqlite3_finalize(stmt)
		found := step(db, stmt) or_return
		if !found {return "Cannot identify database."}
		id, pages, version = integer(stmt, 0), integer(stmt, 1), integer(stmt, 2)
	}
	execute(db, "PRAGMA foreign_keys = ON") or_return
	is_poke := id == 0x504F4B45 // POKE
	if id != 0 && !is_poke {return "Database belongs to another application."}
	if is_poke && version == 1 {return nil}
	// Only version zero can be a new database or a recognized legacy schema.
	if version != 0 {return "Unsupported Poke database version."}

	schema: cstring = SCHEMA
	if is_poke {
		schema = "BEGIN IMMEDIATE;" + TASK_ORDER_V1 + "COMMIT;"
	} else if pages != 0 {
		check_legacy_schema(db) or_return
	}
	if sqlite3_exec(db, schema, nil, nil, nil) != 0 {return db_error(db)}
	return nil
}

prepare :: proc(db: DB, sql: cstring) -> (stmt: Statement, err: Error) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != 0 {return nil, db_error(db)}
	return
}

bind :: proc(db: DB, stmt: Statement, args: ..Param) -> Error {
	for arg, i in args {
		rc: i32
		index := i32(i+1)
		switch v in arg {
		case int: rc = sqlite3_bind_int64(stmt, index, i64(v))
		case string:
			// SQLITE_TRANSIENT copies the bytes before returning.
			rc = sqlite3_bind_text(stmt, index, raw_data(v), i32(len(v)), rawptr(~uintptr(0)))
		case nil: unreachable()
		}
		if rc != 0 {return db_error(db)}
	}
	return nil
}

query :: proc(db: DB, sql: cstring, args: ..Param) -> (stmt: Statement, err: Error) {
	stmt = prepare(db, sql) or_return
	if err = bind(db, stmt, ..args); err != nil {
		sqlite3_finalize(stmt)
		return nil, err
	}
	return
}

step :: proc(db: DB, stmt: Statement) -> (row: bool, err: Error) {
	switch sqlite3_step(stmt) {
	case 100: return true, nil  // SQLITE_ROW
	case 101: return false, nil // SQLITE_DONE
	case: return false, db_error(db)
	}
}

execute :: proc(db: DB, sql: cstring, args: ..Param) -> Error {
	stmt := prepare(db, sql) or_return
	defer sqlite3_finalize(stmt)
	return execute_prepared(db, stmt, ..args)
}

// Rebind every parameter on each execution. Reset preserves the old bindings.
execute_prepared :: proc(db: DB, stmt: Statement, args: ..Param) -> Error {
	bind(db, stmt, ..args) or_return
	_ = step(db, stmt) or_return
	if sqlite3_reset(stmt) != 0 {return db_error(db)}
	return nil
}

column :: proc(stmt: Statement, i: i32) -> string {
	// Borrowed until the next step or finalize.
	text := sqlite3_column_text(stmt, i)
	if text == nil {return ""}
	return string(text[:sqlite3_column_bytes(stmt, i)])
}

integer :: proc(stmt: Statement, i: i32) -> int {
	return int(sqlite3_column_int64(stmt, i))
}

// Legacy tables have no application ID. Their first key_count columns form the primary key.
check_legacy_schema :: proc(db: DB) -> Error {
	unknown :: "Unrecognized database. Choose a Poke database."
	tables := [?]struct {name: string, key_count: int, columns: []string} {
		{"accounts", 1, {"node_id", "host", "login", "synced_at"}},
		{"issues_cache", 2, {"account_node_id", "node_id", "number", "title", "url", "repository",
		                     "state", "assignees", "updated_at", "last_seen_at", "stale"}},
		{"notes", 2, {"account_node_id", "issue_node_id", "body", "created_at", "updated_at"}},
		{"sync_state", 2, {"account_node_id", "key", "value", "updated_at"}},
		{"tasks", 1, {"id", "account_node_id", "issue_node_id", "title", "completed", "position",
		              "created_at", "updated_at"}},
	}
	stmt := query(db, `
		SELECT t.name, c.name, c.hidden, c.pk, c.type FROM main.sqlite_schema t
		LEFT JOIN pragma_table_xinfo(t.name, 'main') c
		WHERE t.type='table' AND t.name NOT GLOB 'sqlite_*'
		  -- tasks.id must alias the rowid returned by sqlite3_last_insert_rowid.
		  AND NOT EXISTS (SELECT 1 FROM pragma_index_list('tasks', 'main') WHERE origin='pk')
		ORDER BY t.name, c.cid`,
	) or_return
	defer sqlite3_finalize(stmt)
	for table in tables {
		for name, i in table.columns {
			found := step(db, stmt) or_return
			pk := i < table.key_count ? i+1 : 0
			kind := "TEXT"
			switch name {
			case "number", "stale", "id", "completed", "position": kind = "INTEGER"
			}
			if !found || column(stmt, 0) != table.name || column(stmt, 1) != name ||
			   integer(stmt, 2) != 0 || integer(stmt, 3) != pk || column(stmt, 4) != kind {
				return unknown
			}
		}
	}
	if step(db, stmt) or_return {return unknown}
	return nil
}

// Older writers could assign duplicate positions. Preserve the displayed order.
TASK_ORDER_V1 :: `
WITH ranked AS (
  SELECT id, row_number() OVER (
    PARTITION BY account_node_id, issue_node_id ORDER BY position, id
  ) AS new_position FROM tasks
)
UPDATE tasks SET position=ranked.new_position
FROM ranked WHERE tasks.id=ranked.id AND tasks.position IS NOT ranked.new_position;
PRAGMA user_version = 1;
`

SCHEMA :: `
PRAGMA journal_mode = WAL;
BEGIN IMMEDIATE;

CREATE TABLE IF NOT EXISTS accounts (
  node_id TEXT PRIMARY KEY,
  host TEXT NOT NULL,
  login TEXT NOT NULL,
  synced_at TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS issues_cache (
  account_node_id TEXT NOT NULL,
  node_id TEXT NOT NULL,
  number INTEGER NOT NULL,
  title TEXT NOT NULL,
  url TEXT NOT NULL,
  repository TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('open', 'closed')),
  assignees TEXT NOT NULL DEFAULT '[]',
  updated_at TEXT NOT NULL,
  last_seen_at TEXT NOT NULL,
  stale INTEGER NOT NULL DEFAULT 0 CHECK (stale IN (0, 1)),
  PRIMARY KEY (account_node_id, node_id),
  FOREIGN KEY (account_node_id) REFERENCES accounts(node_id)
) STRICT;

-- Legacy lookups could match multiple nodes differing only in repository case.
-- Preserve every ambiguous row under its own reference until GitHub resolves it.
UPDATE issues_cache SET stale=1, repository=repository || '@' || hex(node_id)
WHERE (account_node_id, repository COLLATE NOCASE, number) IN (
  SELECT account_node_id, repository, number FROM issues_cache
  GROUP BY account_node_id, repository COLLATE NOCASE, number HAVING count(*) > 1
);
DROP INDEX IF EXISTS issues_reference;
CREATE UNIQUE INDEX issues_reference
  ON issues_cache(account_node_id, repository COLLATE NOCASE, number);

CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  account_node_id TEXT NOT NULL,
  issue_node_id TEXT NOT NULL,
  title TEXT NOT NULL,
  completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1)),
  position INTEGER NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (account_node_id, issue_node_id)
    REFERENCES issues_cache(account_node_id, node_id)
    ON DELETE RESTRICT
) STRICT;

CREATE INDEX IF NOT EXISTS tasks_issue_position
  ON tasks(account_node_id, issue_node_id, position);

CREATE TABLE IF NOT EXISTS notes (
  account_node_id TEXT NOT NULL,
  issue_node_id TEXT NOT NULL,
  body TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (account_node_id, issue_node_id),
  FOREIGN KEY (account_node_id, issue_node_id)
    REFERENCES issues_cache(account_node_id, node_id)
    ON DELETE RESTRICT
) STRICT;

CREATE TABLE IF NOT EXISTS sync_state (
  account_node_id TEXT NOT NULL,
  key TEXT NOT NULL,
  value TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (account_node_id, key),
  FOREIGN KEY (account_node_id) REFERENCES accounts(node_id)
) STRICT;

PRAGMA application_id = 0x504F4B45;
` + TASK_ORDER_V1 + "COMMIT;"

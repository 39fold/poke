package poke

import "base:runtime"
import json "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:time"

GitHub_Error :: struct {
	status:      int,
	retry_after: time.Duration,
}

Account :: struct {
	node_id, login: string,
}

Issue :: struct {
	node_id, title, html_url, repository, state, updated_at, assignees: string,
	number: int,
}

// A coerced or overflowing count of zero would make a partial sync look complete.
Search_Count :: distinct Maybe(int)

@(init)
register_search_count :: proc "contextless" () {
	context = runtime.default_context()
	@(static) decoders: map[typeid]json.User_Unmarshaler
	decoders[Search_Count] = proc(p: ^json.Parser, dest: any) -> json.Unmarshal_Error {
		if p.curr_token.kind != .Integer {return .Invalid_Data}
		count, ok := decimal(p.curr_token.text)
		if !ok {return .Invalid_Data}
		(^Search_Count)(dest.data)^ = count
		json.advance_token(p)
		return nil
	}
	json.set_user_unmarshalers(&decoders)
}

Search_Page :: struct {
	total_count:        Search_Count,
	incomplete_results: Maybe(bool),
	items:              Maybe([]struct {
		node_id, title, html_url, repository_url, state, updated_at: string,
		number: int,
		assignees: []struct {login: string},
	}),
}

Sync_Result :: struct {
	account:  Account,
	issues:   map[string]Issue,
	complete: bool,
}

Client :: struct {
	token: string,
	get:   type_of(github_get),
}

secondary_limit :: proc(body: string) -> bool {
	detail: struct {message: string}
	if body == "" || json.unmarshal_string(body, &detail, .JSON) != nil {return false}
	return strings.contains(strings.to_lower(detail.message), "secondary rate limit")
}

request :: proc(client: Client, path: string, dest: ^$T) -> Error {
	for attempt in 0..<2 {
		response := client.get(path, client.token) or_return
		if response.status == 200 {
			if json.unmarshal_string(response.body, dest, .JSON, flags = {.Disallow_Integer_Wrap}) != nil {
				return "Invalid GitHub JSON response."
			}
			return nil
		}
		delay, retry := retry_delay(response)
		if !retry || attempt > 0 || delay > time.Minute {
			return GitHub_Error{status = response.status, retry_after = delay}
		}
		time.sleep(delay)
	}
	return "GitHub request failed."
}

validate_token :: proc(token: string) -> Error {
	if token == "" {
		return "GitHub authentication required. Set GITHUB_TOKEN to a personal access token."
	}
	if strings.contains_any(token, "\r\n") {return "Invalid GITHUB_TOKEN."}
	return nil
}

// GitHub IDs are opaque. Reject empty IDs, ASCII whitespace and control bytes.
valid_github_id :: proc(id: string) -> bool {
	for c in id {
		if c <= ' ' || c == '\x7f' {return false}
	}
	return id != ""
}

github_issue_url :: proc(repo: string, number: int) -> string {
	return fmt.aprintf("https://github.com/%s/issues/%d", repo, number)
}

fetch_assigned :: proc(client: Client, org: string) -> (result: Sync_Result, err: Error) {
	request(client, "/user", &result.account) or_return
	if !valid_github_id(result.account.node_id) || !valid_github_id(result.account.login) {
		return {}, "Invalid GitHub account."
	}

	result.complete = true
	result.issues = make(map[string]Issue)
	filter := org == "" ? "" : fmt.aprintf("+org:%s", org)
	for state in ([]string{"open", "closed"}) {
		before := len(result.issues)
		expected := -1
		received := 0
		for page in 1..=10 {
			path := fmt.aprintf(
				"/search/issues?q=is:issue+is:%s+assignee:@me+sort:updated-desc%s&per_page=100&page=%d",
				state, filter, page,
			)
			total, count, incomplete := fetch_page(client, path, org, state, &result) or_return
			if page == 1 {expected = total}
			received += count
			// A moving result set can skip issues even when the last count matches.
			if incomplete || total > 1000 || total != expected {result.complete = false}
			if received >= total || count == 0 {break}
		}
		// Duplicate IDs can hide missing issues even when the row count matches.
		if received != expected || len(result.issues)-before != expected {
			result.complete = false
		}
	}
	return
}

fetch_page :: proc(client: Client, path, org, state: string, result: ^Sync_Result) -> (
	total, count: int, incomplete: bool, err: Error,
) {
	// Keep only the fields we store. Discard response buffers and JSON after each page.
	parent := context.allocator
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)

	// Maybe distinguishes missing or null fields from a valid empty search.
	page: Search_Page
	if e := request(client, path, &page); e != nil {
		err = e
		if message, ok := e.(string); ok {err = strings.clone(message, parent)}
		return
	}
	if page.total_count == nil || page.incomplete_results == nil || page.items == nil {
		return 0, 0, false, "Invalid GitHub search result."
	}
	items := page.items.?
	total = page.total_count.?
	if total < len(items) {return 0, 0, false, "Invalid GitHub issue count."}
	for item in items {
		repo := strings.trim_prefix(item.repository_url, "https://api.github.com/repos/")
		if repo == item.repository_url || !valid_repository(repo) ||
		   !valid_github_id(item.node_id) || item.number < 1 || item.title == "" ||
		   item.updated_at == "" {
			return 0, 0, false, "Incomplete issue in GitHub response."
		}
		owner, _, _ := strings.partition(repo, "/")
		if org != "" && !strings.equal_fold(owner, org) {
			return 0, 0, false, "GitHub returned an issue outside the requested organization."
		}
		url := github_issue_url(repo, item.number)
		if !strings.equal_fold(item.html_url, url) {
			return 0, 0, false, "GitHub issue URL does not match its repository and number."
		}
		assigned := false
		logins := make([]string, len(item.assignees))
		for user, i in item.assignees {
			logins[i] = user.login
			if strings.equal_fold(user.login, result.account.login) {assigned = true}
		}
		if !assigned || item.state != state {
			return 0, 0, false, "GitHub issue does not match the requested assignee and state."
		}
		encoded, encode_err := json.marshal(logins)
		if encode_err != nil {return 0, 0, false, "Cannot encode assignees."}
		id := strings.clone(item.node_id, parent)
		issue := Issue{
			node_id    = id,
			number     = item.number,
			title      = strings.clone(item.title, parent),
			repository = strings.clone(repo, parent),
			html_url   = strings.clone(url, parent),
			state      = strings.clone(item.state, parent),
			updated_at = strings.clone(item.updated_at, parent),
			assignees  = strings.clone(string(encoded), parent),
		}
		if previous, ok := result.issues[id]; ok && previous != issue {
			return 0, 0, false, "Conflicting GitHub issue data. Retry sync."
		}
		result.issues[id] = issue
	}
	return total, len(items), page.incomplete_results.?, nil
}

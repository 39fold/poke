package poke

import "core:fmt"
import vmem "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
http_framing :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)

	for raw, i in ([]string{
		"Content-Length: 5\r\n\r\nhello",
		"transfer-encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n",
		"Transfer-Encoding: chunked\r\n\r\n+5\r\nhello\r\n0\r\n\r\n",
		"Transfer-Encoding: chunked\r\n\r\n5_\r\nhello\r\n0\r\n\r\n",
		"Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nBroken-Trailer\r\n\r\n",
		"Content-Length: 1\r\nContent-Length: 5\r\n\r\nhello",
		"Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
		"Content-Length: 10\r\n\r\nhello",
		"Transfer-Encoding: chunked\r\n\r\n3\r\nhe",
		"Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n",
	}) {
		reader: strings.Reader
		strings.reader_init(&reader, fmt.aprintf("HTTP/1.1 200 OK\r\n%s", raw))
		response, err := read_response(strings.reader_to_stream(&reader))
		if i >= 2 {
			testing.expect(t, err != nil)
		} else {
			testing.expect(t, err == nil)
			testing.expect_value(t, response.body, "hello")
		}
	}
}

@(test)
chunked_response_memory :: proc(t: ^testing.T) {
	chunk, _ := strings.repeat("a", 16*1024, context.temp_allocator)
	chunks, _ := strings.repeat(fmt.tprintf("4000\r\n%s\r\n", chunk), 128, context.temp_allocator)
	raw := fmt.tprintf("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n%s0\r\n\r\n", chunks)
	reader: strings.Reader
	strings.reader_init(&reader, raw)

	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	response, err := read_response(strings.reader_to_stream(&reader))
	testing.expect(t, err == nil && len(response.body) == 128*len(chunk))
	testing.expect(t, arena.total_used < 4*len(response.body))
}

fixture_get :: proc(path, token: string) -> (Response, Error) {
	if token == "denied" {return {status = 403}, nil}
	if path == "/user" {
		return {status = 200, body = `{"login":"octo","node_id":"U","extra":123}`}, nil
	}
	if token == "malformed" {return {status = 200, body = `{}`}, nil}
	if strings.contains(path, "is:closed") {
		return {status = 200, body = `{"total_count":0,"incomplete_results":false,"items":[]}`}, nil
	}
	if !strings.contains(path, "is:open+assignee:@me+sort:updated-desc+org:octo&per_page=100") {
		return {}, "Unexpected search query."
	}
	_, _, page_str := strings.partition(path, "&page=")
	page := strconv.parse_int(page_str) or_else 0
	total := token == "capped" ? 1001 : 101
	if page < 1 || page > 10 || (page-1)*100 >= total {return {}, "Unexpected page."}
	rows: [dynamic]string
	available := token == "extra" ? total+1 : total
	for row in (page-1)*100+1 ..= min(available, page*100) {
		n := token == "duplicate" && row == 101 ? 1 : row
		append(&rows, fmt.aprintf(`{{"node_id":"I%d","number":%d,"title":"Example",
			"repository_url":"https://api.github.com/repos/octo/repo","state":"open",
			"updated_at":"2026-01-01","html_url":"https://github.com/octo/repo/issues/%d",
			"assignees":[{{"login":"octo","id":1}]}`, n, n, n))
	}
	items, _ := strings.join(rows[:], ",")
	body := fmt.aprintf(`{{"total_count":%d,"incomplete_results":%v,"items":[%s]}`,
	                    total, token == "partial", items)
	return {status = 200, body = body}, nil
}

@(test)
github_search :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	for token in ([]string{"normal", "partial", "capped"}) {
		result, err := fetch_assigned({token, fixture_get}, "octo")
		if !testing.expectf(t, err == nil, "%v", err) {return}
		testing.expect_value(t, result.complete, token == "normal")
		testing.expect_value(t, len(result.issues), token == "capped" ? 1000 : 101)
		testing.expect_value(t, result.issues["I101"].repository, "octo/repo")
		testing.expect_value(t, result.issues["I101"].assignees, `["octo"]`)
	}
	duplicate, err := fetch_assigned({"duplicate", fixture_get}, "octo")
	testing.expect(t, err == nil && !duplicate.complete && len(duplicate.issues) == 100)
	_, malformed := fetch_assigned({"malformed", fixture_get}, "")
	testing.expect(t, malformed != nil)
	_, denied := fetch_assigned({"denied", fixture_get}, "")
	api_err, ok := denied.(GitHub_Error)
	testing.expect(t, ok && api_err.status == 403)
}

@(test)
conflicting_issue_snapshots :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	get := proc(path, closed_number: string) -> (Response, Error) {
		if path == "/user" {return fixture_get(path, closed_number)}
		state, number := "open", "42"
		if strings.contains(path, "is:closed") {state, number = "closed", closed_number}
		body := fmt.aprintf(`{{"total_count":1,"incomplete_results":false,"items":[{{
			"node_id":"A","number":%s,"title":"Changed","state":"%s","updated_at":"2026",
			"assignees":[{{"login":"octo"}],"html_url":"https://github.com/octo/repo/issues/%s",
			"repository_url":"https://api.github.com/repos/octo/repo"}]}`, number, state, number)
		return {status = 200, body = body}, nil
	}
	db, e := open_db(":memory:")
	if !testing.expect(t, e == nil) {return}
	defer sqlite3_close(db)
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	testing.expect(t, set_note(db, "U", "C", "Keep") == nil)
	for number in ([]string{"42", "6"}) {
		testing.expect(t, sync(db, {number, get}, "", false) != nil)
		first, err := find_issue(db, "U", "octo/repo", 42)
		testing.expect(t, err == nil && first.state == "open" && first.title == "First")
		other, lookup_err := find_issue(db, "U", "octo/repo", 6)
		testing.expect(t, lookup_err == nil && other.id == "C" && other.note == "Keep")
	}
}

@(test)
organization_scope :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	get := proc(path, token: string) -> (Response, Error) {
		if path == "/user" || strings.contains(path, "is:closed") {return fixture_get(path, token)}
		return {status = 200, body = `{"total_count":1,"incomplete_results":false,"items":[{
			"node_id":"D","number":5,"title":"Other","state":"open","updated_at":"2026",
			"assignees":[{"login":"someone"},{"login":"OCTO"}],
			"html_url":"https://github.com/other/repo/issues/5",
			"repository_url":"https://api.github.com/repos/other/repo"}]}`}, nil
	}
	for org in ([]string{"", "OTHER"}) {
		result, err := fetch_assigned({"test", get}, org)
		testing.expect(t, err == nil && result.complete && len(result.issues) == 1)
	}
	db, e := open_db(":memory:")
	if !testing.expect(t, e == nil) {return}
	defer sqlite3_close(db)
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	testing.expect(t, sync(db, {"test", get}, "octo", false) != nil)
	issue, err := find_issue(db, "U", "other/repo", 5)
	testing.expect(t, err == nil && issue.id == "B")
	issue, err = find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, err == nil && !issue.stale)
}

@(test)
reject_inconsistent_issues :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	get := proc(path, body: string) -> (Response, Error) {
		if body == "bad account" && path == "/user" {
			return {status = 200, body = `{"node_id":"U\u0000suffix","login":"octo"}`}, nil
		}
		if path == "/user" || body == "bad account" || strings.contains(path, "is:closed") {
			return fixture_get(path, body)
		}
		return {status = 200, body = body}, nil
	}
	page :: `{"total_count":1,"incomplete_results":false,"items":[{
		"node_id":"A","number":42,"title":"Changed","state":"open","updated_at":"2026",
		"assignees":[{"login":"octo"}],"html_url":"https://github.com/octo/repo/issues/42",
		"repository_url":"https://api.github.com/repos/octo/repo"}]}`
	db, e := open_db(":memory:")
	if !testing.expect(t, e == nil) {return}
	defer sqlite3_close(db)
	testing.expect(t, apply_sync(db, sample(), "") == nil)
	for change in ([][2]string{
		{`"A"`, `"A\u0000suffix"`}, {`"open"`, `"closed"`},
		{`"octo"`, `"other"`}, {`[{"login":"octo"}]`, `[]`},
		{"/issues/42", "/issues/43"}, {"github.com/octo/", "github.com/other/"},
		{"https://github.com/", "https://example.org/"},
		{"octo/repo", `octo/repo\u001b`}, {"octo/repo", `octo/repo\u2029`},
		{"octo/repo", "octo/%2e%2e"}, {"octo/repo", "octo/repo@41"},
	}) {
		body, replaced := strings.replace_all(page, change[0], change[1])
		testing.expectf(t, replaced && sync(db, {body, get}, "", false) != nil, "Accepted %v", change)
	}
	issue, err := find_issue(db, "U", "octo/repo", 42)
	testing.expect(t, err == nil && issue.title == "First")
	issue, err = find_issue(db, "U", "other/repo", 5)
	testing.expect(t, err == nil && !issue.stale)
	_, err = fetch_assigned({"bad account", get}, "octo")
	testing.expect(t, err != nil)
}

@(test)
secondary_rate_limit :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	body :: `{"message":"You have exceeded a secondary rate limit. Please wait."}`
	for framing in ([]string{
		fmt.aprintf("Content-Length: %d\r\n\r\n%s", len(body), body),
		fmt.aprintf("Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(body), body),
	}) {
		reader: strings.Reader
		strings.reader_init(&reader, fmt.aprintf("HTTP/1.1 403 Forbidden\r\nX-RateLimit-Remaining: 10\r\n%s", framing))
		res, err := read_response(strings.reader_to_stream(&reader))
		testing.expect(t, err == nil && res.status == 403 && res.remaining == "10")
		delay, retry := retry_delay(res)
		testing.expect(t, retry && delay == time.Minute)
	}
	for denied in ([]string{"", "not JSON", `{"message":"Resource not accessible by integration"}`}) {
		_, retry := retry_delay({status = 403, body = denied})
		testing.expect(t, !retry)
	}
	for framing in ([]string{
		"Content-Length: 65537\r\n\r\n", "Content-Length: 200\r\n\r\ntruncated",
		"Transfer-Encoding: chunked\r\n\r\n10001\r\n",
	}) {
		reader: strings.Reader
		strings.reader_init(&reader, fmt.aprintf("HTTP/1.1 403 Forbidden\r\n%s", framing))
		res, err := read_response(strings.reader_to_stream(&reader))
		testing.expect(t, err == nil && res.status == 403 && res.body == "")
	}
	delay, retry := retry_delay({status = 403, body = body, retry_after = "12"})
	testing.expect(t, retry && delay == 12*time.Second)
}

@(test)
retry_headers_are_independent :: proc(t: ^testing.T) {
	reset := fmt.tprintf("%d", time.time_to_unix(time.now()) + 180)
	for status in ([]int{403, 429}) {
		for missing in ([]string{"", "invalid"}) {
			delay, retry := retry_delay({status = status, remaining = "0", retry_after = "15", reset = missing})
			testing.expect(t, retry && delay == 15*time.Second)
			delay, retry = retry_delay({status = status, remaining = "0", retry_after = missing, reset = reset})
			testing.expect(t, retry && delay > 170*time.Second)
		}
		delay, retry := retry_delay({status = status, remaining = "0", retry_after = "240", reset = reset})
		testing.expect(t, retry && delay == 240*time.Second)
		delay, retry = retry_delay({status = status, remaining = "0", retry_after = "15", reset = reset})
		testing.expect(t, retry && delay > 170*time.Second)
		delay, retry = retry_delay({status = status, remaining = "0"})
		testing.expect(t, retry && delay == time.Minute)
	}
	for status in ([]int{200, 401, 404, 500}) {
		_, retry := retry_delay({status = status, retry_after = "1", remaining = "0", reset = reset})
		testing.expect(t, !retry)
	}
}

@(test)
rate_limit :: proc(t: ^testing.T) {
	delay, retry := retry_delay({status = 429, retry_after = "90"})
	testing.expect(t, retry && delay == 90*time.Second)
	delay, retry = retry_delay({status = 429})
	testing.expect(t, retry && delay >= time.Minute)
	reset := fmt.tprintf("%d", time.time_to_unix(time.now()) + 180)
	delay, retry = retry_delay({status = 429, remaining = "0", reset = reset})
	testing.expect(t, retry && delay > 170*time.Second)
	attempts := 0
	context.user_ptr = &attempts
	get := proc(path, token: string) -> (Response, Error) {
		n := cast(^int)context.user_ptr
		n^ += 1
		if n^ == 1 {return {status = 429, retry_after = "0"}, nil}
		return fixture_get(path, token)
	}
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	user: Account
	testing.expect(t, request({"test", get}, "/user", &user) == nil)
	testing.expect(t, attempts == 2 && user.login == "octo")

	limited := proc(path, token: string) -> (Response, Error) {
		n := cast(^int)context.user_ptr
		n^ += 1
		return {status = 429, retry_after = "90"}, nil
	}
	attempts = 0
	err := request({"test", limited}, "/user", &user)
	limit, ok := err.(GitHub_Error)
	testing.expect(t, ok && limit.retry_after == 90*time.Second && attempts == 1)
}

@(test)
require_search_fields :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	get := proc(path, body: string) -> (Response, Error) {
		if path == "/user" {return fixture_get(path, body)}
		return {status = 200, body = body}, nil
	}
	for body in ([]string{
		`{"total_count":0}`,
		`{"total_count":"0","incomplete_results":false,"items":[]}`,
		`{"total_count":18446744073709551616,"incomplete_results":false,"items":[]}`,
		`{"total_count":0.0,"incomplete_results":false,"items":[]}`,
		`{"total_count":0,"incomplete_results":false,"items":null}`,
		`{"total_count":0,"items":[]}`,
		`{"total_count":null,"incomplete_results":false,"items":[]}`,
		`{"total_count":0,"incomplete_results":null,"items":[]}`,
		`{"total_count":0,"incomplete_results":false,"items":{}}`,
		`{"total_count":-1,"incomplete_results":false,"items":[]}`,
		`{"total_count":0,"incomplete_results":false,"items":[{}]}`,
	}) {
		_, err := fetch_assigned({body, get}, "")
		testing.expectf(t, err != nil, "Accepted malformed response %s", body)
	}
	empty := `{"total_count":0,"incomplete_results":false,"items":[]}`
	result, err := fetch_assigned({empty, get}, "")
	testing.expect(t, err == nil && result.complete && len(result.issues) == 0)
}

@(test)
inconsistent_totals_preserve_unseen_issues :: proc(t: ^testing.T) {
	arena: vmem.Arena
	context.allocator = vmem.arena_allocator(&arena)
	defer vmem.arena_destroy(&arena)
	get := proc(path, token: string) -> (Response, Error) {
		if strings.has_suffix(path, "&page=2") && strings.contains(path, "is:open") {
			return {status = 200, body = `{"total_count":99,"incomplete_results":false,"items":[]}`}, nil
		}
		return fixture_get(path, token)
	}
	result, err := fetch_assigned({"normal", get}, "octo")
	if !testing.expect(t, err == nil && !result.complete && len(result.issues) == 100) {return}

	db, e := open_db(":memory:")
	if !testing.expect(t, e == nil) {return}
	defer sqlite3_close(db)
	data := sample()
	unseen := data.issues["A"]
	unseen.number = 900
	data.issues["A"] = unseen
	testing.expect(t, apply_sync(db, data, "") == nil)
	testing.expect(t, apply_sync(db, result, "octo") == nil)
	issue, lookup_err := find_issue(db, "U", "octo/repo", 900)
	testing.expect(t, lookup_err == nil && !issue.stale)

	// Both pages report 101, but together they return 102 distinct issues.
	result, err = fetch_assigned({"extra", fixture_get}, "octo")
	if !testing.expect(t, err == nil && len(result.issues) == 102) {return}
	testing.expect(t, !result.complete)
	testing.expect(t, apply_sync(db, result, "octo") == nil)
	issue, lookup_err = find_issue(db, "U", "octo/repo", 900)
	testing.expect(t, lookup_err == nil && !issue.stale)
}

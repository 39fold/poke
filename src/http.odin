package poke

import "core:bufio"
import "core:crypto/tls"
import "core:fmt"
import "core:io"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

Response :: struct {
	status:      int,
	body:        string,
	retry_after: string,
	remaining:   string,
	reset:       string,
}

github_get :: proc(path, token: string) -> (response: Response, err: Error) {
	host :: "api.github.com"
	tcp, dial_err := net.dial_tcp(host, 443)
	if dial_err != nil {
		return {}, fmt.aprintf("Cannot connect to GitHub (%v).", dial_err)
	}
	if net.set_option(tcp, .Receive_Timeout, 30*time.Second) != nil ||
	   net.set_option(tcp, .Send_Timeout, 30*time.Second) != nil {
		net.close(tcp)
		return {}, "Cannot set GitHub connection timeouts."
	}

	socket: tls.Socket
	if tls_err := tls.client_handshake(&socket, tcp, host); tls_err != nil {
		net.close(tcp)
		return {}, fmt.aprintf("GitHub TLS handshake failed (%v).", tls_err)
	}
	defer tls.close(&socket)

	request := fmt.aprintf(
		"GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: poke\r\n" +
		"Accept: application/vnd.github+json\r\nAuthorization: Bearer %s\r\n" +
		"X-GitHub-Api-Version: 2022-11-28\r\nConnection: close\r\n\r\n",
		path, host, token,
	)
	for sent := 0; sent < len(request); {
		n, send_err := tls.send(&socket, transmute([]byte)request[sent:])
		if send_err != nil || n == 0 {
			return {}, "Failed to send GitHub request."
		}
		sent += n
	}
	return read_response(tls.to_stream(&socket))
}

read_line :: proc(reader: ^bufio.Reader) -> (line: string, err: Error) {
	data, read_err := bufio.reader_read_slice(reader, '\n')
	if read_err != nil || !strings.has_suffix(string(data), "\r\n") {
		return "", "Invalid or incomplete HTTP response."
	}
	return string(data[:len(data)-2]), nil
}

parse_header :: proc(line: string) -> (key, value: string, err: Error) {
	name, sep, raw := strings.partition(line, ":")
	if sep == "" || name == "" || strings.contains_any(name, " \t") {
		return "", "", "Invalid HTTP header."
	}
	return name, strings.trim_space(raw), nil
}

// Only accept framed responses so a dropped connection cannot truncate a sync.
read_response :: proc(stream: io.Stream) -> (res: Response, err: Error) {
	reader: bufio.Reader
	bufio.reader_init(&reader, stream, 16*1024)
	defer bufio.reader_destroy(&reader)

	status := read_line(&reader) or_return
	version, _, rest := strings.partition(status, " ")
	code, _, _ := strings.partition(rest, " ")
	res.status = strconv.parse_int(code, 10) or_else 0
	if version != "HTTP/1.1" || len(code) != 3 || res.status < 100 {
		return {}, "Invalid HTTP status."
	}

	chunked := false
	length := -1
	size := 0
	for {
		line := read_line(&reader) or_return
		if line == "" {break}
		size += len(line)
		if size > 64*1024 {return {}, "HTTP headers too large."}
		key, value := parse_header(line) or_return
		switch strings.to_lower(key) {
		case "content-length":
			n := decimal(value) or_else -1
			if chunked || n < 0 || (length >= 0 && length != n) {
				return {}, "Invalid or conflicting HTTP content length."
			}
			length = n
		case "transfer-encoding":
			if length >= 0 || chunked || !strings.equal_fold(value, "chunked") {
				return {}, "Unsupported or ambiguous HTTP transfer encoding."
			}
			chunked = true
		case "retry-after": res.retry_after = strings.clone(value)
		case "x-ratelimit-remaining": res.remaining = strings.clone(value)
		case "x-ratelimit-reset": res.reset = strings.clone(value)
		}
	}

	// A 403 can signal a secondary limit even without usable retry headers.
	if res.status == 403 && res.remaining != "0" {
		res.body, _ = read_body(&reader, chunked, length, size, 64*1024)
	} else if res.status == 200 {
		res.body, err = read_body(&reader, chunked, length, size, 32*1024*1024)
	}
	return
}

read_body :: proc(reader: ^bufio.Reader, chunked: bool, length, header_size, max_body: int) -> (
	data: string, err: Error,
) {
	input := bufio.reader_to_stream(reader)
	if !chunked {
		if length < 0 || length > max_body {return "", "Invalid GitHub response size."}
		buf := make([]byte, length)
		if _, e := io.read_full(input, buf); e != nil {
			return "", "Truncated GitHub response."
		}
		return string(buf), nil
	}

	body: [dynamic]byte
	size := header_size
	for {
		line := read_line(reader) or_return
		hex, _, _ := strings.partition(line, ";")
		if hex == "" || strings.trim(hex, "0123456789abcdefABCDEF") != "" {
			return "", "Invalid HTTP chunk size."
		}
		n := strconv.parse_int(hex, 16) or_else -1
		if n < 0 || n > max_body-len(body) {return "", "Invalid HTTP chunk size."}
		if n == 0 {
			// The final chunk ends with a possibly empty trailer section.
			for {
				trailer := read_line(reader) or_return
				if trailer == "" {break}
				_, _ = parse_header(trailer) or_return
				size += len(trailer)
				if size > 64*1024 {return "", "HTTP trailers too large."}
			}
			break
		}
		start := len(body)
		needed := start+n
		// The page arena retains old buffers, so grow geometrically.
		if needed > cap(body) {
			capacity := min(max_body, max(needed, 2*cap(body)))
			if reserve(&body, capacity) != nil {return "", "Cannot allocate GitHub response."}
		}
		if resize(&body, needed) != nil {return "", "Cannot allocate GitHub response."}
		if _, e := io.read_full(input, body[start:]); e != nil {
			return "", "Truncated HTTP chunk."
		}
		end := read_line(reader) or_return
		if end != "" {return "", "Invalid HTTP chunk."}
	}
	return string(body[:]), nil
}

retry_delay :: proc(res: Response) -> (time.Duration, bool) {
	if res.status != 403 && res.status != 429 {return 0, false}

	// Each header is optional. Respect the later of the valid deadlines.
	seconds := decimal(res.retry_after) or_else -1
	if res.remaining == "0" {
		if reset, ok := decimal(res.reset); ok {
			seconds = max(seconds, reset - int(time.time_to_unix(time.now())), 0)
		}
	}
	if seconds < 0 {
		if res.status == 403 && res.remaining != "0" && !secondary_limit(res.body) {return 0, false}
		return time.Minute, true
	}
	if seconds > int(max(time.Duration)/time.Second) {return 0, false}
	return time.Duration(seconds)*time.Second, true
}

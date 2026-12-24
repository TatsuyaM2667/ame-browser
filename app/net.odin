package ame

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"

// Built from core/render.zig by `make lib/libame_core.a`.
foreign import core "../lib/libame_core.a"

foreign core {
	ame_render :: proc(html: [^]u8, html_len: uint, width: uint, out: [^]u8, out_cap: uint) -> uint ---
}

foreign import media_run "../lib/libame_media.a"
foreign media_run {
	ame_run      :: proc(args: [^]cstring, n: uint, len: ^uint) -> [^]u8 ---
	ame_run_free :: proc(data: [^]u8, len: uint) ---
}

OUT_CAP  :: 8 << 20
PER_LIST :: 12
LITE_URL :: "https://lite.duckduckgo.com/lite/?"

// kind: 'a' link, 'i' image, 'v' video (matches core/render.zig).
Item :: struct {
	kind: u8,
	url:  string,
}

Page :: struct {
	url:   string,
	title: string,
	raw:   []byte,
	width: int,
	lines: []string,
	items: []Item,
}

Shortcut :: struct {
	title: string,
	url:   string,
}

// Runs a program (no shell) and returns its output in the temp allocator, or nil.
capture :: proc(args: ..string) -> []byte {
	list := make([]cstring, len(args), context.temp_allocator)
	for a, i in args {
		list[i] = strings.clone_to_cstring(a, context.temp_allocator)
	}
	n: uint
	data := ame_run(raw_data(list), len(list), &n)
	if data == nil {
		return nil
	}
	defer ame_run_free(data, n)
	return slice.clone(data[:n], context.temp_allocator)
}

// shortcut: fetches through curl (https works, curl must be installed); swap for a native TLS client later.
fetch :: proc(url: string) -> []byte {
	for i in 0 ..< len(url) {
		if url[i] <= ' ' || url[i] == 0x7f {
			return nil
		}
	}
	return capture("curl", "-sL", "--max-time", "15", "--max-filesize", "20000000", "-A", "ame/0.1", "--url", url)
}

urlencode :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		is_plain := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~'
		if is_plain {
			strings.write_byte(&b, c)
		} else {
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

resolve :: proc(base, href: string) -> string {
	return unwrap_result(resolve_href(base, href))
}

// DuckDuckGo result links go through //duckduckgo.com/l/?uddg=<real URL>&rut=...; open the real URL directly.
unwrap_result :: proc(url: string) -> string {
	PREFIX :: "https://duckduckgo.com/l/?uddg="
	if !strings.has_prefix(url, PREFIX) {
		return url
	}
	target, _, _ := strings.partition(url[len(PREFIX):], "&")
	real, ok := net.percent_decode(target, context.temp_allocator)
	if ok && (strings.has_prefix(real, "http://") || strings.has_prefix(real, "https://")) {
		return real
	}
	return url
}

resolve_href :: proc(base, href: string) -> string {
	if strings.has_prefix(href, "http://") || strings.has_prefix(href, "https://") {
		return href
	}
	scheme := strings.index(base, "://")
	if scheme < 0 {
		// about: pages only contain absolute URLs; nothing to resolve against.
		return href
	}
	if strings.has_prefix(href, "//") {
		return fmt.tprintf("%s:%s", base[:scheme], href)
	}
	host_end := strings.index_byte(base[scheme + 3:], '/')
	origin := base if host_end < 0 else base[:scheme + 3 + host_end]
	if strings.has_prefix(href, "/") {
		return fmt.tprintf("%s%s", origin, href)
	}
	last := strings.last_index_byte(base, '/')
	if last < scheme + 3 {
		return fmt.tprintf("%s/%s", base, href)
	}
	return fmt.tprintf("%s/%s", base[:last], href)
}

// Turns what the user typed into a URL: a URL stays, a word becomes a search.
resolve_input :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if t == "" {
		return ""
	}
	if strings.has_prefix(t, "about:") || strings.has_prefix(t, "http://") || strings.has_prefix(t, "https://") {
		return t
	}
	if strings.contains_any(t, " \t") || !strings.contains_rune(t, '.') {
		// AME_SEARCH is a URL with %s where the query goes, e.g. https://www.bing.com/search?q=%s
		tmpl := os.get_env("AME_SEARCH", context.temp_allocator)
		if tmpl == "" {
			tmpl = LITE_URL + "q=%s"
		}
		url, _ := strings.replace_all(tmpl, "%s", urlencode(t), context.temp_allocator)
		return url
	}
	return fmt.tprintf("https://%s", t)
}

html_escape :: proc(s: string) -> string {
	r, _ := strings.replace_all(s, "&", "&amp;", context.temp_allocator)
	r, _ = strings.replace_all(r, "<", "&lt;", context.temp_allocator)
	r, _ = strings.replace_all(r, ">", "&gt;", context.temp_allocator)
	r, _ = strings.replace_all(r, "\"", "&quot;", context.temp_allocator)
	return r
}

html_unescape :: proc(s: string) -> string {
	r, _ := strings.replace_all(s, "&lt;", "<", context.temp_allocator)
	r, _ = strings.replace_all(r, "&gt;", ">", context.temp_allocator)
	r, _ = strings.replace_all(r, "&quot;", "\"", context.temp_allocator)
	r, _ = strings.replace_all(r, "&#39;", "'", context.temp_allocator)
	r, _ = strings.replace_all(r, "&#x27;", "'", context.temp_allocator)
	r, _ = strings.replace_all(r, "&amp;", "&", context.temp_allocator)
	return r
}

// Fits a DuckDuckGo Lite page to a browser without forms: its "Next Page" form becomes a link,
// and its bot check (pictures to pick in a form) becomes a short explanation.
lite_page :: proc(raw: []byte) -> []byte {
	html := string(raw)
	// Spacer rows and the 1px tracking image only waste screen lines.
	for junk in ([]string{"<p class='extra'>&nbsp;</p>", "<p class=\"extra\">&nbsp;</p>", "&nbsp;&nbsp;&nbsp;&nbsp;", "<img src=\"//duckduckgo.com/t/sl_l\"/>"}) {
		html, _ = strings.remove_all(html, junk, context.temp_allocator)
	}
	if strings.contains(html, "anomaly-modal") {
		return transmute([]byte)string("<h1>DuckDuckGo がボット確認を求めています</h1><p>少し待ってから再読み込み（Ctrl-R）するか、Ctrl-E で本物モードに切り替えて、画面の確認に自分で答えてください。</p><p>続くときは、環境変数 AME_SEARCH で別の検索先を指定できます。</p>")
	}
	start := strings.index(html, "class=\"next_form\"")
	if start < 0 {
		return transmute([]byte)html // last page
	}
	form, _, _ := strings.partition(html[start:], "</form>")

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, html)
	strings.write_string(&b, "<p><a href=\"" + LITE_URL)
	for {
		_, _, rest := strings.partition(form, " name=\"")
		if rest == "" {
			break
		}
		name, _, after := strings.partition(rest, "\" value=\"")
		value, _, tail := strings.partition(after, "\"")
		fmt.sbprintf(&b, "%s=%s&amp;", urlencode(name), urlencode(html_unescape(value)))
		form = tail
	}
	strings.write_string(&b, "\">次のページ</a></p>")
	return transmute([]byte)strings.to_string(b)
}

write_list :: proc(b: ^strings.Builder, items: []Shortcut, limit: int) {
	strings.write_string(b, "<ul>")
	for s, i in items {
		if limit > 0 && i >= limit {
			break
		}
		title := s.title if s.title != "" else s.url
		fmt.sbprintf(b, "<li><a href=\"%s\">%s</a></li>", html_escape(s.url), html_escape(title))
	}
	strings.write_string(b, "</ul>")
}

// Internal pages, rendered like any other HTML.
about_html :: proc(name: string) -> []byte {
	b := strings.builder_make(context.temp_allocator)
	lists := load_firefox(BOOKMARKS_SQL, HISTORY_SQL)
	marks, hist := lists[0], lists[1]
	switch name {
	case "about:home":
		strings.write_string(&b, "<h1>ame</h1><p>o で検索・アドレス入力 ／ 数字＋Enter でリンクを開く ／ B ブックマーク ／ H 履歴</p>")
		strings.write_string(&b, "<h2>ブックマーク</h2>")
		if len(marks) == 0 {
			strings.write_string(&b, "<p>Firefox のブックマークが見つかりません（Firefox にサインインして同期してください）</p>")
		} else {
			write_list(&b, marks, PER_LIST)
		}
		strings.write_string(&b, "<h2>最近の履歴</h2>")
		write_list(&b, hist, PER_LIST)
	case "about:bookmarks":
		strings.write_string(&b, "<h1>ブックマーク</h1>")
		write_list(&b, marks, 0)
	case "about:history":
		strings.write_string(&b, "<h1>履歴</h1>")
		write_list(&b, hist, 0)
	case:
		strings.write_string(&b, "<p>不明なページです</p>")
	}
	return transmute([]byte)strings.to_string(b)
}

// Runs the Zig renderer at the given width and fills page.lines and page.items.
layout :: proc(p: ^Page, width: int) {
	p.width = width
	if len(p.raw) == 0 {
		p.lines = nil
		p.items = nil
		return
	}
	out := make([]byte, OUT_CAP, context.temp_allocator)
	n := ame_render(raw_data(p.raw), uint(len(p.raw)), uint(width), raw_data(out), uint(len(out)))
	head, _, tail := strings.partition(string(out[:n]), "\x1f")

	lines: [dynamic]string
	// A link that wraps is closed and reopened at each line break, so every line stands alone.
	open := ""
	for line in strings.split_lines(head) {
		prefix := open
		start := strings.last_index_byte(line, 0x02)
		end := strings.last_index_byte(line, 0x04)
		if start > end {
			num_end := strings.index_byte(line[start:], 0x03)
			open = line[start:start + num_end + 1] if num_end >= 0 else ""
		} else if end >= 0 {
			open = ""
		}
		append(&lines, strings.concatenate({prefix, line, "\x04" if open != "" else ""}))
	}
	p.lines = lines[:]

	items: [dynamic]Item
	for line in strings.split_lines(tail) {
		// Footer line format: "[n] K url"
		if i := strings.index(line, "] "); i >= 0 && len(line) > i + 4 {
			rest := line[i + 2:]
			append(&items, Item{kind = rest[0], url = strings.clone(html_unescape(rest[2:]))})
		}
	}
	p.items = items[:]
}

// Text of the first <title>, on one line and without control codes. Empty if there is none.
page_title :: proc(html: string) -> string {
	i := strings.index(html, "<title")
	if i < 0 {
		return ""
	}
	_, _, rest := strings.partition(html[i:], ">")
	text, _, _ := strings.partition(rest, "</")
	b := strings.builder_make(context.temp_allocator)
	for r in html_unescape(text) {
		strings.write_rune(&b, ' ' if r < 0x20 || (r >= 0x7f && r < 0xA0) else r)
	}
	return strings.clone(strings.trim_space(strings.to_string(b)))
}

load_page :: proc(url: string, width: int) -> (p: Page, ok: bool) {
	raw: []byte
	if strings.has_prefix(url, "about:") {
		raw = about_html(url)
	} else {
		raw = fetch(url)
		if raw != nil && strings.has_prefix(url, LITE_URL) {
			raw = lite_page(raw)
		}
	}
	if raw == nil {
		return
	}
	p.url = strings.clone(url)
	p.raw = make([]byte, len(raw))
	copy(p.raw, raw)
	p.title = page_title(string(p.raw))
	layout(&p, width)
	return p, true
}

// The Firefox profile that is signed in to a Firefox Account (so synced data is included), or "".
firefox_profile :: proc() -> string {
	when ODIN_OS == .Windows {
		roots := []string{fmt.tprintf("%s/Mozilla/Firefox/Profiles", os.get_env("APPDATA", context.temp_allocator))}
	} else {
		home := os.get_env("HOME", context.temp_allocator)
		when ODIN_OS == .Darwin {
			roots := []string{fmt.tprintf("%s/Library/Application Support/Firefox/Profiles", home)}
		} else {
			roots := []string{fmt.tprintf("%s/.config/mozilla/firefox", home), fmt.tprintf("%s/.mozilla/firefox", home)}
		}
	}
	for root in roots {
		dirs, _ := os.read_all_directory_by_path(root, context.temp_allocator)
		for d in dirs {
			if os.exists(fmt.tprintf("%s/places.sqlite", d.fullpath)) && os.exists(fmt.tprintf("%s/signedInUser.json", d.fullpath)) {
				return d.fullpath
			}
		}
	}
	return ""
}

BOOKMARKS_SQL :: `select replace(replace(coalesce(b.title,''),char(9),' '),char(10),' '), p.url
	from moz_bookmarks b join moz_places p on p.id = b.fk
	where b.type = 1 and p.url like 'http%' order by b.dateAdded desc limit 200;`
HISTORY_SQL :: `select replace(replace(coalesce(title,''),char(9),' '),char(10),' '), url
	from moz_places where url like 'http%' and last_visit_date is not null
	order by last_visit_date desc limit 200;`

// Runs each query on a copy of Firefox's database, so Firefox can keep running. Needs sqlite3.
load_firefox :: proc(queries: ..string) -> [][]Shortcut {
	lists := make([][]Shortcut, len(queries), context.temp_allocator)
	profile := firefox_profile()
	if profile == "" {
		return lists
	}
	tmp, err := os.make_directory_temp("", "ame-*", context.temp_allocator)
	if err != nil {
		return lists
	}
	defer os.remove_all(tmp)
	db := fmt.tprintf("%s/places.sqlite", tmp)
	if os.copy_file(db, fmt.tprintf("%s/places.sqlite", profile)) != nil {
		return lists
	}
	os.copy_file(fmt.tprintf("%s-wal", db), fmt.tprintf("%s/places.sqlite-wal", profile))
	for sql, i in queries {
		list := make([dynamic]Shortcut, context.temp_allocator)
		for line in strings.split_lines(string(capture("sqlite3", "-separator", "\t", db, sql)), context.temp_allocator) {
			title, tab, url := strings.partition(line, "\t")
			if tab != "" {
				append(&list, Shortcut{title = title, url = url})
			}
		}
		lists[i] = list[:]
	}
	return lists
}

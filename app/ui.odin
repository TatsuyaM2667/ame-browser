package ame

import "core:fmt"
import "core:strings"

Tab :: struct {
	history: [dynamic]string,
	forward: [dynamic]string,
	page:    Page,
	scroll:  int,
	real:    i32, // Chromium tab shown in real mode, 0 in reading mode
}

Mode :: enum {
	Normal,
	Address,
	Find,
}

Hit_Kind :: enum {
	Tab,
	Tab_Close,
	New_Tab,
	Back,
	Forward,
	Reload,
	Address,
	Engine, // reading / real mode switch
	Link, // n is the link/image/video number
}

// Clickable screen area (1-based cells, inclusive columns) recorded during render.
Hit :: struct {
	row, c0, c1: int,
	kind:        Hit_Kind,
	n:           int,
}

App :: struct {
	tabs:       [dynamic]Tab,
	active:     int,
	mode:       Mode,
	input:      [dynamic]u8, // address or find text while editing
	cursor:     int, // byte offset into input
	select_all: bool, // next typed character replaces the whole address
	find:       string, // last find query, highlighted on the page
	num:        int, // link number being typed in Normal mode
	num_digits: int,
	message:    string,
	hits:       [dynamic]Hit,
	cols, rows: int,
	sites:      map[string]bool, // host -> open in real mode
	dirty:      bool, // the screen must be redrawn
	dragging:   bool, // a mouse button is held on a real-mode page
}

// Colours (256-colour palette).
SGR_STRIP    :: "\x1b[38;5;250;48;5;234m"
SGR_TAB_ON   :: "\x1b[1;38;5;231;48;5;25m"
SGR_TAB_OFF  :: "\x1b[38;5;250;48;5;236m"
SGR_TOOLBAR  :: "\x1b[38;5;250;48;5;235m"
SGR_BUTTON   :: "\x1b[1;38;5;252;48;5;235m"
SGR_FIELD    :: "\x1b[38;5;255;48;5;237m"
SGR_FIELD_ED :: "\x1b[38;5;231;48;5;239m"
SGR_RULE     :: "\x1b[38;5;240m"
SGR_STATUS   :: "\x1b[38;5;231;48;5;24m"
SGR_PROMPT   :: "\x1b[38;5;250m"
SGR_MARKER   :: "\x1b[1;38;5;39m"
SGR_LINK     :: "\x1b[4;38;5;117m"
SGR_FOUND    :: "\x1b[30;43m"

// Display width of one rune: CJK and emoji take two columns. Keep in step with isWide in core/render.zig.
rune_width :: proc(r: rune) -> int {
	switch {
	case (r >= 0x1100 && r <= 0x115F) || (r >= 0x2E80 && r <= 0xA4CF) || (r >= 0xAC00 && r <= 0xD7A3):
		return 2
	case (r >= 0xF900 && r <= 0xFAFF) || (r >= 0xFE30 && r <= 0xFE4F) || (r >= 0xFF00 && r <= 0xFF60):
		return 2
	case (r >= 0xFFE0 && r <= 0xFFE6) || (r >= 0x1F300 && r <= 0x1FAFF) || (r >= 0x20000 && r <= 0x3FFFD):
		return 2
	}
	return 1
}

text_width :: proc(s: string) -> int {
	w := 0
	for r in s {
		w += rune_width(r)
	}
	return w
}

// Longest prefix of s that fits in w columns.
truncate :: proc(s: string, w: int) -> string {
	used := 0
	for r, i in s {
		used += rune_width(r)
		if used > w {
			return s[:i]
		}
	}
	return s
}

// Longest suffix of s that fits in w columns (keeps the cursor end visible).
tail_fit :: proc(s: string, w: int) -> string {
	for _, i in s {
		if text_width(s[i:]) <= w {
			return s[i:]
		}
	}
	return ""
}

// Writes text in a bar style, padded to exactly cols columns.
write_bar :: proc(b: ^strings.Builder, text: string, sgr: string, cols: int) {
	t := truncate(text, cols)
	strings.write_string(b, sgr)
	// Text can come from a page (URLs), so control bytes are blanked.
	for i in 0 ..< len(t) {
		strings.write_byte(b, t[i] if t[i] >= 0x20 && t[i] != 0x7f else ' ')
	}
	for _ in text_width(t) ..< cols {
		strings.write_byte(b, ' ')
	}
	strings.write_string(b, "\x1b[0m")
}

add_hit :: proc(app: ^App, row, c0, c1: int, kind: Hit_Kind, n := 0) {
	append(&app.hits, Hit{row = row, c0 = c0, c1 = c1, kind = kind, n = n})
}

// Hit under a 1-based cell, or false.
hit_at :: proc(app: ^App, row, col: int) -> (Hit, bool) {
	for h in app.hits {
		if h.row == row && col >= h.c0 && col <= h.c1 {
			return h, true
		}
	}
	return {}, false
}

ascii_lower :: proc(c: u8) -> u8 {
	return c + 32 if c >= 'A' && c <= 'Z' else c
}

// Marks every byte of line that starts a case-insensitive match of the find text.
find_ranges :: proc(line, query: string) -> []bool {
	hl := make([]bool, len(line), context.temp_allocator)
	if query == "" {
		return hl
	}
	for i := 0; i + len(query) <= len(line); i += 1 {
		ok := true
		for k in 0 ..< len(query) {
			if ascii_lower(line[i + k]) != ascii_lower(query[k]) {
				ok = false
				break
			}
		}
		if ok {
			for k in i ..< i + len(query) {
				hl[k] = true
			}
		}
	}
	return hl
}

// Writes one page line. Recognises the renderer's zero-width link spans (0x02 n 0x03 text 0x04),
// the [n] markers, and highlights find matches. Records clickable cells as it goes.
write_content :: proc(app: ^App, b: ^strings.Builder, line: string, row, x0: int) {
	hl := find_ranges(line, app.find)
	x := x0
	in_span := -1 // link number of the open span, or -1
	span_x0 := 0
	cur_hl := false
	i := 0
	for i < len(line) {
		c := line[i]
		if c == 0x02 {
			// Span start: 0x02 digits 0x03.
			j := i + 1
			n := 0
			for j < len(line) && line[j] >= '0' && line[j] <= '9' {
				n = n * 10 + int(line[j] - '0')
				j += 1
			}
			in_span = n
			span_x0 = x
			strings.write_string(b, SGR_LINK)
			cur_hl = false
			i = j + 1 if j < len(line) && line[j] == 0x03 else j
			continue
		}
		if c == 0x04 {
			if in_span >= 0 {
				add_hit(app, row, span_x0, x - 1, .Link, in_span)
			}
			in_span = -1
			strings.write_string(b, "\x1b[0m")
			cur_hl = false
			i += 1
			continue
		}
		if c == '[' {
			j := i + 1
			for j < len(line) && line[j] >= '0' && line[j] <= '9' {
				j += 1
			}
			if j > i + 1 && j < len(line) && line[j] == ']' {
				n := 0
				for k in i + 1 ..< j {
					n = n * 10 + int(line[k] - '0')
				}
				if cur_hl {
					strings.write_string(b, "\x1b[0m")
					cur_hl = false
				}
				strings.write_string(b, SGR_MARKER)
				strings.write_string(b, line[i:j + 1])
				strings.write_string(b, "\x1b[0m")
				add_hit(app, row, x, x + (j + 1 - i) - 1, .Link, n)
				x += j + 1 - i
				i = j + 1
				continue
			}
		}
		// One UTF-8 character.
		n := 1
		if c >= 0xF0 {
			n = 4
		} else if c >= 0xE0 {
			n = 3
		} else if c >= 0xC0 {
			n = 2
		}
		n = min(n, len(line) - i)
		if hl[i] != cur_hl {
			cur_hl = hl[i]
			if cur_hl {
				strings.write_string(b, SGR_FOUND)
			} else {
				strings.write_string(b, "\x1b[0m")
				if in_span >= 0 {
					strings.write_string(b, SGR_LINK)
				}
			}
		}
		strings.write_string(b, line[i:i + n])
		x += text_width(line[i:i + n])
		i += n
	}
	if cur_hl || in_span >= 0 {
		strings.write_string(b, "\x1b[0m")
	}
}

tab_title :: proc(t: Tab) -> string {
	if t.real != 0 {
		if title := real_text(t.real, .Title); title != "" {
			return title
		}
	}
	switch t.page.url {
	case "":
		return "新しいタブ"
	case "about:home":
		return "ホーム"
	case "about:bookmarks":
		return "ブックマーク"
	case "about:history":
		return "履歴"
	}
	s := tab_url(t)
	if i := strings.index(s, "://"); i >= 0 {
		s = s[i + 3:]
	}
	if i := strings.index_byte(s, '/'); i >= 0 {
		s = s[:i]
	}
	return s
}

content_width :: proc(app: ^App) -> int {
	return max(app.cols - 4, 20)
}

// Re-wraps the active page when the terminal width changed.
ensure_layout :: proc(app: ^App) {
	tab := &app.tabs[app.active]
	if len(tab.page.raw) > 0 && tab.page.width != content_width(app) {
		layout(&tab.page, content_width(app))
	}
}

// Layout columns (1-based) of the toolbar. Back, forward and reload are 3 cells wide.
NAV_TEXT :: "  ‹   ›   ⟳  "
FIELD_X  :: 14
ENGINE_W :: 6 // the 読む / 本物 switch at the right end

// Draws the whole screen in one write, so there is no flicker.
render :: proc(app: ^App) {
	clear(&app.hits)
	b := strings.builder_make(context.temp_allocator)
	cols, rows := app.cols, app.rows
	tab := &app.tabs[app.active]
	strings.write_string(&b, "\x1b[?25l")

	// Row 1: tab strip. Each tab has a close button; "+" opens a new tab.
	fmt.sbprintf(&b, "\x1b[1;1H")
	strip: strings.Builder = strings.builder_make(context.temp_allocator)
	x := 1
	for t, i in app.tabs {
		label := fmt.tprintf(" %s  ", truncate(tab_title(t), 22))
		seg_w := text_width(label) + 2 // plus "× "
		if x + seg_w + 4 > cols {
			break
		}
		strings.write_string(&strip, SGR_TAB_ON if i == app.active else SGR_TAB_OFF)
		strings.write_string(&strip, label)
		add_hit(app, 1, x + seg_w - 2, x + seg_w - 2, .Tab_Close, i)
		strings.write_string(&strip, "×")
		strings.write_string(&strip, " \x1b[0m")
		add_hit(app, 1, x, x + seg_w - 1, .Tab, i)
		strings.write_string(&strip, SGR_STRIP)
		strings.write_byte(&strip, ' ')
		x += seg_w + 1
	}
	strings.write_string(&strip, SGR_STRIP)
	strings.write_string(&strip, " + ")
	add_hit(app, 1, x + 1, x + 1, .New_Tab)
	x += 3
	for _ in x ..< cols + 1 {
		strings.write_byte(&strip, ' ')
	}
	strings.write_string(&strip, "\x1b[0m")
	strings.write_string(&b, strings.to_string(strip))

	// Row 2: toolbar with navigation buttons and the address field.
	fmt.sbprintf(&b, "\x1b[2;1H")
	field_w := max(cols - FIELD_X + 1 - ENGINE_W, 10)
	add_hit(app, 2, 2, 4, .Back)
	add_hit(app, 2, 6, 8, .Forward)
	add_hit(app, 2, 10, 12, .Reload)
	strings.write_string(&b, SGR_TOOLBAR)
	strings.write_string(&b, NAV_TEXT)
	strings.write_string(&b, "\x1b[0m")
	add_hit(app, 2, FIELD_X, FIELD_X + field_w - 1, .Address)
	if app.mode == .Address {
		avail := field_w - 2
		before := string(app.input[:app.cursor])
		after := string(app.input[app.cursor:])
		shown := tail_fit(before, avail - 1)
		rest := truncate(after, avail - text_width(shown) - 1)
		write_bar(&b, fmt.tprintf(" %s▏%s", shown, rest), SGR_FIELD_ED, field_w)
	} else {
		write_bar(&b, fmt.tprintf(" %s", truncate(tab_url(tab^), field_w - 2)), SGR_FIELD, field_w)
	}

	write_bar(&b, " 本物 " if tab.real != 0 else " 読む ", SGR_TAB_ON if tab.real != 0 else SGR_TAB_OFF, ENGINE_W)
	add_hit(app, 2, FIELD_X + field_w, cols, .Engine)

	// Row 3: rule under the toolbar.
	fmt.sbprintf(&b, "\x1b[3;1H")
	strings.write_string(&b, SGR_RULE)
	for _ in 0 ..< cols {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "\x1b[0m")

	// Rows 4 .. rows-2: the page. In real mode Chromium's picture is there (pump_real draws it).
	height := rows - UI_ROWS if tab.real == 0 else 0
	lines := tab.page.lines
	if height > 0 {
		tab.scroll = clamp(tab.scroll, 0, max(len(lines) - height, 0))
		for k in 0 ..< height {
			row := PAGE_TOP + k
			fmt.sbprintf(&b, "\x1b[%d;1H", row)
			strings.write_string(&b, "  ")
			if idx := tab.scroll + k; idx < len(lines) {
				write_content(app, &b, lines[idx], row, 3)
			}
			strings.write_string(&b, "\x1b[0m\x1b[K")
		}
	}

	// Row rows-1: status bar.
	last := max(len(lines), 1)
	right := fmt.tprintf(" %d/%d行  %d件 ", min(tab.scroll + 1, last), last, len(tab.page.items))
	left := " o 検索 · Ctrl-E 本物モード · Ctrl-F 検索 · j/k 移動 · クリック/数字+Enter で開く · B ブックマーク · H 履歴"
	if tab.real != 0 {
		right = " 読み込み中… " if ame_chrome_flags(tab.real) & FLAG_LOADING != 0 else " Chromium "
		left = " Ctrl-E 読むモードへ · Ctrl-L アドレス · Alt-←/→ 戻る/進む · Ctrl-F 検索 · Ctrl-C コピー · Ctrl-Q 終了"
	}
	left = truncate(left, max(cols - text_width(right), 0))
	fmt.sbprintf(&b, "\x1b[%d;1H", rows - 1)
	write_bar(&b, fmt.tprintf("%s%s", left, right), SGR_STATUS, cols)

	// Row rows: prompt or message.
	fmt.sbprintf(&b, "\x1b[%d;1H", rows)
	prompt: string
	switch {
	case tab.real != 0 && ame_chrome_flags(tab.real) & FLAG_DIALOG != 0:
		prompt = fmt.tprintf(" ページから: %s（Enter/y はい · Esc/n いいえ）", real_text(tab.real, .Dialog))
	case app.mode == .Address:
		prompt = " 検索・アドレス（Enter で開く / Esc で取消）"
	case app.mode == .Find:
		prompt = fmt.tprintf(" ページ内検索: %s▏  %s（Enter で次へ / Esc で終了）", string(app.input[:]), app.message)
	case app.num_digits > 0:
		prompt = fmt.tprintf(" リンク %d を開く（Enter）", app.num)
	case:
		prompt = app.message
	}
	write_bar(&b, prompt, SGR_PROMPT, cols)

	fmt.print(strings.to_string(b))
}

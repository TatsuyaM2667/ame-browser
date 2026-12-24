package ame

import "core:fmt"
import "core:os"
import "core:strings"

// Built from media/ (Rust) by `make lib/libame_media.a`.
foreign import media "../lib/libame_media.a"

foreign media {
	ame_media_show_image :: proc(data: [^]u8, len: uint, cols: u32, rows: u32) -> i32 ---
	ame_media_play_video :: proc(src: cstring, cols: u32, rows: u32, seconds: u32) -> i32 ---
}

HOME_PAGE  :: "about:home"
VIDEO_SECS :: 60
WHEEL_STEP :: 3

// How a navigation changes the tab's history.
Nav :: enum {
	New, // a link, a typed address: remember the current page, clear forward
	Back,
	Forward,
	Replace, // reload: no history change
}

set_message :: proc(app: ^App, msg: string) {
	app.message = strings.clone(msg)
}

// Loads url into the active tab. A failed load leaves the current page untouched.
navigate :: proc(app: ^App, url: string, how := Nav.New) -> bool {
	if url == "" {
		return false
	}
	tab := &app.tabs[app.active]
	from := strings.clone(tab_url(tab^))
	was_real := tab.real != 0
	if was_real && how != .New {
		close_real(tab) // leaving Chromium's own history
	}
	real, chosen := app.sites[url_host(url)]
	page: Page
	if !real {
		set_message(app, fmt.tprintf("読み込み中: %s", url))
		render(app)
		ok: bool
		page, ok = load_page(url, content_width(app))
		if !ok {
			set_message(app, fmt.tprintf("読み込めませんでした: %s", url))
			return false
		}
		real = !chosen && needs_scripts(page)
	}
	wanted_real := real
	if real {
		real = open_real(app, tab, url)
		if real && was_real && how == .New {
			return true // Chromium keeps the history between its own pages
		}
		if !real && page.url == "" {
			return false
		}
	}
	if !real {
		close_real(tab)
		if !wanted_real {
			set_message(app, "") // else keep the reason why Chromium did not open it
		}
	}
	tab.page = page
	tab.page.url = strings.clone(url)
	switch how {
	case .New:
		if from != "" {
			append(&tab.history, from)
		}
		clear(&tab.forward)
	case .Back:
		if from != "" {
			append(&tab.forward, from)
		}
	case .Forward:
		if from != "" {
			append(&tab.history, from)
		}
	case .Replace:
	}
	tab.scroll = 0
	return true
}

back :: proc(app: ^App) {
	tab := &app.tabs[app.active]
	if tab.real != 0 && ame_chrome_go(tab.real, -1) != 0 {
		return
	}
	if len(tab.history) == 0 {
		set_message(app, "戻る履歴がありません")
		return
	}
	if navigate(app, tab.history[len(tab.history) - 1], .Back) {
		pop(&tab.history)
	}
}

forward :: proc(app: ^App) {
	tab := &app.tabs[app.active]
	if tab.real != 0 && ame_chrome_go(tab.real, 1) != 0 {
		return
	}
	if len(tab.forward) == 0 {
		set_message(app, "進む履歴がありません")
		return
	}
	if navigate(app, tab.forward[len(tab.forward) - 1], .Forward) {
		pop(&tab.forward)
	}
}

reload :: proc(app: ^App) {
	tab := app.tabs[app.active]
	if tab.real != 0 {
		ame_chrome_go(tab.real, 0)
	} else {
		navigate(app, tab.page.url, .Replace)
	}
}

new_tab :: proc(app: ^App) {
	append(&app.tabs, Tab{})
	app.active = len(app.tabs) - 1
	navigate(app, HOME_PAGE, .Replace)
}

close_tab :: proc(app: ^App, i: int) {
	close_real(&app.tabs[i])
	if len(app.tabs) <= 1 {
		app.tabs[0] = Tab{}
		navigate(app, HOME_PAGE, .Replace)
		return
	}
	ordered_remove(&app.tabs, i)
	if i < app.active {
		app.active -= 1
	}
	app.active = min(app.active, len(app.tabs) - 1)
}

// Opens link, image or video number n of the active page.
open_item :: proc(app: ^App, n: int) {
	tab := &app.tabs[app.active]
	if n < 1 || n > len(tab.page.items) {
		set_message(app, fmt.tprintf("番号 %d はありません", n))
		return
	}
	item := tab.page.items[n - 1]
	url := resolve(tab.page.url, item.url)
	kind := item.kind
	// A link to a picture or clip opens it as media, not as a page.
	if kind == 'a' && is_image_url(url) {
		kind = 'i'
	} else if kind == 'a' && is_video_url(url) {
		kind = 'v'
	}
	switch kind {
	case 'i':
		show_image(app, url)
	case 'v':
		play_video(app, url)
	case:
		navigate(app, url)
	}
}

// Full-screen image until a key is pressed.
show_image :: proc(app: ^App, url: string) {
	raw := fetch(url)
	if raw == nil {
		set_message(app, "画像を取得できませんでした")
		return
	}
	fmt.print("\x1b[2J\x1b[H")
	if ame_media_show_image(raw_data(raw), uint(len(raw)), u32(app.cols), u32(app.rows - 1)) != 0 {
		set_message(app, "画像をデコードできませんでした")
		fmt.print("\x1b[2J")
		return
	}
	fmt.printf("\x1b[%d;1H画像: 任意のキーで戻る", app.rows)
	for {
		k := read_key()
		if k.kind != .None && k.kind != .Graphics_Reply && !(k.kind == .Mouse && (k.motion || !k.press)) {
			break
		}
	}
	fmt.print("\x1b_Ga=d,d=A,q=2\x1b\\\x1b[2J")
}

// Plays the video in the terminal (ffmpeg, up to VIDEO_SECS). q or Esc stops it early.
play_video :: proc(app: ^App, url: string) {
	fmt.print("\x1b[2J\x1b[H")
	cstr := strings.clone_to_cstring(url, context.temp_allocator)
	if ame_media_play_video(cstr, u32(app.cols), u32(app.rows - 1), VIDEO_SECS) != 0 {
		set_message(app, "動画を再生できませんでした（ffmpeg が必要です）")
	} else {
		set_message(app, "動画の再生が終わりました")
	}
	fmt.print("\x1b[2J")
}

// Extension check on the URL path (ignores any query string).
url_ext_in :: proc(url: string, exts: []string) -> bool {
	path := url
	if i := strings.index_byte(path, '?'); i >= 0 {
		path = path[:i]
	}
	lower := strings.to_lower(path, context.temp_allocator)
	for e in exts {
		if strings.has_suffix(lower, e) {
			return true
		}
	}
	return false
}

is_image_url :: proc(url: string) -> bool {
	return url_ext_in(url, {".png", ".jpg", ".jpeg", ".gif", ".webp"})
}

is_video_url :: proc(url: string) -> bool {
	return url_ext_in(url, {".mp4", ".webm", ".mkv", ".mov", ".m4v"})
}

clear_digits :: proc(app: ^App) {
	app.num = 0
	app.num_digits = 0
}

start_address :: proc(app: ^App, select_all: bool) {
	tab := &app.tabs[app.active]
	app.mode = .Address
	clear(&app.input)
	append(&app.input, ..transmute([]u8)tab_url(tab^))
	app.cursor = len(app.input)
	app.select_all = select_all
}

start_find :: proc(app: ^App) {
	app.mode = .Find
	clear(&app.input)
	append(&app.input, ..transmute([]u8)app.find)
	app.cursor = len(app.input)
	app.select_all = false
}

// Scrolls to the next line (wrapping) that contains app.find, ignoring case.
find_next :: proc(app: ^App) {
	tab := &app.tabs[app.active]
	if tab.real != 0 {
		ok := ame_chrome_find(raw_data(app.find), len(app.find)) != 0
		set_message(app, fmt.tprintf("一致: %s" if ok else "見つかりません: %s", app.find))
		return
	}
	lines := tab.page.lines
	if app.find == "" || len(lines) == 0 {
		return
	}
	for step in 1 ..= len(lines) {
		idx := (tab.scroll + step) % len(lines)
		if contains_any_range(find_ranges(lines[idx], app.find)) {
			tab.scroll = idx
			set_message(app, fmt.tprintf("一致: %s", app.find))
			return
		}
	}
	set_message(app, fmt.tprintf("見つかりません: %s", app.find))
}

contains_any_range :: proc(hl: []bool) -> bool {
	for v in hl {
		if v {
			return true
		}
	}
	return false
}

// Mouse: wheel scrolls; a left click acts on whatever is under the pointer.
handle_mouse :: proc(app: ^App, k: Key) {
	if app.tabs[app.active].real != 0 && (in_page(app, k.my, k.mx) || app.dragging) {
		if k.press && !k.motion && app.mode != .Normal {
			app.mode = .Normal
			app.dirty = true
		}
		real_mouse(app, k)
		return
	}
	if k.motion || (!k.press && k.mb != 64 && k.mb != 65) {
		return
	}
	app.dirty = true
	if k.mb >= 64 && k.mx <= side_width(app) {
		// The wheel over the tab column steps through the tabs.
		app.active = clamp(app.active + (1 if k.mb == 65 else -1), 0, len(app.tabs) - 1)
		return
	}
	if app.tabs[app.active].real != 0 && k.mb >= 64 {
		return
	}
	if k.mb == 64 {
		app.tabs[app.active].scroll -= WHEEL_STEP
		return
	}
	if k.mb == 65 {
		app.tabs[app.active].scroll += WHEEL_STEP
		return
	}
	if !k.press || k.mb != 0 {
		return
	}
	h, ok := hit_at(app, k.my, k.mx)
	if !ok {
		if app.mode != .Normal {
			app.mode = .Normal
		}
		return
	}
	if app.mode != .Normal && h.kind != .Address {
		app.mode = .Normal
	}
	switch h.kind {
	case .Tab:
		app.active = h.n
	case .Tab_Close:
		close_tab(app, h.n)
	case .New_Tab:
		new_tab(app)
	case .Back:
		back(app)
	case .Forward:
		forward(app)
	case .Reload:
		reload(app)
	case .Engine:
		toggle_real(app)
	case .Address:
		start_address(app, true)
	case .Link:
		open_item(app, h.n)
	}
}

// Edits the address or find text. Returns false to quit.
handle_text_edit :: proc(app: ^App, k: Key) -> bool {
	#partial switch k.kind {
	case .Quit:
		return false
	case .Paste:
		if app.select_all {
			clear(&app.input)
			app.cursor = 0
			app.select_all = false
		}
		for c in transmute([]u8)k.paste {
			if c >= 0x20 && c != 0x7f {
				inject_at(&app.input, app.cursor, c)
				app.cursor += 1
			}
		}
	case .Backspace:
		if app.select_all {
			clear(&app.input)
			app.cursor = 0
		} else if app.cursor > 0 {
			// Remove one whole UTF-8 character before the cursor.
			for app.cursor > 0 {
				app.cursor -= 1
				c := app.input[app.cursor]
				ordered_remove(&app.input, app.cursor)
				if (c & 0xC0) != 0x80 {
					break
				}
			}
		}
		app.select_all = false
	case .Delete:
		if app.select_all {
			clear(&app.input)
			app.cursor = 0
		} else if app.cursor < len(app.input) {
			end := app.cursor + 1
			for end < len(app.input) && (app.input[end] & 0xC0) == 0x80 {
				end += 1
			}
			remove_range(&app.input, app.cursor, end)
		}
		app.select_all = false
	case .Left:
		app.select_all = false
		if app.cursor > 0 {
			app.cursor -= 1
			for app.cursor > 0 && (app.input[app.cursor] & 0xC0) == 0x80 {
				app.cursor -= 1
			}
		}
	case .Right:
		app.select_all = false
		if app.cursor < len(app.input) {
			app.cursor += 1
			for app.cursor < len(app.input) && (app.input[app.cursor] & 0xC0) == 0x80 {
				app.cursor += 1
			}
		}
	case .Home:
		app.select_all = false
		app.cursor = 0
	case .End:
		app.select_all = false
		app.cursor = len(app.input)
	case .Text:
		if app.select_all {
			clear(&app.input)
			app.cursor = 0
			app.select_all = false
		}
		text := k.text
		inserted := text[:k.n]
		for c, i in inserted {
			inject_at(&app.input, app.cursor + i, c)
		}
		app.cursor += k.n
	case .Ctrl:
		switch k.text[0] {
		case 'c':
			return false
		case 'a':
			app.select_all = true
		case 'u':
			clear(&app.input)
			app.cursor = 0
			app.select_all = false
		}
	}
	return true
}

// Returns false when the app should quit.
handle_key :: proc(app: ^App, k: Key) -> bool {
	#partial switch k.kind {
	case .Mouse:
		handle_mouse(app, k)
		return true
	case .Graphics_Reply:
		ame_chrome_frame_done()
		return true
	case .None:
		return true
	}
	app.dirty = true
	if t := app.tabs[app.active].real; t != 0 && ame_chrome_flags(t) & FLAG_DIALOG != 0 {
		// The page waits until its question is answered.
		if k.kind == .Quit {
			return false
		}
		yes := k.kind == .Enter || (k.kind == .Text && (k.text[0] == 'y' || k.text[0] == 'Y'))
		if yes || k.kind == .Esc || (k.kind == .Text && (k.text[0] == 'n' || k.text[0] == 'N')) {
			ame_chrome_dialog(t, yes)
		}
		return true
	}
	if app.mode == .Address {
		if k.kind == .Esc {
			app.mode = .Normal
			return true
		}
		if k.kind == .Enter {
			target := resolve_input(string(app.input[:]))
			app.mode = .Normal
			navigate(app, target)
			return true
		}
		return handle_text_edit(app, k)
	}
	if app.mode == .Find {
		if k.kind == .Esc {
			app.mode = .Normal
			return true
		}
		if k.kind == .Enter {
			app.find = strings.clone(string(app.input[:]))
			find_next(app)
			return true
		}
		return handle_text_edit(app, k)
	}

	tab := &app.tabs[app.active]
	// Browser keys work in both modes; in real mode every other key belongs to the page.
	if k.mods & MOD_ALT != 0 && (k.kind == .Left || k.kind == .Right) {
		if k.kind == .Left {
			back(app)
		} else {
			forward(app)
		}
		return true
	}
	if k.mods == MOD_ALT && k.kind == .Text && k.text[0] >= '1' && k.text[0] <= '9' {
		app.active = min(int(k.text[0] - '1'), len(app.tabs) - 1)
		return true
	}
	if k.mods & MOD_CTRL != 0 && (k.kind == .PageUp || k.kind == .PageDown) {
		app.active = (app.active + (1 if k.kind == .PageDown else len(app.tabs) - 1)) % len(app.tabs)
		return true
	}
	if k.kind == .Ctrl {
		switch k.text[0] {
		case 'c':
			if tab.real == 0 {
				return false
			}
			copy_selection(app)
			return true
		case 'e':
			toggle_real(app)
			return true
		case 'l':
			start_address(app, true)
			return true
		case 't':
			new_tab(app)
			return true
		case 'w':
			close_tab(app, app.active)
			return true
		case 'r':
			reload(app)
			return true
		case 'f':
			start_find(app)
			return true
		}
	}
	if tab.real != 0 && k.kind != .Quit {
		app.dirty = false
		if app.message != "" {
			set_message(app, "")
			app.dirty = true
		}
		real_key(k)
		return true
	}
	page_h := page_rows(app)
	#partial switch k.kind {
	case .Quit:
		return false
	case .Enter:
		if app.num_digits > 0 {
			n := app.num
			clear_digits(app)
			open_item(app, n)
		}
	case .Backspace:
		if app.num_digits > 0 {
			app.num /= 10
			app.num_digits -= 1
		} else {
			back(app)
		}
	case .Esc:
		clear_digits(app)
		app.find = ""
	case .Tab:
		app.active = (app.active + 1) % len(app.tabs)
	case .Up:
		tab.scroll -= 1
	case .Down:
		tab.scroll += 1
	case .PageUp:
		tab.scroll -= page_h
	case .PageDown:
		tab.scroll += page_h
	case .Home:
		tab.scroll = 0
	case .End:
		tab.scroll = max(len(tab.page.lines), 0)
	case .Text:
		if k.n != 1 || k.mods != 0 {
			return true
		}
		ch := k.text[0]
		switch {
		case ch >= '0' && ch <= '9':
			if app.num < 100000 {
				app.num = app.num * 10 + int(ch - '0')
				app.num_digits += 1
			}
		case ch == 'j':
			tab.scroll += 1
		case ch == 'k':
			tab.scroll -= 1
		case ch == ' ':
			tab.scroll += page_h
		case ch == 'o' || ch == '/':
			start_address(app, true)
		case ch == 'f':
			start_find(app)
		case ch == 'n':
			find_next(app)
		case ch == 'b':
			back(app)
		case ch == 'r':
			reload(app)
		case ch == 't':
			new_tab(app)
		case ch == 'w':
			close_tab(app, app.active)
		case ch == ']':
			app.active = (app.active + 1) % len(app.tabs)
		case ch == '[':
			app.active = (app.active + len(app.tabs) - 1) % len(app.tabs)
		case ch == 'B':
			navigate(app, "about:bookmarks")
		case ch == 'H':
			navigate(app, "about:history")
		case ch == 'q':
			return false
		}
	}
	return true
}

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "login" {
		// An ordinary window on ame's profile; what is signed in there stays signed in for real mode.
		url := resolve_input(os.args[2]) if len(os.args) > 2 else "https://accounts.google.com/"
		switch ame_chrome_login(strings.clone_to_cstring(url)) {
		case 0:
			return
		case -3:
			fmt.eprintln("本物モードを使っている ame をすべて終了してから、もう一度実行してください")
		case:
			fmt.eprintln("Chromium を開けませんでした（chromium か Google Chrome が必要です）")
		}
		os.exit(1)
	}
	app: App
	app.sites = load_sites()
	app.dirty = true
	app.cols, app.rows = term_size()
	append(&app.tabs, Tab{})

	start := HOME_PAGE
	if len(os.args) > 1 {
		start = resolve_input(os.args[1])
	}

	ame_tty_raw()
	ame_media_probe()
	mouse_on()
	fmt.print("\x1b[?1049h") // alternate screen: the browser leaves no scrollback behind
	navigate(&app, start, .Replace)

	for {
		cols, rows := term_size()
		if cols != app.cols || rows != app.rows {
			app.cols, app.rows = cols, rows
			app.dirty = true
			fmt.print("\x1b[2J")
		}
		ensure_layout(&app)
		sync_real(&app)
		pump_real(&app)
		if app.dirty {
			app.dirty = false
			render(&app)
		}
		if ame_tty_wait(ame_chrome_timeout()) && !handle_key(&app, read_key()) {
			break
		}
		free_all(context.temp_allocator)
	}

	ame_chrome_stop()
	mouse_off()
	fmt.print("\x1b_Ga=d,d=A,q=2\x1b\\\x1b[0m\x1b[?25h\x1b[?1049l")
	ame_tty_restore()
}

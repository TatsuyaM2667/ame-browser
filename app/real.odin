package ame

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Real mode: headless Chromium draws the page (media/src/chrome.rs). A tab with real != 0 shows it.
foreign import chrome "../lib/libame_media.a"

foreign chrome {
	ame_media_probe       :: proc() ---
	ame_chrome_start      :: proc() -> i32 ---
	ame_chrome_stop       :: proc() ---
	ame_chrome_login      :: proc(url: cstring) -> i32 ---
	ame_chrome_open       :: proc(url: cstring) -> i32 ---
	ame_chrome_navigate   :: proc(tab: i32, url: cstring) ---
	ame_chrome_go         :: proc(tab: i32, dir: i32) -> i32 ---
	ame_chrome_close      :: proc(tab: i32) ---
	ame_chrome_show       :: proc(tab: i32, w, h: u32) ---
	ame_chrome_pump       :: proc(top, left, cols, rows: u32) -> i32 ---
	ame_chrome_timeout    :: proc() -> i32 ---
	ame_chrome_frame_done :: proc() ---
	ame_chrome_flags      :: proc(tab: i32) -> i32 ---
	ame_chrome_text       :: proc(tab: i32, what: i32, buf: [^]u8, cap: uint) -> uint ---
	ame_chrome_popup      :: proc() -> i32 ---
	ame_chrome_dialog     :: proc(tab: i32, accept: bool) ---
	ame_chrome_mouse      :: proc(kind, button, x, y: i32, mods: u32) ---
	ame_chrome_key        :: proc(key: i32, ch: u32, mods: u32) ---
	ame_chrome_paste      :: proc(text: [^]u8, len: uint) ---
	ame_chrome_find       :: proc(text: [^]u8, len: uint) -> i32 ---
	ame_chrome_copy       :: proc() -> i32 ---
}

FLAG_LOADING :: 4
FLAG_DIALOG  :: 8

// First screen row of the page, and how many rows the UI takes in total.
PAGE_TOP :: 3
UI_ROWS  :: 4

// A page with scripts whose text is under 1% of its HTML, and short, is an app that reading mode cannot
// show. Measured: YouTube, X, Discord, Spotify have 0-0.3%; Wikipedia, GitHub, Qiita, HN have 1.6% or more.
THIN_SHARE :: 100
THIN_TEXT  :: 1500

Real_Text :: enum i32 {
	Url,
	Title,
	Dialog,
}

real_text :: proc(tab: i32, what: Real_Text) -> string {
	buf := make([]u8, 8192, context.temp_allocator)
	return string(buf[:ame_chrome_text(tab, i32(what), raw_data(buf), len(buf))])
}

tab_url :: proc(t: Tab) -> string {
	return real_text(t.real, .Url) if t.real != 0 else t.page.url
}

url_host :: proc(url: string) -> string {
	i := strings.index(url, "://")
	if i < 0 {
		return ""
	}
	h := url[i + 3:]
	if j := strings.index_any(h, "/?#"); j >= 0 {
		h = h[:j]
	}
	return strings.trim_prefix(h, "www.")
}

// Sites where the user chose a mode: "real host" or "read host" per line.
sites_path :: proc() -> string {
	return fmt.tprintf("%s/ame/sites", data_dir())
}

// The same folder as data_home in media/src/chrome.rs.
data_dir :: proc() -> string {
	if data := os.get_env("XDG_DATA_HOME", context.temp_allocator); data != "" {
		return data
	}
	when ODIN_OS == .Windows {
		return os.get_env("LOCALAPPDATA", context.temp_allocator)
	} else {
		return fmt.tprintf("%s/.local/share", os.get_env("HOME", context.temp_allocator))
	}
}

parse_sites :: proc(text: string) -> map[string]bool {
	sites: map[string]bool
	for line in strings.split_lines(text, context.temp_allocator) {
		mode, _, host := strings.partition(line, " ")
		if host != "" && (mode == "real" || mode == "read") {
			sites[strings.clone(host)] = mode == "real"
		}
	}
	return sites
}

load_sites :: proc() -> map[string]bool {
	data, err := os.read_entire_file_from_path(sites_path(), context.temp_allocator)
	return parse_sites(string(data)) if err == nil else nil
}

remember_site :: proc(app: ^App, url: string, real: bool) {
	host := url_host(url)
	// The search page is opened from everywhere; one bot check must not move all searches to Chromium.
	if host == "" || strings.contains(host, " ") || strings.has_prefix(url, LITE_URL) {
		return
	}
	if host in app.sites {
		app.sites[host] = real
	} else {
		app.sites[strings.clone(host)] = real
	}
	b := strings.builder_make(context.temp_allocator)
	for h, r in app.sites {
		fmt.sbprintf(&b, "%s %s\n", "real" if r else "read", h)
	}
	path := sites_path()
	os.make_directory_all(filepath.dir(path))
	if os.write_entire_file(path, transmute([]byte)strings.to_string(b)) != nil {
		set_message(app, fmt.tprintf("サイトの設定を保存できませんでした: %s", path))
	}
}

// True if the page has scripts but almost no text: its content is drawn by JavaScript.
needs_scripts :: proc(p: Page) -> bool {
	if strings.has_prefix(p.url, "about:") || !strings.contains(string(p.raw), "<script") {
		return false
	}
	n := 0
	for line in p.lines {
		in_number := false // link numbers are ours, not the page's text
		for r in line {
			switch r {
			case 0x02, '[':
				in_number = true
			case 0x03, ']':
				in_number = false
			case ' ', 0x04:
			case:
				n += 0 if in_number else 1
			}
		}
	}
	return n < THIN_TEXT && n * THIN_SHARE < len(p.raw)
}

// Page area in pixels. Without a pixel size from the terminal a cell counts as 8x16.
cell_size :: proc() -> (w, h: int) {
	s: [4]u16
	if ame_tty_size(&s) && s[2] >= s[0] && s[3] >= s[1] {
		return int(s[2]) / int(s[0]), int(s[3]) / int(s[1])
	}
	return 8, 16
}

page_rows :: proc(app: ^App) -> int {
	return max(app.rows - UI_ROWS, 1)
}

// Makes Chromium send pictures of the active tab, or stop when it is in reading mode.
sync_real :: proc(app: ^App) {
	cw, ch := cell_size()
	ame_chrome_show(app.tabs[app.active].real, u32(page_cols(app) * cw), u32(page_rows(app) * ch))
}

// Opens url in Chromium in this tab. Returns false (with a message) if that is not possible.
open_real :: proc(app: ^App, tab: ^Tab, url: string) -> bool {
	if !strings.has_prefix(url, "http://") && !strings.has_prefix(url, "https://") {
		set_message(app, "本物モードで開けるのは http / https のページだけです")
		return false
	}
	curl := strings.clone_to_cstring(url, context.temp_allocator)
	if tab.real != 0 {
		ame_chrome_navigate(tab.real, curl)
		return true
	}
	set_message(app, fmt.tprintf("Chromium で読み込み中: %s", url))
	render(app)
	switch ame_chrome_start() {
	case -1:
		set_message(app, "本物モードには Chromium が必要です（Chrome でも可。AME_CHROMIUM で場所を指定できます）")
		return false
	case -2:
		set_message(app, "Chromium を起動できませんでした（別の ame か ame login が使用中かもしれません）")
		return false
	}
	tab.real = ame_chrome_open(curl)
	if tab.real == 0 {
		set_message(app, "Chromium でページを開けませんでした")
		return false
	}
	set_message(app, "")
	return true
}

close_real :: proc(tab: ^Tab) {
	if tab.real != 0 {
		ame_chrome_close(tab.real)
		tab.real = 0
	}
}

// Switches the page between reading and real mode and remembers the choice for the site.
toggle_real :: proc(app: ^App) {
	tab := &app.tabs[app.active]
	url := strings.clone(tab_url(tab^), context.temp_allocator)
	if tab.real != 0 {
		remember_site(app, url, false)
		navigate(app, url, .Replace)
	} else if open_real(app, tab, url) {
		remember_site(app, url, true)
	}
}

// Takes in what Chromium reported: pictures, titles, windows opened or closed by pages.
pump_real :: proc(app: ^App) {
	if ame_chrome_pump(PAGE_TOP, u32(side_width(app) + 1), u32(page_cols(app)), u32(page_rows(app))) != 0 {
		app.dirty = true
	}
	for id := ame_chrome_popup(); id != 0; id = ame_chrome_popup() {
		append(&app.tabs, Tab{real = id})
		app.active = len(app.tabs) - 1
		app.dirty = true
	}
	#reverse for t, i in app.tabs {
		if t.real != 0 && ame_chrome_flags(t.real) < 0 {
			app.tabs[i].real = 0
			close_tab(app, i)
			app.dirty = true
		}
	}
}

// Copies what is selected on the page to the clipboard.
copy_selection :: proc(app: ^App) {
	set_message(app, "コピーしました" if ame_chrome_copy() != 0 else "選択されている文字がありません")
}

// Sends a key to the page. Returns false for keys the page cannot use.
real_key :: proc(k: Key) -> bool {
	code: i32
	#partial switch k.kind {
	case .Text:
		for r in string_of(k) {
			ame_chrome_key(0, u32(r), k.mods)
			break
		}
		return true
	case .Ctrl:
		ame_chrome_key(0, u32(k.text[0]), k.mods | MOD_CTRL)
		return true
	case .Paste:
		ame_chrome_paste(raw_data(k.paste), len(k.paste))
		return true
	case .Enter:
		code = 1
	case .Backspace:
		code = 2
	case .Delete:
		code = 3
	case .Esc:
		code = 4
	case .Tab:
		code = 5
	case .Up:
		code = 6
	case .Down:
		code = 7
	case .Left:
		code = 8
	case .Right:
		code = 9
	case .Home:
		code = 10
	case .End:
		code = 11
	case .PageUp:
		code = 12
	case .PageDown:
		code = 13
	case:
		return false
	}
	ame_chrome_key(code, 0, k.mods)
	return true
}

in_page :: proc(app: ^App, row, col: int) -> bool {
	return col > side_width(app) && row >= PAGE_TOP && row < PAGE_TOP + page_rows(app)
}

// Sends a mouse event to the page. A drag that leaves the page area still ends on the page.
real_mouse :: proc(app: ^App, k: Key) {
	cw, ch := cell_size()
	x := i32(clamp((2 * (k.mx - side_width(app)) - 1) * cw / 2, 0, page_cols(app) * cw - 1))
	y := i32(clamp((2 * (k.my - PAGE_TOP) + 1) * ch / 2, 0, page_rows(app) * ch - 1))
	button := i32(k.mb)
	switch {
	case k.mb == 64 || k.mb == 65:
		ame_chrome_mouse(3, 1 if k.mb == 65 else -1, x, y, k.mods)
	case k.motion:
		ame_chrome_mouse(2, button, x, y, k.mods)
	case k.press:
		app.dragging = true
		ame_chrome_mouse(0, button, x, y, k.mods)
	case:
		app.dragging = false
		ame_chrome_mouse(1, button, x, y, k.mods)
	}
}

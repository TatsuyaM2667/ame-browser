package ame

import "core:fmt"
import "core:strings"

// Terminal input, per operating system in media/src/sys.rs.
foreign import media_tty "../lib/libame_media.a"
foreign media_tty {
	ame_tty_raw     :: proc() ---
	ame_tty_restore :: proc() ---
	ame_tty_size    :: proc(out: ^[4]u16) -> bool ---
	ame_tty_wait    :: proc(timeout_ms: i32) -> bool ---
	ame_tty_read    :: proc() -> i32 ---
	ame_tty_ready   :: proc() -> bool ---
}

// Current terminal size as (cols, rows); falls back to 80x24.
term_size :: proc() -> (cols, rows: int) {
	s: [4]u16
	if ame_tty_size(&s) {
		return int(s[0]), int(s[1])
	}
	return 80, 24
}

// Mouse reporting with SGR coordinates (1006): press, release, wheel and movement (1003, for hover
// and dragging in real mode). Bracketed paste (2004) keeps pasted text apart from typing.
mouse_on :: proc() {
	fmt.print("\x1b[?1003h\x1b[?1006h\x1b[?2004h")
}

mouse_off :: proc() {
	fmt.print("\x1b[?2004l\x1b[?1006l\x1b[?1003l")
}

Key_Kind :: enum {
	None,
	Text,
	Ctrl, // Ctrl plus a letter; the letter is in text[0]
	Enter,
	Backspace,
	Delete,
	Esc,
	Tab,
	Up,
	Down,
	Left,
	Right,
	Home,
	End,
	PageUp,
	PageDown,
	Mouse,
	Paste,
	Graphics_Reply, // the terminal answered a picture
	Quit,
}

// Modifier bits, as Chromium numbers them.
MOD_ALT   :: 1
MOD_CTRL  :: 2
MOD_SHIFT :: 8

Key :: struct {
	kind:   Key_Kind,
	text:   [4]u8, // one UTF-8 character when kind == .Text
	n:      int,
	// Mouse: button (0 left, 1 middle, 2 right, 64 wheel up, 65 wheel down), 1-based cell, press or release.
	mb:     int,
	mx, my: int,
	press:  bool,
	motion: bool,
	mods:   u32,
	paste:  string, // temp allocator
}

string_of :: proc(k: Key) -> string {
	text := k.text
	return strings.clone(string(text[:k.n]), context.temp_allocator)
}

// Terminals send modifiers as 1 + (1 shift, 2 alt, 4 ctrl).
decode_mods :: proc(m: int) -> (mods: u32) {
	bits := m - 1
	if bits <= 0 {
		return
	}
	mods |= MOD_SHIFT if bits & 1 != 0 else 0
	mods |= MOD_ALT if bits & 2 != 0 else 0
	mods |= MOD_CTRL if bits & 4 != 0 else 0
	return
}

// Turns the parameters and final byte of "ESC [ ..." into a key. Unknown sequences give .None.
decode_csi :: proc(params: string, final: u8) -> (k: Key) {
	vals: [4]int
	field := 0
	is_mouse := strings.has_prefix(params, "<")
	for c in transmute([]u8)(params[1:] if is_mouse else params) {
		if c == ';' {
			field += 1
		} else if c >= '0' && c <= '9' && field < len(vals) {
			vals[field] = min(vals[field] * 10 + int(c - '0'), 100000)
		} else if c != ';' {
			return
		}
	}
	if is_mouse {
		if final != 'M' && final != 'm' {
			return
		}
		b := vals[0]
		k.kind = .Mouse
		k.press = final == 'M'
		k.motion = b & 32 != 0
		k.mods |= MOD_SHIFT if b & 4 != 0 else 0
		k.mods |= MOD_ALT if b & 8 != 0 else 0
		k.mods |= MOD_CTRL if b & 16 != 0 else 0
		k.mb = b &~ (4 | 8 | 16 | 32)
		k.mx, k.my = vals[1], vals[2]
		return
	}
	k.mods = decode_mods(vals[1])
	switch final {
	case 'A':
		k.kind = .Up
	case 'B':
		k.kind = .Down
	case 'C':
		k.kind = .Right
	case 'D':
		k.kind = .Left
	case 'H':
		k.kind = .Home
	case 'F':
		k.kind = .End
	case 'Z':
		k.kind = .Tab
		k.mods = MOD_SHIFT
	case '~':
		switch vals[0] {
		case 1, 7:
			k.kind = .Home
		case 3:
			k.kind = .Delete
		case 4, 8:
			k.kind = .End
		case 5:
			k.kind = .PageUp
		case 6:
			k.kind = .PageDown
		case 200:
			k.kind = .Paste
		}
	}
	return
}

// Reads up to and without the terminator (or to end of input).
read_until :: proc(terminator: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for !strings.has_suffix(strings.to_string(b), terminator) {
		c := ame_tty_read()
		if c < 0 {
			break
		}
		strings.write_byte(&b, u8(c))
	}
	return strings.trim_suffix(strings.to_string(b), terminator)
}

read_utf8 :: proc(k: ^Key, first: i32) {
	k.kind = .Text
	k.text[0] = u8(first)
	k.n = 1
	size := 4 if first >= 0xF0 else 3 if first >= 0xE0 else 2 if first >= 0xC0 else 1
	for k.n < size {
		k.text[k.n] = u8(ame_tty_read())
		k.n += 1
	}
}

// Reads the rest of a sequence that started with ESC.
read_escape :: proc() -> (k: Key) {
	k.kind = .Esc
	// A lone Esc, or the start of a sequence?
	if !ame_tty_ready() {
		return
	}
	c := ame_tty_read()
	switch {
	case c == '_': // answer to a picture: ESC _ G ... ESC \
		reply := read_until("\x1b\\")
		return Key{kind = .Graphics_Reply if strings.has_prefix(reply, "G") else .None}
	case c == '[' || c == 'O':
		params := strings.builder_make(context.temp_allocator)
		for {
			f := ame_tty_read()
			if f < 0 {
				return Key{}
			}
			if f >= 0x40 && f <= 0x7E {
				k = decode_csi(strings.to_string(params), u8(f))
				break
			}
			strings.write_byte(&params, u8(f))
		}
		if k.kind == .Paste {
			k.paste = read_until("\x1b[201~")
		}
	case c >= 0x20 && c != 0x7f:
		read_utf8(&k, c)
		k.mods = MOD_ALT
	}
	return
}

read_key :: proc() -> Key {
	k: Key
	c := ame_tty_read()
	switch {
	case c < 0 || c == 17: // EOF, Ctrl-Q
		k.kind = .Quit
	case c == '\r' || c == '\n':
		k.kind = .Enter
	case c == 127 || c == 8:
		k.kind = .Backspace
	case c == '\t':
		k.kind = .Tab
	case c >= 1 && c <= 26:
		k.kind = .Ctrl
		k.text[0] = u8(c + 'a' - 1)
		k.n = 1
	case c == 27:
		return read_escape()
	case c >= 0x20:
		read_utf8(&k, c)
	}
	return k
}

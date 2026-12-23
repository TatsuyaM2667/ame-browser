//! ame core: HTML -> terminal text.
//! Allocation-free: the caller owns both buffers. Compiles natively (static lib)
//! and to wasm32-freestanding (same exported symbol).
//!
//! Output layout:  <rendered body> 0x1f "\n" then one "[n] K url\n" line per item.
//! K is 'a' (link), 'i' (image) or 'v' (video). Items appear in the body as "text[n]".
const std = @import("std");

const MAX_LINKS = 512;
const LINK_SEP: u8 = 0x1f;
// Zero-width markers around link text, so a UI can map clicks to link numbers.
// Layout: 0x02 <digits> 0x03 <link text> 0x04 "[n]"
const LINK_START: u8 = 0x02;
const LINK_NUM_END: u8 = 0x03;
const LINK_END: u8 = 0x04;
const DEFAULT_WIDTH = 80;

const PARA_TAGS = [_][]const u8{ "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "table", "blockquote", "pre", "section", "article", "header", "footer", "hr" };
const LINE_TAGS = [_][]const u8{ "div", "tr", "dt", "dd" };
const SKIP_TAGS = [_][]const u8{ "script", "style", "head", "title", "select", "svg", "template", "noscript" };

const Entity = struct { name: []const u8, cp: u21 };
const ENTITIES = [_]Entity{
    .{ .name = "amp", .cp = '&' },
    .{ .name = "lt", .cp = '<' },
    .{ .name = "gt", .cp = '>' },
    .{ .name = "quot", .cp = '"' },
    .{ .name = "apos", .cp = '\'' },
    .{ .name = "nbsp", .cp = 0xA0 },
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

fn eqi(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn anyOf(name: []const u8, list: []const []const u8) bool {
    for (list) |s| {
        if (eqi(name, s)) return true;
    }
    return false;
}

const Char = struct { len: usize, cp: u21 };

/// The UTF-8 character at s[i]. An invalid byte counts as one U+FFFD.
fn charAt(s: []const u8, i: usize) Char {
    const bad = Char{ .len = 1, .cp = 0xFFFD };
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return bad;
    if (i + n > s.len) return bad;
    return .{ .len = n, .cp = std.unicode.utf8Decode(s[i .. i + n]) catch return bad };
}

/// CJK and emoji take two columns. Keep in step with rune_width in app/ui.odin.
fn isWide(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD => true,
        else => false,
    };
}

/// Display columns of a UTF-8 string.
fn cols(bytes: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const ch = charAt(bytes, i);
        n += if (isWide(ch.cp)) 2 else 1;
        i += ch.len;
    }
    return n;
}

/// Columns of the word starting at `start`, up to the next space, tag or wide character
/// (CJK text has no spaces, so a line may break before any wide character).
fn wordCols(html: []const u8, start: usize) usize {
    var n: usize = 0;
    var k = start;
    while (k < html.len and !isSpace(html[k]) and html[k] != '<') {
        const ch = charAt(html, k);
        if (isWide(ch.cp)) return if (n == 0) 2 else n;
        n += 1;
        k += ch.len;
    }
    return n;
}

fn hasPrefixAt(html: []const u8, at: usize, p: []const u8) bool {
    return at + p.len <= html.len and std.mem.eql(u8, html[at .. at + p.len], p);
}

fn find(html: []const u8, from: usize, needle: []const u8) ?usize {
    var k = from;
    while (k + needle.len <= html.len) : (k += 1) {
        if (hasPrefixAt(html, k, needle)) return k;
    }
    return null;
}

/// Index of "</name" (case-insensitive) at or after `from`.
fn findCloseTag(html: []const u8, from: usize, name: []const u8) ?usize {
    var k = from;
    while (k + 2 + name.len <= html.len) : (k += 1) {
        if (html[k] == '<' and html[k + 1] == '/' and eqi(html[k + 2 .. k + 2 + name.len], name)) return k;
    }
    return null;
}

/// Byte range of the value of attribute `name` inside a tag's body html[from..to].
fn attrRange(html: []const u8, from: usize, to: usize, name: []const u8) ?[2]usize {
    var k = from + 1;
    while (k + name.len <= to) : (k += 1) {
        if (!eqi(html[k .. k + name.len], name) or !isSpace(html[k - 1])) continue;
        var v = k + name.len;
        while (v < to and isSpace(html[v])) : (v += 1) {}
        if (v >= to or html[v] != '=') continue;
        v += 1;
        while (v < to and isSpace(html[v])) : (v += 1) {}
        if (v >= to) return null;
        if (html[v] == '"' or html[v] == '\'') {
            const q = html[v];
            var e = v + 1;
            while (e < to and html[e] != q) : (e += 1) {}
            return .{ v + 1, e };
        }
        var e = v;
        while (e < to and !isSpace(html[e])) : (e += 1) {}
        return .{ v, e };
    }
    return null;
}

const Decoded = struct { consumed: usize, buf: [4]u8, len: usize };

/// Decodes "&name;" / "&#N;" / "&#xH;" at html[i]. Null if not a known entity.
fn decodeEntity(html: []const u8, i: usize) ?Decoded {
    var j = i + 1;
    while (j < html.len and j < i + 12 and html[j] != ';') : (j += 1) {}
    if (j >= html.len or html[j] != ';') return null;
    const name = html[i + 1 .. j];
    var cp: u21 = 0;
    if (name.len > 1 and name[0] == '#') {
        const hex = name[1] == 'x' or name[1] == 'X';
        const digits = if (hex) name[2..] else name[1..];
        const base: u8 = if (hex) 16 else 10;
        if (digits.len == 0) return null;
        var v: u32 = 0;
        for (digits) |d| {
            const dv = std.fmt.charToDigit(d, base) catch return null;
            v = v * base + dv;
            if (v > 0x10FFFF) return null;
        }
        cp = @intCast(v);
    } else {
        var found: ?u21 = null;
        for (ENTITIES) |e| {
            if (std.mem.eql(u8, name, e.name)) {
                found = e.cp;
                break;
            }
        }
        cp = found orelse return null;
    }
    // Never let a page smuggle terminal control codes (ESC, C1) in as entities.
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xA0)) return null;
    var d = Decoded{ .consumed = j + 1 - i, .buf = undefined, .len = 0 };
    d.len = std.unicode.utf8Encode(cp, &d.buf) catch return null;
    return d;
}

/// Writes n in decimal into the tail of tmp and returns that slice.
fn numStr(n: usize, tmp: *[24]u8) []const u8 {
    var k: usize = tmp.len;
    var v = n;
    while (true) {
        k -= 1;
        tmp[k] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    return tmp[k..];
}

const Renderer = struct {
    out: []u8,
    width: usize,
    len: usize = 0,
    col: usize = 0,
    pending_space: bool = false,
    link_starts: [MAX_LINKS]usize = undefined,
    link_ends: [MAX_LINKS]usize = undefined,
    link_kinds: [MAX_LINKS]u8 = undefined, // 'a' link, 'i' image, 'v' video
    link_count: usize = 0,
    cur_link: ?usize = null,

    /// Records a numbered item (link/image/video) and returns its 1-based number, or 0 if full.
    fn addItem(self: *Renderer, kind: u8, start: usize, end: usize) usize {
        if (self.link_count >= MAX_LINKS) return 0;
        self.link_starts[self.link_count] = start;
        self.link_ends[self.link_count] = end;
        self.link_kinds[self.link_count] = kind;
        self.link_count += 1;
        return self.link_count;
    }

    /// Drops bytes silently once the output buffer is full.
    fn put(self: *Renderer, b: u8) void {
        if (self.len < self.out.len) {
            self.out[self.len] = b;
            self.len += 1;
        }
    }

    fn raw(self: *Renderer, bytes: []const u8) void {
        for (bytes) |b| self.put(b);
        self.col += cols(bytes);
        self.pending_space = false;
    }

    /// Ensures n trailing newlines (no leading blank lines at the top).
    fn breakLines(self: *Renderer, n: usize) void {
        self.col = 0;
        self.pending_space = false;
        if (self.len == 0) return;
        var have: usize = 0;
        while (have < self.len and self.out[self.len - 1 - have] == '\n') have += 1;
        while (have < n) : (have += 1) self.put('\n');
    }

    /// Emits one visible character/word piece, wrapping at word boundaries.
    fn word(self: *Renderer, html: []const u8, i: usize, bytes: []const u8) void {
        if (self.pending_space) {
            self.pending_space = false;
            if (self.col > 0) {
                if (self.col + 1 + wordCols(html, i) > self.width) {
                    self.breakLines(1);
                } else {
                    self.put(' ');
                    self.col += 1;
                }
            }
        }
        // Hard wrap for words longer than the line.
        const w = cols(bytes);
        if (self.col + w > self.width and self.col > 0) self.breakLines(1);
        for (bytes) |b| self.put(b);
        self.col += w;
    }

    fn marker(self: *Renderer, html: []const u8, at: usize, n: usize) void {
        var tmp: [24]u8 = undefined;
        const digits = numStr(n, &tmp);
        var buf: [26]u8 = undefined;
        buf[0] = '[';
        for (digits, 0..) |d, k| buf[1 + k] = d;
        buf[1 + digits.len] = ']';
        self.word(html, at, buf[0 .. digits.len + 2]);
    }

    /// Handles the tag starting at html[start] == '<'. Returns the index after it.
    fn tag(self: *Renderer, html: []const u8, start: usize) usize {
        if (start + 1 >= html.len) return html.len;
        const c1 = html[start + 1];
        if (c1 == '!' or c1 == '?') {
            if (hasPrefixAt(html, start, "<!--")) {
                const end = find(html, start + 4, "-->") orelse return html.len;
                return end + 3;
            }
            var e = start;
            while (e < html.len and html[e] != '>') : (e += 1) {}
            return @min(e + 1, html.len);
        }

        var end = start + 1;
        while (end < html.len and html[end] != '>') : (end += 1) {}
        const next = @min(end + 1, html.len);

        var j = start + 1;
        const closing = html[j] == '/';
        if (closing) j += 1;
        var ne = j;
        while (ne < end and isNameChar(html[ne])) : (ne += 1) {}
        const name = html[j..ne];

        if (!closing and anyOf(name, &SKIP_TAGS)) {
            return findCloseTag(html, next, name) orelse html.len;
        }
        if (eqi(name, "br")) {
            self.breakLines(1);
        } else if (anyOf(name, &PARA_TAGS)) {
            self.breakLines(2);
        } else if (anyOf(name, &LINE_TAGS)) {
            self.breakLines(1);
        } else if (eqi(name, "li") and !closing) {
            self.breakLines(1);
            self.raw("* ");
        } else if (eqi(name, "a")) {
            if (closing) {
                if (self.cur_link) |n| {
                    self.cur_link = null;
                    self.put(LINK_END);
                    self.marker(html, next, n);
                }
            } else if (attrRange(html, start, end, "href")) |r| {
                const n = self.addItem('a', r[0], r[1]);
                if (n != 0) {
                    self.cur_link = n;
                    // Zero-width span start: LINK_START, the link number, LINK_NUM_END.
                    self.put(LINK_START);
                    var tmp: [24]u8 = undefined;
                    for (numStr(n, &tmp)) |d| self.put(d);
                    self.put(LINK_NUM_END);
                }
            }
        } else if (!closing and eqi(name, "img")) {
            // Alt text is the visible label; the marker points at the image URL.
            if (attrRange(html, start, end, "src")) |r| {
                const n = self.addItem('i', r[0], r[1]);
                if (attrRange(html, start, end, "alt")) |alt| {
                    self.run(html[alt[0]..alt[1]]);
                } else {
                    self.word(html, next, "image");
                }
                if (n != 0) self.marker(html, next, n);
            }
        } else if (!closing and (eqi(name, "video") or eqi(name, "source"))) {
            // <video src> or <source src> inside <video>: either way a playable item.
            if (attrRange(html, start, end, "src")) |r| {
                const n = self.addItem('v', r[0], r[1]);
                self.word(html, next, "video");
                if (n != 0) self.marker(html, next, n);
            }
        }
        return next;
    }

    fn run(self: *Renderer, html: []const u8) void {
        var i: usize = 0;
        while (i < html.len) {
            const c = html[i];
            if (c == '<') {
                i = self.tag(html, i);
            } else if (c == '&') {
                if (decodeEntity(html, i)) |d| {
                    self.word(html, i, d.buf[0..d.len]);
                    i += d.consumed;
                } else {
                    self.word(html, i, "&");
                    i += 1;
                }
            } else if (isSpace(c)) {
                self.pending_space = true;
                i += 1;
            } else {
                const ch = charAt(html, i);
                // Raw control codes, C1 included, never reach the terminal.
                if (ch.cp == 0xFFFD) {
                    self.word(html, i, "\u{FFFD}");
                } else if (ch.cp >= 0x20 and !(ch.cp >= 0x7f and ch.cp < 0xA0)) {
                    self.word(html, i, html[i .. i + ch.len]);
                }
                i += ch.len;
            }
        }
    }

    fn finish(self: *Renderer, html: []const u8) void {
        while (self.len > 0 and self.out[self.len - 1] == '\n') self.len -= 1;
        if (self.link_count == 0) return;
        self.put(LINK_SEP);
        self.put('\n');
        var tmp: [24]u8 = undefined;
        for (0..self.link_count) |n| {
            self.put('[');
            for (numStr(n + 1, &tmp)) |d| self.put(d);
            self.put(']');
            self.put(' ');
            self.put(self.link_kinds[n]);
            self.put(' ');
            for (html[self.link_starts[n]..self.link_ends[n]]) |b| self.put(b);
            self.put('\n');
        }
    }
};

/// Renders html into out[0..out_cap]. width 0 means 80. Returns bytes written.
export fn ame_render(html: [*]const u8, html_len: usize, width: usize, out: [*]u8, out_cap: usize) usize {
    const input = html[0..html_len];
    var r = Renderer{ .out = out[0..out_cap], .width = if (width == 0) DEFAULT_WIDTH else width };
    r.run(input);
    r.finish(input);
    return r.len;
}

test "paragraphs, entities, links and script skipping" {
    var buf: [512]u8 = undefined;
    const html = "<html><head><title>T</title></head><body><p>Hello &amp; <a href=\"/x\">world</a>!</p>" ++
        "<script>var a=1;</script><p>Second</p></body></html>";
    const n = ame_render(html.ptr, html.len, 80, &buf, buf.len);
    try std.testing.expectEqualStrings("Hello &\x02" ++ "1\x03 world\x04[1]!\n\nSecond\x1f\n[1] a /x\n", buf[0..n]);
}

test "images and videos are numbered with the links" {
    var buf: [512]u8 = undefined;
    const html = "<img src=\"a.png\" alt=\"Cat &amp; dog\"><video controls><source src=\"m.mp4\"></video>" ++
        "<a href=\"x\">go</a>";
    const n = ame_render(html.ptr, html.len, 80, &buf, buf.len);
    try std.testing.expectEqualStrings("Cat & dog[1]video[2]\x02" ++ "3\x03go\x04[3]\x1f\n[1] i a.png\n[2] v m.mp4\n[3] a x\n", buf[0..n]);
}

test "control characters cannot reach the terminal through entities" {
    var buf: [64]u8 = undefined;
    const html = "a&#27;[2Jb&#x9b;c\x1bd";
    const n = ame_render(html.ptr, html.len, 80, &buf, buf.len);
    try std.testing.expectEqualStrings("a&#27;[2Jb&#x9b;cd", buf[0..n]);
}

test "wide characters take two columns and are never split" {
    var buf: [128]u8 = undefined;
    const html = "ab 日本語の文章 cd";
    const n = ame_render(html.ptr, html.len, 9, &buf, buf.len);
    try std.testing.expectEqualStrings("ab 日本語\nの文章 cd", buf[0..n]);
}

test "raw C1 controls are dropped and invalid UTF-8 is replaced" {
    var buf: [64]u8 = undefined;
    const html = "a\xc2\x9b2Jb\xffc\xe3";
    const n = ame_render(html.ptr, html.len, 80, &buf, buf.len);
    try std.testing.expectEqualStrings("a2Jb\u{FFFD}c\u{FFFD}", buf[0..n]);
}

test "word wrapping at width" {
    var buf: [64]u8 = undefined;
    const html = "aaa bbb ccc ddd";
    const n = ame_render(html.ptr, html.len, 10, &buf, buf.len);
    try std.testing.expectEqualStrings("aaa bbb\nccc ddd", buf[0..n]);
}

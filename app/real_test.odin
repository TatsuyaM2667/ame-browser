package ame

import "core:strings"
import "core:testing"

@(test)
script_pages_need_real_mode :: proc(t: ^testing.T) {
	check :: proc(html: string) -> bool {
		p := Page{url = "https://a.jp/", raw = transmute([]byte)html}
		layout(&p, 80)
		return needs_scripts(p)
	}
	code := strings.repeat("x", 4000, context.temp_allocator)
	app := strings.concatenate({"<script>", code, "</script><a href=x>login</a>"}, context.temp_allocator)
	testing.expect(t, check(app))
	// A small text page with a script stays in reading mode, and so does a page without scripts.
	testing.expect(t, !check("<p>This domain is for use in documentation.</p><script>1</script>"))
	testing.expect(t, !check("<p>hi</p>"))
}

@(test)
escape_sequences_become_keys :: proc(t: ^testing.T) {
	k := decode_csi("1;3", 'D')
	testing.expect(t, k.kind == .Left && k.mods == MOD_ALT)
	k = decode_csi("6;5", '~')
	testing.expect(t, k.kind == .PageDown && k.mods == MOD_CTRL)
	k = decode_csi("<32;10;5", 'M') // dragging with the left button
	testing.expect(t, k.kind == .Mouse && k.motion && k.mb == 0 && k.mx == 10 && k.my == 5)
	k = decode_csi("<65;1;1", 'M')
	testing.expect(t, k.mb == 65 && !k.motion)
	testing.expect(t, decode_csi("?62;4", 'c').kind == .None)
	testing.expect(t, decode_csi("1;2;3;4;5;6", 'M').kind == .None)
}

@(test)
site_choices :: proc(t: ^testing.T) {
	sites := parse_sites("real x.com\nread a.jp:80\njunk\nother b.jp\n")
	testing.expect_value(t, len(sites), 2)
	testing.expect(t, sites["x.com"] && !sites["a.jp:80"])
	testing.expect_value(t, url_host("https://www.x.com/a?b"), "x.com")
	testing.expect_value(t, url_host("http://a.jp:80"), "a.jp:80")
	testing.expect_value(t, url_host("about:home"), "")
}

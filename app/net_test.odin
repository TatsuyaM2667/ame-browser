package ame

import "core:strings"
import "core:testing"

@(test)
search_words_go_to_lite :: proc(t: ^testing.T) {
	testing.expect_value(t, resolve_input("a b"), "https://lite.duckduckgo.com/lite/?q=a%20b")
	testing.expect_value(t, resolve_input("example.com"), "https://example.com")
}

@(test)
result_links_open_the_real_url :: proc(t: ^testing.T) {
	base := "https://lite.duckduckgo.com/lite/?q=x"
	testing.expect_value(t, resolve(base, "//duckduckgo.com/l/?uddg=https%3A%2F%2Fa.jp%2F%3Fb%3D1%26c%3D2&rut=9"), "https://a.jp/?b=1&c=2")
	// Only http(s) targets are unwrapped.
	bad := "https://duckduckgo.com/l/?uddg=file%3A%2F%2F%2Fetc%2Fpasswd&rut=9"
	testing.expect_value(t, resolve(base, bad), bad)
}

@(test)
next_page_form_becomes_a_link :: proc(t: ^testing.T) {
	html := `<p>r</p><form class="next_form" action="/lite/" method="post">
<input type="submit" class='navbutton' value="Next Page &gt;">
<input type="hidden" name="q" value="a &amp; b">
<input type="hidden" name="nextParams" value="">
<input name="kl" value="wt-wt" type="hidden"></form><input name="other" value="1">`
	p := Page{raw = lite_page(transmute([]byte)html)}
	layout(&p, 80)
	testing.expect_value(t, len(p.items), 1)
	testing.expect_value(t, p.items[0].url, "https://lite.duckduckgo.com/lite/?q=a%20%26%20b&nextParams=&kl=wt-wt&")
}

@(test)
titles_are_plain_text :: proc(t: ^testing.T) {
	title := page_title("<head><title lang=ja>\n A &amp; \x1b[2Jあ </title>")
	defer delete(title)
	testing.expect_value(t, title, "A &  [2Jあ")
	testing.expect_value(t, page_title("<p>none</p>"), "")
}

@(test)
last_page_and_bot_check :: proc(t: ^testing.T) {
	last := "<p>r</p>"
	testing.expect_value(t, string(lite_page(transmute([]byte)last)), last)
	check := `<div class="anomaly-modal__title">bots</div>`
	testing.expect(t, strings.contains(string(lite_page(transmute([]byte)check)), "ボット確認"))
}

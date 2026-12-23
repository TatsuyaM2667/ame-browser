ZIG   ?= zig
ODIN  ?= odin
CARGO ?= cargo

all: bin/ame

lib/libame_core.a: core/render.zig
	mkdir -p lib
	$(ZIG) build-lib -O ReleaseSafe -fPIC -fno-stack-check -femit-bin=$@ core/render.zig

lib/libame_media.a: $(wildcard media/src/*.rs) media/Cargo.toml
	mkdir -p lib
	# Zig finds libc through gcc's files. Without gcc installed, name the usual paths instead.
	if $(ZIG) libc >/dev/null 2>&1; then $(CARGO) build --release --manifest-path media/Cargo.toml; else \
		printf '%s\n' include_dir=/usr/include sys_include_dir=/usr/include crt_dir=/usr/lib msvc_lib_dir= \
			kernel32_lib_dir= gcc_dir=/usr/lib cc_dir=/usr/lib darwin_sdk_dir= > lib/libc.txt; \
		ZIG_LIBC=$(CURDIR)/lib/libc.txt $(CARGO) build --release --manifest-path media/Cargo.toml; fi
	cp media/target/release/libame_media.a $@

lib/ame_core.wasm: core/render.zig
	mkdir -p lib
	$(ZIG) build-lib -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic -femit-bin=$@ core/render.zig

bin/ame: lib/libame_core.a lib/libame_media.a $(wildcard app/*.odin)
	mkdir -p bin
	# The Rust media lib bundles Odin braille code that repeats compiler-rt symbols; both copies are identical.
	$(ODIN) build app -out:$@ -o:speed -extra-linker-flags:"-Wl,--allow-multiple-definition,--gc-sections,-s"

test: lib/libame_core.a lib/libame_media.a
	$(ZIG) test core/render.zig
	cd media && $(CARGO) test
	mkdir -p bin
	$(ODIN) test app -out:bin/ame-test -extra-linker-flags:"-Wl,--allow-multiple-definition"

wasm: lib/ame_core.wasm

clean:
	rm -rf bin lib .zig-cache media/target

PREFIX  ?= /usr/local
DESTDIR ?=

install: bin/ame
	install -Dm755 bin/ame $(DESTDIR)$(PREFIX)/bin/ame
	install -Dm644 scripts/firefox-import.sh $(DESTDIR)$(PREFIX)/share/ame/firefox-import.sh
	install -Dm644 data/ame.desktop $(DESTDIR)$(PREFIX)/share/applications/ame.desktop

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/ame $(DESTDIR)$(PREFIX)/share/ame/firefox-import.sh $(DESTDIR)$(PREFIX)/share/applications/ame.desktop

.PHONY: all test wasm clean install uninstall

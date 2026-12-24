ZIG   ?= zig
ODIN  ?= odin
CARGO ?= cargo

ifeq ($(shell uname -s),Linux)
# The Rust media lib bundles Odin braille code that repeats compiler-rt symbols; both copies are identical.
LINK    := -Wl,--allow-multiple-definition
RELEASE := $(LINK),--gc-sections,-s
else ifeq ($(shell uname -s),Darwin)
LINK    := -Wl,-dead_strip
RELEASE := $(LINK)
else
LINK    := -lexecinfo -lpthread
RELEASE := $(LINK) -Wl,--gc-sections,-s
endif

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
	$(ODIN) build app -out:$@ -o:speed -extra-linker-flags:"$(RELEASE)"

test: lib/libame_core.a lib/libame_media.a
	$(ZIG) test core/render.zig
	cd media && $(CARGO) test
	mkdir -p bin
	$(ODIN) test app -out:bin/ame-test -extra-linker-flags:"$(LINK)"

# Drives bin/ame in a terminal, with a real browser.
smoke: bin/ame
	python3 tests/smoke.py bin/ame

wasm: lib/ame_core.wasm

clean:
	rm -rf bin lib .zig-cache media/target

PREFIX  ?= /usr/local
DESTDIR ?=

install: bin/ame
	mkdir -p $(DESTDIR)$(PREFIX)/bin
	install -m755 bin/ame $(DESTDIR)$(PREFIX)/bin/ame
ifneq ($(shell uname -s),Darwin)
	mkdir -p $(DESTDIR)$(PREFIX)/share/applications
	install -m644 data/ame.desktop $(DESTDIR)$(PREFIX)/share/applications/ame.desktop
endif

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/ame $(DESTDIR)$(PREFIX)/share/ame/firefox-import.sh $(DESTDIR)$(PREFIX)/share/applications/ame.desktop

.PHONY: all test smoke wasm clean install uninstall

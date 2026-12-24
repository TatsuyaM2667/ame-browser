@echo off
rem Builds bin\ame.exe. Needs zig, odin and cargo in PATH and the Visual Studio C++ build tools.
rem "build.bat test" also runs the unit tests.
setlocal
cd /d "%~dp0"
if not exist lib mkdir lib
if not exist bin mkdir bin
rem Odin links the static C runtime, so Rust must use it too.
set RUSTFLAGS=-C target-feature=+crt-static
set LIBS=ntdll.lib userenv.lib ws2_32.lib dbghelp.lib
zig build-lib -target x86_64-windows-msvc -O ReleaseSafe -fno-stack-check -femit-bin=lib/libame_core.a core/render.zig || exit /b 1
cargo build --release --manifest-path media/Cargo.toml || exit /b 1
copy /y media\target\release\ame_media.lib lib\libame_media.a >nul || exit /b 1
odin build app -out:bin/ame.exe -o:speed -extra-linker-flags:"%LIBS%" || exit /b 1
if not "%1"=="test" exit /b 0
zig test core/render.zig || exit /b 1
cargo test --manifest-path media/Cargo.toml || exit /b 1
odin test app -out:bin/ame-test.exe -extra-linker-flags:"%LIBS%" || exit /b 1

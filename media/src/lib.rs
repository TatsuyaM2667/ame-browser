//! ame media: show images and play videos inside a terminal.
//!
//! Exported to Odin over the C ABI (see app/main.odin):
//!   ame_media_show_image  – decode bytes, print with the kitty protocol or half-blocks
//!   ame_media_probe       – ask the terminal which picture protocol it supports
//!   ame_chrome_*          – real mode, see chrome.rs
//!   ame_media_play_video  – ffmpeg decodes a URL/path, frames are printed in place
use std::ffi::CStr;
use std::io::{self, Cursor, Read, Write};
use std::os::raw::c_char;
use std::process::{Child, Command, Stdio};

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use terminal_pixel_animation::render_half_block;

mod chrome;

/// How pictures reach the terminal, best last.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Graphics {
    /// Coloured block characters: works everywhere, coarse.
    HalfBlock,
    /// Kitty graphics protocol, pixels inside the escape codes.
    Direct,
    /// Kitty graphics protocol, pixels in shared memory (terminal on the same machine).
    Shm,
}

static GRAPHICS: std::sync::OnceLock<Graphics> = std::sync::OnceLock::new();

fn graphics() -> Graphics {
    *GRAPHICS.get().unwrap_or(&Graphics::HalfBlock)
}

fn shm_name(n: u64) -> String {
    format!("/ame-{}-{n}", std::process::id())
}

/// Creates a shared memory object (user-only) holding data. The terminal unlinks it after reading.
fn shm_write(name: &str, data: &[u8]) -> bool {
    use std::os::fd::FromRawFd;
    let Ok(c) = std::ffi::CString::new(name) else { return false };
    // SAFETY: c is a valid C string; the returned descriptor is owned by the File.
    let mut file = unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_CREAT | libc::O_EXCL | libc::O_RDWR, 0o600);
        if fd < 0 {
            return false;
        }
        std::fs::File::from_raw_fd(fd)
    };
    let ok = file.write_all(data).is_ok();
    if !ok {
        // SAFETY: as above.
        unsafe { libc::shm_unlink(c.as_ptr()) };
    }
    ok
}

/// Reads the answers to the two test pictures (31: direct, 32: shared memory).
fn graphics_from_replies(replies: &str) -> Graphics {
    if replies.contains("\x1b_Gi=32;OK") {
        Graphics::Shm
    } else if replies.contains("\x1b_Gi=31;OK") {
        Graphics::Direct
    } else {
        Graphics::HalfBlock
    }
}

/// Asks the terminal what it can draw. Call once, after switching the tty to raw input.
#[no_mangle]
pub extern "C" fn ame_media_probe() {
    extern "C" fn resized(_: libc::c_int) {
        chrome::wake();
    }
    // A resized window wakes the UI loop, so the loop needs no timer. The descriptors must exist first.
    chrome::ame_chrome_fd();
    // SAFETY: the handler only writes one byte to a pipe, which is allowed in a signal handler.
    unsafe { libc::signal(libc::SIGWINCH, resized as extern "C" fn(libc::c_int) as libc::sighandler_t) };
    let name = shm_name(0);
    shm_write(&name, &[0, 0, 0]);
    // Every terminal answers the last request (device attributes), so an unknown picture request ends there.
    write_stdout(&format!(
        "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b_Gi=32,s=1,v=1,a=q,t=s,f=24,S=3;{}\x1b\\\x1b[c",
        STANDARD.encode(&name)
    ));
    let mut got = Vec::new();
    let end = std::time::Instant::now() + std::time::Duration::from_millis(700);
    loop {
        let text = String::from_utf8_lossy(&got).into_owned();
        let left = end.saturating_duration_since(std::time::Instant::now()).as_millis() as i32;
        let answered = text.rfind("\x1b[?").is_some_and(|i| text[i..].ends_with('c'));
        let mut pfd = libc::pollfd { fd: 0, events: libc::POLLIN, revents: 0 };
        let mut b = 0u8;
        // SAFETY: pfd is a valid pollfd and we read at most one byte into a local.
        let read = !answered
            && unsafe { libc::poll(&mut pfd, 1, left) > 0 && libc::read(0, (&mut b as *mut u8).cast(), 1) == 1 };
        if !read {
            let _ = GRAPHICS.set(graphics_from_replies(&text));
            break;
        }
        got.push(b);
    }
    if let Ok(c) = std::ffi::CString::new(name) {
        // SAFETY: valid C string; fails harmlessly if the terminal already removed it.
        unsafe { libc::shm_unlink(c.as_ptr()) };
    }
}

/// Kitty graphics protocol: base64 payload split into <=4096-byte chunks; `head` goes on the first.
fn kitty_chunks(head: &str, b64: &str) -> String {
    let chunks: Vec<&str> = b64
        .as_bytes()
        .chunks(4096)
        .map(|c| std::str::from_utf8(c).expect("base64 is ASCII"))
        .collect();
    let last = chunks.len() - 1;
    let mut out = String::new();
    for (i, chunk) in chunks.iter().enumerate() {
        let more = u8::from(i < last);
        if i == 0 {
            out += &format!("\x1b_G{head},m={more};{chunk}\x1b\\");
        } else {
            out += &format!("\x1b_Gm={more};{chunk}\x1b\\");
        }
    }
    out
}

/// Half-block cells: 6 bytes each, [top RGB, bottom RGB]. Top pixel is the
/// foreground of the upper-half block, bottom pixel the background.
fn half_block_string(cells: &[u8], cols: u32, rows: u32) -> String {
    let mut out = String::new();
    for row in 0..rows {
        for col in 0..cols {
            let i = ((row * cols + col) * 6) as usize;
            let c = &cells[i..i + 6];
            out += &format!(
                "\x1b[38;2;{};{};{}m\x1b[48;2;{};{};{}m\u{2580}",
                c[0], c[1], c[2], c[3], c[4], c[5]
            );
        }
        out += "\x1b[0m\n";
    }
    out
}

fn write_stdout(s: &str) {
    let mut out = io::stdout().lock();
    let _ = out.write_all(s.as_bytes());
    let _ = out.flush();
}

/// Shows an encoded image (PNG/JPEG/GIF/WebP) in a cols x rows cell area.
/// Returns 0 on success, -1 if the bytes cannot be decoded.
///
/// # Safety
/// `data` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ame_media_show_image(data: *const u8, len: usize, cols: u32, rows: u32) -> i32 {
    if data.is_null() || cols == 0 || rows == 0 {
        return -1;
    }
    let bytes = std::slice::from_raw_parts(data, len);
    let Ok(img) = image::load_from_memory(bytes) else {
        return -1;
    };
    if graphics() != Graphics::HalfBlock {
        let mut png = Cursor::new(Vec::new());
        if img.write_to(&mut png, image::ImageFormat::Png).is_err() {
            return -1;
        }
        write_stdout(&format!("{}\n", kitty_chunks(&format!("a=T,f=100,c={cols},r={rows},q=2"), &STANDARD.encode(png.into_inner()))));
        return 0;
    }
    let rgb = img.to_rgb8();
    let (w, h) = rgb.dimensions();
    match render_half_block(rgb.as_raw(), w, h, cols, rows) {
        Ok(cells) => {
            write_stdout(&half_block_string(&cells, cols, rows));
            0
        }
        Err(_) => -1,
    }
}

/// True if the user pressed q, Esc or Ctrl-C (the terminal is in no-echo, no-signal mode).
fn stop_requested() -> bool {
    let mut pfd = libc::pollfd { fd: 0, events: libc::POLLIN, revents: 0 };
    // SAFETY: pfd is a valid pollfd and we read at most one byte into a local.
    unsafe {
        if libc::poll(&mut pfd, 1, 0) <= 0 || pfd.revents & libc::POLLIN == 0 {
            return false;
        }
        let mut b = 0u8;
        libc::read(0, (&mut b as *mut u8).cast(), 1) == 1 && matches!(b, b'q' | b'Q' | 3 | 27)
    }
}

/// Plays a video (URL or local path) inside a cols x rows cell area for `seconds`.
/// Frames come from ffmpeg; audio from ffplay when it is installed.
/// Returns 0 on success, -1 if ffmpeg cannot be started.
///
/// # Safety
/// `src` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn ame_media_play_video(src: *const c_char, cols: u32, rows: u32, seconds: u32) -> i32 {
    if src.is_null() || cols == 0 || rows == 0 {
        return -1;
    }
    let src = CStr::from_ptr(src).to_string_lossy().into_owned();
    // One cell is one pixel wide and two pixels tall.
    let (pw, ph) = (cols, rows * 2);
    let filter = format!(
        "fps=15,scale={pw}:{ph}:force_original_aspect_ratio=decrease,pad={pw}:{ph}:(ow-iw)/2:(oh-ih)/2:black"
    );
    let mut ffmpeg = match Command::new("ffmpeg")
        .args(["-loglevel", "error", "-t", &seconds.to_string(), "-i", &src, "-vf", &filter])
        .args(["-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
        .stdout(Stdio::piped())
        .stdin(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(_) => return -1,
    };
    // Audio is best effort: playback still works without ffplay.
    let mut audio: Option<Child> = Command::new("ffplay")
        .args(["-nodisp", "-autoexit", "-loglevel", "quiet", "-t", &seconds.to_string(), &src])
        .stdin(Stdio::null())
        .spawn()
        .ok();

    let mut stdout = ffmpeg.stdout.take().expect("piped stdout");
    let mut frame = vec![0u8; (pw * ph * 3) as usize];
    let mut first = true;
    while !stop_requested() && stdout.read_exact(&mut frame).is_ok() {
        let Ok(cells) = render_half_block(&frame, pw, ph, cols, rows) else {
            break;
        };
        let up = if first { String::new() } else { format!("\x1b[{rows}A\r") };
        first = false;
        write_stdout(&format!("{up}{}", half_block_string(&cells, cols, rows)));
    }
    // Stop ffmpeg even if it is still producing frames (user pressed q).
    drop(stdout);
    // Drop the rest of an escape sequence (arrow key, mouse click) so it is not read as typing.
    // SAFETY: tcflush only discards pending input on fd 0.
    unsafe { libc::tcflush(0, libc::TCIFLUSH) };
    let _ = ffmpeg.kill();
    let _ = ffmpeg.wait();
    if let Some(a) = audio.as_mut() {
        let _ = a.kill();
        let _ = a.wait();
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kitty_payload_is_chunked_with_continuation_flags() {
        let seq = kitty_chunks("a=T,f=100,c=10,r=5,q=2", &STANDARD.encode(vec![7u8; 4000])); // base64 is 5336 chars -> 2 chunks
        let parts: Vec<&str> = seq.split("\x1b\\").filter(|p| !p.is_empty()).collect();
        assert_eq!(parts.len(), 2);
        assert!(parts[0].starts_with("\x1b_Ga=T,f=100,c=10,r=5,q=2,m=1;"));
        assert!(parts[1].starts_with("\x1b_Gm=0;"));
    }

    #[test]
    fn best_confirmed_graphics_mode_wins() {
        assert_eq!(graphics_from_replies("\x1b_Gi=31;OK\x1b\\\x1b_Gi=32;OK\x1b\\\x1b[?62c"), Graphics::Shm);
        assert_eq!(graphics_from_replies("\x1b_Gi=31;OK\x1b\\\x1b_Gi=32;ENOENT:shm\x1b\\\x1b[?62c"), Graphics::Direct);
        assert_eq!(graphics_from_replies("\x1b[?62c"), Graphics::HalfBlock);
    }

    #[test]
    fn half_block_cells_map_top_to_foreground() {
        // One cell: top pixel red, bottom pixel blue.
        let cells = [255, 0, 0, 0, 0, 255];
        let s = half_block_string(&cells, 1, 1);
        assert!(s.starts_with("\x1b[38;2;255;0;0m\x1b[48;2;0;0;255m"));
    }

    #[test]
    fn show_image_decodes_a_png() {
        let img = image::RgbImage::from_pixel(4, 4, image::Rgb([10, 20, 30]));
        let mut png = Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let bytes = png.into_inner();
        let rc = unsafe { ame_media_show_image(bytes.as_ptr(), bytes.len(), 4, 2) };
        assert_eq!(rc, 0);
        let rc = unsafe { ame_media_show_image(b"not an image".as_ptr(), 12, 4, 2) };
        assert_eq!(rc, -1);
    }
}

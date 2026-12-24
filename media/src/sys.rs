//! Everything that differs between operating systems: terminal input, waking the UI loop,
//! shared memory and starting Chromium with its two pipes.
use std::ffi::CStr;
use std::os::raw::c_char;
use std::process::{Command, Stdio};

pub(crate) use browser::*;
pub(crate) use imp::*;
pub(crate) use shm::*;

/// Switches the terminal to unprocessed keys. Call before the other ame_tty_* functions.
#[no_mangle]
pub extern "C" fn ame_tty_raw() {
    raw_on();
}

#[no_mangle]
pub extern "C" fn ame_tty_restore() {
    raw_off();
}

/// Fills columns, rows, width and height in pixels (0 if the terminal does not say). False: unknown.
#[no_mangle]
pub extern "C" fn ame_tty_size(out: &mut [u16; 4]) -> bool {
    size().map(|s| *out = s).is_some()
}

/// Waits for a key, wake() or the timeout (-1: none). True if a key can be read.
#[no_mangle]
pub extern "C" fn ame_tty_wait(timeout_ms: i32) -> bool {
    wait(timeout_ms)
}

/// Next input byte, waiting for it. -1: end of input.
#[no_mangle]
pub extern "C" fn ame_tty_read() -> i32 {
    read_byte()
}

/// True if a byte is already there.
#[no_mangle]
pub extern "C" fn ame_tty_ready() -> bool {
    ready(0)
}

/// Runs a program without a shell and returns its output, or null. Free it with ame_run_free.
///
/// # Safety
/// `args` must point to `n` NUL-terminated strings, the program first.
#[no_mangle]
pub unsafe extern "C" fn ame_run(args: *const *const c_char, n: usize, len: &mut usize) -> *mut u8 {
    let args: Vec<_> = std::slice::from_raw_parts(args, n).iter().map(|a| CStr::from_ptr(*a).to_string_lossy()).collect();
    let run = Command::new(&*args[0]).args(args[1..].iter().map(|a| &**a)).stdin(Stdio::null()).stderr(Stdio::null()).output();
    let Ok(out) = run else { return std::ptr::null_mut() };
    *len = out.stdout.len();
    Box::into_raw(out.stdout.into_boxed_slice()).cast()
}

/// # Safety
/// `data` and `len` must come from one ame_run call.
#[no_mangle]
pub unsafe extern "C" fn ame_run_free(data: *mut u8, len: usize) {
    if !data.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, len)));
    }
}

#[cfg(unix)]
mod imp {
    use std::io::{self, PipeReader, PipeWriter};
    use std::os::fd::IntoRawFd;
    use std::process::{Child, Command, Stdio};
    use std::sync::OnceLock;

    static SAVED: OnceLock<libc::termios> = OnceLock::new();

    /// Self-pipe that makes wait() return when something arrived.
    fn wake_fds() -> [i32; 2] {
        static FDS: OnceLock<[i32; 2]> = OnceLock::new();
        *FDS.get_or_init(|| {
            let Ok((r, w)) = io::pipe() else { return [-1; 2] };
            [r.into_raw_fd(), w.into_raw_fd()].map(|fd| {
                // SAFETY: a descriptor we own. A full pipe must not block wake().
                unsafe { libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK) };
                fd
            })
        })
    }

    pub(crate) fn wake() {
        // SAFETY: one byte from a local buffer; a full pipe already means "awake".
        unsafe { libc::write(wake_fds()[1], [1u8].as_ptr().cast(), 1) };
    }

    pub(crate) fn drain_wake() {
        let mut junk = [0u8; 256];
        // SAFETY: non-blocking read into a local buffer.
        while unsafe { libc::read(wake_fds()[0], junk.as_mut_ptr().cast(), junk.len()) } == junk.len() as isize {}
    }

    /// Output processing stays on, so "\n" still starts a new line for the image output.
    pub(super) fn raw_on() {
        extern "C" fn resized(_: libc::c_int) {
            wake();
        }
        wake_fds(); // must exist before the signal handler can run
        // SAFETY: plain libc calls on descriptor 0 and a local struct; the handler only writes to a pipe.
        unsafe {
            // A resized window wakes the UI loop, so the loop needs no timer.
            libc::signal(libc::SIGWINCH, resized as extern "C" fn(libc::c_int) as libc::sighandler_t);
            let mut t: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(0, &mut t) != 0 {
                return;
            }
            let _ = SAVED.set(t);
            // Without ISIG, IXON and IEXTEN, Ctrl-C, Ctrl-Q, Ctrl-S and Ctrl-V arrive as keys.
            t.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ISIG | libc::IEXTEN);
            t.c_iflag &= !libc::IXON;
            t.c_cc[libc::VMIN] = 1;
            t.c_cc[libc::VTIME] = 0;
            libc::tcsetattr(0, libc::TCSADRAIN, &t);
        }
    }

    pub(super) fn raw_off() {
        if let Some(t) = SAVED.get() {
            // SAFETY: t was filled by tcgetattr.
            unsafe { libc::tcsetattr(0, libc::TCSADRAIN, t) };
        }
    }

    pub(super) fn size() -> Option<[u16; 4]> {
        // SAFETY: TIOCGWINSZ fills the struct it is given.
        unsafe {
            let mut w: libc::winsize = std::mem::zeroed();
            let ok = libc::ioctl(1, libc::TIOCGWINSZ, &mut w) == 0 && w.ws_col > 0 && w.ws_row > 0;
            ok.then_some([w.ws_col, w.ws_row, w.ws_xpixel, w.ws_ypixel])
        }
    }

    fn poll(fds: &mut [libc::pollfd], timeout_ms: i32) -> bool {
        // SAFETY: a valid slice of pollfd.
        unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, timeout_ms) };
        fds[0].revents != 0
    }

    pub(super) fn wait(timeout_ms: i32) -> bool {
        let on = |fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        poll(&mut [on(0), on(wake_fds()[0])], timeout_ms)
    }

    pub(crate) fn ready(timeout_ms: i32) -> bool {
        poll(&mut [libc::pollfd { fd: 0, events: libc::POLLIN, revents: 0 }], timeout_ms)
    }

    pub(crate) fn read_byte() -> i32 {
        let mut b = 0u8;
        // SAFETY: reads at most one byte into a local.
        let n = unsafe { libc::read(0, (&mut b as *mut u8).cast(), 1) };
        if n == 1 { b.into() } else { -1 }
    }

    pub(crate) fn drop_input() {
        // SAFETY: only discards pending input on descriptor 0.
        unsafe { libc::tcflush(0, libc::TCIFLUSH) };
    }

    pub(crate) fn spawn_with_pipes(browser: &[String], args: &[String]) -> io::Result<(Child, PipeWriter, PipeReader)> {
        let (chrome_in, to_chrome) = io::pipe()?;
        let (from_chrome, chrome_out) = io::pipe()?;
        // The shell moves the pipes to descriptors 3 and 4, where --remote-debugging-pipe expects them.
        let child = Command::new("sh")
            .args(["-c", "exec \"$0\" \"$@\" 3<&0 4>&1 0</dev/null 1>/dev/null"])
            .args(browser)
            .args(args)
            .stdin(chrome_in)
            .stdout(chrome_out)
            .stderr(Stdio::null())
            .spawn()?;
        Ok((child, to_chrome, from_chrome))
    }
}

#[cfg(windows)]
mod imp {
    use std::collections::VecDeque;
    use std::io::{self, PipeReader, PipeWriter};
    use std::os::windows::io::AsRawHandle;
    use std::process::{Child, Command, Stdio};
    use std::sync::{Mutex, OnceLock};

    use windows_sys::Win32::Foundation::{SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT};
    use windows_sys::Win32::Globalization::CP_UTF8;
    use windows_sys::Win32::System::Console::*;
    use windows_sys::Win32::System::Threading::{CreateEventW, SetEvent, WaitForMultipleObjects, WaitForSingleObject};

    /// Input and output mode and output code page from before raw_on.
    static SAVED: OnceLock<(u32, u32, u32)> = OnceLock::new();
    static INPUT: Mutex<Input> = Mutex::new(Input { bytes: VecDeque::new(), high: 0 });

    struct Input {
        bytes: VecDeque<u8>,
        /// First half of a character that takes two UTF-16 units.
        high: u16,
    }

    impl Input {
        fn push(&mut self, unit: u16) {
            let units = [std::mem::take(&mut self.high), unit];
            if (0xD800..0xDC00).contains(&unit) {
                self.high = unit;
                return;
            }
            for c in char::decode_utf16(units.into_iter().filter(|u| *u != 0)).flatten() {
                self.bytes.extend(c.encode_utf8(&mut [0; 4]).as_bytes());
            }
        }
    }

    fn std_in() -> HANDLE {
        // SAFETY: no arguments that could be invalid.
        unsafe { GetStdHandle(STD_INPUT_HANDLE) }
    }

    fn std_out() -> HANDLE {
        // SAFETY: as above.
        unsafe { GetStdHandle(STD_OUTPUT_HANDLE) }
    }

    /// An event that makes wait() return; it resets itself.
    fn wake_event() -> HANDLE {
        static EVENT: OnceLock<usize> = OnceLock::new();
        // SAFETY: null attributes and name are allowed.
        *EVENT.get_or_init(|| unsafe { CreateEventW(std::ptr::null(), 0, 0, std::ptr::null()) } as usize) as HANDLE
    }

    pub(crate) fn wake() {
        // SAFETY: the event lives as long as the program.
        unsafe { SetEvent(wake_event()) };
    }

    pub(crate) fn drain_wake() {}

    pub(super) fn raw_on() {
        // SAFETY: console calls on the standard handles with local out-parameters.
        unsafe {
            let (mut input, mut output) = (0, 0);
            if GetConsoleMode(std_in(), &mut input) == 0 || GetConsoleMode(std_out(), &mut output) == 0 {
                return;
            }
            let _ = SAVED.set((input, output, GetConsoleOutputCP()));
            // Keys, mouse and paste arrive as the same escape sequences as elsewhere. Window events wake
            // the loop after a resize. Extended flags without quick edit: the mouse belongs to ame.
            SetConsoleMode(std_in(), ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_WINDOW_INPUT | ENABLE_EXTENDED_FLAGS);
            SetConsoleMode(std_out(), output | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
            SetConsoleOutputCP(CP_UTF8);
        }
    }

    pub(super) fn raw_off() {
        if let Some((input, output, page)) = SAVED.get() {
            // SAFETY: values these handles had before.
            unsafe {
                SetConsoleMode(std_in(), *input);
                SetConsoleMode(std_out(), *output);
                SetConsoleOutputCP(*page);
            }
        }
    }

    pub(super) fn size() -> Option<[u16; 4]> {
        // SAFETY: fills the struct it is given.
        unsafe {
            let mut i: CONSOLE_SCREEN_BUFFER_INFO = std::mem::zeroed();
            let ok = GetConsoleScreenBufferInfo(std_out(), &mut i) != 0;
            let w = i.srWindow;
            ok.then(|| [(w.Right - w.Left + 1) as u16, (w.Bottom - w.Top + 1) as u16, 0, 0])
        }
    }

    /// Moves waiting console events into INPUT. False if this is not a console (any more).
    /// Waiting on the handle is not enough: it also reports events that are not keys.
    fn pull(block: bool) -> bool {
        let mut input = INPUT.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            let mut n = 0;
            // SAFETY: a local buffer with its length; the union is read as the kind EventType names.
            unsafe {
                if GetNumberOfConsoleInputEvents(std_in(), &mut n) == 0 {
                    return false;
                }
                if n == 0 && (!block || !input.bytes.is_empty()) {
                    return true;
                }
                let mut events: [INPUT_RECORD; 64] = std::mem::zeroed();
                if ReadConsoleInputW(std_in(), events.as_mut_ptr(), events.len() as u32, &mut n) == 0 {
                    return false;
                }
                for e in &events[..n as usize] {
                    if e.EventType == KEY_EVENT as u16 && e.Event.KeyEvent.bKeyDown != 0 {
                        let unit = e.Event.KeyEvent.uChar.UnicodeChar;
                        for _ in 0..if unit == 0 { 0 } else { e.Event.KeyEvent.wRepeatCount } {
                            input.push(unit);
                        }
                    }
                }
            }
        }
    }

    fn has_input() -> bool {
        !INPUT.lock().unwrap_or_else(|e| e.into_inner()).bytes.is_empty()
    }

    pub(super) fn wait(timeout_ms: i32) -> bool {
        if !has_input() {
            let handles = [std_in(), wake_event()];
            // SAFETY: two valid handles. -1 becomes INFINITE.
            unsafe { WaitForMultipleObjects(2, handles.as_ptr(), 0, timeout_ms as u32) };
        }
        // At the end of input read_byte reports it.
        !pull(false) || has_input()
    }

    pub(crate) fn ready(timeout_ms: i32) -> bool {
        pull(false);
        if !has_input() && timeout_ms > 0 {
            // SAFETY: a valid handle.
            unsafe { WaitForSingleObject(std_in(), timeout_ms as u32) };
            pull(false);
        }
        has_input()
    }

    pub(crate) fn read_byte() -> i32 {
        if !has_input() {
            pull(true);
        }
        INPUT.lock().unwrap_or_else(|e| e.into_inner()).bytes.pop_front().map_or(-1, i32::from)
    }

    pub(crate) fn drop_input() {
        pull(false);
        INPUT.lock().unwrap_or_else(|e| e.into_inner()).bytes.clear();
    }

    pub(crate) fn spawn_with_pipes(browser: &[String], args: &[String]) -> io::Result<(Child, PipeWriter, PipeReader)> {
        let (chrome_in, to_chrome) = io::pipe()?;
        let (from_chrome, chrome_out) = io::pipe()?;
        let (r, w) = (chrome_in.as_raw_handle(), chrome_out.as_raw_handle());
        for h in [r, w] {
            // SAFETY: handles we own. The number stays the same in the child.
            unsafe { SetHandleInformation(h as HANDLE, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) };
        }
        let child = Command::new(&browser[0])
            .args(&browser[1..])
            .arg(format!("--remote-debugging-io-pipes={},{}", r as usize, w as usize))
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        Ok((child, to_chrome, from_chrome))
    }

    #[cfg(test)]
    mod tests {
        #[test]
        fn utf16_input_becomes_utf8() {
            let mut i = super::Input { bytes: Default::default(), high: 0 };
            "aあ😀".encode_utf16().for_each(|u| i.push(u));
            assert_eq!(i.bytes.make_contiguous(), "aあ😀".as_bytes());
        }
    }
}

/// Shared memory for kitty pictures, where terminals can read it that way.
#[cfg(not(any(windows, target_os = "macos")))]
mod shm {
    use std::ffi::CString;
    use std::io::Write;
    use std::os::fd::FromRawFd;

    pub(crate) const HAS_SHM: bool = true;

    /// Creates a shared memory object (user-only) holding data. The terminal unlinks it after reading.
    pub(crate) fn shm_write(name: &str, data: &[u8]) -> bool {
        let Ok(c) = CString::new(name) else { return false };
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
            shm_remove(name);
        }
        ok
    }

    /// Fails harmlessly if the terminal already removed it.
    pub(crate) fn shm_remove(name: &str) {
        if let Ok(c) = CString::new(name) {
            // SAFETY: valid C string.
            unsafe { libc::shm_unlink(c.as_ptr()) };
        }
    }
}

/// shortcut: pictures travel inside the escape codes here. macOS needs mmap instead of write(), Windows a
/// named mapping; add them when real mode is too slow there.
#[cfg(any(windows, target_os = "macos"))]
mod shm {
    pub(crate) const HAS_SHM: bool = false;

    pub(crate) fn shm_write(_name: &str, _data: &[u8]) -> bool {
        false
    }

    pub(crate) fn shm_remove(_name: &str) {}
}

/// Where browsers are installed, and how they are told not to use the system's password store
/// (it would ask the user). Each system has its own list; AME_CHROMIUM names anything else.
#[cfg(windows)]
mod browser {
    pub(crate) const KEYRING_ARG: Option<&str> = None;

    /// Every Windows has Edge.
    pub(crate) fn installed_browser(_profile: &std::path::Path) -> Option<Vec<String>> {
        [
            ("ProgramFiles", r"Google\Chrome\Application\chrome.exe"),
            ("LOCALAPPDATA", r"Google\Chrome\Application\chrome.exe"),
            ("LOCALAPPDATA", r"Chromium\Application\chrome.exe"),
            ("ProgramFiles", r"BraveSoftware\Brave-Browser\Application\brave.exe"),
            ("ProgramFiles(x86)", r"Microsoft\Edge\Application\msedge.exe"),
            ("ProgramFiles", r"Microsoft\Edge\Application\msedge.exe"),
        ]
        .into_iter()
        .filter_map(|(folder, file)| Some(std::path::Path::new(&std::env::var_os(folder)?).join(file)))
        .find(|f| f.is_file())
        .and_then(|f| Some(vec![f.to_str()?.into()]))
    }
}

#[cfg(target_os = "macos")]
mod browser {
    pub(crate) const KEYRING_ARG: Option<&str> = Some("--use-mock-keychain");

    pub(crate) fn installed_browser(_profile: &std::path::Path) -> Option<Vec<String>> {
        let home = std::env::var("HOME").unwrap_or_default();
        ["Google Chrome", "Chromium", "Brave Browser", "Microsoft Edge"]
            .into_iter()
            .flat_map(|app| ["", &home].map(|root| format!("{root}/Applications/{app}.app/Contents/MacOS/{app}")))
            .find(|f| std::path::Path::new(f).is_file())
            .map(|f| vec![f])
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
mod browser {
    pub(crate) const KEYRING_ARG: Option<&str> = Some("--password-store=basic");

    #[cfg(target_os = "linux")]
    const NAMES: [&str; 5] = ["chromium", "chromium-browser", "google-chrome-stable", "google-chrome", "brave"];
    #[cfg(not(target_os = "linux"))]
    const NAMES: [&str; 2] = ["chrome", "chromium"]; // the BSD packages

    pub(crate) fn installed_browser(profile: &std::path::Path) -> Option<Vec<String>> {
        let path = std::env::var_os("PATH")?;
        let native = NAMES.into_iter().find(|name| std::env::split_paths(&path).any(|d| d.join(name).is_file()));
        native.map(|name| vec![name.into()]).or_else(|| flatpak(profile))
    }

    #[cfg(target_os = "linux")]
    fn flatpak(profile: &std::path::Path) -> Option<Vec<String>> {
        let user = crate::chrome::data_home()?.join("flatpak/app");
        let system = std::path::Path::new("/var/lib/flatpak/app");
        ["org.chromium.Chromium", "com.google.Chrome", "com.brave.Browser"]
            .into_iter()
            .find(|id| user.join(id).is_dir() || system.join(id).is_dir())
            // The sandbox does not see ame's profile folder unless it is passed in.
            .map(|id| ["flatpak", "run", &format!("--filesystem={}", profile.display()), id].map(String::from).to_vec())
    }

    #[cfg(not(target_os = "linux"))]
    fn flatpak(_profile: &std::path::Path) -> Option<Vec<String>> {
        None
    }
}

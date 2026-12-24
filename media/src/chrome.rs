//! Real mode: a headless Chromium renders the page, its picture is streamed into the terminal, and
//! the terminal's keys and mouse go back as browser input.
//!
//! Transport is CDP over a pipe (no TCP port, so no other program can drive the browser).
//! A reader thread handles all messages; it wakes the UI loop through `ame_chrome_fd`.
//! Flow control: one picture is in flight at a time. The next one is drawn (and Chromium is told to
//! send more) only after the terminal has confirmed the last, so a slow terminal drops frames
//! instead of lagging behind.
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::CStr;
use std::io::{BufRead, BufReader, Write};
use std::os::raw::c_char;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::{json, Value};

use crate::{graphics, half_block_string, kitty_chunks, shm_name, shm_write, write_stdout, Graphics};

const IMAGE_ID: u32 = 7301;
/// A terminal that never confirms a picture must not freeze the page.
const REPLY_TIMEOUT: Duration = Duration::from_millis(1000);
/// At most 30 pictures a second. Chromium waits for the acknowledgement, so it encodes no more either.
const FRAME_GAP: Duration = Duration::from_millis(32);
const TITLE_GAP: Duration = Duration::from_millis(450);
/// The browser is closed after this long without a real-mode tab; starting it again takes under a second.
const UNUSED_LIMIT: Duration = Duration::from_secs(20);
/// Settings that save memory and background work without weakening the isolation between sites.
const LEAN_ARGS: [&str; 5] = [
    "--enable-low-end-device-mode",
    "--process-per-site",
    "--disable-component-extensions-with-background-pages",
    "--disable-sync",
    "--disk-cache-size=67108864",
];

#[derive(Default)]
struct Tab {
    id: i32,
    target: String,
    session: String,
    url: String,
    title: String,
    loading: bool,
    dialog: Option<String>,
    crashed: bool,
    /// Ids of the previous and next history entries, if any.
    back: Option<i64>,
    forward: Option<i64>,
}

enum Picture {
    Rgb { w: u32, h: u32, data: Vec<u8> },
    /// Already base64, passed through to the terminal as it is.
    Png(String),
}

struct Frame {
    session: String,
    ack: Value,
    picture: Picture,
}

#[derive(Default)]
struct Shared {
    tabs: Vec<Tab>,
    last_id: i32,
    popups: VecDeque<i32>,
    active: i32,
    view: (u32, u32),
    frame: Option<Frame>,
    changed: bool,
    /// Something happened since the title was last asked for.
    stale: bool,
    dead: bool,
    waiting: HashSet<u64>,
    replies: HashMap<u64, Value>,
    /// Requests for a tab's history, answered on the reader thread.
    history: HashMap<u64, i32>,
}

struct Link {
    stdin: Mutex<ChildStdin>,
    shared: Mutex<Shared>,
    cond: Condvar,
    next: AtomicU64,
}

struct Chrome {
    child: Child,
    link: Arc<Link>,
    /// When the picture in flight was sent to the terminal.
    in_flight: Option<Instant>,
    shm: VecDeque<String>,
    shm_count: u64,
    click: Option<(Instant, i32, i32, i32, u32)>,
    pressed: i32,
    asked: Instant,
    drawn: Option<Instant>,
    /// Empty tab in front of the pages while none is shown; Chromium then stops drawing them.
    curtain: i32,
    unused: Option<Instant>,
    _profile_lock: std::fs::File,
}

static CHROME: Mutex<Option<Chrome>> = Mutex::new(None);
/// A browser being closed in the background; it still holds the profile.
static CLOSING: Mutex<Option<std::thread::JoinHandle<()>>> = Mutex::new(None);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Self-pipe that makes the UI loop's poll() return when something arrived.
fn wake_fds() -> [i32; 2] {
    static FDS: OnceLock<[i32; 2]> = OnceLock::new();
    *FDS.get_or_init(|| {
        let mut fds = [-1; 2];
        // SAFETY: fds has room for the two descriptors pipe2 writes.
        unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC | libc::O_NONBLOCK) };
        fds
    })
}

pub(crate) fn wake() {
    // SAFETY: one byte from a local buffer; a full pipe already means "awake".
    unsafe { libc::write(wake_fds()[1], [1u8].as_ptr().cast(), 1) };
}

/// Page text shown in the UI must not carry terminal control codes.
fn clean(s: &str) -> String {
    s.chars().map(|c| if c.is_control() { ' ' } else { c }).collect()
}

impl Shared {
    fn by_session(&mut self, session: &str) -> Option<&mut Tab> {
        self.tabs.iter_mut().find(|t| t.session == session)
    }
    fn by_id(&mut self, id: i32) -> Option<&mut Tab> {
        self.tabs.iter_mut().find(|t| t.id == id)
    }
}

impl Link {
    fn send(&self, session: &str, method: &str, params: Value) -> u64 {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        self.send_as(id, session, method, params);
        id
    }

    fn send_as(&self, id: u64, session: &str, method: &str, params: Value) {
        let mut msg = json!({"id": id, "method": method, "params": params});
        if !session.is_empty() {
            msg["sessionId"] = json!(session);
        }
        let mut bytes = msg.to_string().into_bytes();
        bytes.push(0);
        // A write error means Chromium is gone; the reader thread reports that.
        let _ = lock(&self.stdin).write_all(&bytes);
    }

    /// Sends and waits for the result. UI thread only: the reader thread delivers the answer.
    fn call(&self, session: &str, method: &str, params: Value, timeout: Duration) -> Option<Value> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        lock(&self.shared).waiting.insert(id);
        self.send_as(id, session, method, params);
        let (mut s, _) = self
            .cond
            .wait_timeout_while(lock(&self.shared), timeout, |s| !s.dead && !s.replies.contains_key(&id))
            .unwrap_or_else(|e| e.into_inner());
        s.waiting.remove(&id);
        s.replies.remove(&id)
    }

    fn ask_history(&self, session: &str, tab: i32) {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        lock(&self.shared).history.insert(id, tab);
        self.send_as(id, session, "Page.getNavigationHistory", json!({}));
    }

    fn set_view(&self, session: &str, (w, h): (u32, u32)) {
        self.send(
            session,
            "Emulation.setDeviceMetricsOverride",
            json!({"width": w, "height": h, "deviceScaleFactor": 1, "mobile": false}),
        );
    }

    fn on_reply(&self, id: u64, msg: &Value) {
        let mut s = lock(&self.shared);
        if let Some(tab) = s.history.remove(&id) {
            let at = msg["result"]["currentIndex"].as_i64().unwrap_or(0) as usize;
            let entries = &msg["result"]["entries"];
            let entry = |i: Option<usize>| i.and_then(|i| entries[i]["id"].as_i64());
            let (back, forward) = (entry(at.checked_sub(1)), entry(Some(at + 1)));
            let title = clean(entries[at]["title"].as_str().unwrap_or(""));
            if let Some(t) = s.by_id(tab) {
                let title = if title.is_empty() { t.title.clone() } else { title };
                if (t.back, t.forward, &t.title) != (back, forward, &title) {
                    (t.back, t.forward, t.title) = (back, forward, title);
                    s.changed = true;
                }
            }
        } else if s.waiting.contains(&id) {
            s.replies.insert(id, msg["result"].clone());
            self.cond.notify_all();
        }
    }

    fn on_event(&self, msg: &Value) {
        lock(&self.shared).stale = true;
        let p = &msg["params"];
        let session = msg["sessionId"].as_str().unwrap_or("");
        let text = |v: &Value| v.as_str().unwrap_or("").to_string();
        match msg["method"].as_str().unwrap_or("") {
            "Target.attachedToTarget" => {
                let info = &p["targetInfo"];
                if info["type"] != "page" {
                    return;
                }
                let session = text(&p["sessionId"]);
                let mut s = lock(&self.shared);
                s.last_id += 1;
                let id = s.last_id;
                s.tabs.push(Tab {
                    id,
                    target: text(&info["targetId"]),
                    session: session.clone(),
                    url: text(&info["url"]),
                    title: clean(&text(&info["title"])),
                    loading: true,
                    ..Tab::default()
                });
                // Maybe opened by a page (sign-in window, target=_blank); ame_chrome_open takes back its own.
                // The first tab is the empty one from startup.
                if id > 1 {
                    s.popups.push_back(id);
                }
                s.changed = true;
                let view = s.view;
                drop(s);
                self.set_view(&session, view);
                self.send(&session, "Page.enable", json!({}));
                self.send(&session, "Inspector.enable", json!({}));
                self.cond.notify_all();
            }
            "Target.targetInfoChanged" => {
                let info = &p["targetInfo"];
                let mut s = lock(&self.shared);
                let Some(t) = s.tabs.iter_mut().find(|t| t.target == info["targetId"]) else { return };
                t.url = text(&info["url"]);
                t.title = clean(&text(&info["title"]));
                let (session, id) = (t.session.clone(), t.id);
                s.changed = true;
                drop(s);
                self.ask_history(&session, id);
            }
            "Target.targetDestroyed" => {
                let mut s = lock(&self.shared);
                s.tabs.retain(|t| t.target != p["targetId"]);
                s.changed = true;
            }
            "Page.frameStartedLoading" | "Page.frameStoppedLoading" => {
                let mut s = lock(&self.shared);
                let Some(t) = s.by_session(session) else { return };
                if t.target != p["frameId"] {
                    return; // an iframe
                }
                t.loading = msg["method"] == "Page.frameStartedLoading";
                let id = t.id;
                s.changed = true;
                drop(s);
                self.ask_history(session, id);
            }
            "Page.javascriptDialogOpening" => {
                let kind = match p["type"].as_str() {
                    Some("beforeunload") => "このページを離れますか？ ".to_string(),
                    _ => clean(&text(&p["message"])),
                };
                let mut s = lock(&self.shared);
                if let Some(t) = s.by_session(session) {
                    t.dialog = Some(kind);
                }
                s.changed = true;
            }
            "Page.javascriptDialogClosed" => {
                let mut s = lock(&self.shared);
                if let Some(t) = s.by_session(session) {
                    t.dialog = None;
                }
                s.changed = true;
            }
            "Inspector.targetCrashed" => {
                let mut s = lock(&self.shared);
                if let Some(t) = s.by_session(session) {
                    t.dialog = Some("ページがクラッシュしました。再読み込みしますか？".into());
                    t.crashed = true;
                    t.loading = false;
                }
                s.changed = true;
            }
            "Page.screencastFrame" => {
                let data = p["data"].as_str().unwrap_or("");
                // Decoded here so the UI thread stays free for input.
                let picture = if graphics() == Graphics::Direct {
                    Some(Picture::Png(data.to_string()))
                } else {
                    STANDARD.decode(data).ok().and_then(|b| image::load_from_memory(&b).ok()).map(|img| {
                        let rgb = img.into_rgb8();
                        Picture::Rgb { w: rgb.width(), h: rgb.height(), data: rgb.into_raw() }
                    })
                };
                let ack = p["sessionId"].clone();
                let mut s = lock(&self.shared);
                let shown = s.active != 0 && s.by_session(session).map(|t| t.id) == Some(s.active);
                // A frame that is replaced or not shown is acknowledged now, or Chromium stops sending.
                let skipped = match picture {
                    Some(picture) if shown => s.frame.replace(Frame { session: session.into(), ack, picture }),
                    _ => {
                        drop(s);
                        self.ack(session, &ack);
                        return;
                    }
                };
                drop(s);
                if let Some(f) = skipped {
                    self.ack(&f.session, &f.ack);
                }
            }
            _ => return,
        }
        wake();
    }

    fn ack(&self, session: &str, ack: &Value) {
        self.send(session, "Page.screencastFrameAck", json!({"sessionId": ack}));
    }
}

fn read_loop(link: Arc<Link>, out: impl std::io::Read) {
    let mut out = BufReader::with_capacity(1 << 20, out);
    let mut buf = Vec::new();
    while matches!(out.read_until(0, &mut buf), Ok(n) if n > 0) {
        if buf.last() == Some(&0) {
            buf.pop();
        }
        if let Ok(msg) = serde_json::from_slice::<Value>(&buf) {
            match msg["id"].as_u64() {
                Some(id) => {
                    link.on_reply(id, &msg);
                    wake();
                }
                None => link.on_event(&msg),
            }
        }
        buf.clear();
    }
    let mut s = lock(&link.shared);
    s.dead = true;
    s.changed = true;
    s.tabs.clear();
    drop(s);
    link.cond.notify_all();
    wake();
}

/// The command that runs Chromium: $AME_CHROMIUM, else a known name in $PATH, else a Flatpak app.
fn find_browser(profile: &std::path::Path) -> Option<Vec<String>> {
    if let Some(b) = std::env::var("AME_CHROMIUM").ok().filter(|b| !b.is_empty()) {
        return Some(vec![b]);
    }
    let path = std::env::var_os("PATH")?;
    let native = ["chromium", "chromium-browser", "google-chrome-stable", "google-chrome", "brave"]
        .into_iter()
        .find(|name| std::env::split_paths(&path).any(|d| d.join(name).is_file()));
    if let Some(name) = native {
        return Some(vec![name.into()]);
    }
    let user = data_home()?.join("flatpak/app");
    let system = std::path::PathBuf::from("/var/lib/flatpak/app");
    ["org.chromium.Chromium", "com.google.Chrome", "com.brave.Browser"]
        .into_iter()
        .find(|id| user.join(id).is_dir() || system.join(id).is_dir())
        // The sandbox does not see ame's profile folder unless it is passed in.
        .map(|id| ["flatpak", "run", &format!("--filesystem={}", profile.display()), id].map(String::from).to_vec())
}

fn data_home() -> Option<std::path::PathBuf> {
    std::env::var_os("XDG_DATA_HOME")
        .filter(|d| !d.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| Some(std::path::PathBuf::from(std::env::var_os("HOME")?).join(".local/share")))
}

/// ame's own profile, so logins persist and the user's normal Chromium profile is never touched.
fn profile_dir() -> Option<std::path::PathBuf> {
    use std::os::unix::fs::DirBuilderExt;
    let dir = data_home()?.join("ame/chromium");
    // It holds cookies: readable by the user only.
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir).ok()?;
    Some(dir)
}

/// Held while a browser uses the profile. Chromium's own check fails between Flatpak sandboxes, and two
/// browsers on one profile would corrupt it. The lock ends with the process, so a crash cannot leave it.
fn lock_profile(profile: &std::path::Path) -> Option<std::fs::File> {
    use std::os::fd::AsRawFd;
    let file = std::fs::File::create(profile.with_extension("lock")).ok()?;
    // SAFETY: flock on a descriptor we own.
    (unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0).then_some(file)
}

/// Flags shared by the headless browser and `ame login`; both must store cookies the same way.
fn base_args(profile: &std::path::Path) -> [String; 5] {
    [
        format!("--user-data-dir={}", profile.display()),
        "--password-store=basic".into(),
        "--no-first-run".into(),
        "--no-default-browser-check".into(),
        // Without this, Chrome downloads tens of megabytes of prediction models into the profile.
        "--disable-features=MediaRouter,OptimizationHints,OptimizationGuideOnDeviceModel".into(),
    ]
}

fn start() -> Result<Chrome, i32> {
    let profile = profile_dir().ok_or(-2)?;
    let browser = find_browser(&profile).ok_or(-1)?;
    let profile_lock = lock_profile(&profile).ok_or(-2)?;
    // The shell moves the pipes to descriptors 3 and 4, where --remote-debugging-pipe expects them.
    let mut child = Command::new("sh")
        .args(["-c", "exec \"$0\" \"$@\" 3<&0 4>&1 0</dev/null 1>/dev/null"])
        .args(&browser)
        .args(["--headless=new", "--remote-debugging-pipe"])
        .args(base_args(&profile))
        .args(LEAN_ARGS)
        .arg("about:blank")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| -1)?;
    let stdin = child.stdin.take().expect("piped stdin");
    let stdout = child.stdout.take().expect("piped stdout");
    let link = Arc::new(Link {
        stdin: Mutex::new(stdin),
        shared: Mutex::new(Shared { view: (800, 600), ..Shared::default() }),
        cond: Condvar::new(),
        next: AtomicU64::new(1),
    });
    let reader = link.clone();
    std::thread::spawn(move || read_loop(reader, stdout));

    let mut chrome = Chrome {
        child,
        link,
        in_flight: None,
        shm: VecDeque::new(),
        shm_count: 0,
        click: None,
        pressed: 0,
        asked: Instant::now(),
        drawn: None,
        curtain: 1, // the empty tab from startup
        unused: None,
        _profile_lock: profile_lock,
    };
    // Exits at once when another ame holds the profile.
    if chrome.link.call("", "Browser.getVersion", json!({}), Duration::from_secs(15)).is_none() {
        let _ = chrome.child.kill();
        let _ = chrome.child.wait();
        return Err(-2);
    }
    // shortcut: downloads are refused, because a page could drop files unasked; add a save prompt to allow them.
    chrome.link.send("", "Browser.setDownloadBehavior", json!({"behavior": "deny"}));
    chrome.link.send("", "Target.setDiscoverTargets", json!({"discover": true}));
    chrome.link.send(
        "",
        "Target.setAutoAttach",
        json!({"autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true, "filter": [{"type": "page"}]}),
    );
    Ok(chrome)
}

/// Runs f with the running browser, if there is one.
fn with<T>(default: T, f: impl FnOnce(&mut Chrome) -> T) -> T {
    match lock(&CHROME).as_mut() {
        Some(c) => f(c),
        None => default,
    }
}

impl Chrome {
    fn session(&self, tab: i32) -> Option<String> {
        lock(&self.link.shared).by_id(tab).map(|t| t.session.clone())
    }

    /// Opens a browser tab in front and waits until it can be used. 0 if that fails.
    fn open(&self, url: &str) -> i32 {
        let wait = Duration::from_secs(10);
        let Some(r) = self.link.call("", "Target.createTarget", json!({"url": url}), wait) else { return 0 };
        let Some(target) = r["targetId"].as_str() else { return 0 };
        let (mut s, _) = self
            .link
            .cond
            .wait_timeout_while(lock(&self.link.shared), wait, |s| !s.dead && !s.tabs.iter().any(|t| t.target == target))
            .unwrap_or_else(|e| e.into_inner());
        let id = s.tabs.iter().find(|t| t.target == target).map_or(0, |t| t.id);
        s.popups.retain(|p| *p != id);
        id
    }

    fn close(&self, tab: i32) {
        let mut s = lock(&self.link.shared);
        let Some(target) = s.by_id(tab).map(|t| t.target.clone()) else { return };
        s.tabs.retain(|t| t.id != tab);
        drop(s);
        self.link.send("", "Target.closeTarget", json!({"targetId": target}));
    }

    /// Asks the browser to exit, giving it a moment to save cookies.
    fn stop(mut self) {
        self.link.send("", "Browser.close", json!({}));
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline && matches!(self.child.try_wait(), Ok(None)) {
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        self.clean_shm(0);
    }

    fn active_session(&self) -> Option<String> {
        let id = lock(&self.link.shared).active;
        self.session(id)
    }

    fn cast(&self, session: &str) {
        let format = if graphics() == Graphics::Direct { "png" } else { "jpeg" };
        self.link.send(session, "Page.startScreencast", json!({"format": format, "quality": 90}));
    }

    fn draw(&mut self, f: &Frame, top: u32, left: u32, cols: u32, rows: u32) {
        let place = format!("i={IMAGE_ID},p=1,c={cols},r={rows},C=1");
        let body = match &f.picture {
            Picture::Png(b64) => kitty_chunks(&format!("a=T,f=100,{place}"), b64),
            Picture::Rgb { w, h, data } if graphics() == Graphics::Shm => {
                self.shm_count += 1;
                let name = shm_name(self.shm_count);
                if !shm_write(&name, data) {
                    return;
                }
                self.clean_shm(2); // a stalled terminal must not fill memory
                let head = format!("a=T,f=24,t=s,s={w},v={h},S={},{place}", data.len());
                let seq = kitty_chunks(&head, &STANDARD.encode(&name));
                self.shm.push_back(name);
                seq
            }
            Picture::Rgb { w, h, data } => {
                match terminal_pixel_animation::render_half_block(data, *w, *h, cols, rows) {
                    // Each row is placed on its own: the page does not start at the left edge.
                    Ok(cells) => half_block_string(&cells, cols, rows)
                        .lines()
                        .enumerate()
                        .map(|(i, line)| format!("\x1b[{};{left}H{line}", top + i as u32))
                        .collect(),
                    Err(_) => return,
                }
            }
        };
        // Synchronized update (2026): the terminal shows the new picture in one step.
        write_stdout(&format!("\x1b[?2026h\x1b[{top};{left}H{body}\x1b[?2026l"));
        if graphics() != Graphics::HalfBlock {
            self.in_flight = Some(Instant::now());
        }
    }

    /// Removes shared memory the terminal did not take (it unlinks what it reads).
    fn clean_shm(&mut self, keep: usize) {
        while self.shm.len() > keep {
            if let Some(name) = self.shm.pop_front().and_then(|n| std::ffi::CString::new(n).ok()) {
                // SAFETY: valid C string; the object is ours or already gone.
                unsafe { libc::shm_unlink(name.as_ptr()) };
            }
        }
    }
}

/// Starts the browser if needed. 0 ok, -1 no Chromium found, -2 it did not start (profile in use?).
#[no_mangle]
pub extern "C" fn ame_chrome_start() -> i32 {
    let mut slot = lock(&CHROME);
    if let Some(c) = slot.as_mut() {
        if !lock(&c.link.shared).dead {
            return 0;
        }
        let _ = c.child.kill();
        let _ = c.child.wait();
        c.clean_shm(0);
        *slot = None;
    }
    if let Some(closing) = lock(&CLOSING).take() {
        let _ = closing.join();
    }
    match start() {
        Ok(c) => {
            *slot = Some(c);
            0
        }
        Err(e) => e,
    }
}

/// Closes the browser and waits for it.
#[no_mangle]
pub extern "C" fn ame_chrome_stop() {
    if let Some(c) = lock(&CHROME).take() {
        c.stop();
    }
    if let Some(closing) = lock(&CLOSING).take() {
        let _ = closing.join();
    }
}

/// Opens an ordinary Chromium window on ame's profile (for signing in).
/// Same return values as start, and -3: the profile is in use.
///
/// # Safety
/// `url` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_login(url: *const c_char) -> i32 {
    let Some(profile) = profile_dir() else { return -2 };
    let Some(browser) = find_browser(&profile) else { return -1 };
    let Some(_lock) = lock_profile(&profile) else { return -3 };
    let url = CStr::from_ptr(url).to_string_lossy().into_owned();
    match Command::new(&browser[0]).args(&browser[1..]).args(base_args(&profile)).arg(url).stderr(Stdio::null()).status() {
        Ok(s) if s.success() => 0,
        _ => -2,
    }
}

/// Readable when ame_chrome_pump has work.
#[no_mangle]
pub extern "C" fn ame_chrome_fd() -> i32 {
    wake_fds()[0]
}

/// Opens url in a new browser tab. Returns its id, or 0.
///
/// # Safety
/// `url` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_open(url: *const c_char) -> i32 {
    let url = CStr::from_ptr(url).to_string_lossy().into_owned();
    with(0, |c| c.open(&url))
}

/// # Safety
/// `url` must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_navigate(tab: i32, url: *const c_char) {
    let url = CStr::from_ptr(url).to_string_lossy().into_owned();
    with((), |c| {
        if let Some(s) = c.session(tab) {
            c.link.send(&s, "Page.navigate", json!({"url": url}));
        }
    })
}

/// Moves through the tab's history: -1 back, 1 forward, 0 reload. Returns 0 if there is nowhere to go.
#[no_mangle]
pub extern "C" fn ame_chrome_go(tab: i32, dir: i32) -> i32 {
    with(0, |c| {
        let mut s = lock(&c.link.shared);
        let Some(t) = s.by_id(tab) else { return 0 };
        let entry = if dir < 0 { t.back } else { t.forward };
        let session = t.session.clone();
        drop(s);
        match (dir, entry) {
            (0, _) => c.link.send(&session, "Page.reload", json!({})),
            (_, Some(id)) => c.link.send(&session, "Page.navigateToHistoryEntry", json!({"entryId": id})),
            _ => return 0,
        };
        1
    })
}

#[no_mangle]
pub extern "C" fn ame_chrome_close(tab: i32) {
    with((), |c| c.close(tab))
}

/// Shows a tab (0: none) at the given page size in pixels.
#[no_mangle]
pub extern "C" fn ame_chrome_show(tab: i32, w: u32, h: u32) {
    with((), |c| {
        let view = (w.max(100), h.max(100));
        let mut s = lock(&c.link.shared);
        let old = s.active;
        if old == tab && s.view == view {
            return;
        }
        s.active = tab;
        s.view = view;
        let stale = s.frame.take();
        drop(s);
        if let Some(f) = stale {
            c.link.ack(&f.session, &f.ack);
        }
        if let Some(prev) = c.session(old) {
            c.link.send(&prev, "Page.stopScreencast", json!({}));
        }
        if let Some(session) = c.session(tab) {
            c.link.set_view(&session, view);
            c.link.send(&session, "Page.bringToFront", json!({}));
            c.cast(&session);
            let curtain = std::mem::take(&mut c.curtain);
            c.close(curtain);
        } else if c.curtain == 0 && lock(&c.link.shared).tabs.iter().any(|t| t.id != tab) {
            c.curtain = c.open("about:blank");
        }
        if tab == 0 && old != 0 && graphics() != Graphics::HalfBlock {
            write_stdout(&format!("\x1b_Ga=d,d=I,i={IMAGE_ID},q=2\x1b\\"));
        }
    })
}

/// Handles what arrived since the last call and draws the newest picture at screen cell `top`, `left`.
/// Returns 1 if titles, addresses or tabs changed.
#[no_mangle]
pub extern "C" fn ame_chrome_pump(top: u32, left: u32, cols: u32, rows: u32) -> i32 {
    let mut junk = [0u8; 256];
    // SAFETY: non-blocking read into a local buffer.
    while unsafe { libc::read(wake_fds()[0], junk.as_mut_ptr().cast(), junk.len()) } == junk.len() as isize {}
    let changed = with(0, |c| {
        if c.in_flight.is_some_and(|t| t.elapsed() > REPLY_TIMEOUT) {
            c.in_flight = None;
        }
        let mut s = lock(&c.link.shared);
        // Chromium does not announce title changes made by scripts, so ask when something happened.
        let ask = s.stale && c.asked.elapsed() >= TITLE_GAP;
        if ask {
            s.stale = false;
        }
        let active = s.active;
        let changed = std::mem::take(&mut s.changed);
        let ready = c.in_flight.is_none() && c.drawn.is_none_or(|t| t.elapsed() >= FRAME_GAP);
        let frame = if ready { s.frame.take() } else { None };
        let in_use = s.dead || s.tabs.iter().any(|t| t.id != c.curtain);
        c.unused = if in_use { None } else { c.unused.or_else(|| Some(Instant::now())) };
        drop(s);
        if ask {
            c.asked = Instant::now();
            if let Some(session) = c.session(active) {
                c.link.ask_history(&session, active);
            }
        }
        if let Some(f) = frame {
            c.drawn = Some(Instant::now());
            c.draw(&f, top, left, cols, rows);
            c.link.ack(&f.session, &f.ack);
        }
        i32::from(changed)
    });
    if with(false, |c| c.unused.is_some_and(|t| t.elapsed() >= UNUSED_LIMIT)) {
        if let Some(c) = lock(&CHROME).take() {
            *lock(&CLOSING) = Some(std::thread::spawn(move || c.stop()));
        }
    }
    changed
}

/// Milliseconds until ame_chrome_pump has something to do even if nothing arrives; -1: never.
#[no_mangle]
pub extern "C" fn ame_chrome_timeout() -> i32 {
    with(-1, |c| {
        let s = lock(&c.link.shared);
        let left = |since: Instant, limit: Duration| limit.saturating_sub(since.elapsed());
        let frame = match (&s.frame, c.in_flight, c.drawn) {
            (None, ..) => None,
            (_, Some(t), _) => Some(left(t, REPLY_TIMEOUT)),
            (_, None, Some(t)) => Some(left(t, FRAME_GAP)),
            _ => Some(Duration::ZERO),
        };
        let title = (s.stale && s.active != 0).then(|| left(c.asked, TITLE_GAP));
        let unused = c.unused.map(|t| left(t, UNUSED_LIMIT));
        // Rounded up, or the loop would spin through the last fraction of a millisecond.
        [frame, title, unused].into_iter().flatten().min().map_or(-1, |d| d.as_millis() as i32 + 1)
    })
}

/// The terminal confirmed (or refused) a picture: the next one may go out.
#[no_mangle]
pub extern "C" fn ame_chrome_frame_done() {
    with((), |c| {
        c.in_flight = None;
        c.clean_shm(1);
    });
    wake();
}

/// Bits: 1 can go back, 2 can go forward, 4 loading, 8 a dialog is open. -1: the tab is gone.
#[no_mangle]
pub extern "C" fn ame_chrome_flags(tab: i32) -> i32 {
    with(-1, |c| {
        let mut s = lock(&c.link.shared);
        s.by_id(tab).map_or(-1, |t| {
            i32::from(t.back.is_some())
                | i32::from(t.forward.is_some()) << 1
                | i32::from(t.loading) << 2
                | i32::from(t.dialog.is_some()) << 3
        })
    })
}

/// Copies s into buf, cut at a character boundary. Returns its length.
unsafe fn copy_out(s: &str, buf: *mut u8, cap: usize) -> usize {
    let mut n = s.len().min(cap);
    while !s.is_char_boundary(n) {
        n -= 1;
    }
    std::ptr::copy_nonoverlapping(s.as_ptr(), buf, n);
    n
}

/// Copies the tab's url (0), title (1) or dialog text (2) into buf.
///
/// # Safety
/// `buf` must have room for `cap` bytes.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_text(tab: i32, what: i32, buf: *mut u8, cap: usize) -> usize {
    let text = with(String::new(), |c| {
        let mut s = lock(&c.link.shared);
        s.by_id(tab).map_or(String::new(), |t| match what {
            0 => t.url.clone(),
            1 => t.title.clone(),
            _ => t.dialog.clone().unwrap_or_default(),
        })
    });
    copy_out(&text, buf, cap)
}

/// Id of a tab that a page opened, or 0.
#[no_mangle]
pub extern "C" fn ame_chrome_popup() -> i32 {
    with(0, |c| lock(&c.link.shared).popups.pop_front().unwrap_or(0))
}

#[no_mangle]
pub extern "C" fn ame_chrome_dialog(tab: i32, accept: bool) {
    with((), |c| {
        let mut s = lock(&c.link.shared);
        let Some(t) = s.by_id(tab) else { return };
        let session = t.session.clone();
        if std::mem::take(&mut t.crashed) {
            t.dialog = None;
            drop(s);
            if accept {
                c.link.send(&session, "Page.reload", json!({}));
            }
            return;
        }
        drop(s);
        c.link.send(&session, "Page.handleJavaScriptDialog", json!({"accept": accept}));
    })
}

/// Mouse event at page pixel x, y. kind: 0 press, 1 release, 2 move, 3 wheel (button = notches, down > 0).
/// button: 0 left, 1 middle, 2 right, 3 none.
#[no_mangle]
pub extern "C" fn ame_chrome_mouse(kind: i32, button: i32, x: i32, y: i32, mods: u32) {
    with((), |c| {
        let Some(s) = c.active_session() else { return };
        let name = |b| ["left", "middle", "right"].get(b as usize).copied().unwrap_or("none");
        let mut msg = json!({"x": x, "y": y, "modifiers": mods, "button": name(button)});
        match kind {
            0 => {
                // Presses close in time and place make a double or triple click.
                let count = match c.click {
                    Some((t, b, cx, cy, n))
                        if b == button && t.elapsed() < Duration::from_millis(400) && (cx - x).abs() + (cy - y).abs() < 8 =>
                    {
                        n % 3 + 1
                    }
                    _ => 1,
                };
                c.click = Some((Instant::now(), button, x, y, count));
                c.pressed = [1, 4, 2].get(button as usize).copied().unwrap_or(0);
                msg["type"] = json!("mousePressed");
                msg["clickCount"] = json!(count);
            }
            1 => {
                c.pressed = 0;
                msg["type"] = json!("mouseReleased");
                msg["clickCount"] = json!(c.click.map_or(1, |k| k.4));
            }
            2 => msg["type"] = json!("mouseMoved"),
            _ => {
                msg["type"] = json!("mouseWheel");
                msg["button"] = json!("none");
                msg["deltaX"] = json!(0);
                msg["deltaY"] = json!(button * 100);
            }
        }
        msg["buttons"] = json!(c.pressed);
        c.link.send(&s, "Input.dispatchMouseEvent", msg);
    })
}

/// (key, code, Windows key code, text) for a named key or an ASCII character.
fn key_info(key: i32, ch: char) -> (String, String, u32, String) {
    const NAMED: [(&str, u32); 13] = [
        ("Enter", 13), ("Backspace", 8), ("Delete", 46), ("Escape", 27), ("Tab", 9), ("ArrowUp", 38), ("ArrowDown", 40),
        ("ArrowLeft", 37), ("ArrowRight", 39), ("Home", 36), ("End", 35), ("PageUp", 33), ("PageDown", 34),
    ];
    if let Some((name, vk)) = (key as usize).checked_sub(1).and_then(|i| NAMED.get(i)) {
        let text = if *name == "Enter" { "\r" } else { "" };
        return (name.to_string(), name.to_string(), *vk, text.into());
    }
    let up = ch.to_ascii_uppercase();
    let (code, vk) = match up {
        'A'..='Z' => (format!("Key{up}"), up as u32),
        '0'..='9' => (format!("Digit{up}"), up as u32),
        ' ' => ("Space".into(), 32),
        ';' | ':' => ("Semicolon".into(), 186),
        '=' | '+' => ("Equal".into(), 187),
        ',' | '<' => ("Comma".into(), 188),
        '-' | '_' => ("Minus".into(), 189),
        '.' | '>' => ("Period".into(), 190),
        '/' | '?' => ("Slash".into(), 191),
        _ => (String::new(), 0),
    };
    (ch.to_string(), code, vk, ch.to_string())
}

/// A key press. key: 0 for the character ch, else 1-13 (see NAMED). mods: 1 Alt, 2 Ctrl, 8 Shift.
#[no_mangle]
pub extern "C" fn ame_chrome_key(key: i32, ch: u32, mods: u32) {
    with((), |c| {
        let Some(s) = c.active_session() else { return };
        let ch = char::from_u32(ch).unwrap_or(' ');
        if key == 0 && !ch.is_ascii() {
            c.link.send(&s, "Input.insertText", json!({"text": ch.to_string()}));
            return;
        }
        let mods = if key == 0 && ch.is_ascii_uppercase() { mods | 8 } else { mods };
        let (name, code, vk, text) = key_info(key, ch);
        let mut msg = json!({"type": "rawKeyDown", "key": name, "code": code, "windowsVirtualKeyCode": vk, "modifiers": mods});
        // With Ctrl or Alt it is a shortcut, not typing.
        if !text.is_empty() && mods & 3 == 0 {
            msg["type"] = json!("keyDown");
            msg["text"] = json!(text);
        }
        c.link.send(&s, "Input.dispatchKeyEvent", msg.clone());
        msg["type"] = json!("keyUp");
        msg.as_object_mut().expect("object").remove("text");
        c.link.send(&s, "Input.dispatchKeyEvent", msg);
    })
}

/// Pasted text.
///
/// # Safety
/// `text` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_paste(text: *const u8, len: usize) {
    if len == 0 {
        return;
    }
    let text = String::from_utf8_lossy(std::slice::from_raw_parts(text, len)).replace('\r', "\n");
    with((), |c| {
        if let Some(s) = c.active_session() {
            c.link.send(&s, "Input.insertText", json!({"text": text}));
        }
    })
}

/// Selects the next match of text in the page. Returns 1 if found.
///
/// # Safety
/// `text` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ame_chrome_find(text: *const u8, len: usize) -> i32 {
    if len == 0 {
        return 0;
    }
    let text = String::from_utf8_lossy(std::slice::from_raw_parts(text, len)).into_owned();
    let js = format!("window.find({}, false, false, true)", json!(text));
    with(0, |c| i32::from(c.evaluate(&js) == Some(Value::Bool(true))))
}

impl Chrome {
    fn evaluate(&self, js: &str) -> Option<Value> {
        let s = self.active_session()?;
        let params = json!({"expression": js, "returnByValue": true});
        let r = self.link.call(&s, "Runtime.evaluate", params, Duration::from_secs(1))?;
        Some(r["result"]["value"].clone())
    }
}

/// Copies the page's selected text to the terminal's clipboard (OSC 52). Returns 1 if there was any.
#[no_mangle]
pub extern "C" fn ame_chrome_copy() -> i32 {
    // Text selected inside a form field is not part of the document selection.
    let js = "(()=>{const e=document.activeElement;\
              if(e&&typeof e.selectionStart==='number'&&e.type!=='password'&&e.selectionEnd>e.selectionStart)\
              return e.value.slice(e.selectionStart,e.selectionEnd);return String(getSelection())})()";
    let text = with(None, |c| c.evaluate(js));
    match text.as_ref().and_then(Value::as_str) {
        Some(t) if !t.is_empty() => {
            write_stdout(&format!("\x1b]52;c;{}\x07", STANDARD.encode(t)));
            1
        }
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_map_to_browser_codes() {
        assert_eq!(key_info(1, ' '), ("Enter".into(), "Enter".into(), 13, "\r".into()));
        assert_eq!(key_info(13, ' ').2, 34);
        assert_eq!(key_info(0, 'k'), ("k".into(), "KeyK".into(), 75, "k".into()));
        assert_eq!(key_info(0, '?').1, "Slash");
    }

    #[test]
    fn page_text_loses_control_codes() {
        assert_eq!(clean("a\x1b]0;x\x07b\u{9b}c"), "a ]0;x b c");
    }
}

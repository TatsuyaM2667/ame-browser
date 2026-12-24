"""Runs ame in a terminal and uses it like a person would: python3 tests/smoke.py bin/ame
Needs a browser for real mode. On Windows also: pip install pywinpty"""
import http.server, os, re, shutil, sys, tempfile, threading, time

COLS, ROWS = 100, 40
SIDE = 24  # tab column
PAGES = {
    "/read.html": "<title>READING</title><p>plain text works</p>",
    # The page also changes visibly: ame asks for the title when something was drawn.
    "/app.html": """<title>READY</title><body style="background:#0a5;font-size:60px"><script>
let show=s=>document.title=document.body.textContent=s;
onkeydown=e=>show('KEY-'+e.key); onresize=()=>show('WIDTH-'+innerWidth);
onmousedown=e=>show('CLICK-'+Math.floor(e.clientX/80)+'-'+Math.floor(e.clientY/160))</script>""",
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = PAGES.get(self.path, "").encode()
        self.send_response(200 if body else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Terminal:
    def __init__(self, args):
        self.text, self.ended = "", False
        if os.name == "nt":
            import winpty

            self.p = winpty.PtyProcess.spawn(args, dimensions=(ROWS, COLS))
        else:
            import pty

            self.pid, self.fd = pty.fork()
            if self.pid == 0:
                time.sleep(0.3)  # until the size is set
                os.execv(args[0], args)
            self.resize(COLS)
        threading.Thread(target=self.pump, daemon=True).start()

    def resize(self, cols):
        if os.name == "nt":
            self.p.setwinsize(ROWS, cols)
        else:
            import fcntl, struct, termios

            fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, cols, 0, 0))

    def pump(self):
        data = b""
        while True:
            try:
                if os.name == "nt":
                    self.text += self.p.read(65536)
                    continue
                new = os.read(self.fd, 65536)
            except (OSError, EOFError):
                new = b""
            if not new:
                self.ended = True
                return
            data += new
            self.text = data.decode("utf-8", "replace")
            if b"\x1b[c" in new:  # "what are you?": a terminal without pictures
                self.send("\x1b[?62c")

    def send(self, s):
        if os.name == "nt":
            self.p.write(s)
        else:
            os.write(self.fd, s.encode())

    def exit_code(self):
        if os.name == "nt":
            return self.p.wait()
        return os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1])


failed = 0


def check(name, terminal, action, want, seconds=10):
    """Does action, then waits for want (a regular expression) in what the terminal gets after that."""
    global failed
    start, end = len(terminal.text), time.time() + seconds
    action()
    while time.time() < end and not re.search(want, terminal.text[start:]):
        time.sleep(0.05)
    ok = re.search(want, terminal.text[start:]) is not None
    print("PASS" if ok else "FAIL", name, flush=True)
    if not ok:
        failed += 1
        print("  wanted", want, "in", ascii(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|▀", "", terminal.text[start:])[-1500:]))


def click(t, col, row):
    t.send(f"\x1b[<0;{col};{row}M")
    t.send(f"\x1b[<0;{col};{row}m")


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
site = f"http://127.0.0.1:{server.server_port}"

# Not the user's own profile and settings. Flatpak looks for its browsers in the same folder.
data = tempfile.mkdtemp(prefix="ame-test-")
flatpak = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "flatpak")
if os.path.isdir(flatpak):
    os.symlink(flatpak, os.path.join(data, "flatpak"))
os.environ["XDG_DATA_HOME"] = data

t = Terminal([os.path.abspath(sys.argv[1]), site + "/read.html"])
t.text = ""
check("reading mode shows text", t, lambda: None, "plain text works", 20)
check("Ctrl-E: the browser's picture appears", t, lambda: t.send("\x05"), "▀", 60)
check("typing an address", t, lambda: (t.send("\x0c"), time.sleep(0.5), t.send(site + "/app.html\r")), "READY", 20)
time.sleep(1)
# A cell counts as 8x16 pixels: this is x 300, y 200 in the page.
check("mouse click reaches the page", t, lambda: click(t, SIDE + 38, 3 + 12), "CLICK-3-1")
check("key reaches the page", t, lambda: t.send("k"), "KEY-k")
check("resizing the window resizes the page", t, lambda: t.resize(COLS - 10), f"WIDTH-{(COLS - 10 - SIDE) * 8}")
t.send("\x11")
end = time.time() + 10
while time.time() < end and not t.ended and not (os.name == "nt" and not t.p.isalive()):
    time.sleep(0.05)
done = t.ended or (os.name == "nt" and not t.p.isalive())
code = t.exit_code() if done else "still running"
print("PASS" if code == 0 else "FAIL", "Ctrl-Q ends ame:", code)
shutil.rmtree(data, ignore_errors=True)  # removes the link to flatpak, not what it points to
sys.exit(1 if failed or code != 0 else 0)

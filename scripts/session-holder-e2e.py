"""Runs the built app and checks that shells outlive it.

    uv run --no-project python scripts/session-holder-e2e.py <CodeSpark.app>

Unit tests can't make a Ghostty surface, so this is the only thing that sees the
app, the relay and the holder together. Everything it touches is its own: a
store in a temporary folder (which gives it its own sockets), a zsh whose rc
files are written here, and the setting passed as a launch argument. It signals
only processes whose pids it was told by its own holders or started itself.
Works with the screen locked.
"""
import hashlib, os, re, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, time

# Under a name of its own. The app remembers the selected project, the order and
# the window in its defaults, and under the usual name those are the developer's.
NAME = "com.jinto.codespark.e2e"
ROOT = os.path.realpath(tempfile.mkdtemp(prefix="csheld."))
APP = f"{ROOT}/CodeSpark.app"
STORE = f"{ROOT}/store.sqlite3"
SOCKETS = os.path.expanduser("~/.local/state/codespark/") + hashlib.sha256(STORE.encode()).hexdigest()[:12]
SUPPORT = os.path.expanduser(f"~/Library/Application Support/{NAME}")
TABS = ["screen", "job", "leaver", "brief"]
failures = 0
app = None
shells: dict[str, int] = {}


def check(what, ok, detail=""):
    global failures
    failures += not ok
    print(("ok   " if ok else "FAIL ") + what + (f"  {detail}" if detail != "" and not ok else ""), flush=True)
    return ok


def until(condition, seconds=10):
    end = time.time() + seconds
    while time.time() < end:
        if value := condition():
            return value
        time.sleep(0.05)
    return condition()


def query(sql, *arguments):
    # From a copy: reading the live file locks it, and the app's next write fails.
    for _ in range(50):
        try:
            for suffix in ["", "-journal"]:
                if os.path.exists(STORE + suffix):
                    shutil.copyfile(STORE + suffix, f"{ROOT}/peek{suffix}")
                elif os.path.exists(f"{ROOT}/peek{suffix}"):
                    os.remove(f"{ROOT}/peek{suffix}")
            db = sqlite3.connect(f"{ROOT}/peek")
            try:
                return db.execute(sql, arguments).fetchall()
            finally:
                db.close()
        except (sqlite3.DatabaseError, FileNotFoundError):
            time.sleep(0.02)   # caught mid-write
    raise RuntimeError(f"cannot read the store: {sql}")


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def row(title):
    """(id, state, close_reason) of the newest tab with this title."""
    return query("select id, state, close_reason from sessions where title = ? order by created_at desc, rowid desc limit 1", title)[0]


def shell(title):
    """The shell's pid, as its holder tells it."""
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(3)
    try:
        s.connect(f"{SOCKETS}/{row(title)[0]}")
        s.sendall(b"\x01C")
        said = b""
        while b"\n" not in said:
            more = s.recv(64)
            if not more:
                return None
            said += more
        return int(re.search(rb"ready (\d+)", said).group(1))
    except (OSError, AttributeError):
        return None
    finally:
        s.close()


def relays(title):
    lines = subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines()
    return [int(l.split()[0]) for l in lines if f"{SOCKETS} {row(title)[0]}" in l and " open " in l and "login" not in l and "bash" not in l]


def launch(bundle=APP, setting=None):   # None: what someone who never opened Settings gets
    global app
    environment = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "GHOSTTY", "TERM", "XDG_DATA"))}
    environment |= {"CODESPARK_STORE_PATH": STORE, "ZDOTDIR": f"{ROOT}/zsh"}
    app = subprocess.Popen([f"{bundle}/Contents/MacOS/CodeSpark", "-hasCompletedOnboarding", "YES"] + (["-keepsShellsRunning", setting] if setting else []),
                           env=environment, stdout=subprocess.DEVNULL, stderr=open(f"{ROOT}/app.log", "a"))


def attached(titles):
    return until(lambda: all(relays(t) and shell(t) for t in titles), 20)


def crash():
    app.kill()
    app.wait()


def leave():
    script = f"ObjC.import('AppKit'); $.NSRunningApplication.runningApplicationWithProcessIdentifier({app.pid}).terminate"
    subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True)
    try:
        app.wait(15)
    except subprocess.TimeoutExpired:
        check("the app quits when asked", False)
        crash()


def tell(title, command):
    """Has the tab's shell run something at its prompt."""
    with open(f"{ROOT}/{title}/command", "w") as f:
        f.write(command)
    os.kill(shells[title], signal.SIGUSR1)


def screen(title):
    """What libghostty had on the tab when the app last quit."""
    rows = query("select cast(payload as text) from snapshots where session_id = ? order by created_at desc, rowid desc limit 1", row(title)[0])
    return "\n".join(l.rstrip() for l in (rows[0][0] if rows else "").split("\n") if not l.startswith("Last login: ")).rstrip()


def prepare():
    shutil.copytree(sys.argv[1], APP, symlinks=True)
    subprocess.run(["/usr/libexec/PlistBuddy", "-c", f"Set :CFBundleIdentifier {NAME}", f"{APP}/Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", APP], check=True, capture_output=True)
    os.mkdir(f"{ROOT}/zsh")
    with open(f"{ROOT}/zsh/.zshrc", "w") as f:
        f.write("""
PS1='%% '; unsetopt PROMPT_SP
here=${PWD#%s/}; here=${here%%%%/*}; export here
TRAPUSR1() { print -r -- "> $(<%s/$here/command)"; eval "$(<%s/$here/command)"; zle && zle reset-prompt }
[[ $here == brief && -e %s/brief/again ]] && exit 0
echo "TAB $here"
""" % (ROOT, ROOT, ROOT, ROOT))
    # The app makes its own schema; the rows are what a run before this one left.
    launch()
    until(lambda: os.path.exists(STORE) and query("select 1 from sqlite_master where name = 'timeline_events'"), 15)
    time.sleep(1)
    leave()
    now = int(time.time())
    db = sqlite3.connect(STORE)
    db.execute("insert into projects (id, name, note_body, updated_at, last_opened_at, path, transport) values ('p', 'e2e', '', ?, ?, ?, 'local')", (now, now, ROOT))
    for i, title in enumerate(TABS):
        os.makedirs(f"{ROOT}/{title}")
        db.execute("insert into sessions (id, project_id, transport, target_label, title, shell, initial_cwd, last_cwd, state, updated_at, created_at, workspace_path)"
                   " values (?, 'p', 'local', 'local', ?, '/bin/zsh', ?, ?, 'live', ?, ?, ?)", (f"seed{i}", title, f"{ROOT}/{title}", f"{ROOT}/{title}", now, now + i, ROOT))
    db.commit()
    db.close()


def defaults():
    return subprocess.run(["defaults", "export", "com.jinto.codespark.dev", "-"], capture_output=True).stdout


def main():
    theirs = defaults()
    prepare()
    check("the developer's own settings are not touched", defaults() == theirs)

    launch()
    # First of all: with no holder every check below could pass on ordinary tabs.
    if not check("every tab's shell is held", attached(TABS), {t: (row(t), relays(t), shell(t)) for t in TABS}):
        print(open(f"{ROOT}/app.log").read()[-3000:])
        return
    shells.update({t: shell(t) for t in TABS})
    ids = {t: row(t)[0] for t in TABS}
    time.sleep(1)
    tell("job", f"print -r -- $TERMINFO > {ROOT}/terminfo")   # `ps` won't show a system binary's environment
    terminfo = until(lambda: os.path.exists(f"{ROOT}/terminfo") and open(f"{ROOT}/terminfo").read().strip()) or ""
    check("the shell's terminfo is not inside the app", terminfo.startswith(SUPPORT) and os.path.exists(terminfo), terminfo)

    time.sleep(1)
    tell("screen", "for i in {1..120}; do print -P \"%F{$((i%8))}line $i%f\"; done; echo " + "wide" * 60)
    tell("job", f"cd {ROOT}/job; mkdir -p '한글 dir'; cd '한글 dir'; (sleep 300; echo LATER) & disown")
    until(lambda: query("select last_cwd from sessions where id = ?", ids["job"])[0][0].endswith("한글 dir"))
    check("cd is reported from a held shell", query("select last_cwd from sessions where id = ?", ids["job"])[0][0] == f"{ROOT}/job/한글 dir")
    time.sleep(1)

    leave()
    before = {t: screen(t) for t in TABS}
    check("the screen was there to compare", "line 1\n" in before["screen"] and "line 120" in before["screen"], len(before["screen"]))
    check("quitting leaves the shells running", all(alive(p) for p in shells.values()))
    launch(setting="NO")
    check("the next launch attaches, whatever the setting says", attached(TABS))
    check("to the same shells", {t: shell(t) for t in TABS} == shells)
    check("in the same tabs", {t: row(t)[:2] for t in TABS} == {t: (i, "live") for t, i in ids.items()}, {t: row(t) for t in TABS})
    time.sleep(1.5)
    leave()
    for t in TABS:
        check(f"{t}: same screen and scrollback", screen(t) == before[t], f"{len(before[t])} and {len(screen(t))} characters")

    launch()
    attached(TABS)
    if nvim := shutil.which("nvim"):
        tell("screen", f"{nvim} --clean -n --listen {ROOT}/nvim {os.path.realpath(__file__)}")
        until(lambda: os.path.exists(f"{ROOT}/nvim"))
        time.sleep(1)
    crash()
    check("a crash leaves the shells running", all(alive(p) for p in shells.values()))
    updated = f"{ROOT}/updated/CodeSpark.app"
    shutil.copytree(APP, updated, symlinks=True)
    launch(updated)
    check("an updated app in another place attaches", attached(TABS) and {t: shell(t) for t in TABS} == shells)
    if nvim:
        time.sleep(1)
        subprocess.run([nvim, "--server", f"{ROOT}/nvim", "--remote-send", ":qa!<CR>"], capture_output=True)
        time.sleep(1)
        tell("screen", "echo AFTER")
        time.sleep(1)

    old = relays("job")
    for pid in old:
        os.kill(pid, signal.SIGKILL)
    check("a tab whose relay died attaches again", until(lambda: relays("job") and relays("job") != old, 8) and shell("job") == shells["job"])
    check("and stays open", row("job")[1] == "live", row("job"))

    tell("leaver", "exit 3")
    check("exit closes the tab", until(lambda: row("leaver")[1:] == ("closed", "process_exited"), 8), row("leaver"))
    check("and its holder goes", until(lambda: not os.path.exists(f"{SOCKETS}/{ids['leaver']}.lock"), 8))
    time.sleep(1)
    leave()
    if nvim:
        check("the shell's history is intact after nvim", screen("screen").startswith(before["screen"].rsplit("\n", 1)[0]) and "AFTER" in screen("screen"), screen("screen")[-400:])

    # A reboot, as far as the app can tell: holders gone while it was closed.
    open(f"{ROOT}/brief/again", "w").close()
    for t in ["job", "brief"]:
        os.kill(shells[t], signal.SIGKILL)
        until(lambda: not os.path.exists(f"{SOCKETS}/{ids[t]}.lock"), 8)
    launch()
    check("a tab whose holder is gone comes back as a new shell", until(lambda: row("job")[0] != ids["job"] and shell("job"), 15) not in (None, False, shells["job"]), row("job"))
    check("beside one that never stopped", until(lambda: shell("screen") == shells["screen"] and relays("screen"), 8))
    check("a shell that ends at once closes its tab, once", until(lambda: row("brief")[1:] == ("closed", "process_exited"), 15), row("brief"))
    shells["job"] = shell("job")
    time.sleep(2)
    leave()
    check("with what was on its screen", "TAB job" in screen("job") and "mkdir" in screen("job"), screen("job")[:400])
    check("nothing was opened over and over", query("select count(*) from sessions")[0][0] <= 10, query("select title, state, close_reason from sessions"))


try:
    main()
finally:
    if app and app.poll() is None:
        crash()
    for name in os.listdir(SOCKETS) if os.path.isdir(SOCKETS) else []:
        if not name.endswith(".lock"):   # everything in here was started by this run
            with socket.socket(socket.AF_UNIX) as s:
                try:
                    s.connect(f"{SOCKETS}/{name}")
                    s.sendall(b"\x01CE")
                    s.settimeout(6)
                    while s.recv(64):
                        pass
                except OSError:
                    pass
    time.sleep(0.5)
    if failures:
        print(f"left for inspection: {ROOT}")
    else:
        shutil.rmtree(ROOT)
    shutil.rmtree(SOCKETS, ignore_errors=True)
    shutil.rmtree(SUPPORT, ignore_errors=True)
    subprocess.run(["defaults", "delete", NAME], capture_output=True)
print(f"{failures} failed" if failures else "all passed")
sys.exit(1 if failures else 0)

"""Runs the built app against an ssh server of its own and checks that shells there
outlive the app and the connection.

    uv run --no-project python scripts/remote-session-e2e.py <CodeSpark.app>

The server is an sshd started here, on a free port of 127.0.0.1, with keys and a home
folder made for this run; neither ~/.ssh nor this Mac's own Remote Login is used. The
app gets an `ssh` that knows only that server, a store in a temporary folder and a
bundle id of its own. Works with the screen locked, so nothing here is typed or
clicked: typing is tested in SessionHolder/test_remote.c, closing in RemoteSessionsTests.
"""
import hashlib, json, os, re, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, time

NAME = "com.jinto.codespark.e2e-remote"
ROOT = os.path.realpath(tempfile.mkdtemp(prefix="csfar.", dir="/tmp"))   # short: sockets go in its home
APP, STORE, HOME = f"{ROOT}/CodeSpark.app", f"{ROOT}/store.sqlite3", f"{ROOT}/h"
LOCAL = os.path.expanduser("~/.local/state/codespark/")
def ledger_folder(store): return LOCAL + hashlib.sha256(store.encode()).hexdigest()[:12]
SOCKETS = ledger_folder(STORE)
SUPPORT = os.path.expanduser(f"~/Library/Application Support/{NAME}")
TABS = ["screen", "count", "leaver", "away", "gone", "shut", "still"]
failures, app, sshd = 0, None, None
shells: dict[str, int] = {}


def check(what, ok, detail=""):
    global failures
    failures += not ok
    print(("ok   " if ok else "FAIL ") + what + (f"  {detail}" if detail != "" and not ok else ""), flush=True)
    return ok


def until(condition, seconds=10.0):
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
            time.sleep(0.02)
    raise RuntimeError(f"cannot read the store: {sql}")


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def row(title): return query("select id, state, close_reason from sessions where title = ? order by created_at desc, rowid desc limit 1", title)[0]
def shell(title): return int(read(f"{ROOT}/{title}/pid") or 0)
def processes(): return [(int(p), int(q), c) for p, q, c in (l.split(None, 2) for l in subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="], text=True).splitlines())]


def relay(title):
    """(the tab's `remote`, its ssh), or None while there isn't one of each."""
    ps, id = processes(), row(title)[0]
    ours = [p for p, _, c in ps if f" remote " in c and f"{SOCKETS} {id} " in c and re.match(r"\S*(/|\s).*codespark-sessions", c) and "/bin/sh -c" not in c.split("codespark-sessions")[0]]
    for r in ours:
        for p, parent, c in ps:
            if parent == r and "ssh" in c:
                return r, p
    return None


def held(title):
    """The pid of the holder on the server, as the shell's parent."""
    pid = shell(title)
    ps = {p: (q, c) for p, q, c in processes()}
    parent = ps.get(pid, (0, ""))[0]
    return parent if "hold --remote" in ps.get(parent, (0, ""))[1] else None


def launch(store=STORE):
    environment = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "GHOSTTY", "TERM", "XDG_", "SSH_"))}
    environment |= {"CODESPARK_STORE_PATH": store}
    return subprocess.Popen([f"{APP}/Contents/MacOS/CodeSpark", "-hasCompletedOnboarding", "YES", "-sshExecutable", f"{ROOT}/ssh"],
                            env=environment, stdout=subprocess.DEVNULL, stderr=open(f"{ROOT}/app.log", "a"))


def attached(titles, seconds=25.0): return until(lambda: all(relay(t) and held(t) for t in titles), seconds)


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
    with open(f"{ROOT}/{title}/command", "w") as f:
        f.write(command)
    os.kill(shells[title], signal.SIGUSR1)


def screen(title):
    rows = query("select cast(payload as text) from snapshots where session_id = ? order by created_at desc, rowid desc limit 1", row(title)[0])
    return "\n".join(l.rstrip() for l in (rows[0][0] if rows else "").split("\n") if not l.startswith("Last login: ")).rstrip()


def ledger(): return json.loads(read(f"{SOCKETS}/remote.json") or "{}")


def prepare():
    global app, sshd
    shutil.copytree(sys.argv[1], APP, symlinks=True)
    subprocess.run(["/usr/libexec/PlistBuddy", "-c", f"Set :CFBundleIdentifier {NAME}", f"{APP}/Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", APP], check=True, capture_output=True)

    os.mkdir(HOME)
    for key in ["host", "key"]:
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{ROOT}/{key}"], check=True)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    with open(f"{ROOT}/sshd_config", "w") as f:
        f.write(f"Port {port}\nListenAddress 127.0.0.1\nHostKey {ROOT}/host\nAuthorizedKeysFile {ROOT}/key.pub\nPidFile none\n"
                f"UsePAM no\nStrictModes no\nPasswordAuthentication no\nMaxStartups 100\nSetEnv HOME={HOME}\n")
    with open(f"{ROOT}/ssh_config", "w") as f:
        f.write(f"Host box\n HostName 127.0.0.1\n Port {port}\n IdentityFile {ROOT}/key\n IdentitiesOnly yes\n IdentityAgent none\n"
                f" UserKnownHostsFile {ROOT}/known\n StrictHostKeyChecking accept-new\n")
    with open(f"{ROOT}/ssh", "w") as f:   # `down`: the server can't be reached
        f.write(f"#!/bin/sh\n[ -e {ROOT}/down ] && {{ echo 'ssh: no route to host' >&2; exit 255; }}\nexec /usr/bin/ssh -F {ROOT}/ssh_config \"$@\"\n")
    os.chmod(f"{ROOT}/ssh", 0o755)
    sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-f", f"{ROOT}/sshd_config", "-E", f"{ROOT}/sshd.log"])
    with open(f"{HOME}/.zshrc", "w") as f:
        f.write(f"""
unset HISTFILE; PS1='%% '; unsetopt PROMPT_SP
here=${{PWD##*/}}
TRAPUSR1() {{ eval "$(<{ROOT}/$here/command)"; zle && zle reset-prompt }}
# The first to come: the app on a copy of the store opens shells of its own here.
[[ -d {ROOT}/$here && ! -e {ROOT}/$here/pid ]] && echo $$ > {ROOT}/$here/pid
echo "TAB $here"
""".replace("%%", "%"))

    # What `Install` in the dialog would have written.
    uuid = re.search(r'"IOPlatformUUID" = "([^"]+)"', subprocess.check_output(["ioreg", "-rd1", "-c", "IOPlatformExpertDevice"], text=True)).group(1)
    machine = hashlib.sha256(f"{uuid} {os.getuid()}".encode()).hexdigest()[:12]
    answers = json.dumps({"box": [{"machine": {"id": machine, "system": "darwin-arm64"}, "isAllowed": True}]})
    subprocess.run(["defaults", "write", NAME, "remoteHolderAnswers", "-data", answers.encode().hex()], check=True)

    app = launch()
    until(lambda: os.path.exists(STORE) and query("select 1 from sqlite_master where name = 'timeline_events'"), 15)
    time.sleep(1)
    leave()
    now = int(time.time())
    db = sqlite3.connect(STORE)
    db.execute("insert into projects (id, name, note_body, updated_at, last_opened_at, path, transport) values ('p', 'e2e', '', ?, ?, ?, 'ssh')", (now, now, f"ssh://box{ROOT}"))
    for i, title in enumerate(TABS):
        os.makedirs(f"{ROOT}/{title}")
        db.execute("insert into sessions (id, project_id, transport, target_label, title, shell, initial_cwd, last_cwd, state, updated_at, created_at, workspace_path)"
                   " values (?, 'p', 'ssh', 'box', ?, '/bin/zsh', ?, ?, 'live', ?, ?, ?)", (f"seed{i}", title, f"{ROOT}/{title}", f"{ROOT}/{title}", now, now + i, f"ssh://box{ROOT}"))
    db.commit()
    db.close()


def main():
    global app
    prepare()
    app = launch()
    if not check("every tab's shell is held on the server", attached(TABS), {t: (row(t), relay(t), shell(t), held(t)) for t in TABS}):
        print(read(f"{ROOT}/app.log")[-3000:])
        return
    shells.update({t: shell(t) for t in TABS})
    ids = {t: row(t)[0] for t in TABS}
    holders = {t: held(t) for t in TABS}
    check("and written down", set(ledger()) == set(ids.values()), ledger())
    time.sleep(1.5)
    tell("screen", "for i in {1..120}; do print -P \"%F{$((i%8))}한글 줄 $i%f\"; done")
    tell("count", f"(i=0; while :; do head -c 100000 /dev/zero | tr '\\0' z; i=$((i+1)); echo $i > {ROOT}/count/n; sleep .1; done)")
    time.sleep(1)

    # A silent link: nothing arrives, nobody hangs up. Fifteen seconds until both ends notice.
    count = relay("count")
    os.kill(count[1], signal.SIGSTOP)
    stopped = time.time()

    # The link breaks. Nothing is left of the old ssh, and the shell is the same.
    before = {t: relay(t) for t in ["screen", "still", "gone", "shut"]}
    for _, ssh in before.values():
        os.kill(ssh, signal.SIGKILL)
    check("a broken link comes back by itself, in the same tab", until(lambda: all((r := relay(t)) and r[0] == before[t][0] and r[1] != before[t][1] for t in before), 10),
          {t: (relay(t), before[t]) for t in before})
    check("to the same shells", all(shell(t) == shells[t] and alive(shells[t]) for t in before))

    tell("leaver", "exit 255")
    check("exit closes the tab, whatever its status", until(lambda: row("leaver")[1:] == ("closed", "process_exited"), 8), row("leaver"))
    check("at once", not alive(shells["leaver"]) and ids["leaver"] not in ledger())

    # Over while nobody could see it.
    open(f"{ROOT}/down", "w").close()
    os.kill(relay("away")[1], signal.SIGKILL)
    time.sleep(.3)
    tell("away", "exit")
    until(lambda: not alive(shells["away"]))
    os.remove(f"{ROOT}/down")
    check("a shell that ended out of sight is told about", until(lambda: read(f"{SOCKETS}/{ids['away']}.ended") == "ended", 12))
    check("in a tab that waits to be read", row("away")[1] == "live", row("away"))

    until(lambda: time.time() > stopped + 17, 20)
    n = int(read(f"{ROOT}/count/n"))
    check("a program behind a silent link goes on", until(lambda: int(read(f"{ROOT}/count/n") or 0) > n + 10, 8), n)
    check("and its tab finds another way", until(lambda: (r := relay("count")) and r[0] == count[0] and r[1] != count[1], 12), (relay("count"), count))
    check("leaving no ssh behind", until(lambda: not alive(count[1]), 3))

    leave()
    still_running = [t for t in TABS if t not in ("leaver", "away")]
    saved = screen("screen")
    check("the screen was there to compare", "한글 줄 1\n" in saved and "한글 줄 120" in saved, saved[-300:])
    check("quitting leaves the shells running", all(alive(shells[t]) for t in still_running))
    check("and nothing of the tabs", until(lambda: not [c for _, _, c in processes() if SOCKETS in c], 3), [c[:150] for _, _, c in processes() if SOCKETS in c])

    # While it is closed: a server that restarted, as far as anyone can tell, and a tab
    # closed just before the app died.
    os.kill(holders["gone"], signal.SIGKILL)
    os.kill(shells["gone"], signal.SIGKILL)
    os.remove(f"{ROOT}/gone/pid")
    owed = ledger()
    owed[ids["shut"]] |= {"isEnding": True, "isClosed": True}
    with open(f"{SOCKETS}/remote.json", "w") as f:
        json.dump(owed, f)

    app = launch()
    check("the next launch attaches", attached(["screen", "count", "still"]))
    check("to the same shells, in the same tabs", all(shell(t) == shells[t] and row(t)[:2] == (ids[t], "live") for t in ["screen", "count", "still"]))
    check("a shell the server lost comes back as a new one", until(lambda: held("gone"), 10) and row("gone")[0] == ids["gone"], (shell("gone"), row("gone")))
    check("the tab closed before the crash is closed", until(lambda: row("shut")[1] == "closed", 5), row("shut"))
    check("and its shell ended", until(lambda: not alive(shells["shut"]) and ids["shut"] not in ledger(), 10), ledger())
    check("the tab whose shell was over does not return", row("away")[1] == "closed", row("away"))

    # An app on a copy of the store must leave these shells alone.
    copy = f"{ROOT}/copy/store.sqlite3"
    os.mkdir(f"{ROOT}/copy")
    time.sleep(1)
    shutil.copyfile(STORE, copy)
    other = launch(copy)
    time.sleep(4)
    other.kill()
    other.wait()
    check("an app on a copy of the store ends nothing", all(alive(shells[t]) for t in ["screen", "count", "still"]) and all(relay(t) for t in ["screen", "still"]))
    copied = set(json.loads(read(f"{ledger_folder(copy)}/remote.json") or "{}"))
    check("and keeps its own books", not copied & set(ids.values()), copied)

    crash()
    check("a crash leaves the shells running", all(alive(shells[t]) for t in ["screen", "count", "still"]))
    app = launch()
    check("and the next launch attaches", attached(["screen", "still", "gone"]) and shell("screen") == shells["screen"], {t: (relay(t), held(t), shell(t), shells[t], row(t)) for t in ["screen", "still", "gone"]})
    time.sleep(1.5)
    leave()
    check("same screen and scrollback after all that", screen("screen") == saved, f"{len(saved)} and {len(screen('screen'))}\n{screen('screen')[-500:]}")
    check("the lost shell's last screen is above the new one", screen("gone").count("TAB gone") == 2, screen("gone"))
    check("nothing was opened over and over", query("select count(*) from sessions")[0][0] == 2 * len(TABS), query("select title, state, close_reason from sessions"))


try:
    main()
finally:
    if app and app.poll() is None:
        crash()
    # Everything below was started by this run: its own server, in its own home.
    subprocess.run(["/bin/sh", "-c", f'for r in {HOME}/.local/share/codespark/holder/*/run; do for s in {HOME}/.local/state/codespark/*; do i=$("$r" list "$s"); [ -z "$i" ] || "$r" end "$s" $i; done; done'], capture_output=True)
    if sshd:
        sshd.terminate()
    time.sleep(0.5)
    left = [c[:160] for _, _, c in processes() if ROOT in c and "remote-session-e2e" not in c]
    check("no process is left", not left, left)
    if failures:
        print(f"left for inspection: {ROOT}")
    else:
        shutil.rmtree(ROOT)
    for folder in [SOCKETS, ledger_folder(f"{ROOT}/copy/store.sqlite3"), SUPPORT]:
        shutil.rmtree(folder, ignore_errors=True)
    # Deleting the whole domain leaves some of it behind.
    subprocess.run(["defaults", "delete", NAME, "remoteHolderAnswers"], capture_output=True)
    subprocess.run(["defaults", "delete", NAME], capture_output=True)
print(f"{failures} failed" if failures else "all passed")
sys.exit(1 if failures else 0)

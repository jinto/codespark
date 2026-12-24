import os, sys, sqlite3, subprocess as sp, time, signal, shutil, json, ast
D=os.path.dirname(os.path.realpath(__file__)); APP=os.path.realpath(D+"/../dd/Build/Products/Debug/CodeSpark.app"); H=D+"/holder"; RES=APP+"/Contents/Resources"
mode=sys.argv[1]; T=f"{D}/run-{mode}"; shutil.rmtree(T,ignore_errors=True); os.makedirs(T); DB=T+"/s.sqlite3"
SH=f'export GHOSTTY_RESOURCES_DIR="{RES}/ghostty" GHOSTTY_SHELL_FEATURES=title\n'
P={"keys":f"exec /usr/bin/python3 {D}/tui-keys.py"} if mode=="keys" else {
 "zsh":SH+f'export ZDOTDIR="{RES}/ghostty/shell-integration/zsh"\nexec /bin/zsh -l',
 "claude":"cd /Users/jinto/projects/codespark; unset CLAUDECODE; exec $HOME/.local/bin/claude",
 "bash":"exec /bin/bash -l",
 "fish":SH+f'export GHOSTTY_SHELL_INTEGRATION_XDG_DIR="{RES}/ghostty/shell-integration" XDG_DATA_DIRS="{RES}/ghostty/shell-integration:/usr/local/share:/usr/share"\nexec {shutil.which("fish") or "/opt/homebrew/bin/fish"} -l'}
if mode!="keys" and not (shutil.which("fish")): P.pop("fish"); print("NOTE fish not installed: skipped")
bad=0; T0=time.time()
def ok(name,c,info=""):
    global bad; bad+=not c; print(("PASS " if c else "FAIL ")+name,info,flush=True)
src=os.path.expanduser("~/Library/Application Support/com.jinto.codespark.dev/store.sqlite3")
s=sqlite3.connect(f"file:{src}?mode=ro",uri=True); d=sqlite3.connect(DB)
for (q,) in s.execute("select sql from sqlite_master where sql is not null and name not like 'sqlite_%'"): d.execute(q)
d.execute("insert into schema_version values(?)",s.execute("select version from schema_version").fetchone()); n=int(time.time())
d.execute("insert into projects values('p','spike','',?,?,?,'local')",(n,n,T))
for i,k in enumerate(P):
    os.makedirs(f"{T}/{k}/한글 dir"); open(f"{T}/{k}/prog","w").write("#!/bin/sh\n"+P[k]+"\n"); os.chmod(f"{T}/{k}/prog",0o755)
    d.execute("insert into sessions values(?,'p','local','local',?,'/bin/zsh',?,?,'live',null,null,?,?,?)",(k,k,f"{T}/{k}",f"{T}/{k}",n,n+i,T))
d.commit(); d.close()
open(T+"/tab","w").write(f'''#!/bin/sh
R=$PWD; while [ "$R" != / ] && [ ! -f "$R/prog" ]; do R=$(dirname "$R"); done
export HOLD_TRACE="$R/trace"
[ -S "$R/tab.sock" ] || (cd "$R"; {H} run "$R/tab.sock" ./prog 2>>"$R/err"); sleep .3
exec {H} attach "$R/tab.sock" a
'''); os.chmod(T+"/tab",0o755)
pid=lambda k: int(sp.run([H,"pid",f"{T}/{k}/tab.sock"],capture_output=True,text=True).stdout or 0)
say=lambda k,t: sp.run([H,"type",f"{T}/{k}/tab.sock",t],check=True)
app=None
def launch(events=False):
    global app
    e={**os.environ,"CODESPARK_STORE_PATH":DB,"CODESPARK_HOLDER_CMD":T+"/tab"}
    if events: e["CODESPARK_SPIKE_EVENTS"]="1"
    marks={k:os.path.getsize(f"{T}/{k}/trace") if os.path.exists(f"{T}/{k}/trace") else 0 for k in P}
    app=sp.Popen([APP+"/Contents/MacOS/CodeSpark"],env=e,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
    for _ in range(80):
        if all(os.path.exists(f"{T}/{k}/trace") and os.path.getsize(f"{T}/{k}/trace")>marks[k] for k in P): break
        time.sleep(.25)
    time.sleep(2)
def crash(): app.kill(); app.wait(); time.sleep(.5)
def quit():
    sp.run(["osascript","-l","JavaScript","-e",f"ObjC.import('AppKit'); $.NSRunningApplication.runningApplicationWithProcessIdentifier({app.pid}).terminate"],capture_output=True)
    try: app.wait(15)
    except sp.TimeoutExpired: ok("app quits",False); app.kill(); app.wait()
    time.sleep(.5)
def q(sql,*a):
    c=sqlite3.connect(DB); r=c.execute(sql,a).fetchone(); c.close(); return r and r[0]
def snap(k):
    p=q("select cast(n.payload as text) from snapshots n join sessions s on s.id=n.session_id where s.title=? order by n.created_at desc, n.rowid desc limit 1",k) or ""
    return "\n".join(l.rstrip() for l in p.split("\n") if not l.startswith("Last login: ")).rstrip()
cwd=lambda k:q("select last_cwd from sessions where title=? order by created_at desc, rowid desc limit 1",k)
try:
    if mode=="keys":
        def run():
            open(T+"/keys/in.log","w").close(); launch(True); time.sleep(3)
            return b"".join(ast.literal_eval(l)[1] for l in open(T+"/keys/in.log")).replace(b"\x1b[I",b"").replace(b"\x1b[O",b"")
        a=run(); p0=pid("keys"); crash(); b=run(); ok("same program",p0 and p0==pid("keys"),p0); ok("fresh tab got the keys",len(a)>100,len(a)); ok("same bytes after crash+reattach",a==b,(a,b) if a!=b else ""); crash()
    else:
        launch(); pids={k:pid(k) for k in P}; ok("holders started",all(pids.values()),pids)
        for k in P:
            if k=="claude": continue
            say(k,f"cd '{T}/{k}/한글 dir'\r"); 
        time.sleep(2.5)
        for k in P:
            if k!="claude": ok(f"{k}: cd reported",cwd(k)==f"{T}/{k}/한글 dir",cwd(k))
        say("zsh","for i in $(seq 1 300); do printf '\\e[3%dmline %d\\e[0m\\n' $((i%8)) $i; done; echo BEFORE-VIM\r"); say("claude","unsent draft"); time.sleep(5)
        quit(); s1={k:snap(k) for k in P}; ok("snapshot has content","BEFORE-VIM" in s1["zsh"] and "line 1\n" in s1["zsh"] and "unsent draft" in s1["claude"],{k:len(v) for k,v in s1.items()})
        launch(); ok("pids survive quit",pids=={k:pid(k) for k in P}); quit(); s2={k:snap(k) for k in P}
        import difflib
        same=lambda x,y:[l for l in difflib.unified_diff(x.split("\n"),y.split("\n"),lineterm="",n=0) if not l.startswith(("---","+++","@@"))]
        c=sqlite3.connect(DB); ok("no login banner after reattach",not any("Last login" in t for (t,) in c.execute("select cast(payload as text) from snapshots order by created_at desc, rowid desc limit ?",(len(P),)))); c.close()
        for k in P: ok(f"{k}: identical screen+scrollback after reattach",s1[k]==s2[k],same(s1[k],s2[k])[:6])
        launch(); say("zsh",f"nvim -n {D}/h0.c\r"); time.sleep(2)
        for _ in range(20): say("zsh","\x04")
        time.sleep(1); crash(); say("bash","printf '\\e[c'; IFS= read -rs -t 3 -d c x; echo \"GOT:${x#?}\"\r"); say("fish","fish -c 'echo NESTED-OK'; exec fish\r"); time.sleep(2.5); ok("pids survive crash",pids=={k:pid(k) for k in P}); launch(); quit(); inv=snap("zsh"); launch(); say("zsh",":q\r"); time.sleep(1); say("zsh","echo AFTER-VIM\r"); time.sleep(1); quit(); s3=snap("zsh")
        ok("query answered while the app was gone","GOT:[?" in snap("bash"),[l for l in snap("bash").split("\n") if "GOT" in l])
        ok("fish restarted while the app was gone, no wait","NESTED-OK" in snap("fish") and "waiting for 10 seconds" not in snap("fish"))
        ok("nvim on screen after crash+reattach","ghostty" in inv or "struct" in inv or "writeAll" in inv,len(inv))
        ok("shell history intact after :q",s3.startswith(s1["zsh"].rsplit("\n",1)[0]) and "AFTER-VIM" in s3,same(s1["zsh"],s3)[:8])
    print("--- when each tab learned its size (ms after relay start)")
    for k in P:
        t0=None
        for l in open(f"{T}/{k}/trace").read().split("\n")[:-1]:
            t,p,w,z=l.split(" "); 
            if w=="start": t0=float(t); print(f"  {k:7} start {z}",end="")
            else: print(f"  +{(float(t)-t0)*1000:.0f}ms {z}",end="")
            if w=="start": pass
        print()
finally:
    if app and app.poll() is None: app.kill()
    for k in P:
        p=pid(k)
        if p: os.kill(p,signal.SIGKILL)
    for k in P:
        e=f"{T}/{k}/err"
        if os.path.exists(e) and os.path.getsize(e): print("STDERR",k,open(e).read()[:600])
print(f"{time.time()-T0:.0f}s"); print("FAILED" if bad else "ALL PASS",bad); sys.exit(bool(bad))

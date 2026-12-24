# Which redraw nudge leaves the program's own screen unchanged? tmux's own grid is the referee where possible.
from probe import *
src=open(D+"/holder.c").read()
line=next(l for l in src.split("\n") if "if (h[1] & W) { size(" in l)
V={"rows-1":line,
   "cols-1":"      if (h[1] & W) { size(pty, r, co > 1 ? co - 1 : co + 1); usleep(60000); }",
   "rows+1":"      if (h[1] & W) { size(pty, r + 1, co); usleep(60000); }",
   "signal only":"      if (h[1] & W) { pid_t g = tcgetpgrp(pty); size(pty, r, co); if (g > 0) kill(-g, SIGWINCH); }"}
APPS={"codex":(["/bin/sh","-c","exec codex -s read-only"],7,[],"/Users/jinto/projects/codespark"),
      "tmux":(["/bin/sh","-c","exec tmux -L cs-spike -f /dev/null new -s x"],2,[b"seq 1 100\r"],D),
      "claude":([os.path.expanduser("~/.local/bin/claude")],8,[b"hello"],"/Users/jinto/projects/codespark"),
      "nvim":(["/opt/homebrew/bin/nvim","-n",D+"/holder.c"],3,[b"\x04"]*3,D)}
import probe
name=sys.argv[1]; cmd,boot,keys,cwd=APPS[name]
for v,l in V.items():
    tag=v.replace(" ","").replace("+","p").replace("-","m"); exe=f"{D}/h_{name}_{tag}"
    open(exe+".c","w").write(src.replace(line,l)); subprocess.check_call(["clang","-O2","-w","-o",exe,exe+".c"]); probe.H=exe
    globals()["H"]=exe
    if name=="tmux": subprocess.run(["tmux","-L","cs-spike","kill-server"],capture_output=True); time.sleep(.3)
    sock=probe.start(f"{name}_{tag}",cmd,1<<20,cwd); t=Term(sock,"a"); t.pump(boot)
    for k in keys: t.send(k); t.pump(.3)
    t.pump(1.5); a=screen(t.out)
    cap=lambda: subprocess.run(["tmux","-L","cs-spike","capture-pane","-p"],capture_output=True,text=True).stdout.split("\n") if name=="tmux" else None
    c0=cap(); t.kill()
    rs=[]
    for i in range(2):
        n=Term(sock,"a"); n.pump(2.5); b=screen(n.out); rs.append(sum(x!=y for x,y in zip(a,b))); n.kill()
    print(f"{name:7}{v:12} rows changed after attach 1,2: {rs}  bytes={len(n.out)} blank={sum(not x for x in b)}(was {sum(not x for x in a)})"+(f"  tmux grid same={cap()==c0} screen==grid={[x for x in b if x][:3]} vs {[x for x in c0 if x][:3]}" if name=="tmux" else ""),flush=True)
    os.kill(int(subprocess.check_output([exe,"pid",sock])),signal.SIGKILL)
if name=="tmux": subprocess.run(["tmux","-L","cs-spike","kill-server"],capture_output=True)

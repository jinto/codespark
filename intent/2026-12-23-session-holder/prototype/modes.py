from probe import *
APPS={"nvim":(["/opt/homebrew/bin/nvim","-n","-c","set mouse=a",D+"/holder.c"],4,[b"\x04"]*8+[b"\x15"]*8,D),
      "claude":([os.path.expanduser("~/.local/bin/claude")],12,[b"hello",b"\x7f"*5]*15,"/Users/jinto/projects/codespark"),
      "codex":(["/bin/sh","-c","exec codex -s read-only"],7,[b"hello",b"\x7f"*5]*4,"/Users/jinto/projects/codespark"),
      "tmux":(["/bin/sh","-c","exec tmux -L cs-spike -f /dev/null new -s x"],2,[b"seq 1 100\r"],D),
      "less":(["/usr/bin/less","-R",D+"/holder.c"],2,[b" ",b" ",b"b"],D),
      "top":(["/usr/bin/top","-s","60"],3,[],D),
      "shell":(["/bin/zsh","-f","-i"],1,[b"seq 1 3000\r",b"printf '\\e[31mred\\e[0m\\n'\r",b"echo half-typed"],D)}
for name in sys.argv[1:] or APPS:
    cmd,boot,keys,cwd=APPS[name]
    for tail,label in((1<<20,"tail 1MiB"),(4096,"tail 4KiB")):
        sock=start(name,["/bin/sh","-c","sleep .7; exec \"$@\"","x",*cmd],tail,cwd); pid=pidof(sock)
        t=Term(sock,""); t.pump(boot)
        for k in keys: t.send(k); t.pump(.12)
        t.pump(1); want=modes(t.out); ref=screen(t.out); t.kill()
        print(f"\n== {name} / {label}  bytes={len(t.out)}\n  original      {want}")
        for fl in("w","r","a"):
            n=Term(sock,fl,answer=False); n.pump(3)
            got=modes(n.out); miss=[k for k in want if got[k]!=want[k]]; sc=screen(n.out)
            diff=sum(a!=b for a,b in zip(ref,sc))
            print(f"  attach {fl:3} missing={miss}  rows differing={diff}/40  replayed-queries={len(n.replies)}  bytes={len(n.out)}")
            open(f"{D}/{name}-{tail}-{fl}.bin","wb").write(n.out); open(f"{D}/{name}-{tail}-{fl}.txt","w").write("\n".join(sc))
            n.kill()
        open(f"{D}/{name}-{tail}-orig.txt","w").write("\n".join(ref))
        print("  same pid, alive after 5 SIGKILLed clients:",pidof(sock)==pid and alive(pid))
        os.kill(pid,signal.SIGTERM); time.sleep(1.5)
        if alive(pid): os.kill(pid,signal.SIGKILL); time.sleep(.5)
        print("  holder gone with its program:",not os.path.exists(sock))

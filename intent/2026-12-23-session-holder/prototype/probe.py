import os, re, sys, time, signal, subprocess, pty, fcntl, termios, struct, select, pyte
D=os.path.dirname(os.path.abspath(__file__)); H=D+"/holder"
TI="/Users/jinto/projects/codespark/vendor/ghostty/zig-out/share/terminfo"
ENV={k:os.environ[k] for k in("HOME","USER","PATH","LANG","SHELL","TMPDIR") if k in os.environ}
ENV.update(TERM="xterm-ghostty",TERMINFO=TI,TERM_PROGRAM="ghostty",TERM_PROGRAM_VERSION="1.4.0",COLORTERM="truecolor",LANG="en_US.UTF-8")
Q=[(rb"\x1b\[\?u",b"\x1b[?0u"),(rb"\x1b\[0?c",b"\x1b[?62;22c"),(rb"\x1b\[>0?c",b"\x1b[>1;10;0c"),(rb"\x1b\[6n",b"\x1b[1;1R"),
   (rb"\x1b\[>0?q",b"\x1bP>|ghostty 1.4.0\x1b\\"),(rb"\x1b\]11;\?(?:\x07|\x1b\\)",b"\x1b]11;rgb:1111/1111/1111\x1b\\"),
   (rb"\x1b\]10;\?(?:\x07|\x1b\\)",b"\x1b]10;rgb:eeee/eeee/eeee\x1b\\"),(rb"\x1b\[\?2026\$p",b"\x1b[?2026;2$y")]
class Term:
    """The real `holder attach` on a real pty, answering queries the way Ghostty would."""
    def __init__(s,sock,flags,answer=True,rows=40,cols=120):
        s.out=b""; s.seen=0; s.answer=answer; s.replies=[]
        s.pid,s.fd=pty.fork()
        if s.pid==0:
            time.sleep(.1); os.execve(H,[H,"attach",sock,flags],ENV)
        fcntl.ioctl(s.fd,termios.TIOCSWINSZ,struct.pack("HHHH",rows,cols,0,0))
    def pump(s,sec):
        end=time.time()+sec
        while time.time()<end:
            r,_,_=select.select([s.fd],[],[],.05)
            if r:
                try: b=os.read(s.fd,65536)
                except OSError: return
                if not b: return
                s.out+=b
                new=s.out[s.seen:]
                hits=sorted((m.start(),a) for q,a in Q for m in re.finditer(q,new))
                ends=[m.end() for q,_ in Q for m in re.finditer(q,new)]
                if ends: s.seen+=max(ends)
                for _,a in hits:
                    s.replies.append(a)
                    if s.answer: os.write(s.fd,a)
    def send(s,b): os.write(s.fd,b)
    def kill(s): os.kill(s.pid,signal.SIGKILL); os.waitpid(s.pid,0); os.close(s.fd)
def modes(b):
    on={}
    for m in re.finditer(rb"\x1b\[\?([\d;]+)([hl])",b):
        for x in m[1].split(b";"): on[int(x)]=m[2]==b"h"
    k=0; st=[]
    for m in re.finditer(rb"\x1b\[([>=<])([\d;]*)u",b):
        if m[1]==b">": st.append(int(m[2] or 0))
        elif m[1]==b"<": st=st[:-int(m[2] or 1)]
        elif m[2]: st=st[:-1]+[int(m[2].split(b";")[0])]
    mk=[m[1].decode() for m in re.finditer(rb"\x1b\[>4;?(\d*)m",b)]
    r={n:on.get(n,False) for n in(1049,2004,1000,1002,1003,1006,1004,2031)}
    r["kitty"]=st[-1] if st else 0; r["mok"]=mk[-1] if mk else "-"
    return r
def screen(b,rows=40,cols=120):
    b=re.sub(rb"\x1b\[[<>=][\d;]*[a-zA-Z]|\x1b\[\?u|\x1b\[>q|\x1b\[[\d:;]*:[\d:;]*m|\x1b\[\?[\d;]*\$p|\x1bP.*?\x1b\\|\x1b_.*?\x1b\\",b"",b,flags=re.S)
    b=re.sub(rb"\x1b\](?:[^\x07\x1b])*(?:\x07|\x1b\\)",b"",b)
    b=re.sub(rb"\x1b\[\?(1049|1047)h",b"\x1b[2J\x1b[H",b)
    s=pyte.Screen(cols,rows); st=pyte.ByteStream(s); st.feed(b); return [l.rstrip() for l in s.display]
def pidof(sock): return int(subprocess.check_output([H,"pid",sock]))
def alive(p):
    try: os.kill(p,0); return True
    except ProcessLookupError: return False
def start(name,cmd,tail=1<<20,cwd=D):  # first attach replays, so the reference misses nothing
    sock=f"{D}/{name}.sock"; subprocess.check_call([H,"run",sock,*cmd],env={**ENV,"HOLD_TAIL":str(tail)},cwd=cwd); time.sleep(.2); return sock

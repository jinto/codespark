# Sets its modes ONCE, redraws on SIGWINCH only, and on SIGUSR1 asks the terminal what is really on.
import os,sys,tty,signal,select,time
tty.setraw(0); w=lambda b:os.write(1,b)
w(b"\x1b[?1049h\x1b[>11u\x1b[?1000h\x1b[?1006h\x1b[?2004h\x1b[?1004h")
draw=lambda *_:w(b"\x1b[2J\x1b[H"+f"TUI-ALIVE pid={os.getpid()} size={os.get_terminal_size()}".encode())
def ask(*_): w(b"\x1b[?u"+b"".join(b"\x1b[?%d$p"%m for m in(1049,1000,1006,2004,1004)))
signal.signal(signal.SIGWINCH,draw); signal.signal(signal.SIGUSR1,ask); draw()
while 1:
    try: b=os.read(0,4096)
    except InterruptedError: continue
    open("in.log","ab").write(repr((round(time.time()),b)).encode()+b"\n")

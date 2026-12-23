D=$(cd $(dirname $0); pwd); T=$D/live; APP=$D/../dd/Build/Products/Debug/CodeSpark.app; ST=$T/store.sqlite3
rm -rf $T; mkdir -p $T/tui $T/shell; T=$(cd $T; pwd -P)
printf '#!/bin/sh\nexec /usr/bin/python3 %s/tui.py\n' $D > $T/tui/prog; printf '#!/bin/sh\nexec /bin/zsh -f -i\n' > $T/shell/prog; chmod +x $T/*/prog
SRC=~/Library/Application\ Support/com.jinto.codespark.dev/store.sqlite3
sqlite3 -readonly "$SRC" .schema | sqlite3 $ST; V=$(sqlite3 -readonly "$SRC" 'select version from schema_version'); N=$(date +%s)
sqlite3 $ST "insert into schema_version values($V); insert into projects values('p','spike','',$N,$N,'$T','local');
insert into sessions select k,'p','local','local',k,'/bin/zsh','$T/'||k,'$T/'||k,'live',null,null,$N,$N,'$T' from (select 'tui' k union select 'shell');"
printf '#!/bin/sh\n[ -S tab.sock ] || %s/holder run tab.sock ./prog\nsleep .2\nexec %s/holder attach tab.sock a\n' $D $D > $T/tab; chmod +x $T/tab; CMD=$T/tab
launch(){ open -n -g --env CODESPARK_STORE_PATH=$ST --env "CODESPARK_HOLDER_CMD=$CMD" $APP; for i in $(seq 40); do P=$(pgrep -f "^$(cd $APP; pwd -P)/Contents/MacOS/CodeSpark|^$APP/Contents/MacOS/CodeSpark" | head -1); [ -n "$P" ] && [ $(pgrep -f "holder attach tab.sock" | wc -l) -ge 2 ] && break; sleep .25; done; sleep 2; }
pids(){ for t in tui shell; do (cd $T/$t; printf "$t=%s " $($D/holder pid tab.sock 2>&1)); done; echo; }
ask(){ : > $T/tui/in.log; kill -USR1 "$(cd $T/tui; $D/holder pid tab.sock)"; sleep .7; cat $T/tui/in.log; }
gone(){ for i in $(seq 40); do kill -0 $P 2>/dev/null || { echo "app $P gone"; return; }; sleep .25; done; echo "APP STILL RUNNING $P"; }
echo "== first launch"; launch; echo "app=$P"; pids; ask
(cd $T/shell; $D/holder type tab.sock $'x=KEPT; seq 1 200; printf \'\\e[31mred\\e[0m\\n\'\r'); sleep .5
echo "== crash (SIGKILL)"; kill -9 $P; gone; sleep 1; pids
(cd $T/shell; $D/holder type tab.sock $'echo while-app-was-dead $x\r')
: > $T/tui/in.log; launch; echo "relaunched app=$P"; pids; echo "typed into TUI by reattach:"; cat $T/tui/in.log; echo "modes:"; ask
echo "== normal quit"; osascript -e "with timeout of 5 seconds
tell application \"System Events\" to return 1
end timeout" >/dev/null 2>&1; /usr/bin/python3 - $P <<'PY' 2>/dev/null || osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($P).terminate" 
import sys; from AppKit import NSRunningApplication as R; R.runningApplicationWithProcessIdentifier_(int(sys.argv[1])).terminate()
PY
gone; sleep 1; pids
echo "== what libghostty had on screen at quit"; sqlite3 $ST "select s.title, n.cols||'x'||n.rows, cast(n.payload as text) from snapshots n join sessions s on s.id=n.session_id order by n.created_at desc limit 2" | cut -c1-6000 | tail -c 3000
echo; echo "== relaunch"; launch; echo "app=$P"; pids; ask; echo "$P" > $T/app.pid
echo "== coalition/parents"; for t in tui shell; do p=$(cd $T/$t; $D/holder pid tab.sock); ps -o pid,ppid,pgid,lstart,command -p $p; ps -o pid,ppid,command -p $(ps -o ppid= -p $p); done

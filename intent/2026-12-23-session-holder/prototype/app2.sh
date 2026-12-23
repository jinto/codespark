D=$(cd $(dirname $0); pwd); T=$D/live; APP=$D/../dd/Build/Products/Debug/CodeSpark.app; ST=$T/store.sqlite3
SRC=~/Library/Application\ Support/com.jinto.codespark.dev/store.sqlite3
printf '#!/bin/sh\n[ -S tab.sock ] || %s/holder run tab.sock ./prog\nsleep .2\nexec %s/holder attach tab.sock a\n' $D $D > $T/tab; chmod +x $T/tab; CMD=$T/tab
launch(){ open -n -g --env CODESPARK_STORE_PATH=$ST --env "CODESPARK_HOLDER_CMD=$CMD" $APP; for i in $(seq 40); do P=$(pgrep -f "^$(cd $APP; pwd -P)/Contents/MacOS/CodeSpark|^$APP/Contents/MacOS/CodeSpark" | head -1); [ -n "$P" ] && [ $(pgrep -f "holder attach tab.sock" | wc -l) -ge 2 ] && break; sleep .25; done; sleep 2; }
pids(){ for t in tui shell; do (cd $T/$t; printf "$t=%s " $($D/holder pid tab.sock 2>&1)); done; echo; }
ask(){ : > $T/tui/in.log; kill -USR1 "$(cd $T/tui; $D/holder pid tab.sock)"; sleep .7; cat $T/tui/in.log; }
gone(){ for i in $(seq 40); do kill -0 $P 2>/dev/null || { echo "app $P gone"; return; }; sleep .25; done; echo "APP STILL RUNNING $P"; }
T=$(cd $T; pwd -P); CMD=$T/tab; ST=$T/store.sqlite3; P=$(cat $T/app.pid)
snap(){ sqlite3 $ST "select cast(n.payload as text) from snapshots n join sessions s on s.id=n.session_id where s.title='$1' order by n.created_at desc limit 1"; }
quit(){ osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($P).terminate" >/dev/null; gone; }
echo "== before"; pids
echo "== SIGKILL app"; kill -9 $P; gone; pids; : > $T/tui/in.log; launch; echo "app=$P"; pids; echo "stdin the TUI got from reattach: [$(cat $T/tui/in.log)]"; ask
echo "== app replaced on disk (update)"; quit
cp -R $APP $D/../updated.app.tmp; mkdir -p $D/../new; mv $D/../updated.app.tmp $D/../new/CodeSpark.app; mv $APP $APP.old; APP=$(cd $D/../new; pwd -P)/CodeSpark.app
: > $T/tui/in.log; launch; echo "app=$P $(ps -o command= -p $P)"; pids; echo "stdin from reattach: [$(cat $T/tui/in.log)]"; ask
echo "== real claude inside the app"; (cd $T/shell; $D/holder type tab.sock $'cd /Users/jinto/projects/codespark && env -u CLAUDECODE claude\r'); sleep 9
sh=$(cd $T/shell; $D/holder pid tab.sock); c=$(pgrep -P $sh | head -1); echo "claude pid=$c"
(cd $T/shell; $D/holder type tab.sock 'typed before quit'); sleep 1; quit; launch; sleep 1; echo "claude alive after relaunch: $(ps -o pid=,command= -p $c)"
(cd $T/shell; $D/holder type tab.sock ' + after'); sleep 1; quit; echo "-- libghostty's screen after reattach:"; snap shell | grep -v '^ *$' | tail -14
echo "== cleanup"; for t in tui shell; do p=$(cd $T/$t; $D/holder pid tab.sock); kill $c 2>/dev/null; kill -HUP $p; done; sleep 2; for t in tui shell; do [ -S $T/$t/tab.sock ] && echo "$t holder still up" || echo "$t holder gone"; done

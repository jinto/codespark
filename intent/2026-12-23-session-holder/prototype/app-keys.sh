D=$(cd $(dirname $0); pwd); T=$D/live; APP=$D/../dd/Build/Products/Debug/CodeSpark.app; ST=$T/store.sqlite3
rm -rf $T; mkdir -p $T/tui $T/shell; T=$(cd $T; pwd -P)
printf '#!/bin/sh\nexec /usr/bin/python3 %s/tui2.py\n' $D > $T/tui/prog; printf '#!/bin/sh\nexec /bin/zsh -f -i\n' > $T/shell/prog; chmod +x $T/*/prog
SRC=~/Library/Application\ Support/com.jinto.codespark.dev/store.sqlite3
sqlite3 -readonly "$SRC" .schema | sqlite3 $ST; V=$(sqlite3 -readonly "$SRC" 'select version from schema_version'); N=$(date +%s)
sqlite3 $ST "insert into schema_version values($V); insert into projects values('p','spike','',$N,$N,'$T','local');
insert into sessions select k,'p','local','local',k,'/bin/zsh','$T/'||k,'$T/'||k,'live',null,null,$N,$N,'$T' from (select 'tui' k);"
printf '#!/bin/sh\n[ -S tab.sock ] || %s/holder run tab.sock ./prog\nsleep .2\nexec %s/holder attach tab.sock a\n' $D $D > $T/tab; chmod +x $T/tab; CMD=$T/tab
launch(){ open -n --env CODESPARK_SPIKE_EVENTS=1 --env CODESPARK_STORE_PATH=$ST --env "CODESPARK_HOLDER_CMD=$CMD" $APP; for i in $(seq 40); do P=$(pgrep -f "^$(cd $APP; pwd -P)/Contents/MacOS/CodeSpark|^$APP/Contents/MacOS/CodeSpark" | head -1); [ -n "$P" ] && [ $(pgrep -f "holder attach tab.sock" | wc -l) -ge 1 ] && break; sleep .25; done; sleep 2; }
pids(){ for t in tui shell; do (cd $T/$t; printf "$t=%s " $($D/holder pid tab.sock 2>&1)); done; echo; }
ask(){ : > $T/tui/in.log; kill -USR1 "$(cd $T/tui; $D/holder pid tab.sock)"; sleep .7; cat $T/tui/in.log; }
gone(){ for i in $(seq 40); do kill -0 $P 2>/dev/null || { echo "app $P gone"; return; }; sleep .25; done; echo "APP STILL RUNNING $P"; }
printf '#!/bin/sh\nexport GHOSTTY_RESOURCES_DIR=/private/tmp/claude-501/s/121547935080/scratchpad/holder/../dd/Build/Products/Debug/CodeSpark.app/Contents/Resources/ghostty ZDOTDIR=/private/tmp/claude-501/s/121547935080/scratchpad/holder/../dd/Build/Products/Debug/CodeSpark.app/Contents/Resources/ghostty/shell-integration/zsh GHOSTTY_SHELL_FEATURES=title\nexec /bin/zsh -l\n' > $T/shell/prog
say(){ (cd $T/shell; $D/holder type tab.sock "$1"); }
snap(){ sqlite3 $ST "select cast(n.payload as text) from snapshots n join sessions s on s.id=n.session_id where s.title='$1' order by n.created_at desc limit 1"; }
cwd(){ sqlite3 $ST "select state,last_cwd from sessions where title='shell' order by created_at desc, rowid desc limit 1"; }
printf '#!/bin/sh\nS=$PWD/tab.sock; [ -S "$S" ] || case "$PWD" in */tui) ;; */shell) ;; *) S=$PWD/../shell/tab.sock;; esac\n[ -S "$S" ] || %s/holder run "$S" ./prog\nsleep .2\nexec %s/holder attach "$S" a\n' $D $D > $T/tab
F=$(osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier")
run(){ : > $T/tui/in.log; launch; sleep 3; /usr/bin/python3 - $T/tui/in.log <<'PY' | tee $T/$1
import ast,sys
print(repr(b"".join(ast.literal_eval(l)[1] for l in open(sys.argv[1])).replace(b"\x1b[I",b"").replace(b"\x1b[O",b"").decode("utf8","replace")))
PY
}
echo "== fresh"; run a; pid0=$(cd $T/tui; $D/holder pid tab.sock); kill -9 $P; gone
echo "== after crash + reattach"; run b; pid1=$(cd $T/tui; $D/holder pid tab.sock); echo "program pid $pid0 -> $pid1"
[ $(wc -c < $T/a) -gt 40 ] && cmp $T/a $T/b && echo "IDENTICAL, $(wc -c < $T/a) bytes"
kill -9 $pid1; kill -9 $P; osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($F).activateWithOptions(2)" >/dev/null

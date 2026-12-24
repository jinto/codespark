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
printf '#!/bin/sh\nexport GHOSTTY_RESOURCES_DIR=/private/tmp/claude-501/s/121547935080/scratchpad/holder/../dd/Build/Products/Debug/CodeSpark.app/Contents/Resources/ghostty ZDOTDIR=/private/tmp/claude-501/s/121547935080/scratchpad/holder/../dd/Build/Products/Debug/CodeSpark.app/Contents/Resources/ghostty/shell-integration/zsh GHOSTTY_SHELL_FEATURES=title\nexec /bin/zsh -l\n' > $T/shell/prog
say(){ (cd $T/shell; $D/holder type tab.sock "$1"); }
snap(){ sqlite3 $ST "select cast(n.payload as text) from snapshots n join sessions s on s.id=n.session_id where s.title='$1' order by n.created_at desc limit 1"; }
cwd(){ sqlite3 $ST "select state,last_cwd from sessions where title='shell' order by created_at desc, rowid desc limit 1"; }
printf '#!/bin/sh\nS=$PWD/tab.sock; [ -S "$S" ] || case "$PWD" in */tui) ;; */shell) ;; *) S=$PWD/../shell/tab.sock;; esac\n[ -S "$S" ] || %s/holder run "$S" ./prog\nsleep .2\nexec %s/holder attach "$S" a\n' $D $D > $T/tab
launch; pids; sleep 1; echo "cwd before: $(cwd)"; mkdir -p "$T/한글 dir"; say $'cd "'"$T"$'/한글 dir"\r'; sleep 1.5; echo "cwd after cd: $(cwd)"
say $'echo BEFORE-VIM; seq 1 30\r'; sleep .5; say $'nvim -n '$D$'/holder.c\r'; sleep 2; for i in $(seq 60); do say $'\004'; say $'\025'; done; sleep 1
echo "== crash inside nvim"; kill -9 $P; gone; launch; pids; echo "cwd after relaunch: $(cwd)"; sleep .5; say $':q\r'; sleep 1; say $'echo AFTER-VIM\r'; sleep .7
osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($P).terminate" >/dev/null; gone
echo "== screen after :q"; snap shell | grep -v '^ *$' | cut -c1-110 | tail -46
for t in tui shell; do kill -9 $(cd $T/$t; $D/holder pid tab.sock); done

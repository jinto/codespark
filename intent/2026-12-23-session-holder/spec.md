# Spec: session holder

- Intent: intent.md (approved 2026-12-25)
- Status: approved (2026-12-25, rev 3)

## 1. 추가 실측 (2026-12-25)
intent 이후 확인한 것만 적는다. 코드는 `prototype/`.

- **모드 복원**: nvim, claude, codex 0.180.0, less, zsh에서 빠진 모드 0. 기준은 프로그램보다 먼저 붙은 터미널이 받은 전체 바이트다. codex는 다시 붙은 뒤 빈 줄 하나가 줄어 아래가 한 줄 밀린 적이 있다. codex의 재배치이고 내용은 같다.
- **Ghostty의 터미널 라이브러리로 상태 옮기기**(`prototype/vt.c`): `libghostty-vt`에 출력을 먹이고 상태를 VT로 내보내 새 터미널에 넣었다. 리뷰가 찾은 함정(제목 속에 숨은 질의, `ESC Z`, OSC 21·52, 1049h 뒤 47l, 1002h 뒤 1000l, 악의적인 kitty pop, 다시 그리지 않는 alt 화면, RIS, origin 모드)과 nvim·claude·codex·less·top·셸의 실제 출력, 모두 19가지에서 원본과 복원본이 같았다. 복원 바이트가 유발한 답은 0이다(원래 바이트는 답을 유발했다). 20MB 해석에 약 33ms, 10MB 한도에서 메모리 +9MB, 831KB 복원 바이트를 만드는 데 5ms.
- **(rev 3에서 쓰지 않음) 다시 그리게 하는 방법**: 행을 하나 줄였다 되돌리기가 넷 중 유일하게 모두 안전했다. SIGWINCH만 보내면 claude와 codex가 다시 그리지 않는다. 열을 바꾸거나 행을 늘리면 tmux 화면이 어긋난다.
- **셸 스크롤백**: 진짜 앱에서 `seq` → nvim → 앱 강제 종료 → 재실행 → `:q`. nvim을 열기 전 화면이 그대로 있었다. alt screen 동안의 출력을 보관하지 않기 때문이다(§2).
- **cwd 추적**: holder가 띄운 zsh에 Ghostty integration 환경을 넣으면 OSC 7이 `last_cwd`까지 도달한다. 공백과 한글이 든 경로로 확인했다.
- **권한 주체(TCC)**: `responsibility_get_pid_responsible_for_pid`로 쟀다.

| holder를 띄운 방법 | 앱이 살아 있을 때 | 앱이 죽은 뒤 | 재실행 뒤 |
|---|---|---|---|
| 그냥 fork | CodeSpark | 셸 자신 | 셸 자신 |
| disclaim 후 다시 fork | 셸 자신 | 셸 자신 | 셸 자신 |
| **disclaim한 프로세스가 그대로 holder** | **holder** | **holder** | **holder** |

- **입력**: 실험용 앱이 자기 창에 같은 NSEvent를 앱 강제 종료 전과 재접속 뒤에 넣었고, 프로그램이 받은 173바이트가 완전히 같았다(kitty 플래그 11). Shift+Enter, Shift만 누름·뗌, Ctrl+C, 방향키, Shift+Tab, `insertText`로 넣은 한글(bracketed paste로 도착). 마우스는 뗌만 잡혔고 누름과 휠은 양쪽 다 기록되지 않아 확인하지 못했다.
- **확인하지 못한 것**: 손으로 치는 키보드와 한글 입력기, 마우스 누름과 휠. 로그아웃 뒤의 생존(확인하려면 이 기계에서 로그아웃해야 한다). 실제 권한 창에 뜨는 이름. bash와 fish의 integration.

## 2. holder
로컬 탭 하나에 프로세스 하나. 실행 파일은 하나다.

- `open <id> -- <셸 argv>`: 표면이 실행하는 중계. 소켓에 붙고, 없으면 holder를 띄운 뒤 붙는다.
- `hold`: holder 본체. `open`만 부른다.
- `open --attach-only <id>`: 있는 holder에만 붙고 새로 띄우지 않는다. 시작할 때 살아 있던 탭을 다시 붙일 때 쓴다. 그 사이 holder가 죽었으면 빈 셸이 열리는 대신 화면 재생 복원으로 간다.

중계는 자기 경로를 `argv[0]`이 아니라 `_NSGetExecutablePath`로 찾는다(`exec -l`이 `argv[0]` 앞에 `-`를 붙인다). `TERMINFO`와 `GHOSTTY_RESOURCES_DIR`은 앱 번들을 가리킨 채 넘어오므로 사본 경로로 바꿔서 holder에 준다.

**id 하나에 holder 하나**: holder는 `<id>.lock`을 `flock`으로 평생 쥔다. 살아 있는지는 소켓 파일이 아니라 이 잠금으로 판정한다. 잠금을 얻은 쪽만 남은 소켓을 지우고 새로 연다. 시제품은 확인·삭제·bind 사이에 틈이 있어, 동시에 둘이 뜨면 먼저 뜬 셸이 소켓 없이 남는다.

**상태는 Ghostty가 기억한다.** holder는 pty 출력을 붙은 앱에 넘기면서 `libghostty-vt` 터미널 하나에도 먹인다. 해석기를 직접 만들지 않는다.
- 시제품의 손으로 짠 모드 추적과 재생 필터는 버린다. 두 리뷰가 구멍을 여섯 개 찾았고, 전부 "Ghostty와 다르게 읽는다"는 한 가지 병이다. 표시하는 쪽과 같은 해석기를 쓰면 생기지 않는다.
- 스크롤백 한도는 앱의 표면과 같은 10MB로 한다. 더 오래된 것은 버리고 종료 스냅샷과 잇지 않는다.
- 라이브러리는 `scripts/build-ghostty.sh`가 이미 만드는 `libghostty-vt.a`를 정적으로 링크한다. holder 실행 파일은 약 2.7MB다.
- holder의 Ghostty 버전이 앱보다 낡아도 된다. 둘 사이에 오가는 것은 스냅샷 형식이 아니라 보통의 VT 바이트다.

**다시 붙기**
1. alt screen이면 상태를 복사해 복사본에서 alt screen을 빠져나온 뒤, 숨은 셸 화면과 스크롤백을 먼저 보낸다. formatter는 활성 화면만 내보내기 때문이다.
2. 활성 화면을 모드, 커서, 스타일, 제목, cwd와 함께 보낸다. 동기화 출력(2026)은 새 화면을 얼리므로 뺀다.
3. 그다음부터 실시간 출력을 넘긴다. 받다 만 escape 시퀀스는 라이브러리의 continuation API로 이어 보낸다.

프로그램에게 다시 그리라고 시키지 않는다. 화면을 그대로 옮기므로 필요 없고, 크기가 정말 달라졌을 때만 보통의 SIGWINCH가 간다. kitty 스택은 맨 위 값만 옮긴다. 한 프로그램이 여러 단계를 쌓아 둔 경우 아래 단계는 잃는다.

표면은 800×600으로 태어난 뒤 실제 크기를 받는다. 중계는 **실제 크기를 받은 뒤** 붙는다. 이 시점을 어떻게 아는지는 plan의 첫 단계에서 실측으로 정한다.

**프로토콜**
- 첫 바이트가 버전이다. 앱이 모르는 버전이면 셸을 건드리지 않고 "이 세션은 다른 버전의 CodeSpark가 연 것"이라고 탭에 말한다.
- **화면 연결**(중계): 붙기, 입력, 크기. 하나만 붙고 나중 것이 이긴다.
- **제어 연결**(앱): 셸 pid, 끝내기, 그리고 holder가 보내는 `ready`·`exited`. 앱은 셸이 끝났는지를 추측하지 않고 이 말을 듣는다. 셸이 앱의 연결보다 먼저 끝나면 holder가 5초 기다렸다가 결과를 전하고 끝난다.
- 입력은 큐에 넣는다. 시제품은 pty에 막히면서 쓰므로, 읽지 않는 프로그램에 큰 붙여넣기를 하면 holder 전체가 멈춘다.
- 클라이언트가 붙어 있는데 읽지 않으면 pty 읽기를 멈춘다. 보통 터미널과 같은 배압이다. 붙은 클라이언트가 없으면 계속 읽어 셸이 막히지 않게 한다.

**끝**: **셸 프로세스가 끝나면** holder도 끝나고 소켓을 지운다. 시제품은 pty의 EOF를 기다려서, 백그라운드 작업이 tty를 쥐고 있으면 `exit`해도 탭이 남는다. 끝내기 요청을 받으면 pty를 닫아 SIGHUP을 보낸다. 지금 탭을 닫을 때와 같다.

**언어는 C.** 프로세스 API와 `libghostty-vt`가 모두 C이고 시제품이 출발점이 된다.

## 3. 어디에 두나
- 앱 번들 안의 `CodeSpark Sessions.app`(LSUIElement)에 holder, terminfo, shell integration을 넣고 함께 서명·공증한다. holder가 그 번들의 `CFBundleExecutable`이다(그래야 권한 창에 번들 이름이 나온다). 스크립트로 복사하지 않고 별도 타깃으로 만들어 embed & sign 한다. `project.yml`과 pbxproj를 함께 고친다.
- 앱은 쓰기 전에 이것을 `~/Library/Application Support/<bundle id>/holder/<내용 해시>/`로 복사한다. 임시 이름으로 복사한 뒤 `rename`한다. 도는 서명된 실행 파일을 그 자리에서 덮으면 커널이 그 프로세스를 죽인다. holder와 셸은 이 사본만 본다. 앱 번들을 갈아 끼워도 도는 셸의 `TERMINFO`가 남는다.
- 옛 사본은 지우지 않는다. 몇 MB이고, 잘못 지우면 도는 셸이 망가진다. 쌓여서 문제가 되면 그때 넣는다.
- 소켓은 `~/.local/state/codespark/<스토어 경로의 짧은 해시>/<session id>`, 디렉터리 0700. Application Support 아래는 unix 소켓 경로 한도(104바이트)를 넘기 쉽다. `$TMPDIR`은 시스템이 청소한다. 그래도 한도를 넘으면 그 탭은 지금 방식으로 연다.
- **스토어 하나에 앱 하나.** 앱은 스토어를 열기 **전에** 스토어 옆의 잠금을 `flock`으로 쥔다. 못 쥐면 "이미 실행 중"이라고 말하고 먼저 뜬 앱을 앞으로 가져온 뒤 끝난다. holder만 막는 것으로는 부족하다. 두 번째 앱이 시작하며 첫 번째 앱의 `live` 행을 전부 `interrupted`로 바꾸고 소비하면, 셸은 살아 있는데 행이 없어진다. 해시는 심링크를 푼 스토어 경로로 만든다.
- 앱은 실행마다 한 번, 사본의 서명이 온전하고 cdhash가 번들 안의 것과 같은지 확인한다. 아니면 새로 복사한다.

## 4. 권한
- `open`이 `posix_spawn`에 `POSIX_SPAWN_SETSID`와 `responsibility_spawnattrs_setdisclaim`을 주어 holder를 띄운다. **그 뒤 holder는 fork로 자신을 바꾸지 않는다.** disclaim한 pid가 사라지면 권한 주체가 셸로 떨어진다.
- `setdisclaim`은 비공개 API다. `dlsym`으로 찾고, 없으면 그 탭은 지금 방식으로 연다. 그냥 띄우면 도는 중에 권한 주체가 바뀐다.
- **대가**: macOS가 보는 권한 주체가 CodeSpark에서 CodeSpark Sessions로 바뀐다. 사용자는 파일 접근 같은 권한을 **한 번 더** 허용해야 하고, 전체 디스크 접근을 줬다면 다시 줘야 한다. disclaim하지 않으면 재시작할 때마다 주체가 바뀌므로 이쪽이 낫다.
- **알고 받아들이는 위험**: 같은 사용자로 도는 다른 프로세스는 소켓에 붙어 셸에 입력할 수 있다. 그 셸이 전체 디스크 접근을 가졌다면 그 권한을 빌리는 셈이다. 소켓 디렉터리 0700과 `getpeereid`로 다른 사용자는 막지만 같은 사용자는 막지 못한다. 서명을 검사해도 우리 중계를 대신 실행하면 그만이다. tmux와 herdr도 같은 모델로 안다. 그래서 전체 디스크 접근을 권하지 않는다.

## 5. 앱
**탭 열기**: 로컬이고 명령이 없는 탭 중에 **그 id의 holder가 살아 있거나 설정이 켜져 있으면**, `GhosttyTerminalHost.attach`가 `open` 중계를 `command`로 준다.
- `command`는 앞에 `exec -l`이 붙으므로 단일 명령이어야 한다. 경로는 따옴표로 감싼다.
- 셸은 passwd의 로그인 셸을 login shell로 띄운다. zsh는 `ZDOTDIR`, fish는 `XDG_DATA_DIRS`로 integration을 넣고, bash는 지금의 `PROMPT_COMMAND`를 쓴다.

**앱 시작**: 새 복원 경로를 만들지 않는다.
- `reconcileInterruptedSessions`에 "holder가 살아 있는 세션 id 목록"을 넘긴다. 그 행은 `live`로 남는다.
- 그러면 기존 `attachLiveSessions()`가 `command: nil`로 붙이고, 위의 탭 열기 규칙이 살아 있는 holder에 연결한다. 세션 id가 그대로라 탭 순서와 이름도 유지된다.
- 나머지 행은 지금처럼 `interrupted`가 되어 화면 재생으로 복원된다.
- `liveSessions.isEmpty` 조건 셋을 함께 푼다: `restoreInterruptedTabs`, `selectProject`의 제안, `MainContentView`의 Restore 버튼. 한 프로젝트에 산 탭과 죽은 탭이 섞일 수 있고, 지금 조건이면 죽은 쪽이 복원되지 않는다.
- 다시 붙이는 데 실패한 `live` 행은 `interrupted`를 거치지 않고 바로 화면 재생으로 복원한다(plan E).

**셸 pid**: `shellPID`는 소켓으로 물은 값을 쓴다. 앱의 자식 목록으로는 중계만 보인다.

**중계가 끝났을 때**: `command`가 있으면 `wait-after-command`가 켜져 "Press any key"에서 멈춘다. `GHOSTTY_ACTION_SHOW_CHILD_EXITED`를 받아 셋으로 가른다. 종료 코드는 macOS에서 믿을 수 없으므로 제어 연결이 들은 말로 정한다.
- **`exited`를 들었다** → 셸이 끝났다. 탭을 닫는다.
- **holder가 살아 있다** → 중계만 죽었다. 같은 세션 id로 표면을 새로 만들어 붙인다. 같은 표면은 `child_exited`가 켜져 있어 다음 키 입력에 닫힌다. SwiftUI는 id가 같으면 옛 뷰를 계속 쓰므로, 표면의 세대 번호를 발행해 뷰의 정체성에 넣고 옛 세대의 콜백은 버린다. 세 번 연속 실패하면 멈추고 탭에 말한다.
- **`ready`를 들은 적이 없다** → 띄우지 못했다. 같은 세션 id로 지금 방식의 탭을 연다.

`handleSurfaceClose`도 holder가 살아 있으면 행을 `closed`로 만들지 않는다. ssh와 명령 탭은 지금 그대로다.

**끄기와 닫기**
- 탭 닫기: 끝내기를 보낸다. **표면이 없는 탭도** 마찬가지다. `closeSession`은 지금 host가 없으면 아무것도 안 해서, 한 번도 열지 않은 프로젝트를 지우면 셸이 남는다.
- 프로젝트 삭제: 닫을 탭을 화면 상태가 아니라 **스토어에서 프로젝트 id로** 읽는다. 지금은 프로젝트를 바꾸는 중에 지우면 `selection.id`는 새 프로젝트이고 `liveSessions`는 옛 프로젝트라, 남의 셸을 끝낸다.
- Quit: 아무것도 보내지 않는다.
- **Quit and End All Sessions**: 모든 holder에 끝내기를 보내고 종료한다. 실행 중인 것이 있으면 확인한다.

**주인 없는 holder**: 스토어에 살아 있는 행이 없는 소켓. 시작할 때 "연결되지 않은 세션 N개"로 알리고 끝내기를 준다. 열기는 두지 않는다. 넣을 프로젝트를 말해 줄 행이 없다. 자동으로 죽이지 않는다.

**설정**: "앱을 꺼도 셸 유지", 기본 꺼짐. 끄더라도 이미 도는 holder 탭은 그대로 다시 붙는다.

## 6. 실패했을 때
| 상황 | 동작 |
|---|---|
| holder를 못 띄움, 경로가 너무 김 | 지금 방식의 탭으로 연다 |
| 소켓 파일만 남고 holder는 없음 | 화면 재생으로 복원. 소켓은 다음 holder가 잠금을 쥐고 지운다 |
| holder가 죽음 | 셸도 죽는다. 지금의 "프로세스 종료"와 같다 |
| 재부팅, 로그아웃 | 셸이 죽는다고 본다. 화면 재생으로 복원 |

## 7. 테스트
- **상태 복원**: `prototype/vt.c`의 19가지를 옮긴다. 원본과 복원본이 같고, 복원 바이트가 답을 유발하지 않으며, 대조군은 유발한다. 받다 만 시퀀스에서 끊긴 경우를 더한다.
- **holder** (진짜 pty): 클라이언트를 SIGKILL해도 셸 pid 유지, 셸이 끝나면 `exited`가 오고 소켓이 사라짐, 즉시 끝나는 셸, 백그라운드 작업이 남은 채 `exit`, 같은 id로 동시에 두 번 열기, 큰 붙여넣기와 읽지 않는 클라이언트에 멈추지 않음, 다른 버전 거절, 소켓 권한.
- **스토어**: 살아 있는 id의 행은 `live`로 남고 나머지만 `interrupted`가 된다.
- **앱**: 산 탭과 죽은 탭이 섞인 프로젝트, 탭 닫기는 끝내고 종료는 남김, 표면 없는 탭 닫기, 중계만 죽었을 때 행이 닫히지 않음, 같은 스토어의 두 번째 앱은 행을 건드리지 않고 끝남, 프로젝트를 바꾸는 중의 삭제, ssh 탭은 바뀌지 않음, 설정이 꺼지면 지금과 같음.
- **번들**: `CodeSpark Sessions.app`의 실행 파일, terminfo, integration이 있고 서명이 유효함.
- **E2E**: `prototype/app.sh`를 옮긴다. 화면이 잠겨 있어도 돈다.
- **수동(잠금 해제 필요)**: 다시 붙은 claude에서 Shift+Enter, 여러 줄 붙여넣기, 마우스, 한글. CLAUDE.md의 kitty 바이트 오라클. 권한 창의 이름.

## 8. 하지 않는 것
ssh 탭, 여러 클라이언트, 앱이 꺼진 동안의 알림, 탭 유실 버그 3건(별도 작업). 단 `liveSessions.isEmpty` 조건은 여기서 푼다.

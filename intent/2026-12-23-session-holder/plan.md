# Plan: session holder

- Spec: spec.md (approved 2026-12-25, rev 3)
- Status: approved (2026-12-25, rev 2)

커밋 순서: 0(길 내기, 커밋 없음) → A(스토어 잠금) → B(holder) → C(번들) → D(스토어) → E(앱 연결) → F(설정·메뉴) → G(검증·문서). 설정이 꺼진 채 들어가므로 중간에 릴리스해도 탭의 동작은 바뀌지 않는다. A만 예외다: 같은 스토어로 두 번째 앱을 띄울 수 없게 된다.

- 각 단계는 실패하는 테스트부터 쓴다. "유닛"은 pre-commit이 도는 집합이다(`CodeSparkUITests`, `SSHIntegrationTests` 제외).
- **시험은 진짜 세션을 건드리지 않는다.** 사본 폴더, 소켓 폴더, 스토어 경로는 모두 주입받고 시험은 임시 폴더만 쓴다. 테스트 호스트는 개발판과 bundle id가 같다. 끝낼 프로세스는 자기가 띄우며 적어 둔 pid로만 찾는다(`pgrep` 금지).
- 새 Swift 파일은 `project.yml`과 pbxproj 양쪽에 있어야 한다.
- 시작 전에 v1.6.4의 미커밋 변경(`project.yml`, pbxproj, `release.yml`)을 먼저 커밋한다. C가 같은 파일을 고친다.

## 0. 길 내기 (버리는 코드)
spec이 따로 떼어 확인한 것을 실제 앱에서 본다. 여기서 막히면 spec으로 돌아간다.
- [x] 시제품 holder의 보관·모드 추적을 `vt.c`의 `paint`로 바꿔 실험용 앱에 붙였다(`prototype/e2e0.py`, 다르면 실패로 끝난다). zsh·claude·bash·fish 네 탭과 키 입력 비교가 모두 통과했다(2026-12-25).
  - 여기서 찾아 고친 것: 접힌 줄이 진짜 줄바꿈이 됨, 붙을 때마다 "Last login" 줄, 화면이 붙기 전의 질의에 답이 없어 fish가 10초 멈춤. spec §2에 적었다.
- [x] 표면이 실제 크기를 받는 시점: 배경 탭까지 전부 중계가 시작할 때 이미 실제 크기(116x36)였고 뒤따르는 변화도 없었다. → 중계는 바로 붙는다.
- [x] bash 3.2와 fish에서 OSC 7이 온다(한글·공백 경로).

## A. 스토어 하나에 앱 하나
- [x] 빨강: 같은 스토어의 잠금을 두 번 잡으면 두 번째가 실패한다, 심링크를 거친 경로도 같은 잠금이다, 쥔 프로세스가 죽으면 풀린다, **진 쪽은 SQLite 파일을 열지 않는다**.
- [x] `<store>.lock`에 `flock(LOCK_EX|LOCK_NB)`, `O_CLOEXEC`. **`ProjectCoreClient.live` 안에서 `project_service_new`보다 먼저** 쥔다. `initializeAndLoad`는 늦다. `CodeSparkApp`이 만들어질 때 이미 스토어를 열고 마이그레이션한다.
- [x] 유닛 테스트 호스트도 지금 진짜 스토어를 연다. 임시 스토어를 쓰게 한다.
- [x] 못 쥐면 알리고, 먼저 뜬 앱을 앞으로 가져오고, 끝낸다.
  → verify: 빌드한 앱을 스토어 사본으로 두 번 띄운다. 두 번째가 끝나고 사본의 바이트가 그대로다.

## B. holder (`apps/macos/SessionHolder/`, C)
- [x] `state.c`: `libghostty-vt`에 먹이기, `paint`, continuation(먹이기 전에 켜야 하고, 한도를 넘어도 holder는 죽지 않는다). 제목은 formatter가 내보내지 않으므로 제어 문자를 지워 따로 보낸다.
  - 테스트: `vt.c`의 경우 전부와 실제 프로그램 출력을 고정 파일로 둔다. 상태가 같은지와 **답이 0인지를 각각 단언**하고, 제목과 받다 만 시퀀스를 더한다.
- [x] `holder.c`: `open`, `open --attach-only`, `hold`. `<id>.lock`, 화면 연결과 제어 연결, 입력 큐, 배압, 첫 붙기 뒤에 셸 시작, 화면이 없을 때의 질의에 답하기.
  - 셸이 끝나면 **`exited`를 제어 연결에 먼저 쓰고 나서** 화면 연결을 닫는다.
  - `setdisclaim`은 `dlsym`으로 찾고 반환값을 본다. 상대의 uid를 확인한다. 소켓을 만들 때만 umask를 바꾸고 셸에는 원래 값을 준다(시제품은 077을 물려줘 사용자가 만드는 모든 파일의 권한이 바뀐다).
- [x] 시험용 클라이언트(붙기, 입력, pid)를 테스트 폴더에 둔다. 제품 바이너리에는 넣지 않는다.
- [x] `test.sh`: `clang -Wall -Wextra -Werror -fsanitize=address,undefined`. `.a`를 경로로 직접 링크한다(옆에 dylib이 있다). pre-commit에 넣고, release.yml에서는 "Build GhosttyKit" **뒤에** 둔다.
  → verify: spec §7의 holder 항목 전부가 새니타이저를 켠 채 초록. 같은 id를 동시에 20번 열어도 holder는 하나다. 20MB를 쏟아도 셸이 멈추지 않는다.
  → 결과(2026-12-25): 상태 검사(21가지 + 스트림을 바이트마다 자른 경우 + 실제 출력 5개)와 프로세스 검사 17개가 약 6초에 돈다. 일부러 망가뜨린 14가지 중 동작이 달라지는 것은 전부 잡았다.
  - 옮기지 않는 것: 프로그램이 `ESC 7`로 저장한 커서.
  - 잠금은 `flock`이 아니라 `fcntl`이다. 쥐지 않고도 누가 쥐고 있는지 물을 수 있어, 확인이 막 뜨는 holder를 방해하지 않는다.
  - `exited`를 들은 제어 연결이 없으면 화면 연결을 최대 5초 열어 둔다. 앱이 늦게 물어도 이유를 듣는다.

## C. 번들과 사본
- [x] `CodeSpark Sessions` 타깃을 `project.yml`과 pbxproj에 넣고 embed & sign 한다. terminfo와 shell integration을 그 안에 넣는다.
- [x] `SessionHelper`: 내용 해시로 사본을 만들고(임시 이름 → `rename`) 실행 파일 경로를 준다. 사본의 서명이 유효하고 **cdhash가 번들 안의 것과 같은지** 본다. 팀 이름으로 보면 ad-hoc 서명인 Debug에서 기능이 조용히 꺼진다. 실패하면 nil이고 탭은 지금 방식으로 열린다.
- [x] 테스트: 번들 내용, 두 번 만들어도 같음, 망가진 사본은 **다른 이름으로** 새로 만듦(도는 실행 파일을 덮지 않는다), 소켓 경로가 104바이트를 넘으면 nil.
  → verify: Debug에서 **nil이 아니다**. Release는 `codesign --verify --deep --strict`와 팀 확인.
  → 결과(2026-12-25): 별도 Xcode 타깃 대신 **빌드 단계 스크립트**(`SessionHolder/bundle.sh`)로 만들고 거기서 서명한다. 앱이 나중에 바깥에서 서명하며 봉인한다. 하드닝을 켠 Release(ad-hoc)가 `--deep --strict`를 통과하고, 안의 파일 하나를 바꾸면 실패한다. Developer ID 서명과 공증은 CI가 처음 확인한다(이 Mac에서는 키체인 허용 창이 필요했다).
  - 사본 폴더의 이름이 곧 cdhash다. 안의 모든 파일을 덮는 값이라 내용 해시를 따로 재지 않는다.

## D. 스토어
- [x] 빨강(zig): live 행 셋 중 둘의 id를 넘기면 둘은 `live`로 남고 하나만 `interrupted`가 된다. 남긴 둘의 프로젝트에는 중단 기록이 생기지 않는다. 빈 목록이면 지금과 같다.
- [x] `reconcileInterruptedSessions(alive_ids)`. zig 호출부 10곳, C API와 헤더, Swift 프로토콜, mock, `AppModel`을 한 커밋에서 옮긴다.
- [x] 프로젝트 삭제는 닫을 탭을 기존 `projectDetail(id:)`로 읽는다. 빨강: 프로젝트를 바꾸는 중에 새 프로젝트를 지워도 옛 프로젝트의 탭이 닫히지 않는다.

## E. 앱 연결
- [x] `SessionLink`: 제어 연결. 앱에서 소켓을 말하는 곳은 여기 하나다. `shellPID`(Level 1 판정)를 여기서 받은 값으로 바꾼다.
- [x] `attach`에 **의도를 넘긴다**: 새로 열기 / 다시 붙기. 판정은 순수 함수로 뺀다.
  - 다시 붙기가 실패하면 빈 셸을 열지 않는다. **그 `live` 행에서 바로** 화면 재생으로 복원하고 옛 행을 닫는다(`restoreInterruptedTabs`의 반복문 한 번 분량을 함수로 뺀다). `interrupted`로 돌렸다가 읽지 않는다. 그 행만 새 시각이 찍히면 다음 실행의 폐기 규칙이 다른 프로젝트의 복원 전 탭을 전부 닫는다.
  - 버전이 다른 holder는 실패가 아니다. 셸을 두고 탭에 말한다.
- [x] `liveSessions.isEmpty` 조건 셋을 "**holder로 다시 붙은 것 말고는** 산 탭이 없다"로 바꾼다. 그냥 지우면 설정을 끈 사용자도 New Terminal을 고른 뒤 클릭할 때마다 복원을 다시 묻는다. 복원이 도는 중의 두 번째 복원은 `restoreProgress`로 막는다(지금은 이 조건이 우연히 막고 있다). 빨강: 두 경우 모두.
- [x] `SHOW_CHILD_EXITED`: holder 탭일 때만 `true`를 돌려준다. ssh와 명령 탭은 `false` 그대로라 ssh 오류 문구가 남는다. 갈래를 고르기 전에 제어 연결의 `exited` 또는 EOF를 기다린다. `ready` 뒤에 holder가 죽은 경우는 다시 붙기 실패와 같다.
- [x] 표면 세대 번호를 발행하고 `TerminalSurfaceHostView`의 정체성에 넣는다. 옛 세대의 콜백은 버린다.
- [x] 탭 닫기, 표면 없는 탭 닫기, 워크트리 삭제, 프로젝트 삭제가 모두 끝내기를 보낸다. `handleSurfaceClose`는 holder가 살아 있으면 행을 닫지 않는다.
- [x] **E2E를 여기서 새로 쓴다**(`scripts/session-holder-e2e.py`). 유닛은 표면을 못 만들어 위 항목을 못 본다. 임시 스토어, 실행 인자로 켠 설정, 제품의 붙기 경로, B의 시험용 클라이언트를 쓴다. **holder pid가 있다는 것부터 단언**한다. 없으면 보통 탭으로 돌면서 통과한다.
  → verify: 정상 종료, 강제 종료, 앱 교체, 중계만 죽임, `exit`, 즉시 끝나는 셸, 산 탭과 죽은 탭이 섞인 프로젝트. pid·바이트·화면을 비교하고 다르면 0이 아닌 값으로 끝난다. 기존 ssh·명령 탭 테스트가 그대로 초록이다.
  → 결과(2026-12-25): 모델 테스트 19개, 실제 앱 E2E 24가지가 통과한다(약 30초, 화면이 잠겨 있어도 돈다). `SHOW_CHILD_EXITED` 처리를 일부러 끄면 4가지가 실패한다.
  - holder가 사라졌을 때의 복원은 **같은 세션 행에 새 셸**을 여는 것으로 단순해졌다. 행을 옮기지 않으므로 폐기 규칙과 부딪히지 않는다.
  - 표면의 세대 번호 대신 뷰 정체성을 표면 객체 자체로 둔다(`.id(ObjectIdentifier(surfaceView))`). 옛 표면의 콜백은 `hosts`에서 찾아지지 않아 버려진다.
  - 시험용 클라이언트는 만들지 않았다. E2E는 셸의 rc 파일과 시그널로 명령을 넣는다. 화면 연결을 뺏으면 앱의 중계가 끊기기 때문이다.

## F. 설정과 메뉴
- [x] 설정 "앱을 꺼도 셸 유지"(기본 꺼짐). 권한을 한 번 더 물을 수 있다는 것과, 앱을 꺼도 메모리가 풀리지 않는다는 것을 설명에 적는다.
- [x] **Quit and End All Sessions**. 도는 셸이 하나라도 있으면 확인한다(무엇이 바쁜지는 열지 않은 프로젝트의 탭까지 알 수 없다). 주인 없는 세션을 알리고 끝내기를 준다.

## G. 검증과 문서
- [x] E2E를 pre-push에 넣는다.
- [x] XCUITest도 임시 스토어를 쓰게 한다. 안 그러면 개발자의 진짜 holder에 붙고 닫는다.
- [ ] 수동(마우스 누름·휠·끌기와 키는 XCUITest로 재시작 전후가 같음을 확인. 남은 것: 한글 입력기, 권한 창)(잠금 해제 필요): 다시 붙은 claude에서 한글 입력기, Shift+Enter, 여러 줄 붙여넣기, 마우스 누름과 휠. 권한 창의 이름.
- [x] 설정을 끈 채 유닛과 XCUITest 전체. 켠 채 `footprint`로 탭당 메모리.
- [x] CLAUDE.md에 잰 것과 함정을 적는다. codex·fable 구현 리뷰, 마지막에 ponytail-review.

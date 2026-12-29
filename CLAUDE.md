# CodeSpark

macOS terminal multiplexer powered by [Ghostty](https://ghostty.org) engine.

## Build

```bash
# 1. Build GhosttyKit (ReleaseFast required — debug build has 100x slower allocator)
#    zig는 고정된 Ghostty가 정한 0.17이어야 한다(brew install zig@0.17). 스크립트가 keg를 먼저 찾는다.
#    Xcode 26은 Metal Toolchain을 따로 받아야 셰이더가 빌드된다: xcodebuild -downloadComponent MetalToolchain
scripts/build-ghostty.sh

# 2. Build CodeSpark
xcodebuild -project apps/macos/CodeSpark.xcodeproj -scheme CodeSpark \
  -configuration Release -derivedDataPath /tmp/CodeSparkDerivedData \
  -destination 'platform=macOS' build
```

## Ghostty Integration

Reference implementation: `vendor/ghostty/macos/Sources/Ghostty/`

When modifying terminal code, always check the official Ghostty source first:
- **Key input**: `NSEvent+Extension.swift` (`ghosttyCharacters`, `ghosttyKeyEvent`)
- **Surface sizing**: `SurfaceView_AppKit.swift` (`sizeDidChange`, `convertToBacking`)
- **Wakeup/tick**: `Ghostty.App.swift` (`wakeup`, `appTick`)
- **Scroll view**: `SurfaceScrollView.swift` (layout, synchronization)

Key patterns:
- `ghostty_surface_set_size` expects **physical pixels** (use `convertToBacking`), and **크기가 그대로면 아무것도 안 한다** — `updateSize`가 첫 줄에서 돌아가고, 이유로 SwiftUI를 명시한다(`embedded.zig`). 다시 보이게 된 탭을 재렌더시키려고 같은 크기로 부르던 코드가 여기 있었다: 렌더는 셸의 출력이나 크기 변화로만 걸리는데 idle 프롬프트에 두고 온 탭엔 둘 다 없어서, 낡은 프레임(빈 화면 + 커서 자국)을 그대로 입고 돌아왔다. 크기 델타 없이 그리게 하는 API는 따로 있다 — **`ghostty_surface_refresh`**(= `queueRender`). 오라클: 출력이 끝난 탭에서 다른 탭에 갔다 오면 화면이 비고 Ctrl-L로 살아나면 그 병이다.
  - **0×0은 넘기지 않는다**(`GhosttyTerminalSurfaceView.reportsSize`). 메인 영역이 `.terminals`를 떠났다 돌아오면(탭 없는 워크트리·프로젝트를 거쳐 오면) SwiftUI가 떼어낸 **모든** 표면의 프레임을 0×0으로 만든다(실측). 그대로 넘기면 Ghostty가 그리드를 1×1로 잡고(`GridSize.update`의 `@max(1, …)`) pty에 SIGWINCH, 몇 ms 뒤 원래 크기로 또 SIGWINCH — Claude Code 같은 전체화면 TUI가 한 줄짜리 화면에 맞춰 그렸다 돌아와 **출력과 입력창 사이에 빈 칸**이 남는다("Jump to bottom"이 같이 뜬다). 공식 Ghostty는 크기를 `GeometryReader`에서 받아 이걸 안 본다; 우리는 `setFrameSize`를 그대로 넘겨서 봤다. 오라클: 탭에서 `trap 'echo WINCH $(stty size) >> f' WINCH; while sleep 0.1; do :; done`을 돌리고 `Cmd` 숫자로 탭 없는 자리를 거쳐 온다 — 크기가 안 변했는데 WINCH가 찍히면 그 병이다.
- Control characters (< 0x20) must be sent as original char + Ctrl modifier, not raw control code
- Ghostty manages its own Metal layer — do NOT set `wantsLayer = true`
- **숨은 탭은 `ghostty_surface_set_occlusion(false)`를 듣고 GPU를 놓는다**(ghostty#14017). 판정과 호출은 `GhosttyTerminalSurfaceView.syncVisibility()` 한 곳이다(창 있음 + 숨김 아님 + 창 occlusion visible). 포커스와는 독립이다 — 다른 앱 뒤에서 보이는 탭은 visible이고 unfocused다. 미러는 libghostty처럼 `true`로 태어나고 init 직후 `false`를 한 번 민다(포커스 미러와 같은 이유).
  - **같은 자리에서 `layer.needsDisplayOnBoundsChange`도 끈다 — 빼면 occlusion이 무력해진다.** Ghostty 레이어는 bounds가 바뀔 때마다 메인 스레드에서 `drawFrame(true)`을 부르는데 그 경로엔 visible 검사가 없고, 그 draw가 방금 놓은 swap chain을 다시 만든다. SwiftUI는 숨은 탭에도 프레임을 주므로 마운트·창 리사이즈마다 그랬다. 실측(탭 11개): 이것 없이 IOSurface 34장/468MB, 있으면 4장/62MB(`docs/2026-10-23-hidden-tab-gpu-memory.md`).
  - 보였다 숨은 탭은 IOSurface **1장**을 남긴다 — CoreAnimation이 쥔 마지막 프레임이고, 돌아올 때 빈 화면 깜빡임을 막는다. 회귀가 아니다.
  - **오라클은 `footprint -p <pid>`의 IOSurface 장수**다. 키 입력 없이 재려면 dev 스토어 사본에 `live` 세션 N개를 남기고 `open -n --env CODESPARK_STORE_PATH=<사본> CodeSpark.app` — 복원이 탭을 연다. SSH에서도 된다.
- **클립보드 쓰기의 `data`는 NUL로 끝나지 않는다**(`ghostty_clipboard_content_s.len`, b58ef1d67부터). `String(cString:)`은 버퍼 뒤를 읽는다 — 필드 추가라 컴파일러가 못 잡는다. 항목은 `len`개이고 순서가 없으니 `text/plain`을 골라 읽는다. 오라클: `printf '\e]52;c;%s\a' $(printf 한글abc | base64)` 뒤 `pbpaste | od -c`가 정확히 9바이트.
- `close_surface_cb` receives **`config.userdata`가 준 포인터**를 돌려준다 — `config.platform.macos.nsview`가 아니다. 둘은 같은 뷰를 가리켜도 서로 무관한 필드이고, `userdata`를 안 채우면 콜백은 nil을 받아 첫 줄에서 돌아간다. 초기 커밋부터 그 상태였다: `exit`한 로컬 탭도, 끊긴 ssh 탭도 "Process exited. Press any key to close the terminal."을 찍은 채 영영 남았고 — 그 키 입력도 같은 close로 가서 같이 버려지므로 — **어떤 키로도 못 닫혔다**. 스토어에 `close_reason = process_exited`가 1,250여 세션 중 **한 번도** 없던 것이 그 흔적이다.
- One surface per session — host owns it, `TerminalSurfaceHostView` borrows via `surfaceNSView`
- **`config.command`을 준 표면은 `wait-after-command`가 켜진다** — 우리가 안 켜도. `embedded.zig`가 명령을 세팅하면서 같이 켠다(`:572`). 그래서 셸이 끝났을 때 로컬 탭(명령 없음)은 **스스로 닫히고**, 명령 탭(ssh·claude·복원된 원격)은 "Press any key"에 서서 기다린다. 이건 버그가 아니라 명령이 왜 끝났는지 읽으라는 것이고, C API로 끌 방법도 없다(플래그는 true로만 간다). 대신 그 키가 실제로 닫아야 한다 — 위 `userdata` 항목.
  - 그러므로 폴링으로 `ghostty_surface_process_exited`를 보고 탭을 걷어내면 **안 된다**: `child_exited`는 비정상 종료 분기 **앞에서** 켜지므로(`Surface.zig:1299`), 방금 뜬 `ssh: Could not resolve hostname`을 사용자가 읽기 전에 지운다.
- **OSC 7의 hostname은 RFC 1123을 통과해야 한다**(v1.4.0부터, `stream_handler.zig`의 `HostName.fromUri`). `my_mac.local`·`mac-.local`·`한글.local`은 `InvalidHostName`으로 로그만 남고 **버려진다**. Ghostty의 zsh·bash integration은 `$HOST`를 실으므로, 그런 hostname의 Mac에서는 로컬 탭의 cwd 추적이 조용히 죽고 복원이 프로젝트 폴더로 떨어진다. 판별: `scutil --get LocalHostName`. 우리 리포터(원격·로컬 Apple bash)는 `localhost`를 실어 해당이 없다.
- `config.command`은 **`/bin/sh -c`로 실행된다** (`embedded.zig`의 `.{ .shell = cmd }`). 즉 명령 문자열은 만들 때가 아니라 **로컬 셸이 파싱한 뒤**의 argv가 진짜다. `&&`, `;`, `$VAR`를 따옴표 없이 넣으면 원격이 아니라 여기서 해석된다 — 명령 문자열만 비교하는 테스트로는 절대 안 보인다(`SSHConnectionInfoTests`의 stub `ssh` argv 테스트 참고)

## Architecture

```
apps/macos/CodeSpark/
  App/          — CodeSparkApp entry point, AppDelegate, window
  Models/       — AppModel (state), view data types
  Views/        — SwiftUI views (Sidebar, MainContent, Settings, Onboarding)
  Terminal/     — Ghostty integration (Runtime, SurfaceView, Host, Protocol)
  Bridge/       — workspace-core C FFI bridge
  Services/     — GitBranchService, GitWorktreeService, TerminalFontSettings, TerminalStateDetector
  Theme/        — AppTheme colors
```

## Window Layout

Uses `NavigationSplitView` with `.windowToolbarStyle(.unifiedCompact)`:
- Sidebar icons (toggle, +) placed via `.toolbar` in sidebar column
- Project name via `.navigationTitle`; `.navigationSubtitle` shows `activeBranchLabel` — the **활성 워크트리의** 브랜치, 프로젝트 경로의 브랜치가 아니다
- Sidebar hidden when no projects exist, auto-shown on first project add
- Sidebar toggle persisted via `@AppStorage(StorageKeys.isSidebarVisible)`

### 창 위치는 우리가 기억한다 — SwiftUI에 맡기면 업데이트마다 잊는다

`MainWindowFrame`이 창 프레임을 `mainWindowFrame` 키 하나에 직접 쓰고(이동·리사이즈 알림마다) 실행 시 되읽는다. AppKit의 autosave를 쓰지 않는다.

- **왜**: SwiftUI가 이미 창을 autosave하는데, 그 이름에 **뷰 계층 전체의 맹글링된 타입**이 박혀 있다(`NSWindow Frame SwiftUI.ModifiedContent<…>-1-AppWindow-1`). 뷰를 하나만 고쳐도 이름이 바뀌고 저장해둔 위치는 아무도 안 읽는 키에 남는다 — 이 기계의 dev 도메인에 그런 키가 **35개** 쌓여 있었다. 즉 "업데이트하면 창 위치를 잊는다".
- **`setFrameAutosaveName("CodeSparkMain")`은 그걸 뺏어오지 못한다**: 돌고 있는 앱에서 창을 옮겨보면 새 프레임은 **SwiftUI 키에** 찍히고 `CodeSparkMain`은 옛 값 그대로였다(실측). 그 창의 autosave 이름은 SwiftUI 것이고, 우리가 덮어써도 되찾아간다. 그래서 AppKit에 맡기지 않는다.
- **화면 밖은 복원하지 않는다**: 저장된 프레임과 겹치는 `NSScreen`이 하나도 없으면 그냥 둔다. 외장 모니터를 뽑고 켜면 창이 세상 밖에서 열리고, 거기서 돌아오는 방법은 defaults 편집뿐이다.
- **종료 시점에 저장하지 않는다** — 강제 종료·크래시는 그 코드를 안 지나고, 그때 있던 자리가 사용자가 원하는 자리다.
- **창은 지연으로 기다리지 않는다**(원인은 아니었다): 예전엔 `applicationDidFinishLaunching` + 0.1초 뒤에 `NSApp.windows.first`였다. 실측해보니 그 시점에 창은 **이미 있었고**(`windows=1 vis=true`) 이 지연은 이 버그의 원인이 아니다 — 원인은 위의 autosave 이름이다. 그래도 "언젠가 늦으면 조용히 아무것도 안 한다"는 형태라, 있으면 즉시·없으면 `didBecomeMainNotification`으로 바꿨다.
- **알고 있는 가정**: SwiftUI가 자기 프레임 복원을 마친 *뒤에* 우리 `setFrame`이 실행된다고 보고 있다. 이 기계에서 이동→종료→재실행을 3번 돌려 확인했을 뿐, AppKit이 보장하는 순서는 아니다.
- **테스트가 `.standard`를 만지면 안 된다**: 테스트 호스트는 진짜 앱과 defaults 도메인을 공유한다. 여기 쓰면 **개발자의 실제 창 위치를 덮어쓴다** — 실제로 한 번 그랬다. `UserDefaults(suiteName:)`로 격리하고 teardown에서 지운다.

### 선택은 색으로만 말한다

클릭으로 상태가 바뀌는 행의 라벨은 **글꼴 두께를 고정한다**. 선택은 배경과 글자색이 말하고, 두께는 관여하지 않는다.

- **왜**: `weight: isSelected ? .semibold : .regular`은 글자 폭까지 바꾼다. 누른 행의 글자들이 커서 밑에서 제자리 리플로우되고, 클릭이 딸깍이 아니라 덜컹으로 읽힌다. 색만 바뀌면 폭은 그대로다.
- **게이트**: `test_no_row_label_reweights_itself_when_selected`가 `Views/`를 훑어 `weight: is… ?` 패턴을 거부한다. 뷰를 렌더해 값을 읽는 테스트로는 안 보이는 종류라 소스에서 막는다.

## Worktree Scoping

탭은 워크트리 소속이다. 사이드바가 계층, 탭바가 그 안의 탭이다.

- **표시**: 워크트리가 2개 이상일 때만 `sidebarWorktrees(for:)`가 자식 행을 낸다. 1개면 평면 — 프로젝트 행이 곧 그 워크트리고, 모든 프로젝트에 "main" 한 줄이 붙는 건 노이즈다.
  - **경로는 줄이 아니라 hover다**: 모든 행(프로젝트·워크트리)이 `.help`로 자기 디렉터리를 말하고(`hoverPath`), 화면에는 어떤 행도 경로 줄을 갖지 않는다 — 예전처럼 main 행만 두 줄이면 "왜 얘만?"으로 읽힌다.
  - **본체는 표식이 말한다**: main 워크트리 행에는 브랜치명 옆에 집 표식(`mainWorktreeMark`)이 붙는다. "본체임"을 브랜치명이 우연히 main인 것에 실으면, 본체가 다른 브랜치를 체크아웃하는 순간 그 정보가 화면에서 사라진다 — 표식은 어떤 브랜치에서도 남는다. (한때 "main은 언제나 접히지 않는다"는 예외의 근거이기도 했지만, 그 예외는 2026-09-01 사라졌다 — 아래 "탭 없는 워크트리는 접힌다".)
  - **프로젝트 행의 부제는 비지 않는다**(`projectInfoLine(for:)`). 상태마다 *다른 사실*을 말한다: 접히면 정체(`main`/`non-git`/원격은 `main on emac`)에 규모를 덧붙이고(`main · 3 worktrees`), 펼치면 규모만 말한다(`3 worktrees`) — 정체는 바로 아래 main 행이 이어받으므로. 개수를 아직 모르면(캐시 콜드) 정체만, `non-git`을 조회 전에 말하지 않는 것과 같은 규칙이다.
    - **왜**: 예전엔 펼쳤을 때 이 줄을 `.opacity(0)`으로 감추고 자리만 남겼다. 그런데 자식이 전부 접히는 상태(아래 "탭 없는 워크트리는 접힌다")가 겹치면 이름 밑에 설명 없는 빈 줄만 남아 렌더 오류로 읽힌다. 게다가 `expandedProjectIDs`는 UserDefaults에 남고 "전부 보기"는 메모리라, 그게 **재실행 때마다의 기본 상태**였다.
    - 접힌 행의 개수는 **클릭하면 트리가 열린다는 유일한 예고**이기도 하다. 삼각형을 없앤 뒤로 펼침 여부를 말하는 것은 이 줄뿐이다.
    - **원격 행도 브랜치로 시작한다**(`main on emac`). 호스트만 말하면 한 상자에 프로젝트가 여럿일 때 사이드바를 내려가며 같은 단어만 반복되고, 정작 행마다 다른 것은 안 보인다. 브랜치가 앞이고 호스트가 뒤인 이유: 다른 것이 앞에 와야 눈이 훑는다. 그러면 로컬 행과도 줄이 맞는다 — 모든 프로젝트의 부제가 브랜치로 시작한다.
      - 브랜치의 출처는 **워크트리 스캔의 main 워크트리**다. `gitBranches`는 로컬 전용이고(`git -C`는 이쪽에서 돈다) 원격 경로를 넣으면 안 되므로. 스캔 전이거나 `remotePath` 없는 `ssh://host`면 호스트만 말한다 — 안 물어보고 브랜치를 말하는 건 `non-git`을 조회 전에 말하는 것과 같은 추측이다.
    - 개수의 출처는 `worktreeCount(for:)` = `gitWorktreeService.worktrees(for:)`. `sidebarWorktrees(for:)`를 쓰면 안 된다 — 그건 선택된 프로젝트만 라이브 그룹핑을 읽어서, 클릭 한 번에 숫자가 변한다.
- **펼침**: **프로젝트 행 클릭이 곧 토글이다**(`selectProjectAndToggleWorktrees`). 디스클로저 삼각형(▶/▼)은 없앴다 — 8pt짜리 과녁이라 조준이 어렵고, 있고 없고에 따라 제목이 가로로 밀렸다. 행 전체가 과녁이고 클릭은 선택 + 펼치기를 겸한다.
  - **트리 유무를 먼저 묻지 않고 토글한다.** 선택이 git으로 워크트리 목록을 새로 읽으므로 캐시가 비어 있는 첫 클릭에는 "없음"으로 보인다 — 가드를 두면 이번 세션에 처음 여는 프로젝트마다 첫 클릭을 삼킨다. 워크트리가 1개면 아무것도 안 그리는 플래그만 저장될 뿐이다.
  - `expandedProjectIDs`(UserDefaults 저장)가 기준이고 **다른 프로젝트의 선택과는 무관하다** — Cmd+1로 옮겨가도 열어둔 트리는 그대로다. detail이 도착한 프로젝트는 `workspaces`(라이브)를, 나머지는 `liveSessionDetails`를 그룹핑해 행을 만든다(아래 `selectedProject` 항목).
  - **UI 테스트 주의**: 삼각형이 사라지면서 "워크트리 여러 개인 프로젝트"를 공짜로 걸러주던 수단도 사라졌다. 이제 모든 행이 클릭을 받으므로 `projectRowWithATree()`가 눌러보고 `worktreeBranch` 개수가 변하는 행을 찾는다. `worktreeDisclosure`를 찾던 옛 방식대로 두면 테스트가 **조용히 skip되며 통과**한다.
    - **그리고 헬퍼가 옳아도 재료가 없으면 같은 일이 벌어진다.** XCUITest는 개발자의 **진짜 스토어**(`~/Library/Application Support/com.jinto.codespark.dev/store.sqlite3`)를 열기 때문에, 그 스토어의 프로젝트가 전부 워크트리 1개면 `projectRowWithATree()`가 `XCTSkip("no multi-worktree project in this store")`를 던진다. 트리 관련 테스트 5개가 통째로 건너뛰고 **`** TEST SUCCEEDED **`가 뜬다** — 사이드바 트리의 pre-push 게이트가 이 기계에서만 눈을 감고 있는 상태다(2026-08-31 실제로 그랬다).
    - **판별**: 초록불이 아니라 skip 수를 읽을 것. `Executed 13 tests, with 5 tests skipped`가 그 신호다.
    - **해결**: 돌리기 전에 워크트리를 하나 만들어 재료를 주고, 끝나면 지운다. 이걸 하고 나서야 5개가 실제로 돌았다.
      ```bash
      git worktree add -b tmp/ui-verify /tmp/codespark-uiverify
      # …XCUITest 실행…
      git worktree remove /tmp/codespark-uiverify && git branch -D tmp/ui-verify
      ```
  - **탭 없는 워크트리는 접힌다**(`sidebarWorktreeRows(for:)`, `·· N more`). 접히지 않는 것 **둘뿐**: 탭이 있는 것(= `Cmd` 숫자가 가리키는 곳)과 **지금 서 있는 행**(선택된 프로젝트의 `activeWorkspacePath` — 하이라이트와 같은 판정이라, 강조된 행이 접혀서 화면에서 사라지는 일이 없다).
    - **main도 remembered도 접힌다**(2026-09-01 반전, 이전 규칙은 "셋이 안 접힌다"였다). main 예외의 근거였던 "빈 줄 밑 `N more`" 문제는 info line이 모든 상태에서 말을 하게 되면서 사라졌는데, 예외는 남아서 리포마다 놀고 있는 main 행이 사이드바에 줄줄이 쌓였다. remembered(`projectSelectedWorkspaces`) 예외도 같이 갔다 — 서 있지도 않은 프로젝트의 빈 행을 잡아두는 건 기억이 아니라 소음이다.
    - **알고 받아들인 대가**: 빈 워크트리에서 떠나면 그 행이 접혀 **선택이 행 개수를 바꾼다** — remembered 규칙이 피하려던 그 flap이다. 탭이 하나도 없는 리포는 펼쳐도 `·· N more` 한 줄만 남는데, 바로 위 info line(`N worktrees`)이 그걸 설명하므로 렌더 오류로 읽히지 않는다.
  - **탭 개수는 한 곳에만 적힌다**: 워크트리 행이 보이는 동안 프로젝트 행은 개수 배지를 지운다(`SidebarProjectGroup.sessionCount` — 행이 보이면 nil). 같은 탭이 한 열에서 두 번 세지면 안 되므로. 배지 숫자는 `.fixedSize()`로 고정한다 — `.layoutPriority(-1)`은 긴 프로젝트 이름이 배지를 깎아 반쪽 숫자를 그렸다(워크트리 배지가 먼저 맞고 고친 병과 같은 것).
  - **`prunable`은 이유를 달고 온다**: git은 `prunable <reason>`을 찍지 `prunable` 한 단어를 찍지 않는다. 완전 일치로 비교하던 동안 **prunable 워크트리가 한 번도 걸러지지 않았고**, 디렉터리가 사라진 워크트리가 사이드바에 남아 클릭하면 없는 경로에 서게 됐다.
    - 걸러낼 때 **"첫 번째" 표시를 지우면 안 된다**: 그 플래그는 "우리가 남기는 것 중 첫 번째"라는 뜻이다. 지우면 첫 stanza가 prunable일 때 **main 워크트리가 하나도 없는 목록**이 나오고, `projectIdentityLine`의 `.first(where: \.isMainWorktree)?.branch`가 nil이 되어 원격 행이 조용히 브랜치를 잃는다.
  - **밖에서 만든 워크트리는 폴링으로만 발견된다**: 앱이 만든 것(`addWorktree`)은 즉시 반영되지만, 에이전트가 탭 안에서 만든 것이나 다른 체크아웃의 것은 10초 타이머가 찾는다. 타이머는 `NSApp.isActive`일 때만 돌고 TTL은 30초(실패 60초)라 최대 ~40초. **앱이 배경에 있으면 아예 돌지 않으므로** 활성화되는 순간(`didBecomeActiveNotification`) 한 번 더 묻는다 — 안 그러면 몇 시간 자리를 비운 뒤 돌아와도 다음 tick까지 낡은 목록을 본다.
  - **조회 실패는 로그로 남긴다**: 실패하면 그 프로젝트의 워크트리 행이 조용히 하나로 접힌다. stderr를 버리던 동안에는 왜 그런지 알아낼 방법이 아무 데도 없었다.
  - **캐시 주의**: `GitWorktreeService.refreshWorktrees(for:)`는 **넘기지 않은 경로의 캐시를 지운다**. 선택된 프로젝트 하나만 넘기면 나머지 프로젝트의 워크트리 행이 통째로 사라진다 — 항상 `worktreeProjectPaths`(워크트리를 가질 수 있는 프로젝트 전부, 원격 포함)를 넘길 것.
- **스코프**: 탭바·`Cmd+[/]`·새 탭은 전부 `activeWorkspacePath` 기준(`visibleSessions`). 안 보이는 워크트리의 Ghostty surface는 계속 살아 있다 — `terminalContent`는 여전히 `allSessions`를 순회해야 한다.
- **`workspaces`는 `selection.onScreen`의 것이다 — `selection.id`의 것이 아니다**. ID는 클릭/숫자를 누른 즉시 움직이고 detail은 git 왕복 뒤에 온다. 그 사이 `workspaces`는 **떠나온 프로젝트**를 설명하므로, `workspaces(for:)`가 ID로 판정하면 두 행이 동시에 거짓말한다 — 펼쳐둔 트리가 한 프레임 접혔다 펴지고(`showsWorktreeRows`가 빈 목록을 보므로), 워크트리가 없는 프로젝트가 남의 워크트리 네 줄을 잠깐 입는다(숫자가 들어오는 길에 트리를 열어두므로). 배지도 같은 그룹핑을 읽으니 `Cmd`를 누른 채로 번호가 출렁인다. detail이 도착하기 전까지 프로젝트는 **자기 요약**이다 — 선택 안 된 행들이 이미 읽는 그것.
  - 이제 그 구분은 `Selection` 타입이 강제한다: `id`(고른 것) / `detail`(**고르고 도착한** 것 — 무언가를 대신 실행하는 모든 곳) / `onScreen`(라이브 상태가 설명하는 프로젝트). `(id: B, detail: A)`는 만들 수 없는 값이다.
  - 사이드바 문자열은 전부 `SidebarPresenter`에 있다 — `SidebarSnapshot` 하나를 받는 순수 함수라 모델·메인 액터·git 없이 테스트한다. 뷰는 `sidebarGroups`를 **바디당 한 번** 잡는다(게이트: `test_no_view_asks_the_model_about_one_row_at_a_time`). 모델에 남은 한 프로젝트짜리 함수들은 메뉴와 테스트용이다.
  - 눈으로만 보이는 한 프레임이라 테스트는 왕복 중간에 들여다본다(`modelWithASlowLookup`). 끝난 뒤 상태를 보는 테스트로는 한 개도 안 잡힌다.
- **추월당한 네비게이션은 손을 뗀다**(`navigation` 세대 번호). 취소는 `detailTask` **안**만 덮는다 — 거기선 모든 분기가 `Task.isCancelled`를 묻는다. 못 덮는 것은 **호출자가 자기 `await` 뒤에 남겨둔 문장**이고, `selectWorktree`에 그게 하나 있었다: `Cmd` 숫자를 빠르게 세 번 누르면 추월당한 두 번째가 왕복에서 돌아와 **방금 도착한 프로젝트에 남의 워크트리 경로를 대입했다**. 그 경로에 맞는 워크스페이스가 없으니 `visibleSessions`가 비고 `didSet`이 활성 탭을 놓아, **탭이 있고 배지가 1이라고 말하는 행 옆에서 메인 영역이 "New Terminal"을 내밀었다**. 다른 프로젝트에 갔다 오면 `apply(detail:)`이 경로를 다시 써서 낫는다 — 그래서 "가끔"으로 보인다.
  - `selectProject`/`selectWorktree`가 **자기가 아직 현재인지 Bool로 돌려준다**. 대입·스크롤·`removeWorktree` 같은 왕복 **뒤의** 행동은 전부 그 뒤에 선다. `startAndAttachSession` 계열이 이미 쓰던 `guard selection.id == project.id`의 일반형이고, 같은 프로젝트 안에서 워크트리만 갈아타는 추월까지 잡으려면 ID 비교로는 부족해서 세대 번호다.
  - **손으로 고른 워크트리는 늦게 도착한 착지에 지지 않는다**(`worktreeChoices`). 숫자·행 클릭·`Cmd+Opt+[/]`가 셀 때마다 올리고, 진행 중인 네비게이션은 시작한 뒤 이 값이 바뀌었으면 자기 워크트리를 쓰지 않는다 — `selectWorktree`의 await 뒤 대입도, `apply(landingOn:)`의 착지도. 없을 때는 `Cmd+3` → `Cmd+4`가 4에 섰다가 3으로 튀었다(사용자 보고, 2026-11-22): 같은 프로젝트 안의 선택은 `selectProject`를 건너뛰므로 3의 네비게이션이 여전히 "현재"였고, 그 워크트리 refresh(원격 프로젝트까지 줄을 선다)가 끝나며 3을 다시 썼다.
    - **`navigation`을 올리면 안 된다**(처음 고친 방식이 그랬다). 프로젝트 안의 선택은 프로젝트를 추월한 게 아니고, 호출자가 그 Bool에 행동한다 — 확인받은 워크트리 삭제, New Worktree 시트, 스크롤이 조용히 안 일어났다(fable 리뷰).
    - **"이미 거기"는 `selection.detail`로 판정한다 — `id`가 아니라.** 앞 숫자가 아직 detail을 기다리는 동안 누른 숫자는 `selectProject`를 거쳐야 앞의 것을 취소하고 겨냥한 곳에 선다.
    - 순환은 detail이 없으면(전환 중) 아무것도 안 한다 — 그때 `workspaces`는 떠나는 프로젝트의 행이다.
    - `selectWorktree`의 await 뒤 대입은 지우면 안 된다 — 캐시가 차가워 `apply`가 프로젝트 경로로 떨어졌을 때 목적지 워크트리에 세우는 줄이다.
  - **스텁 지연은 취소를 견뎌야 한다**: `MockProjectCoreClient`가 `try? await Task.sleep`으로 기다리면 취소되는 순간 **즉시** 돌아온다. 그러면 낡은 대입이 새 프로젝트의 `apply(detail:)`보다 **먼저** 떨어지고 `apply`가 덮어써서, 고치지 않은 코드도 초록불이 된다. 진짜 왕복은 아무도 안 기다린다고 일찍 오지 않으므로 `Task.detached`로 감싼다(`test_an_overtaken_digit_does_not_empty_the_project_it_was_overtaken_by`).
- **순서 (중요)**: `recomputeWorkspaces()`는 **선택 대입보다 먼저** 실행해야 한다. `activeWorkspacePath`의 `didSet`이 `workspaces`를 읽기 때문에, 낡은 그룹핑이면 방금 만든 탭을 못 보고 선택을 옛 탭으로 되돌린다.
  - **탭을 만들었으면 그 자리에서 다시 그룹핑한다**: 탭바는 `visibleSessions`를 거쳐 그룹핑을 읽으므로, `liveSessions`에만 넣고 recompute를 안 하면 **아무도 못 보는 탭**이 된다. `startAndAttachSession`이 직접 하는 이유다 — 예전엔 `newSession`만 따로 부르고 복원 경로는 안 불러서, 복원된 탭이 cwd 보고 같은 엉뚱한 계기가 지나갈 때까지 안 보였다.
- **재귀**: `activeSessionID`와 `activeWorkspacePath`의 `didSet`이 서로를 부른다. `workspaceSelectedSessions`를 **먼저** 쓰고 부등호 가드로 끊는 순서가 종료 조건이다.
- **기억은 두 겹**: `workspaceSelectedSessions`(워크스페이스→탭)와 `projectSelectedWorkspaces`(프로젝트→워크스페이스). 돌아왔을 때 "떠난 자리"로 복귀하려면 둘 다 필요하다.
  - `apply(detail:)`는 기억된 워크트리로 열고, 그게 사라졌을 때만 프로젝트 경로로 떨어진다.
  - `attachLiveSessions()`는 **첫 탭이 아니라 기억된 탭**을 고른다. 여기서 `visibleSessions.first`를 쓰면 워크트리별 기억이 프로젝트를 오갈 때마다 덮여쓰인다.
  - 탭이 자기 워크트리를 데려오는 규칙(`activeSessionID.didSet`)은 **그 워크트리가 아직 존재할 때만** 적용된다. 사라진 워크트리 경로를 들고 사이드바를 옮기면 안 된다.
- **선택은 존재하는 워크스페이스만 가리킨다**: 없는 경로에 서 있으면 `visibleSessions`가 비고 메인 영역이 빈 화면이 된다. `recomputeWorkspaces()`가 정정하는데, 조건이 두 겹으로 좁다.
  - `worktrees`가 **nil이나 빈 배열이면 정정하지 않는다**. git 조회 실패와 "워크트리가 삭제됨"은 다르다 — 구분하지 않으면 git이 한 번 실패할 때마다 사용자를 작업 중인 워크트리에서 끌어낸다.
  - `apply(detail:)`은 recompute 전에 `activeWorkspacePath = nil`을 넣는다. 전환 중엔 선택이 아직 *이전* 프로젝트를 가리키므로, 안 비우면 정정 로직이 그걸 "사라진 워크트리"로 보고 **새 프로젝트의 기억을 읽기도 전에 덮어쓴다**.
- **메인 영역은 탭바를 따른다**: 렌더 분기는 `liveSessions`가 아니라 `visibleSessions` 기준. 프로젝트에 탭이 있어도 *지금 워크트리*에 없으면 "New Terminal"을 내밀어야 한다.
  - 그 판단은 **`AppModel.mainAreaContent`** 한 곳에 있다(`sshReconnect` / `restoring` / `empty` / `terminals`). 뷰에서 조건을 다시 늘어놓지 말 것 — 어느 화면이 뜨는지는 앱을 띄워야만 보이는 종류라, 모델에 두어야 테스트가 본다. 실제로 그 덕에 "이미 돌아와 쓸 수 있는 터미널을 진행 화면이 덮는" 순서 실수가 잡혔다.
- **전환 수단**: 사이드바 행 클릭 + `Cmd+Opt+[`/`]` 순환 + `Cmd+1…9`. 사이드바를 숨기면 클릭 경로가 사라지므로 핫키가 없으면 다른 워크트리의 탭이 고립된다.
  - **순환도 숫자의 매너를 따른다**(`cycleWorktree`): 트리를 열고(접지는 않는다) 내려선 행으로 스크롤한다. 예전엔 접힌 트리에서 순환하면 타이틀 부제만 바뀌어 **고장으로 읽혔다**. 순환은 빈 워크트리도 밟는다는 점이 숫자와 다르다 — `workspaces` 전체를 걷지, 탭 있는 곳만 골라 뛰지 않는다.
  - `Cmd+1…9`는 **탭이 있는 자리**를 가리킨다(`numberedPlaces`, 사이드바 순서). 자리는 프로젝트이거나 그 안의 워크트리다(`NumberedPlace`).
    - 워크트리가 여럿인 리포에서는 **탭이 있는 워크트리들이** 각각 번호를 받는다. 일이 벌어지는 곳이 그 워크트리이므로. 빈 워크트리는 받지 않는다 — 뛰어들 데가 아니다.
    - 워크트리가 전부 비었으면 **프로젝트가 자기 이름으로** 번호를 받는다. 탭이 하나도 없는 프로젝트도 마찬가지다 — 탭이 없는 프로젝트야말로 탭을 열러 가는 곳이다.
  - **접힘은 번호를 바꾸지 않는다.** `numberedPlaces`는 `expandedProjectIDs`를 보지 않는다. 워크트리 사이를 걸어다녀도 마찬가지 — 배지가 두 행 사이를 왔다갔다하면 안 되므로 `projectSelectedWorkspaces`도 보지 않는다. 대신 **탭을 열고 닫으면 아래 번호들이 밀린다**; 손가락 기억보다 "일하는 자리로 한 번에"를 택한 거래다.
  - **배지는 한 번에 계산한다**(`numberedBadges`). 행마다 묻는 함수는 **지웠다** — 있으면 매 행이 전체 번호매김을 다시 만들어 사이드바가 프로젝트 수의 제곱만큼 그룹핑을 돌았고, `@Published`가 바뀔 때마다(= 셸이 프롬프트마다 보내는 cwd 보고마다) 그랬다. 뷰는 바디당 한 번 `let`으로 잡는다 — 컴퓨티드 프로퍼티를 행마다 읽으면 같은 제곱이다.
  - **배지만 화면을 따라간다**: 자기 이름으로 번호를 받은 프로젝트 행은 언제나 자기 배지를 단다. 번호가 워크트리 행에 있는 프로젝트는 **펼치면 배지를 놓고**(그 행이 화면에 있으므로), **접히면 자기 안의 첫 번호를 대신 단다** — 접힌 상태에서 그 숫자가 가리킬 수 있는 유일한 행이 그것이다.
  - **숫자는 데려다 준다**: 선택 + 트리 **열기** + 워크트리 번호면 **그 워크트리에 서기**. 프로젝트 번호는 **떠났던 워크트리로 복귀**한다(`projectSelectedWorkspaces`를 `apply(detail:)`이 읽는다). 클릭은 겨냥한 행을 토글하지만 숫자는 "거기로 가 줘"라서, **접지는 않는다** — 두 번 누르면 트리가 펄럭이고, 숫자는 보지 않고 누르라고 있는 것이다.
    - **가는 길에 딴 데를 들르지 않는다**(`selectProject(landingOn:)`). `apply(detail:)`은 프로젝트를 **떠났던 워크트리**로 여는 게 기본인데, 숫자는 이미 목적지를 알고 있다. 안 알려주면 떠났던 행이 먼저 켜지고 — 워크트리 refresh가 끝날 때까지 거기 앉아 있다가 — 그제야 부른 행으로 옮겨간다. 프로젝트를 오갈 때마다 눈에 보이는 2단계다(사용자 보고 + bbbb.mov, 2026-09-04).
      - **끝난 뒤 상태로는 안 보인다** — 최종 선택은 내내 옳았다. 테스트는 `$activeWorkspacePath`를 구독해 **거쳐간 값 전부**를 모으고 떠났던 워크트리가 그 안에 없는지 본다.
      - 캐시가 차갑거나(워크트리 목록을 아직 모름) 그 워크트리가 사라졌으면 여전히 프로젝트 경로로 떨어진다 — `landingOn`은 힌트지 명령이 아니다.
    - **사이드바도 따라 스크롤한다**(`sidebarScrollRequest` → `ScrollViewReader`): 숫자는 보지 않고 누르므로 내려선 행이 스크롤 밖일 수 있다 — 선택이 끝난 뒤 서 있는 행(워크트리 행이 화면에 있으면 그것, 아니면 프로젝트 행)을 데려온다. **클릭은 스크롤하지 않는다** — 이미 보이는 행을 겨냥한 것이고, 커서 밑에서 목록이 움직이면 안 된다. 같은 숫자를 다시 눌러도 다시 데려오도록 요청에 세대 번호가 붙는다(`onChange`는 같은 값에 침묵하므로).
    - **스크롤은 2단계다 — 워크트리 행 id 하나로는 안 된다**: 워크트리 행은 `LazyVStack` 아이템 안의 중첩 `ForEach`라, 멀리 스크롤돼 한 번도 만들어지지 않은 그룹의 행 id는 `scrollTo`가 **아무 말 없이 무시한다**(실측 — 요청은 갔는데 목록이 안 움직였다). 프로젝트 행은 최상위 id라 언제나 해석되므로, 먼저 프로젝트로 스크롤해 그룹을 만들게 하고 다음 런루프에 행으로 다듬는다. 그래서 `ScrollRequest`가 `projectID`를 같이 들고 다닌다.
  - 단축키 등록 규칙은 아래 "Keyboard Shortcuts" 참고.
- **원격(ssh) 프로젝트도 워크트리를 갖는다**: 원격 워크트리의 주소는 `ssh://user@host/remote/path` URI다. `workspacePath`가 소속·선택·복원·삭제가 공유하는 단일 키이므로, 원격도 같은 문자열 공간에 넣어 그 로직을 그대로 쓴다.
  - **두 네임스페이스는 `WorkspaceAddress`가 갈라놓는다.** 예전엔 문장이었다 — "`workspacePath`는 URI, `last_cwd`와 git 인자는 원격 raw 경로이고 변환은 두 함수 밖에서 하지 않는다". 같은 실수로 fix가 네 번 나온 뒤 타입이 됐다.
    - `localPath`는 **`.local`일 때만** 값이 있다. `git -C`와 파일 API는 이걸 받으므로 URI를 줄 방법이 없다(`git -C 'ssh://…'`는 `cannot change to`로 죽는다). `displayName`은 자기가 무엇을 들고 있는지 알아서, 틸드 축약이 URI의 `//`를 먹어 `ssh:/box/srv/repo`로 만드는 일이 안 생긴다.
    - `storageKey`가 스토어·UserDefaults·`workspace_path` 컬럼으로 나가는 **유일한 철자**이고, 그걸 다시 `init`에 넣으면 같은 주소가 돌아온다.
    - **정규화는 `init`에서 한 번.** git은 해소된 경로(`/private/tmp/proj`)를 찍고 프로젝트는 추가될 때의 철자(`/tmp/proj`)를 들고 있다. 철자가 둘이면 워크스페이스가 둘이고, **한쪽의 탭은 아무도 선택할 수 없는 행에 속한다** — 예전엔 `recomputeWorkspaces`만 `sameWorkspace(as:)`로 맞춰보고 `visibleSessions`는 `==`로 비교해 못 찾아서, **돌고 있는 탭 위에 "New Terminal"이 떴다**.
    - **로컬 팔에만 적용한다.** 다른 기계의 경로를 이 기계의 파일시스템으로 해소하는 것이야말로 이 주소 체계가 피하려는 그 혼동이다(`test_a_remote_address_is_left_as_the_host_spelled_it`).
    - **`case local(String)`이지 `URL`이 아니다.** `URL`은 끝 슬래시·퍼센트 인코딩이라는 자기 철자 변주를 갖고 오는데, 그게 바로 이 타입이 고치는 병이다.
    - **타입이 못 잡는 것 하나**: 원격 탭의 `last_cwd`는 **URI가 아니라 저쪽의 raw 경로**라 글자만 봐서는 로컬 경로와 구분되지 않는다. 그래서 `gitBranchQueryPaths`의 `transport != "ssh"` 필터는 여전히 필요하다 — 타입은 URI를 전부 막고, 나머지는 그 탭이 속한 프로젝트만 안다.
    - **게이트 2겹**: `test_the_git_services_never_classify_a_raw_string`(Git* 서비스 안에서 `hasPrefix("ssh://")`/`SSHConnectionInfo(uri:` 금지 — 분류는 받는 것이지 하는 게 아니다)와 `test_only_the_address_type_abbreviates_a_path`.
  - **주소는 git이 부르는 대로 쓴다**: 워크트리를 만든 뒤 경로를 우리가 조립하면 안 된다. git은 심링크가 해소된 경로를 기록하므로(macOS의 `/var` → `/private/var`), 생성 스크립트가 `pwd -P`로 찍어준 걸 그대로 받는다. 철자가 둘이면 워크스페이스가 둘이고, 그중 하나는 아무 탭도 안 가리킨다 — 스텁 테스트로는 안 보이고 실제 ssh 왕복에서만 드러난다.
  - **`remotePath` 없는 `ssh://host`는 스캔하지 않는다** — 리포 위치를 모르므로.
  - **게이트가 두 겹**: `worktreeProjectPaths`의 필터와 `selectProject`의 호출 조건. 하나만 열면 원격 스캔은 아무 증상 없이 죽어 있는다. 그래서 호출부가 `worktreeProjectPaths.contains(...)`로 **같은 질문**을 한다.
  - **조회 실패는 워크트리 삭제가 아니다 — 화면에서도**: 실패해도 캐시가 직전 성공 목록을 유지하고, "지금 다시 읽어라"는 `invalidateCache`가 아니라 **`expireCache`**다. 엔트리를 지워버리면 이어지는 조회가 실패했을 때 남는 게 없고, `groupSessions`가 프로젝트 하나로 재그룹핑해서 워크트리에 서 있던 선택이 아무것도 못 맞춘다(`visibleSessions`가 빈 배열) — 메인 영역이 빈다. 원격은 일상적으로 끊기므로 이게 기본 경로다.
  - **원격 생성은 스크립트 한 번**: `$HOME` 전개·이름 충돌 확인(exit 3)·`git worktree add`·만들어진 경로 출력이 모두 원격에서 한 번에 일어난다. `'~/worktrees'`는 따옴표 안에서 전개되지 않으므로 루트만 `remoteRootExpression`이 따로 다룬다.
  - **삭제는 git이 성공한 뒤에 탭을 닫는다**(로컬도 동일). 순서가 반대면 삭제에 실패해도 터미널만 잃는다. 그래서 삭제 테스트는 `/tmp`의 가짜 경로가 아니라 **진짜 git 워크트리** 위에서 돈다 — 가짜 경로에서는 git이 실패해 테스트가 아무것도 검증하지 못한다.
  - **자식 프로세스는 `Subprocess.run` 하나로 띄운다.** 예전엔 7곳이 각자 다른 방식으로 기다렸고, 그중 둘은 이 리포가 **다른 파일에서 이미 진단하고 고친** 버그를 그대로 갖고 있었다.
    - **두 파이프를 동시에 비운다**: stdout부터 끝까지 읽으면 자식이 stderr 64KB를 채우는 순간 교착한다. 우리 원격 워크트리 생성 스크립트가 `git worktree add`의 출력을 **일부러 stderr로 보내므로**(`1>&2`), 가장 수다스러운 명령이 두 번째로 읽히고 있었다.
    - **`terminationHandler`는 `run()` 전에 단다**: `waitUntilExit()`는 *부르는 스레드의* 런루프를 돌고 `await` 뒤에는 다른 스레드에서 재개될 수 있다. 반대편 함정도 같다 — 자식이 이미 끝난 뒤에 핸들러를 달면 Foundation은 부를 의무가 없고, continuation 하나가 안 깨어나면 **이후 모든 워크트리 refresh가 영원히 대기한다**(줄을 서므로).
    - **데드라인은 항상 있다**: 원격에만 있었다. `index.lock`에 막힌 로컬 git이 같은 줄을 통째로 세웠다.
  - **동시 ssh는 4개까지**, `ControlMaster`는 쓰지 않는다(고아 마스터·소켓 경로 길이·dead socket 재사용을 들이는 대가가 지연시간 절약보다 크다). refresh는 겹치면 버리지 않고 **줄을 선다** — 버리면 워크트리 생성/삭제 직후의 refresh가 사라진다.

## Project Groups

프로젝트는 사용자가 만든 **그룹**에 묶을 수 있다(`ProjectGroups`, UserDefaults `projectGroups` 키 하나에 JSON). 어느 그룹에도 없는 프로젝트는 **기본 그룹**이고, 기본 그룹은 저장되지 않으며(= 나머지 전부) **헤더를 그리지 않는다** — 그룹을 하나도 안 만든 사이드바는 예전과 똑같다. 명명 그룹이 위, 기본 그룹이 맨 아래.

- **그룹 안의 순서는 `projectOrder` 그대로다.** 그룹은 소속만 말한다. 그래서 그룹에 넣으면(헤더에 드랍·메뉴·새 그룹) 전역 순서의 **끝**으로 옮겨 그 그룹의 마지막이 된다.
- **드랍 위치가 곧 그룹이다**: 행 위 = 그 행의 그룹, 헤더 = 그 그룹 끝, 목록 아래 빈 공간 = 기본 그룹(맨 아래에 그려지므로).
- **그룹을 지우면 라벨만 지운다** — 프로젝트는 기본 그룹으로 돌아간다. 사라진 그룹을 가리키는 소속은 기본 그룹으로 읽는다(`groupID(of:)`).
- **접힌 그룹은 `Cmd` 숫자를 받지 않는다**(사용자 선택). 워크트리 접힘은 번호를 안 바꾸는 것과 반대다 — 그룹은 화면 밖이고, 9개 숫자를 보이는 곳에 쓰는 게 낫다고 골랐다.
- **헤더와 프로젝트 행은 한 `ForEach`의 형제다**(`SidebarItem`). 헤더 밑에 중첩하면 프로젝트 행이 최상위 id가 아니게 되어 `scrollTo`가 조용히 못 찾는다 — 위 "스크롤은 2단계다"와 같은 함정.
- **`AppModel`이 `defaults`를 주입받는다.** 테스트 호스트는 진짜 앱과 도메인을 공유해서, 예전 재정렬 테스트가 개발자의 `projectOrder`를 매번 지웠다. 그룹엔 사용자가 적은 이름이 들어가므로 테스트는 `UserDefaults(suiteName:)`만 쓴다.
- **검증 주의**: osascript의 AX `click`은 헤더의 `onTapGesture`를 부르지 않는다(실측 — 상태 불변). 진짜 마우스 이벤트(`CGEvent`)로 눌러야 접힘이 토글된다.

## Moving Tabs Between Worktrees

탭을 사이드바의 워크트리/프로젝트 행으로 드래그하거나 탭 우클릭 → Move to…로 **소속만** 옮긴다(`moveSession`). 같은 호스트끼리만 — 로컬↔로컬, ssh는 같은 user@host:port(`onSameHost`, 세션의 `targetLabel`이 아니라 **소속 프로젝트끼리** 비교한다). 셸은 그대로라 cwd가 다른 워크트리면 visiting 알약이 말한다. 프로젝트 행에 떨어뜨리면 main 워크트리다 — 접힌 행이 곧 그 워크트리이므로.

- **코어는 `updateSessionWorkspace` 하나이고 `project_id`를 같이 바꾼다.** 복원이 프로젝트 단위로 읽으므로(`sessionsForProject`), 워크스페이스만 바꾸면 다음 실행에 탭이 옛 프로젝트로 돌아간다.
- **활성 탭을 옮기면 사용자는 남고 탭만 간다**: `activeSessionID.didSet`이 탭의 워크트리로 사이드바를 끌고 가므로, 탭 닫기와 같은 왼쪽-이웃 규칙(`leftNeighbour`)으로 먼저 넘긴 뒤 재그룹핑한다.
- **드래그 페이로드는 JSON이다 — 커스텀 UTType이 아니라.** `UTType(exportedAs:)`는 번들이 선언하지 않으면 **드랍 쪽이 조용히 무시한다**. 드래그 프리뷰는 소스 쪽 일이라 멀쩡히 떠서, 기능이 죽었는데 살아 보인다.
- **한 뷰에 `dropDestination`은 하나다.** 가장 안쪽 것이 **모든** 드래그를 이기고, 못 읽는 페이로드는 그냥 삼킨다 — 타입별로 하나씩 쌓으면 순서와 무관하게 한쪽이 죽는다(양방향 다 재봤다). 프로젝트 행이 재정렬(String)과 탭(JSON)을 `ProjectRowDrop` union 하나로 받는 이유다.
- **호버 중에는 페이로드를 못 읽는다.** 재정렬 줄이냐 이동 링이냐는 드랍 전에 정해야 하므로 `dragIsTab`이 드래그 페이스트보드(`NSPasteboard(name: .drag)`)를 직접 본다.
- 터미널 위에 놓친 드랍은 무해하다 — Ghostty가 JSON 페이로드를 붙여넣지 않는 것을 실제 드래그로 확인했다(2026-08-31).
- **알려진 대가**: 크로스 프로젝트로 옮긴 탭은 재시작 후 `created_at` 순서로 다시 선다. Move to…의 다른 프로젝트 워크트리 목록은 스캔 캐시에서 오므로, 키 인증이 안 되는 원격 호스트는 항목이 안 뜬다(사이드바 트리와 같은 한계).

## New Worktree (issue → Claude)

프로젝트 우클릭 → New Worktree… (탭바에도 버튼이 있었지만 2026-09-02 뺐다 — 우클릭이면 충분) → 시트에 **issue를 적으면** headless `claude -p`가 프로젝트 디렉터리에서 브랜치명을 지어 워크트리를 만든다(`ClaudeWorktreeCreator`, 도구는 `--allowedTools "Bash(git:*)" Read Glob Grep`으로 제한, 데드라인 180초). 응답 마지막 줄의 `WORKTREE_PATH:` 마커가 앱과의 계약이다 — 마지막 마커 줄만 믿고, 없거나 실재하지 않는 경로면 출력 꼬리를 에러로 보여준다. 성공하면 앱이 issue를 **임시 디렉터리의 mission 파일**로 남기고(워크트리 안이 아니라 — 실수 커밋할 untracked가 없다), 새 워크트리에 `claude '<mission 경로> 를 읽고 작업을 시작해줘' --add-dir <mission 디렉터리>` 탭을 연다. 로컬 프로젝트만.

- **`--add-dir <directories...>`는 가변 인자다**: positional 프롬프트를 그 뒤에 두면 **디렉터리로 삼켜져 claude가 빈 채로 뜬다**. 프롬프트가 먼저다. `--print`에서는 "Input must be provided" 에러로 드러나지만 대화형에서는 조용히 죽는 종류라, 유닛 테스트가 명령 문자열의 순서를 고정한다.
- **마커 경로는 git이 해소한 철자다**(`/private/tmp/…`): 스캔의 정규화 철자와 다르면 워크스페이스가 둘이 되어 **새 탭이 어느 행에도 안 보인다**. `WorkspaceAddress(…).storageKey`로 경계에서 한 번 정규화한다 — 위 "주소는 git이 부르는 대로 쓴다"의 headless판.
- **claude 바이너리는 로그인 셸로 찾는다**(`$SHELL -lc 'command -v claude'`, 캐시): GUI 앱의 PATH에는 없다.
- 생성 중 취소는 결과를 버리는 것이다: 프로세스는 데드라인까지 스스로 정리되고, 그 사이 완성된 워크트리는 폴링이 발견한다.
- **알려진 대가**: 새 워크트리의 첫 claude는 폴더 신뢰 다이얼로그를 먼저 묻는다. mission 파일명은 워크트리 디렉터리명만 키라서 이름이 같은 워크트리가 두 프로젝트에 있으면 서로 덮어쓴다 — 읽고 나면 역할이 끝나는 파일이라 실해는 없다.
- **원격(ssh) 프로젝트도 된다** — claude가 **저쪽에서** 돈다. 생성 스크립트와 mission 기록이 각각 ssh 왕복 하나씩이고(`remoteCreationScript`/`remoteMissionScript`, `/bin/sh -c` 한 단어로 감싸서), 탭은 `sshCommand(running:)`으로 원격 claude를 직접 exec한다. 키 인증(BatchMode)과 원격에 claude 설치가 전제이고, 실패는 시트에 ssh stderr로 뜬다.
  - **claude는 `"$SHELL" -lic`로 찾는다 — `-lc`가 아니라.** PATH 추가가 `.zshrc`(대화형 전용)에 사는 기계에서 `-lc`는 claude를 못 본다. 로컬에서 `-lc`가 통과하는 건 부모 셸의 PATH를 물려받아서일 뿐, ssh의 새 환경에서 바로 죽는다 — localhost로 재현했다. 수다스러운 rc 출력은 `tail -1`로 자른다.
  - 마커가 주는 원격 raw 경로는 `address(forRemotePath:).storageKey`로 URI가 되어 파일되고, `last_cwd`에는 raw 그대로 — 두 네임스페이스 규칙 그대로다.
  - macOS의 `$TMPDIR`는 슬래시로 끝난다 — 안 떼면 모든 경로에 `//`가 박힌다(`${d%/}`).

## ssh 옵션은 `--` 앞에 (v1.2.0 회귀)

`sshCommand()`가 `-t`를 **`-- host` 뒤에** 붙이고 있었다. `--`는 옵션 파싱의 끝이라 그 뒤의 `-t`는 옵션이 아니라 **원격 명령의 첫 단어**가 되고, 원격 셸이 `bad option string: '-t /bin/sh -c …'`로 죽는다 — **명령을 싣는 모든 ssh 탭**(새 원격 세션·복원·replay)이 여는 순간 깨지는 회귀이고, `--` 방어를 넣은 39fb7ea(v1.2.0 포함)가 만들었다.
- 스텁 ssh 테스트는 **argv 순서를 그대로 고정하고 있어서** 못 잡았다 — argv가 어떻게 생겼는지는 봐도, 원격 셸이 그걸 어떻게 읽는지는 스텁이 모른다. 실제 `ssh localhost` 왕복(E2E)에서만 드러났다.
- 규칙: 옵션(`-p`, `-t`)은 전부 `--` 앞, `--` 뒤는 목적지와 명령뿐. `test_the_remote_command_reaches_ssh_as_a_single_argument`가 순서를 고정한다.

## Keyboard Shortcuts

앱 단축키는 **반드시 `AppShortcuts.swift`의 `AppShortcut`에 케이스로 선언**하고 `.keyboardShortcut(.그케이스)`로 쓴다. 시트 안의 `.defaultAction`/`.cancelAction`은 메뉴 단축키가 아니므로 예외다.

- **왜**: 터미널이 메뉴보다 먼저 키를 본다. `KeyEventRouter`가 `forwardToKeyDown`으로 보내는 조합은 메뉴 아이템이 **아예 안 눌리고** 터미널에 raw 이스케이프만 찍힌다. 액션 함수 테스트로는 절대 안 보인다 — `Cmd+Ctrl+S`가 그래서 오래 죽어 있었다.
- **라우터 기준**: Ctrl 단독은 셸, Cmd+Ctrl은 메뉴.
- **게이트 2겹**:
  - `test_every_app_shortcut_reaches_the_menu` — 선언된 모든 조합이 `.delegateToSuper`인지 검사하고 실패 시 어느 단축키인지 이름을 찍는다. 충돌 검사도 함께.
  - pre-commit 훅이 인라인 `keyboardShortcut("…"`을 거부한다. 표를 우회하면 테스트가 볼 수 없기 때문.
- **3겹째 (pre-push, XCUITest)**: `test_cmd_ctrl_s_toggles_the_sidebar_with_a_terminal_open`이 실제 앱에서 조합을 눌러 동작까지 확인하고, `test_declared_commands_are_wired_to_menu_items`가 선언만 하고 Button에 안 붙인 경우를 잡는다.
  - **터미널이 열려 있어야 재현된다.** `performKeyEquivalent`는 윈도우 뷰 트리를 훑으므로 세션이 없으면 가로챌 Ghostty surface가 없어 버그가 숨는다. 이 조건을 빼먹으면 테스트가 통과하면서 아무것도 못 잡는다.
  - UI 테스트는 앱을 띄우고 포커스를 뺏어서 pre-commit이 아니라 **pre-push**에 있다.
  - `testmanagerd`가 오래 떠 있으면 "Timed out while enabling automation mode"로 러너가 안 뜬다. 내리면 launchd가 다시 만든다(SIP 때문에 `launchctl kickstart`는 막힌다). **`kill -9`여야 한다** — 그냥 `kill`은 아무 말 없이 실패하고 PID가 그대로 남아, 고친 줄 알고 다시 돌렸다가 같은 오류를 두 번 본다.
  - 화면이 **잠겨 있으면** 러너가 아예 초기화되지 않는다(`LocalAuthentication Code=-4 "System authentication is running."`). 잠금 화면의 인증 세션이 자동화를 막는 것이라 우회할 방법이 없다 — 풀고 돌려야 한다.
  - **한글 자판이 켜져 있으면 글자 단축키 테스트가 통째로 실패한다.** `typeKey("n", .command)`는 *문자* `n`을 현재 레이아웃에서 그 문자를 내는 물리 키로 되짚어 누른다 — **세벌식 390**에서는 그게 다른 키라(혹은 없어서) 앱은 다른 조합을 받는다. 앱은 멀쩡하다: 같은 순간 `osascript`로 **`key code 45`(물리 N) + Cmd**를 보내면 New Project 시트가 정상적으로 열리고, `keystroke "n" using command down`은 안 열린다(실측, 2026-09-04).
    - **증상이 앱 버그와 구분되지 않는다**: `test_cmd_ctrl_s_toggles_the_sidebar_with_a_terminal_open`이 "터미널이 chord를 삼켰다"고 말하는데, 그건 이 파일이 문서화한 **진짜** 회귀의 메시지와 같은 문장이다. 실제로 v1.2.4 검증 때 이걸 앱 회귀로 오판할 뻔했다.
    - **가려내는 법**: 숫자 단축키(`Cmd+1/2`)와 `key code`는 레이아웃과 무관하게 통과한다. 글자 chord만 실패하면 자판을 의심할 것 — 라우터는 `Cmd+N`·`Cmd+Ctrl+S`·`Cmd+1`을 전부 `.delegateToSuper`로 똑같이 보내므로 라우터 탓일 수 없다.
    - **돌리기 전에 입력 소스를 ABC로 바꾼다.** 세벌식에서 13개 중 4개가 실패하던 것이 ABC로 바꾸자 **13개 전부 통과(skip 0)** 했다 — 코드는 한 줄도 안 건드리고. 안 바꾸면 그 4개가 영구히 빨간불이고, 그게 진짜 회귀를 덮는다.
  - `osascript` 기반 `UIVerificationTests`(`TEST_RUNNER_UI_VERIFICATION=1`)는 이 macOS에서 `entire contents of window 1`이 **0을 돌려주어** 사실상 죽어 있다. `static texts of window 1`처럼 직접 지정하면 읽힌다. 눈으로 확인할 일이 있으면 `screencapture`(화면 기록 권한 필요) 쪽이 낫고, 진짜 게이트는 XCUITest다.

### 포커스는 표면이 스스로, 커밋이 끝난 뒤에 가져간다

새 탭이 가끔 키보드를 못 받고, 안쪽을 클릭하면 살아나던 버그. 포커스를 주장하는 곳은 이제 `GhosttyTerminalSurfaceView.claimFocus()` **하나**이고(게이트: `test_only_the_surface_view_claims_the_keyboard`), 규칙은 `TerminalFocus.shouldClaim`에 값으로 있다.

- **일회성이면 안 된다**: `updateNSView`는 새로 삽입된 뷰에 대해 **언제나 `window == nil`일 때** 돈다(실측). 거기서 부른 `makeFirstResponder`는 조용한 no-op이고, SwiftUI는 **representable 자기 입력이 바뀔 때만** `updateNSView`를 다시 부른다 — 무관한 `@Published`가 5번 바뀌어도 0번이었다(실측). 그래서 한 번 놓치면 10초 폴링도, cwd 보고도, git 조회도 낫게 하지 못하고 **클릭할 때까지 영구히** 먹통이다. 그래서 뷰가 `viewDidMoveToWindow`·`viewDidUnhide`에서 다시 주장한다.
- **동기로 주장하면 안 된다**: 시트가 떠 있는 동안 탭을 바꾸면, `viewDidUnhide` 안에서 얻은 first responder를 **같은 SwiftUI 커밋이 되돌린다**(나가는 뷰의 `updateNSView`가 그걸 숨기는 순간 `resignFirstResponder`). 포커스는 창에 남고 회복되지 않는다 — 고치려던 증상 그대로다. 순수 AppKit은 형제에게 이러지 않으므로 SwiftUI의 장부다. 그래서 `DispatchQueue.main.async`로 커밋 밖에서 주장한다.
- **조건은 실행 시점에 다시 묻는다**: 블록이 도는 사이 탭이 바뀌었을 수 있고, **AppKit은 숨겨진 뷰도 first responder로 받아준다**(실측 — 거절하지 않는다). 안 물으면 키보드가 보이지 않는 탭에 앉는다.
- **`isActiveTab`은 `!isHidden`으로 대체되지 않는다**: 한 번도 마운트된 적 없는 표면은 숨겨져 있지도 않다. 둘은 다른 질문이다.
- **나가는 탭은 키를 삼키지 않는다**: 숨기는 순간 AppKit이 회수하고 **창**이 받는다(실측). 그래서 증상이 "다른 탭에 찍힌다"가 아니라 "아무 데도 안 간다"였다.
- **`AppModel.focusActiveTerminal()`은 지웠다**: `asyncAfter(0.15)` 타이머라 FIFO가 아니었고(150ms 안에 탭을 바꾸면 숨겨진 표면에 내려앉는다), 빈 화면의 버튼 두 곳에만 붙어 있어 정작 가장 흔한 경로인 `Cmd+T` → 세션 선택 → New Terminal은 보호하지 못했다.
- **libghostty에게도 알린다**: `become/resignFirstResponder`가 `ghostty_surface_set_focus`를 부른다(공식 `SurfaceView_AppKit.swift`와 같은 자리). 아무도 안 알려주던 동안 libghostty는 모든 표면이 포커스를 가졌다고 믿었고, **타이핑이 안 되는 탭이 커서를 멀쩡히 그렸다** — 눈으로 구분할 수 없던 이유다.
- **미러는 libghostty처럼 `true`로 태어난다**: 표면은 focused로 만들어지고(`renderer/Thread.zig`) `set_focus(false)`를 받아야만 display link를 멈춘다. 미러가 `false`로 시작하면 프로젝트를 열 때 한꺼번에 만들어지는 나머지 탭에는 그 호출이 **영영 안 가서**, 안 보는 탭마다 vsync로 그린다 — 사용자 기계에서 표면 14개 중 13개, 배터리 메뉴의 "Using Significant Energy". 그래서 생성 직후 `false`를 한 번 민다.
  - **창의 key 알림도 듣는다**: 다른 앱으로 가도 창은 first responder를 놓지 않아(`AppKitResponderAssumptionTests`) `resignFirstResponder`가 안 울린다. 공식 Ghostty의 `syncFocusToSurfaceTree`와 같은 식(`isKeyWindow && firstResponder === self`)으로 다시 계산한다.
  - **오라클은 스레드 수다**: `sample <pid> 2`의 `CVDisplayLink` 스레드 — 배경이면 0. 앞이면 1이었지만 b58ef1d67부터는 idle이면 앞이어도 0이고(display link를 idle에 멈춘다), 보이지만 포커스 없는 탭도 출력 중이면 1일 수 있다. 회귀가 아니다. sudo가 되면 `spindump`의 renderer 우선순위(46 = libghostty가 포커스로 믿음, 37 = 아님)가 표면별로 말해준다. 유닛 테스트 환경은 표면을 못 만들어 소스 게이트뿐이다. 진단 전체: `docs/2026-09-15-idle-tab-battery-drain.md`.
- **오라클**: 유닛 테스트로는 순서를 못 본다. `Cmd+T` → New Terminal 직후 바로 타이핑, 그리고 **선택 다이얼로그가 떠 있는 동안 탭을 바꿨다가 닫고** 타이핑 — 둘 다 그 탭에 글자가 들어가야 한다. 잠긴 화면에서는 검증이 성립하지 않는다(창이 key가 안 된다).

### 모디파이어 키는 누름/뗌을 가려 보낸다 (kitty keyboard protocol)

`flagsChanged`(Shift·Ctrl·Alt·Cmd·CapsLock 변화)는 **누름인지 뗌인지 판정**해 `GHOSTTY_ACTION_PRESS`/`RELEASE`를 보낸다(`modifierKeyAction`, `KeyEventRouter.swift`). 예전엔 항상 PRESS였다.

- **왜 오래 안 보였나**: 옛 인코딩은 맨 모디파이어를 바이트로 만들지 않으므로 뗌을 PRESS로 보내도 아무 증상이 없다. 그런데 TUI가 **kitty keyboard protocol**을 켜면(atuin의 검색 TUI가 켠다 — 바이너리에 `PushKeyboardEnhancementFlags`) 모든 키의 누름·뗌이 바이트가 되고, Shift 뗌이 "두 번째 누름"으로 도착해 TUI 입장에선 **Shift가 영영 안 떨어진 키보드**가 된다. 사용자 보고: "atuin 깔자마자 입력이 이상하고 텍스트 버퍼가 남은 느낌".
- **좌/우 구분과 device bit**: AppKit의 `.shift` 플래그는 어느 쪽 Shift인지 안 알려주고, 둘 다 눌렀다 하나만 떼면 플래그가 그대로 켜져 있다. `NSEvent.modifierFlags.rawValue`의 IOKit device bit(`NX_DEVICER*KEYMASK`)로 눌린 쪽을 판정한다 — 공식 Ghostty `SurfaceView_AppKit.swift`의 `flagsChanged` 판정표를 순수 함수로 옮긴 것.
- **바이트 오라클로 검증한다**: atuin 없이도 합/불이 갈린다. 탭에서 `printf '\e[>11u'; cat -v`로 kitty 모드를 켜고 맨 Shift를 눌렀다 뗀다. **뗌이 `^[[57441;1:3u`(release, `:3`)로 찍히면 통과**, `^[[57441u`(두 번째 press)면 회귀. 같은 각본을 **공식 Ghostty.app**에서 돌린 게 대조군이다(둘의 바이트 열이 일치해야 함 — 실측으로 일치 확인). kitty 모드에선 Ctrl+C조차 바이트라 `cat`이 안 죽으니, 끝낼 땐 탭을 새로 연다.
- **유닛 게이트**: `ModifierKeyActionTests`가 4종 모디파이어 × 누름/뗌 × 좌/우 device bit를 공식 판정표와 대조한다. 실제 키 이벤트가 필요한 E2E는 위 바이트 오라클(수동)로 남긴다 — `ssh -t` 회귀와 같은 교훈이다.
- **테스트용 셸 환경**: oh-my-zsh+atuin 재현은 개발자 홈을 안 건드리고 1회용 HOME으로 만든다 — `/tmp`에 `.oh-my-zsh` clone + `.zshrc`에 `eval "$(atuin init zsh)"`, 탭에서 `env HOME=/tmp/… ATUIN_SESSION=$(atuin uuid) exec zsh -il`.

## Terminal State Detection

Process detection + screen parsing replaces the old hook system:
- **Level 1**: `proc_listchildpids(shellPID)` — child process = running
  - **Read its return value the way libproc means it.** With no buffer it answers a buffer *size* (1025 for any pid); with a buffer it answers a *count* of pids, not bytes. The code read it the other way round both times, so `hasChildProcesses` was always true and `childPIDs` was always empty. `_shellPID` was never captured, Level 1 never ran, and no local tab could say `running` because of a child (found 2026-10-18). `TerminalStateDetector.childPIDs` is the only reader now.
  - **The PID we catch is `login(1)`'s**, not the shell's: Ghostty starts every tab through it, and login always has a child. `GhosttyTerminalHost.shell(startedBy:)` steps down to the shell. It reads the name from the `sysctl` process table, because `proc_name` can't read root-owned login.
- **Level 2**: `extractSnapshot()` screen pattern matching — shell prompt = idle, `>` + `?` = needsInput
- 5s debounce on active session output, 10s polling for inactive sessions
- `TerminalStateDetector` is a pure-function enum for testability
- **Asked prompts outrank Level 1** (`docs/2026-10-18-input-wait-detection.md`). An agent waiting on an answer is still a running child, so Level 1 alone never said `needsInput` for one.
  - **Claude Code posts OSC 777** (`GHOSTTY_ACTION_DESKTOP_NOTIFICATION`, mapped by raw surface pointer like OSC 7) → `sessionsAwaitingAnswer`. It holds until a key reaches that tab or the screen reads as a shell prompt again (asker killed without an answer).
  - **Codex sends nothing** (measured: no OSC 9/777, no BEL, even with `tui.notifications`). A child plus its footer `Press enter to confirm or esc to cancel` in the last 10 lines = `needsInput`.
  - **Remote**: ssh doesn't carry `TERM_PROGRAM`, and Claude Code's `auto` channel goes silent without it, so `remoteCommand` exports `TERM_PROGRAM=ghostty`.
  - **Known limit**: Ghostty rate-limits notifications app-wide (1/s, identical text 5s). Two tabs asking together lose the second one, and that tab reads `running`, as it did before.

## Session Restore

탭의 정체성은 "셸 프로세스"가 아니라 "일하던 자리"다. 프로세스는 앱과 함께 죽고, 자리를 복원한다.

- **순서는 연 순서다**: `store.zig`의 `sessionsForProject`가 내주는 배열이 곧 탭바의 왼쪽→오른쪽이고, 복원도 그 순서로 다시 연다. 그래서 `order by created_at asc`다 — `updated_at`으로 정렬하면 rename이나 `cd` 한 번에 탭이 자리를 옮기고, 실행 중엔 오른쪽에 붙던 새 탭이 프로젝트를 다시 읽는 순간 맨 왼쪽으로 튄다. 인메모리 `liveSessions`는 append(오른쪽)이므로 스토어가 내림차순이면 둘이 어긋난다.
- **탭을 닫으면 왼쪽 이웃으로 간다**(`terminalHostDidClose`). 눈이 이미 거기 있으므로. 예전엔 "남은 것 중 첫 번째"라서 어느 탭을 닫든 맨 왼쪽으로 튀었다 — 일하던 탭을 닫으면 탭바 반대편으로 던져지고 걸어 돌아와야 했다. 맨 왼쪽 탭은 왼쪽이 없으니 오른쪽에게 넘긴다.
  - **테스트는 세 번째 탭을 닫아야 한다**. 두 번째를 닫으면 "맨 왼쪽"이 곧 "왼쪽 이웃"이라 옛 코드로도 통과한다.
- **cwd 추적**: Ghostty `GHOSTTY_ACTION_PWD`(OSC 7) → `AppModel.sessionDidReportCwd` → `last_cwd`. 값이 실제로 바뀔 때만 store에 쓴다.
  - OSC 7은 Ghostty **shell integration이 주입돼야** 나온다. 빌드 페이즈가 `vendor/ghostty/zig-out/share/ghostty/shell-integration`을 `Contents/Resources/ghostty/`로 복사하고, `GhosttyRuntime.initialize()`가 `ghostty_init` **전에** `GHOSTTY_RESOURCES_DIR`를 거기로 설정한다. 이게 빠지면 cwd 추적이 조용히 죽는다.

### 한글 글꼴은 설정에 적는다 — 찾아낸 글꼴은 한 번 실패하면 영영 없다

`TerminalFontSettings.buildConfigString()`이 `font-family`를 **두 줄** 낸다: 사용자의 글꼴 다음에 한글 글꼴(`Apple SD Gothic Neo`, 없으면 `AppleGothic`). Ghostty에서 `font-family`를 반복하면 교체가 아니라 **fallback 추가**이고, 첫 줄이 primary(메트릭·ASCII의 출처)다.

- **왜**: 기본값 Menlo에는 한글 글리프가 **하나도 없다**. 컬렉션에 없는 코드포인트는 Ghostty가 CoreText로 찾아오는데, 그 탐색은 실패할 수 있고 **실패가 캐시된다** — `SharedGrid.getIndex`의 주석 그대로 "this even caches negative matches". 그리고 그 grid는 **앱의 모든 surface가 공유한다**. 한 번 놓치면 재실행 전까지 모든 탭에서 한글이 사라진다.
- **증상이 데이터 손실처럼 보인다**: 못 찾은 글리프는 그려지지 않을 뿐 셀은 그대로 두 칸을 먹는다. 그래서 **배치는 멀쩡한 채 한글만 공백**이고, ASCII·박스문자(`─`는 Ghostty의 sprite font)·`▶`·`❯`(Menlo가 갖고 있다)는 멀쩡히 남는다. 스냅샷·스토어·재생 payload에는 한글이 그대로 들어 있다 — 바이트를 쫓으면 아무것도 안 나온다.
- **복원이 이걸 드러내는 이유**: 이전 화면 재생이 앱이 뜨는 그 순간에 **한 화면치 한글을 한꺼번에** 들이민다. 사용자 보고도 "껐다 켜서 리스토어하면 가끔"이었다.
- **설정에 적은 얼굴이 discovery보다 먼저다 — 실측**: 둘째 줄을 `Nanum Myeongjo`로 바꿔 복원시키니 재생된 한글이 **명조로** 그려졌다(탐색이 골랐다면 고딕이다). 이 한 장이 "우리가 적은 줄이 실제로 쓰인다"의 증거이자, **공백 있는 글꼴 이름이 따옴표 없이 파싱된다**는 증거다 — 실제로 싣는 이름(`Apple SD Gothic Neo`)이 세 단어인데, 그게 안 먹히면 조용히 옛 동작으로 돌아가고 게이트는 전부 초록이다. 고딕으로는 이 구분이 안 된다(탐색이 고르는 것과 같은 얼굴이라).
- **한글만 답하는 게 아니다**: Apple SD Gothic Neo는 Menlo에 없는 かな·漢字·`①`·`「`도 갖고 있어, 이제 그것들도 **탐색이 고르던 얼굴 대신** 이 글꼴로 나온다. 무작위보다 결정적인 쪽을 택한 거래다. 일본어 로케일은 `resolvedFontFamily()`가 JP 글꼴을 primary로 잡으므로 영향이 없고, Menlo를 쓰면서 일본어를 읽는 사람만 얼굴이 바뀐다. `font-codepoint-map`으로 한글만 좁히는 길은 **없다** — 그 경로는 `getIndexCodepointOverride`가 다시 discovery를 타므로 지금 고치는 그 실패에 똑같이 노출된다.
- **게이트**: `TerminalFontSettingsTests`가 config에 적힌 이름들 중 하나가 **실제로 `가` 글리프를 갖는지** `CTFontGetGlyphsForCharacters`로 확인한다. 이름만 비교하는 테스트는 macOS가 모르는 글꼴 이름을 적어도 통과한다.
- **재현하지 못한 것**: 탐색이 *왜* 실패하는지는 못 밝혔다. 이 수정은 실패할 수 있는 탐색을 경로에서 **뺀** 것이지 고친 게 아니다. 같은 함정이 이모지·일본어·중국어에도 그대로 있다 — 그 글꼴들은 아직 안 적었다.

### terminfo도 번들에 넣는다 — TERM=xterm-ghostty의 해석본

libghostty는 `resources_dir`이 있으면 **무조건** `TERM=xterm-ghostty`를 셸에 넣고, `TERMINFO`를 **`dirname(GHOSTTY_RESOURCES_DIR)/terminfo`**로 계산한다(`Exec.zig`) — 존재 확인 없이. 우리가 `GHOSTTY_RESOURCES_DIR`를 `Resources/ghostty`로 설정하므로 `TERMINFO = Resources/terminfo`다. **그 디렉터리가 번들에 없으면** ncurses/ZLE가 그 터미널 타입을 못 읽어 백스페이스·라인 편집이 화면에서 어긋난다(셸 버퍼는 멀쩡, 화면만 — 커서가 오른쪽으로 가고 지운 글자가 남는다). 그래서 빌드 페이즈가 `zig-out/share/terminfo`를 **`ghostty/`의 형제**로(안이 아니라) 복사한다 — Exec.zig가 형제로 가정하므로. (이슈 #2, 2026-09-02)

- **왜 릴리즈까지 갔나 — 그리고 개발자가 못 본 진짜 이유**: `resourcesdir.zig`는 release에서 `GHOSTTY_RESOURCES_DIR`을 검사 없이 채택하고 Debug는 sentinel 탐색 실패 **후** 채택한다(`:111-120`) — **Debug도 결국 채택한다**. 그러니 "Debug는 재현 안 됨"은 틀렸다(실측: Debug 번들의 `TERMINFO`도 죽은 경로를 가리켰다). 진짜 경계는 **"발견 가능한 xterm-ghostty terminfo DB가 있는 기계인가"**다 — Ghostty.app을 써본 기계는 `~/.terminfo/78/xterm-ghostty`가 있어 ncurses가 fallback으로 가려준다. 신고자는 Ghostty가 없어 재현됐다. **검증할 땐 반드시 `HOME` 격리 + `TERMINFO_DIRS` 언셋**으로 그 fallback을 치워야 한다 — 안 하면 `infocmp OK`에 속는다(이 기계에서 실제로 그랬다).
- **sentinel 철자는 우리가 고른 게 아니다**: macOS는 `terminfo/78/xterm-ghostty`(`78`=`x`의 16진), 리눅스는 `x/xterm-ghostty`. `resourcesdir.zig:64`가 하드코딩한다. 게이트가 이 경로를 쓴다.
- **빌드 페이즈는 fail-closed**: terminfo(`78/xterm-ghostty`)나 shell-integration이 없으면 **`exit 1`**(예전엔 경고+`exit 0`). stale `zig-out`이면 둘 다 없는 번들이 조용히 나왔다. 실패 메시지가 `scripts/build-ghostty.sh`를 가리킨다. `--delete`는 각 대상(`Resources/terminfo`, `Resources/ghostty`)으로 스코프된다 — 다른 리소스를 지우지 않게.
- **`setenv`는 그대로 둔다 — terminfo 존재로 게이팅하지 말 것**: `GHOSTTY_RESOURCES_DIR`이 nil이 되면 libghostty가 **shell integration(OSC 7)을 끄고**(`Exec.zig:796-799`) XDG_DATA_DIRS·MANPATH도 잃는다. terminfo만 번들에 넣으면 원래 setenv 경로가 그대로 옳다(TERM 해석 + integration 유지). "안전망"이라며 게이팅하면 방금 고친 cwd 추적을 죽인다(Codex 리뷰가 잡았다).
- **게이트**: `AppBundleMetadataTests`가 **빌드된 앱 번들**(`Bundle.main`, `TEST_HOST`)에서 `terminfo/78/xterm-ghostty` 존재+readable, `ghostty/shell-integration` 존재, terminfo가 ghostty의 형제인지 검사한다. 파일 존재만으론 부족해서 — 화면 렌더는 실셸이 `TERM`을 해석해야 드러나므로 — 검증은 `env -u TERMINFO_DIRS HOME=/빈곳 infocmp -A "$TERMINFO" "$TERM"`로 `cub1`까지 확인한다. 릴리즈는 `codesign --verify --deep --strict`로 terminfo 트리까지 서명 검증한다(심링크가 번들 밖을 가리키면 공증 전에 잡는다 — 현재 DB는 심링크 없음).
- **`project.yml`과 pbxproj를 같이 고친다**: pbxproj가 실제로 도는 것이지만 xcodegen(`build-macos.sh`)이 `project.yml`에서 재생성하므로, 한쪽만 고치면 되돌아간다(`ReleaseWorkflowTests`가 둘의 벌어짐을 감시한다).
  - **Apple `/bin/bash`에는 우리가 직접 심는다**: Ghostty는 macOS의 `/bin/bash`에 integration 주입을 **설계상 거부한다**(`shell_integration.zig` — SIP이 bash 3.2를 못 바꾸게 하는데, 그 bash는 주입이 딛는 ENV 기반 POSIX 시작이 죽어 있다). 로그인 셸이 그 bash인 기계에서는 로컬 탭의 OSC 7이 아예 없어 `last_cwd`가 탭 생성 시점에 얼어붙고, **복원이 언제나 프로젝트 폴더로 열렸다**(2026-09-02 elabs 증상과 정확히 일치 — 그 기계의 로그인 셸은 미확인). 그래서 surface 환경이 원격 리포터와 같은 `PROMPT_COMMAND` 문자열을 심는다(`RemoteCwdReporter.bashPromptCommand`, `GhosttyTerminalHost.terminalEnvironment`) — bash만 읽고 zsh/fish는 무시하므로 조건 없이 넣는다. 대가도 원격과 같다: 시작 파일이 `PROMPT_COMMAND`를 대입하면 리포터가 죽는다. 검증은 진짜 bash 3.2로 한다(`LocalCwdReporterTests`).
  - **GUI로 뜬 앱은 `$SHELL`을 안 본다**: Ghostty 설정 마무리가 `probable_cli`일 때만 `$SHELL`을 읽고(Finder/Dock 실행은 아님), 아니면 **passwd의 로그인 셸**을 쓴다. "내 셸은 zsh인데"가 터미널의 `$SHELL` 얘기라면 앱 안의 탭과 다를 수 있다 — 기준은 `dscl . -read ~/ UserShell`.
  - 임베디드 surface는 `ghostty_surface_userdata()`가 nil이다. 탭 식별은 raw surface 포인터 비교로 한다.
  - `sessionDidReportCwd`는 `liveSessions`가 아니라 **`allSessions`**를 본다. 선택되지 않은 프로젝트의 탭도 셸이 살아 있어 `cd`할 수 있고(그 탭에서 도는 에이전트), 좁은 목록을 읽으면 그 보고가 버려져 스토어에 낡은 경로가 남는다.
  - SSH 탭의 `cwd`는 **원격 경로 그대로** 넘긴다. 그 인자가 Ghostty의 working directory이면서 동시에 스토어에 기록되는 탭 위치다. nil로 바꾸면 다음 복원부터 자리를 잃는다. Ghostty는 열 수 없는 working directory를 경고 로그만 남기고 무시한다(`embedded.zig`).
  - **원격도 OSC 7을 보낸다 — 우리가 심어서**(`RemoteCwdReporter`). 예전엔 원격에 shell integration이 없어 `last_cwd`가 탭을 연 순간에 얼어붙었고, 원격에서 `cd`한 자리는 복원 때마다 사라졌다. 이제 접속 스크립트가 원격 셸의 시작 파일을 하나 놔두고 프롬프트마다 OSC 7을 찍게 한다.
  - **원격에 terminfo도 심는다 — 접속 시, 없을 때만**(`RemoteCwdReporter.terminfoInstaller`). ssh가 pty로 우리 `TERM=xterm-ghostty`를 전파하는데, Ghostty를 안 써본 원격 박스엔 그 terminfo가 없어 백스페이스·라인 편집이 저쪽에서 깨진다 — 로컬 번들 fix(위 "terminfo도 번들에")와 **별개**다(번들은 로컬 셸용, 원격은 원격 DB를 쓴다). nwork001·coin-dataset 둘 다 재현·해결 실증(2026-09-02).
    - **컴파일된 DB는 못 보낸다 — source를 보낸다**: 번들의 컴파일된 엔트리를 `infocmp -A <번들>/terminfo -x`로 source로 되돌려(`RemoteTerminfo.bundledSourceBase64`, 앱 버전당 한 번 캐시) **base64**로 실어 보내고(따옴표·`printf`·ssh를 무사통과), 원격 `tic`이 컴파일한다. `sshCommand(installingTerminfo:)`가 `cd` 뒤·exec/launcher 앞에 preamble로 끼운다.
    - **가드 둘 다 필수**: ① **멱등·비파괴** — `infocmp xterm-ghostty`가 이미 성공하면 아무것도 안 한다. Ghostty 유저의 박스엔 자기 것(더 새것일 수 있음)이 있고 `~/.terminfo`가 시스템 DB를 가리므로, 덮어쓰면 fix가 아니라 회귀다. **특히 원격이 mac이면** 이 가드가 원본을 지킨다. ② **옛 동작으로 degrade** — `tic`이 없거나 컴파일 실패면 조용히 아무것도 안 한다(`|| true`). 최악이 이 기능 전의 동작이다.
    - **게이트**: `RemoteTerminfoInstallerTests`가 진짜 `/bin/sh`+`tic`+`infocmp`로 (a) 없을 때 심고 (b) 있을 때 mtime 불변(스킵)을 검증한다 — 셸 시퀀싱이라 명령 문자열 테스트로는 안 보인다. E2E는 coin-dataset에서 지운 뒤 앱과 같은 base64로 재설치가 `FAIL→OK`가 됨을 확인했다.
    - **`running:` 경로(headless claude)에도 넣는다**: claude도 TUI라 원격 terminfo가 필요하다. 그래서 installer는 `run`이 있든(exec 직접) launcher가 붙든 양쪽 다 preamble로 실행된다.
    - 전제는 `RemoteCwdReporter`와 같다 — 키 인증(BatchMode)과 원격 `tic`. 비밀번호 호스트·`tic` 없는 호스트는 자동이 안 되고, 그게 degrade의 대상이다.
    - **payload는 URI다 — `$PWD`를 percent-encoding 해야 한다.** Ghostty는 OSC 7을 `std.Uri`로 파싱하고 경로를 **percent-decode** 한다(`termio/stream_handler.zig`). 날것으로 찍으면 `a%20b`라는 디렉터리가 `a b`로 돌아오고, 이름에 `#`나 `?`가 있으면 **거기서 잘린다**(각각 fragment·query 구분자라서). 탭의 cwd가 조용히 다른 디렉터리가 되고 다음 복원이 그리로 간다. Ghostty 자신의 통합은 인코딩한다 — 우리 재구현만 안 했다.
      - 패턴은 대괄호로 쓴다(`${p//[#]/%23}`): `\#`는 Swift raw string(`#"…"#`)에서 이스케이프로 읽히고, `?`는 셸 글로브 와일드카드라 어차피 감싸야 한다.
    - **인코딩 전에 제어 바이트를 지운다**(`${PWD//[[:cntrl:]]}`, fish는 `string replace -ra "[[:cntrl:]]" ""`). 디렉터리 이름은 신뢰할 수 없는 글자다 — BEL이 든 이름은 우리 OSC 7을 거기서 끝내고, 나머지(`ESC ]52;c;…`)가 **클립보드 쓰기**가 된다. 원격이면 남의 서버의 디렉터리 이름이 이 Mac의 클립보드를 쓴다. Ghostty 1.4.0이 자기 integration에서 고친 GHSA-2r63와 같은 구멍이었다.
      - **fish는 겹따옴표**: 함수 전체가 `-C '…'` 안에 있어 홑따옴표 패턴은 바깥 따옴표를 닫는다 — 경로가 빈 OSC 7이 나간다.
      - **테스트는 셸을 그 디렉터리에서 시작한다**: 대화형 bash 3.2는 파이프 stdin에도 readline을 돌려 `cd`로 치는 BEL·ESC를 먹고, `LANG`이 없으면 한글도 먹는다 — 리포터와 무관한 이유로 빨개진다. 비교는 바이트로(`OSC7Report`) — `String ==`은 한글의 NFC/NFD를 숨긴다.
      - **이 수정이 막는 범위는 리포터까지다.** bash 프롬프트의 `\w`는 이름을 날것으로 찍어서(`PS1='[\w]$ '`, Debian 기본), 같은 디렉터리가 프롬프트를 통해 주입한다. 번들 bash integration의 제목(`\w`)도 그렇다. 사용자 프롬프트는 우리가 못 고친다. zsh의 `%~`는 제어 바이트를 `^G`로 찍어 안전하다.
    - **hostname은 반드시 `localhost`다.** Ghostty는 local이 아닌 host의 OSC 7을 **버린다**(`termio/stream_handler.zig`의 `hostname.isLocal`). 원격 셸이 자기 `$HOST`를 찍으면 로그 한 줄 남기고 사라진다 — Ghostty 자신의 zsh 통합을 그대로 원격에 갖다 놔도 안 되는 이유이고, 이 한 글자가 기능 전체를 좌우한다.
    - **셸마다 주입 지점이 다르다**: zsh는 `ZDOTDIR`, bash는 `PROMPT_COMMAND`(환경변수), fish는 `-C`. 함수는 `exec`을 건너지 못하므로 zsh·fish는 시작 파일/초기 명령이라야 하지만, bash의 `PROMPT_COMMAND`는 문자열이라 환경변수로 건너간다 — 그게 bash를 로그인 셸로 만들 수 있는 유일한 이유다(아래). 모르는 셸은 그냥 셸을 연다 — 최악이 예전 동작이어야 한다.
    - **fish는 `fish_prompt`가 아니라 `--on-variable PWD`**다. `fish_prompt` 이벤트는 tty가 없으면 아예 안 뜨고, 어차피 우리가 알고 싶은 건 디렉터리가 바뀌는 순간이다.
    - **`/etc/zshrc`가 우리 두 파일 사이에서 돈다**: 그때의 `ZDOTDIR`로 `HISTFILE`을 잡으므로, 우리 `.zshrc`가 되돌려놓지 않으면 **원격 셸의 히스토리가 우리 캐시로 옮겨간다**. `.zshenv`는 반대로 되돌리면 안 된다 — zsh가 우리 `.zshrc`를 못 찾는다.
    - **끝나면 흔적을 지운다**: 우리 `.zshrc`가 마지막에 `CS_RC_*`를 unset하고, 원래 없던 `ZDOTDIR`(값이 `$HOME`)도 unset한다 — 남겨두면 탭의 모든 자식 프로세스가 물려받았다. 탭 안에서 `exec zsh`를 하면 리포터는 없다(새 zsh는 사용자 파일만 읽는다).
    - 시작 파일은 `~/.cache/codespark/shell`에 **고정 경로**로 둔다. `mktemp -d`는 그걸 읽은 셸만 지울 수 있어서, 프롬프트까지 못 간 접속마다 원격에 쓰레기가 쌓인다.
    - **테스트는 진짜 셸에 물린다**(`SSHConnectionInfoTests`). 이 기능의 실패는 전부 셸 시작 순서에 있고, 명령 문자열을 비교하는 테스트로는 한 개도 안 보인다 — 위의 HISTFILE 이동도 그렇게 잡혔다.
    - **알려진 대가**: Ghostty는 이 보고를 로컬 surface의 pwd로도 받으므로, ssh 탭의 proxy icon이 이 기계에 없는 경로를 가리킨다.
  - **원격 셸은 로그인 셸이다**(`exec $SHELL -l -i`). macOS의 기본 PATH는 `/usr/libexec/path_helper`가 만들고 그걸 부르는 건 `/etc/zprofile` 한 곳뿐이라, 로그인이 아니면 `/etc/paths.d/*`를 아예 안 읽는다 — `.zshrc`는 돌아서 `vi`가 `nvim`으로 별칭되는데 `nvim`은 PATH에 없는 상태가 된다. `~/.zprofile`·`~/.bash_profile`에 넣어둔 것(Homebrew 공식 안내 위치)도 전부 같이 사라진다. Ghostty가 로컬 셸을 `login(1)`으로 여는 게 정확히 이 이유이므로(`termio/Exec.zig`), 원격만 아니면 한 앱의 두 반쪽이 서로 다른 기계가 된다.
    - **`-l`은 셸마다 주입 지점과 다르게 충돌한다. 셋 다 재봤다**:
      - **zsh**: `.zprofile`과 `.zlogin`도 `$ZDOTDIR`에서 읽는다 — 우리 것. `.zprofile`은 `.zshenv`와 같은 왕복을 하는 시임을 하나 더 놔야 한다. **`.zlogin`은 필요 없다** — 우리 `.zshrc`가 이미 `ZDOTDIR`를 사용자에게 돌려준 뒤라 사용자 것이 그대로 잡힌다.
      - **bash**: 로그인 셸이 되는 순간 **`--rcfile`이 무시된다**. 그래서 훅을 환경으로 넘긴다. 대가: 시작 파일이 `PROMPT_COMMAND`를 이어붙이지 않고 **대입**하면 리포터가 죽는다(셸은 멀쩡, cwd만 멈춤). 그리고 로그인 bash는 `.bashrc`가 아니라 `.bash_profile`을 읽는다 — 이 기계의 다른 모든 터미널과 같은 동작이다.
      - **fish**: 충돌 없음. `-C`가 `-l` 아래서 그대로 돈다.
    - **모르는 셸에는 `-l`을 붙이지 않는다**: `dash`는 `-l`을 거부하고, `exec`이 실패하면 사용자가 터미널을 잃는다.
  - **원격 cwd를 로컬 git에 넘기지 말 것**: `git -C`는 이쪽에서 도는데 원격 경로는 저쪽 것이라, 이름이 같은 로컬 디렉터리가 대신 답한다. `gitBranchQueryPaths`가 걸러낸다 — 원격이 이제 `cd`마다 보고하므로 안 거르면 상시로 들어온다.
- **워크스페이스 소속**: 세션 행의 `workspace_path`에 생성 시점 고정. `cd`로 탭이 사이드바에서 이동하면 안 된다. 빈 값(컬럼 이전 행)만 `last_cwd` 기반 매칭으로 폴백 — 이 판정이 `SessionViewData.belongs(to:)` 하나에 모여 있고, 그룹핑과 **워크트리 삭제가 같은 걸 써야 한다**. 삭제를 cwd로 판정하면 밖으로 `cd`한 탭이 살아남고 남의 워크트리 방문객이 대신 닫힌다. 복원이 `workspaceSelectedSessions`에 쓰는 키도 **`workspace_path`다** — `last_cwd`로 쓰면 워크트리 안쪽 디렉터리에서 끝난 탭이 어떤 워크스페이스도 답하지 않는 키에 기억된다.
- **종료**: `saveAllSessionsForRestore()`는 최종 스냅샷만 저장하고 **세션을 닫지 않는다**. 행이 `live`로 남아야 다음 실행의 `reconcileInterruptedSessions()`가 `interrupted`로 전환하고, 복원은 그걸 읽는다. 여기서 닫으면 복원이 종료 타이밍에 좌우되는 복불복이 된다.
- **시작**: `load()`가 자동 복원한다. 각 탭은 자기 `last_cwd`로, SSH는 `remotePath`를 통한 `cd` 주입으로 돌아간다.
- **폐기는 한 세대 뒤에**: `reconcileInterruptedSessions`가 시작 시 남아 있던 `interrupted` 행을 폐기하는데, **전부가 아니라 최신 세대를 뺀 나머지**다. 한 번의 reconcile이 `now()` 하나로 그 실행의 탭 전부를 찍으므로 `updated_at`이 곧 세대 번호다.
  - **왜**: 복원은 탭마다 왕복 하나(원격이면 접속까지)라 느리고, 행은 하나씩 `interrupted`에서 빠진다. 중간에 죽으면 나머지가 남는데, 예전에는 다음 실행이 **읽기 전에 전부 닫았다** — 아직 안 돌아온 탭이 조용히 영구 삭제됐다. "복원 안 한 것"과 "복원 중에 죽은 것"은 데이터상 구분되지 않으므로, 추측으로 지우는 대신 한 세대 더 남긴다.
  - **대가**: 다시 안 여는 프로젝트는 탭을 한 번 더 제안받는다. 누적은 여전히 **두 세대로 경계**가 있다.
- **중복 방지 (중요)**: 복원한 `interrupted` 행은 `consumeInterruptedSession`으로 즉시 닫는다. 안 그러면 다음 실행에서 그 행이 자기 대체 세션과 **함께** 복원돼 탭이 매번 2배가 된다. 폐기 규칙은 위 "폐기는 한 세대 뒤에" 참고.
- **복원은 진행을 말한다**: 탭마다 왕복이 한 번이고 ssh면 그 위에 원격 접속이 얹히므로, 복원은 눈에 보일 만큼 걸린다. `AppModel.restoreProgress`(nil = 복원 중 아님)가 `completed`/`total`을 들고, 아직 아무것도 못 돌려놨으면 화면 전체가, 첫 탭이 돌아온 뒤에는 터미널 위의 띠가 그걸 말한다(`restoreBannerProgress`). 로컬·원격 구분이 없다 — 루프가 구분하지 않으므로.
  - **돌아온 탭이 자리를 갖는다**: 진행 화면이 복원 끝까지 터미널을 덮으면 안 된다. 쓸 수 있게 된 탭은 즉시 화면을 갖고, 남은 것은 띠로 밀려난다.
  - **`ProgressView(value:)`를 쓰지 말 것**: 자기 값을 향해 애니메이션하는데 카운트마다 뷰가 다시 만들어져 **끝내 도달하지 못한다**. 화면에는 "5 of 6" 옆에 텅 빈 바가 떴다. 채워진 길이만큼 직접 그린다(`progressBar`). 숫자를 검사하는 테스트로는 안 보인다 — 숫자는 내내 옳았다.
  - **알려진 한계**: ssh 탭은 세션이 *시작*되면 완료로 센다. 원격 접속이 끝나기를 기다리지 않으므로 마지막 탭에서 바가 100%인데 화면은 아직 연결 중일 수 있다.
- **이전 화면 재생**: 종료 직전 화면은 오버레이가 아니라 **진짜 스크롤백**으로 돌아온다. `RestoredScreenReplay`가 화면을 임시 파일에 담고, 그걸 `cat`하는 명령을 Ghostty `initial_input`(= pty 입력)으로 주입한다. 페이로드가 `ESC[2J`로 시작해 주입 명령의 에코를 지우므로, 흐린 이전 화면 아래에 새 프롬프트가 찍힌다.
  - Ghostty에는 화면에 직접 쓰는 API가 없고, `sh -c '…; exec $SHELL'` 래핑은 `shell_integration.zig`의 shell 검출에 걸려 integration이 아예 주입되지 않는다(→ cwd 추적 사망). 그래서 셸에게 시키는 우회가 유일한 길이다.
  - **알려진 대가**: 주입 명령이 셸 히스토리에 남는다. 복원된 탭에서 Up을 누르면 `cat /var/folders/…`가 뜬다.
  - **SSH 탭은 다른 길**: `initial_input`은 pty로 들어가므로 원격 셸이 그걸 읽는다 — 로컬 임시 파일 경로를 원격에 타이핑하는 꼴이라 `No such file or directory`만 남는다. 그래서 SSH는 payload를 `RestoredScreenReplay.inlineCommand`(= `printf '%b' '…'`)로 만들어 **ssh 원격 명령 안에** 실어 보낸다. pty에 아무것도 타이핑하지 않으니 에코도 히스토리 오염도 없다.

## Session Holder (앱을 꺼도 셸은 산다)

설정 "Keep shells running when CodeSpark quits"(`keepsShellsRunning`, 기본 켜짐)가 켜져 있으면 새 로컬 탭의 셸을 앱 밖의 프로세스가 쥔다: `앱(libghostty) ↔ 중계(open) ↔ unix socket ↔ holder(hold) ↔ pty ↔ 셸`. 탭 하나에 holder 하나. 설계와 실측은 `intent/2026-12-23-session-holder/`.

- **표면은 중계만 실행한다.** libghostty 임베디드에는 외부 pty를 넘기는 길이 없다(`exec` 백엔드뿐). 그래서 앱이 보는 자식은 셸이 아니라 중계이고, Level 1 판정은 holder가 알려 준 pid로 한다(`AppModel.shellPID(of:)`).
- **화면 상태는 `libghostty-vt`가 기억한다 — 해석기를 직접 만들지 말 것.** 손으로 짠 모드 추적과 재생 필터는 리뷰 두 번에 구멍이 여섯 개 나왔다. 전부 "Ghostty와 다르게 읽는다"였고, 결과는 틀린 화면이나 **프로그램에 타이핑되는 질의 답**이다.
  - formatter의 함정: 활성 화면만 내보낸다(숨은 셸 화면은 스냅샷 복사본에서 alt를 빠져나와 읽는다), `unwrap`을 끄면 접힌 줄이 진짜 줄바꿈이 된다, 모드 비트만으로는 실제 마우스 모드를 모른다(`1002h 1000l`), 2027(이모지 폭)은 앱의 기본값과 맞춰야 커서가 안 어긋난다.
- **셸은 첫 화면이 붙은 뒤에 시작한다.** 먼저 시작하면 fish가 켜지며 한 질의에 답이 없어 10초 멈춘다. 붙은 화면이 없는 동안의 질의에는 holder의 터미널이 답한다.
- **holder는 스스로 권한 주체가 된다**(`responsibility_spawnattrs_setdisclaim`). 안 하면 앱이 죽는 순간 macOS가 셸의 TCC 주체를 CodeSpark에서 `zsh`로 바꾸고, 앱을 다시 켜도 안 돌아온다(실측). **disclaim한 그 프로세스가 끝까지 남아야 한다** — 뒤에 fork하면 주체가 셸로 떨어진다. 대가는 권한을 "CodeSpark Sessions" 이름으로 한 번 더 묻는 것이다.
- **holder는 앱 번들이 아니라 사본에서 돈다**(`SessionHelper`, Application Support의 cdhash 폴더). 업데이트가 번들을 갈아 끼워도 도는 셸의 `TERMINFO`가 남는다. 망가진 사본은 고치지 않고 옆에 새로 만든다 — 도는 서명된 실행 파일을 덮으면 커널이 죽인다.
- **살아 있는지는 소켓 파일이 아니라 `<id>.lock`의 `fcntl` 잠금이다.** `F_GETLK`는 쥐지 않고 묻는다.
- **시작할 때 도는 세션의 행은 `live`로 둔다**(`reconcileInterruptedSessions(running:)`). 그러면 기존 `attachLiveSessions()`가 다시 붙인다. 같은 id, 같은 행이다. holder까지 사라졌으면 같은 행에 새 셸을 열고 화면을 재생한다.
  - **도는 셸에 붙을 때는 `initial_input`을 쓰지 않는다.** `cat <파일>`이 그 프로그램에 타이핑된다.
  - **도는 셸을 보여 줄 수 없으면 같은 id로 보통 셸을 열지 않는다.** 그 탭을 닫는 순간 안 보이는 진짜 셸이 끝난다.
- **중계가 끝난 이유는 holder에게 듣는다.** macOS에서 Ghostty의 종료 코드는 못 믿는다. `SHOW_CHILD_EXITED`에 `true`를 돌려주는 것은 holder 탭뿐이다 — ssh 탭까지 삼키면 "Could not resolve hostname"이 사라진다. `child_exited`가 켜진 표면은 다음 키에 닫히므로 다시 붙을 땐 새 표면이고, 뷰는 `.id(ObjectIdentifier(surfaceView))`로 갈린다.
- **탭 닫기 = 셸 끝, 앱 종료 = 셸 유지.** 메모리를 돌려받는 길은 Quit and End All Sessions다. holder 자체는 쉬는 탭 하나에 약 1MB, 스크롤백이 가득 차면 약 12MB이다.
- **스토어 하나에 앱 하나**(`StoreLock`). 두 번째 앱은 첫 번째의 `live` 행을 중단으로 바꾸고 자기 것으로 복원한다. 잠금은 SQLite를 열기 전에 쥐고, 스토어는 `App.init`에서 연다 — `StateObject` 클로저 안에서 `exit`하면 AttributeGraph가 abort한다.
- **테스트 세 겹**: `SessionHolder/test.sh`(진짜 pty, 새니타이저), `HeldTabTests`(가짜 holder), `scripts/session-holder-e2e.py`(진짜 앱, pre-push). E2E는 bundle id를 바꾼 앱 사본으로 돈다 — `CFFIXED_USER_HOME`으로는 defaults가 격리되지 않고, 한 번 개발판의 선택을 덮어썼다. 돌고 있는 앱의 스토어를 직접 읽지 말 것: 읽기 잠금이 앱의 쓰기를 실패시킨다.
- **알려진 한계**: 재부팅·로그아웃이면 셸이 죽는다고 본다. 명령 탭은 해당 없음(ssh 탭은 아래). `ESC 7`로 저장한 커서와 kitty 스택의 아래 단계는 옮기지 않는다. 같은 사용자로 도는 다른 프로그램은 소켓으로 입력할 수 있다(tmux와 같은 모델로 안다).

### 서버의 셸 (원격 holder)

허락한 서버의 ssh 탭은 `표면 ↔ remote(이 Mac) ↔ ssh -T ↔ open --remote ↔ 소켓 ↔ holder ↔ pty ↔ 셸`이다. 설계와 실측은 `intent/2026-12-29-remote-session-holder/`, 두 끝이 나누는 말은 `SessionHolder/wire.h`.

- **끝난 이유는 서버 쪽이 말로 한다. 종료 코드로 추측하지 말 것.** 시작 파일이나 강제 명령이 낸 코드를 "셸이 끝났다"로 읽으면 도는 셸의 탭이 닫힌다. 앱은 `remote`가 남긴 `<id>.ended`(`ended`/`closed`/`plain`)로만 안다.
- **조용히 끊긴 연결은 프로그램을 멈춰 세운다**(실측: 약 2MB 뒤 정지). 그래서 양쪽이 5초마다 신호를 보내고, holder는 15초 조용한 화면을 뗀다. 입력이 밀려 우리가 안 읽는 동안은 세지 않는다.
- **붙었던 탭은 묻지 않고 새 셸을 열지 않는다.** 서버가 "그런 셸 없음"이라고 말한 경우만 예외다. 연결 실패, 다른 기계, 다른 버전은 모두 기다린다.
- **ssh가 물을 수 있는 동안 `remote`는 터미널을 읽지 않는다.** 같이 읽으면 비밀번호가 샌다. 저절로 다시 붙을 때는 `BatchMode`에 `ControlPath=none`이다.
- **앱이 만드는 ssh 명령에는 `"$@"`가 `--` 앞에 있어야 한다.** `remote`가 더하는 옵션의 자리다.
- **다시 붙은 표면에는 `CAN`과 `ESC c`를 먼저 보낸다.** holder의 그림은 새 터미널을 가정한다.
- **장부는 스토어별 소켓 폴더의 `remote.json`이다.** UserDefaults에 두면 사본 스토어로 띄운 앱이 진짜 앱의 셸을 끝낸다. 서버별 대답만 UserDefaults다.
- **holder의 HUP**: holder는 HUP을 무시하고 자식이 잠깐 그것을 물려받는다. fork 앞뒤로 막아 두지 않으면 열자마자 닫은 탭이 5초 뒤에야 끝난다.
- **Linux 빌드는 `SessionHolder/linux.sh`**(zig cc, 정적 musl). prefix와 캐시를 CPU마다 따로 둔다 — `.a` 이름이 같아 macOS용을 덮는다.
- **테스트**: `test_holder.c`(서버 쪽), `test_remote.c`(이 Mac 쪽, 가짜 ssh), `RemoteHolderTests`(진짜 셸을 거친 설치), `RemoteSessionsTests`(장부와 모델), `scripts/remote-session-e2e.py`(진짜 앱, 전용 sshd). E2E의 서버 홈은 짧아야 한다: 소켓 경로가 104바이트다.

## Remote Folder Picker

SSH 프로젝트의 **기본 폴더는 URI의 경로 부분**이다(`ssh://user@host:port/경로`). Add SSH Project 시트의 `Browse…`가 원격을 훑어 그 칸을 채우면 나머지는 기존 길을 그대로 탄다 — `createProject`가 URI로 저장하고, `startSession`이 `ssh -t 'cd 경로 && exec $SHELL'`로 연다. `RemoteDirectoryLister`가 목록을, `RemoteFolderPickerSheet`/`RemoteFolderPickerModel`이 화면을 맡는다.

- **원격 셸이 한 번 더 파싱한다**: ssh는 뒤따르는 인자를 공백으로 이어 붙여 원격 *로그인 셸*에 넘긴다. 그 셸은 우리가 못 고른다 — csh는 따옴표 안 줄바꿈을 거부하고 `!`를 따옴표 안에서도 확장하며, fish는 홑따옴표 안 `\'`·`\\`를 이스케이프로 읽고, xonsh는 겹친 `'\''`를 문법 오류로 낸다. 따옴표로 감싼 스크립트는 sh처럼 따옴표를 읽는 셸에서만 산다. 그래서 원격 스크립트는 전부 **`RemoteShell.posixCommand`** 하나로 보낸다: 스크립트를 base64로 실어 `/bin/sh -c 'd=…; eval "$(… | base64 -d || … base64 -D)"'` — 이 단어엔 어떤 셸에도 특별한 글자가 없다(탭·폴더 피커·원격 git·원격 claude 생성 모두).
  - **대가: 원격에 `base64`가 있어야 한다**(GNU coreutils·BusyBox·macOS 모두 있다; `-D`는 옛 macOS용 폴백). 없으면 탭이 아예 안 열린다.
  - **풀지 못하면 127로 죽는다**: `eval ""`는 성공이고, 호출자는 성공에 행동한다 — 원격 워크트리 삭제가 아무것도 안 지우고 성공을 말해 탭을 닫았다(fable 리뷰). 변수 이름이 `__cs_b64`인 건 xonsh가 홑따옴표 안의 `$x`도 전개해서다. xonsh에서는 종료 코드가 1로 뭉개져 이름 충돌 재시도(3)·claude 없음(9) 구분이 안 된다 — 알고 둔다.
  - `$(…)`가 끝 줄바꿈을 떼므로 **원격 스크립트를 heredoc 구분자로 끝내지 말 것**.
  - **재생 예산은 도착 크기로 잰다**: ssh 복원 재생(`RestoredScreenReplay.inlineCommand`)은 `\033`·`\n`으로 가득하고 한 번 따옴표에 싸인 뒤 base64(4/3)가 된다. 앞 크기로 재면 따옴표 많은 화면이 Linux의 인자 상한 128KB를 넘어 탭이 안 열린다.
  - **login + interactive는 `RemoteShell.loginInteractiveFlags`**: csh는 `-l`을 단독으로만 받아 `-lic`가 `Unknown option`으로 죽는다 — csh면 `-ic`. 그 `case`는 패턴을 `(`로 연다: macOS `/bin/sh`(bash 3.2)는 `$(…)` 안의 맨 `pat)`를 잘못 파싱한다.
  - 런처의 셸 판별은 `zsh*`/`bash*`/`fish*`다 — `$SHELL`이 `bash-5.2` 같은 버전 이름이면 정확 일치는 리포터 없는 비로그인 셸로 떨어졌다. csh·sh·ksh는 리포터 없이 셸만 연다.
  - 테스트는 stub `ssh`가 `$SHELL -c`로 넘기는 진짜 왕복으로 본다(`overTheWire:`, zsh·bash·fish·csh·tcsh). 명령 문자열을 들여다보는 테스트는 `revealingRemoteScripts`로 base64를 풀어 읽는다.
- **`~`만 원격에 맡긴다**: `remoteExpression(for:)`이 선행 `~`만 `"$HOME"`으로 남기고 나머지는 통째로 따옴표에 넣는다. 경로를 그냥 노출하면 `$(...)`가 원격에서 실행된다.
- **마커 뒤부터가 답이다**: 수다스러운 `.bashrc`는 우리 스크립트보다 먼저 찍는다. `__CODESPARK_LS__` 줄 다음이 payload고, 마커가 없으면 `malformedOutput` — 첫 줄을 경로로 믿으면 "Welcome to prod!"에 들어가 앉는다.
- **BatchMode 고정**: 비밀번호를 묻는 호스트에서 피커가 멈추면 안 된다. 못 열면 배너만 띄우고 **경로 입력창은 그대로 살려둔다** — 브라우징 실패가 프로젝트 생성을 막지 않는 게 설계다.
- **stdout/stderr를 동시에 비운다**: 배너가 긴 호스트에서 stderr 파이프가 차면, stdout부터 끝까지 읽는 코드는 교착한다.
- **`Process.waitUntilExit()`를 async 안에서 부르지 말 것**: 이 함수는 **부르는 스레드의 런루프**를 돈다. `await` 뒤에는 cooperative 풀의 다른 스레드에서 재개될 수 있고, 그 런루프는 종료 통지를 못 받아 **ssh가 죽은 지 한참 뒤에도 영원히 매달린다**. `run()` **전에** `terminationHandler`를 걸고 continuation으로 받는다(`exitStatus(of:)`). 단독 실행에선 잘 통과하다가 전체 스위트에서만 걸리는 종류라, `test_listing_returns_every_time_instead_of_hanging`이 라운드 사이에 MainActor 홉을 끼워 강제로 재현한다.
- **실패해도 서 있던 자리는 지킨다**: `RemoteFolderPickerModel.move(to:)`는 호스트가 답한 경로만 반영한다. 못 여는 폴더를 눌러도 목록은 그대로고 배너만 바뀐다.
- **마지막에 요청한 사람이 답을 갖는다**: 클릭 하나가 `Task` 하나라 왕복 두 개가 동시에 날아다닐 수 있다. 모든 왕복은 `beginRequest()`로 세대 번호를 받고, 응답이 돌아왔을 때 그 번호가 아직 최신일 때만 상태를 쓴다. 안 그러면 느린 응답이 나중에 도착해 **사용자를 방금 떠난 폴더로 되돌린다**. **목록뿐 아니라 `createFolder()`도 포함**이다 — mkdir 왕복 중에 다른 폴더로 옮기면, 늦게 온 생성 결과가 사용자를 새 폴더로 끌고 간다.
- **선택은 화면에 있는 것만 가리킨다**: 숨김 폴더를 고른 뒤 토글을 끄면 `Choose`가 화면에 없는 경로를 내놓는다. `showsHiddenFolders`의 `didSet`이 안 보이게 된 선택을 버린다.

## Testing

**TDD**: 중요 기능은 반드시 실패하는 테스트를 먼저 작성한 후 구현한다 (red → green → refactor).

테스트 수준:
- **Unit tests**: 모델 로직, 서비스, 프로토콜 준수 (`ProjectFlowTests` 등)
- **Integration tests**: 화면 캡처(`screencapture`)로 렌더링 검증, 키보드 이벤트 시뮬레이션(`CGEvent`)으로 입력 경로 검증

```bash
# Unit tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild test -project apps/macos/CodeSpark.xcodeproj \
  -scheme CodeSpark -destination 'platform=macOS'
```

**구현 완료 후 필수 검증 절차:**
1. 유닛 테스트 전체 통과 확인
2. 앱 빌드 후 실행하여 accessibility API (`osascript`)로 UI 요소 존재 확인:
   - 사이드바 toolbar 버튼들 (sidebar toggle, + 버튼)
   - 프로젝트/워크스페이스 행 표시
   - Cmd 홀드 시 핫키 overlay 표시
3. 모든 검증 통과 후에만 완료 보고

## Release

태그 push만으로 CI가 빌드 → 서명 → 공증 → DMG → GitHub Release를 자동 생성한다.

```bash
# 1. 최근 태그 확인
git tag --sort=-v:refname | head -5

# 2. 새 태그 생성 + push (이것만 하면 끝)
git tag v{VERSION}
git push origin v{VERSION}

# gh release create는 하지 말 것 — CI가 자동 생성
```

- CI: `.github/workflows/release.yml` (`on: push: tags: ['v*']`)
- **ghostty는 `.ghostty-version`의 커밋에 고정된다**: `vendor/`는 gitignore라 CI가 직접 받아온다. 예전엔 `main`을 clone해서 **릴리즈가 업스트림과 경주했다** — 우리 쪽 변경이 없어도 어느 날 깨진다(v1.1.4: `read_clipboard_cb`의 인자가 3개에서 6개로 늘었다). 올릴 때는 `vendor/ghostty`를 그 커밋으로 옮기고 `git -C vendor/ghostty rev-parse HEAD > .ghostty-version`, zig 버전도 같이 본다(`build.zig.zon`의 `minimum_zig_version`).
  - **zig는 고정된 Ghostty를 따른다.** Ghostty의 `requireZig`는 minor가 어긋나면 양방향으로 컴파일 에러다. release.yml의 setup-zig, workspace-core의 `minimum_zig_version`, 세 호출부(pre-commit·`build-ghostty.sh`·빌드 페이즈)의 keg 경로(`/opt/homebrew/opt/zig@X.Y`)를 함께 올린다 — `ReleaseWorkflowTests.test_every_zig_consumer_agrees_with_the_pinned_ghostty`가 지킨다. 현재 minor의 `zig@X.Y`는 brew `zig`의 **별칭**이고(`brew info --json=v2 zig`의 `aliases`), 다음 minor가 나오면 brew가 그것을 버전 formula로 떼어 낸다 — 그래서 keg 경로가 언제나 존재한다.
  - workspace-core는 `@cImport`가 아니라 빌드의 `addTranslateC`(`src/sqlite3_c.h`)로 sqlite를 본다 — zig 0.17이 `@cImport`를 없앴다. `minimum_zig_version`은 하한일 뿐이라 안전망이 아니다; 버전을 크게 실패시키는 건 Ghostty의 `requireZig` 하나다.
  - `git clone`은 커밋을 못 가리키고 shallow fetch는 **전체 40자 SHA**만 받는다. `ReleaseWorkflowTests`가 이 두 가지를 지킨다 — 유닛 테스트로는 안 보이고 릴리즈가 죽어야만 드러나는 종류라 워크플로 파일을 직접 검사한다.
  - **캐시는 적중한 적이 없다**: 캐시는 ref 단위로 격리되는데 릴리즈는 매번 새 태그에서 돈다. `ghosttykit-relfast-*`는 쓰이기만 하고 읽히지 않는다.
- 서명: Developer ID Application (QN9P7KSSMU)
- 산출물: `CodeSpark-v{VERSION}.dmg` (릴리즈에 자동 첨부)

## Known Issues

- SSH remote sessions: terminal state detection works via screen parsing only (no shell PID access for remote processes)
- 원격 워크트리 스캔은 키 인증(`BatchMode=yes`)이 되는 호스트에서만 동작한다. 비밀번호를 묻는 호스트에서는 워크트리 행이 조용히 안 나온다 — 백그라운드 폴링이 프롬프트에 매달릴 수 없기 때문. 사용자가 직접 누르는 생성/삭제는 실패 시 `loadErrorMessage`에 뜬다.
- IPv6 리터럴 호스트는 `SSHConnectionInfo` 파서(`lastIndex(of: ":")`) 한계로 지원하지 않는다. 원격 워크트리 주소가 이 파서 위에 서 있으므로, 고칠 때 함께 봐야 한다.

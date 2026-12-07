# NotchIsland 기술 문서

사용자용 설명은 `README.md`, 릴리스 변경 목록은 `RELEASE.md` 에 있다. 이 문서는 구조, 빌드, 배포, 업데이트 검증만 다룬다.

## 구조

모든 소스는 `NotchIsland/` 아래에 있다 (macOS 14+, Apple Silicon 전용, Swift + C 브리지).

- `main.swift`: 진입점과 실행 인자(`--force-open`, `--demo-*` 등 테스트용 옵션).
- `App.swift` 와 `App+*.swift`: `App` 클래스를 기능별로 나눈 extension (Actions, Brightness, Events, HUD, Keyboard, Layout, Menu, Panel, Polling, Render, Shape, Update 등).
- 모델/모니터: `Media`, `Lyrics*`, `TimerModel`, `Battery`, `AirPods`, `CalendarModel`/`CalendarMonitor`, `TransferModel`/`TransferMonitor`, `Privacy`, `SoundMonitor`, `AudioLevels` 등. 화면 없이 테스트할 수 있게 순수 로직으로 둔다.
- 화면: `IslandView`, `NotchShape`, `LyricsView`, `Overlay`, `SettingsWindow`, `UIScale`, `Motion`.
- `Updater.swift`: GitHub Releases 자동 업데이트.
- `als_bridge.c/.h`: 조도 센서(ALS) 읽기. 터치 제스처(`SensorGesture.swift`)가 사용한다.
- `als.c` (저장소 루트): 센서 확인용 단독 도구. 산출물 `/als` 는 `.gitignore` 대상.
- `Resources/make-icon.swift`: 빌드 때 앱 아이콘을 생성한다.
- `NotchIsland.entitlements`: 하드닝 런타임에 허용한 권한.

## 버전

`NotchIsland/VERSION` 한 곳이 기준이다. `build.sh` 가 `Info.plist` 의 `CFBundleShortVersionString` 과 `CFBundleVersion` 에 같은 값을 넣는다. 형식은 점으로 구분한 숫자 (예: `2.7`). 업데이터는 `CFBundleShortVersionString` 만 비교한다.

## 빌드

프로젝트 루트에서:

```sh
NotchIsland/build.sh             # 개발 빌드: build/NotchIsland.app, build/NotchIsland-arm64-dev.zip
RELEASE=1 NotchIsland/build.sh   # 릴리스 빌드: build/NotchIsland-arm64.zip (업데이터가 찾는 이름)
NotchIsland/install.sh           # 빌드 후 ~/Applications 에 설치하고 로그인 때마다 실행
NotchIsland/install.sh --stop | --uninstall
```

- `RELEASE=1` 은 안정 서명 정체성과 보안 타임스탬프가 없으면 실패한다. 개발 빌드는 이름이 `-dev` 라 릴리스 자산으로 잘못 올라가지 않는다.
- 하부 명령(`swiftc`, `codesign` 등)을 직접 실행하지 않고 `build.sh` 만 쓴다.

## 테스트

```sh
NotchIsland/Tests/run.sh
```

앱을 띄우거나 시스템 오디오를 잡지 않고 모델과 `App` 동작을 `assert()` 로 검사한다. `-Onone` 으로만 빌드하며, 시작 때 canary 로 assert 가 켜져 있는지 확인한다.

## 서명

- 한 번만 `NotchIsland/make-signing-cert.sh` 를 실행해 자체 서명 정체성 `NotchIsland Local Signing` 을 만든다.
- 키 위치: `~/Library/Keychains/notchisland-signing.keychain-db` (로그인 키체인은 건드리지 않는다). 키 내용은 문서나 저장소에 두지 않는다.
- 이유: 손쉬운 사용 권한이 서명에 묶여 있어서, 서명이 바뀌면 빌드마다 권한이 사라진다.

## 릴리스 절차

1. `NotchIsland/VERSION` 을 올리고 `RELEASE.md` 에 변경을 적는다.
2. 커밋과 push 는 사용자가 한다.
3. `RELEASE=1 NotchIsland/build.sh` 로 `build/NotchIsland-arm64.zip` 을 만든다.
4. `gh release create v<버전>` (제목은 `v` 없는 `<버전>`, 본문은 `RELEASE.md` 해당 절) 으로 올리고 zip 을 첨부한다.
5. 올린 뒤 `gh release view`, `git ls-remote --tags origin v<버전>` 으로 확인하고 `RELEASE.md` 절 제목에 `- 완료` 를 붙인다.

## 업데이트 검증

`Updater.swift` 의 흐름: GitHub API 로 최신 릴리스 조회 → 현재보다 새 버전이면 `NotchIsland-arm64.zip` 다운로드 → 크기, GitHub 의 SHA-256, 번들 ID, 버전, 그리고 현재 앱의 designated requirement 에 대한 코드 서명 검사 → 앱 옆에 준비해 두었다가 유휴 때 교체하고 재실행.

- 릴리스는 설치된 앱과 같은 서명 정체성이어야 통과한다.
- ad-hoc 서명 앱은 비교할 정체성이 없어 스스로 설치하지 않고 릴리스 페이지만 안내한다.
- 저장소: `KusBeoms/NotchIsland`.

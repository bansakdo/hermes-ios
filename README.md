# Hermes app

An iPhone app for talking to a Hermes agent that runs on your own Mac.

- `plugin/hermes_app/`: a Hermes platform plugin (`hermes-app`). It serves an authenticated HTTP/WebSocket API on
  `127.0.0.1:8643`, stores conversations in `~/.hermes/data/hermes-app/app.db`, and streams replies and tool progress.
- `ios/`: the SwiftUI app (iOS 26+). The server address is kept in the app settings and the token in the Keychain.
- `tailscale serve` publishes the plugin on your tailnet (for example `https://my-mac.example.ts.net/app`), so only
  your own devices can reach it.

## 1. Install the plugin (on the Mac that runs Hermes)

```bash
bash scripts/install-plugin.sh
hermes gateway restart
```

The installer:

- copies the plugin to `~/.hermes/plugins/hermes-app/` and enables it in `~/.hermes/config.yaml` (with
  `streaming.enabled: true` and the `platform_toolsets.hermes-app` list);
- adds `HERMES_APP_TOKEN`, `HERMES_APP_PORT=8643`, `HERMES_APP_ALLOWED_USERS=owner` and
  `HERMES_APP_HOME_CHANNEL=inbox` (where Hermes delivers cron results for this platform) to `~/.hermes/.env`;
- runs `tailscale serve --bg --https=443 --set-path /app http://127.0.0.1:8643`, which adds the `/app` mapping and
  leaves an existing `/` mapping alone.

Before it changes a file it saves a backup as `*.bak-hermes-app-<timestamp>`. Running it again changes nothing.

Check it: `curl https://<your-mac>.<your-tailnet>.ts.net/app/health` should return 200.

### Rooms (optional)

The app shows Hermes group rooms (several agents in one chat) that belong to the default profile. To create rooms from the
app, list the profiles it may invite in `~/.hermes/.env` and restart the gateway:

```bash
HERMES_APP_ROOM_PROFILES=alpha,beta,gamma
```

With fewer than two profiles listed, existing rooms still work but the app cannot create one. Room members run with the
tools their profile allows, so list only profiles whose tools you are happy to use in a group discussion. Creating a room
or adding a member uses a one-time host-wide gateway ticket, which is dropped right after; everything else uses the default
profile's own connection.

Plugin tests: `bash scripts/test-plugin.sh` (uses Hermes' bundled Python under `~/.hermes/tools`; override with
`HPY=/path/to/python3` and `HERMES_SRC=/path/to/hermes-agent`).

## 2. Get the token

```bash
grep '^HERMES_APP_TOKEN=' ~/.hermes/.env | cut -d= -f2-
```

Anyone with this token can talk to your Hermes. Do not commit it or paste it into chats.

## 3. Build the app

1. `cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig` (git-ignored) and set:
   - `DEVELOPMENT_TEAM`: your Apple team ID;
   - `HERMES_DEFAULT_SERVER_URL` (optional): the address the app starts with. Leave it out and the app asks for the
     address on first launch. In an xcconfig `//` starts a comment, so write `https:/$()/my-mac.example.ts.net/app`.
2. `cd ios && xcodegen` (run this again after changing `project.yml`).
3. Open `ios/Hermes.xcodeproj` in Xcode.
4. Connect the iPhone, select it as the run destination, and press Run (⌘R). The first time, turn on Developer Mode on
   the iPhone and trust the developer certificate.
5. With a free Apple account the app expires after 7 days; run it from Xcode again (or see below).

## 4. First launch

1. Make sure Tailscale is on on the iPhone.
2. Open 설정 › 서버 연결, enter the server address and the token, and save.
3. The connection status should show 연결됨.

## Tests

- CI (`.github/workflows/ci.yml`, GitHub-hosted runners) runs on pushes and pull requests to `dev` and `main`: the
  plugin suite against Hermes core v1.0.0 on Linux, and the iOS unit tests (`HermesTests`) on the `xcode-27` image
  (Xcode 27.2) with ad hoc signing and no team. UI tests stay local because they need a live plugin.
- Unit tests: `cd ios && xcodebuild test -scheme Hermes -only-testing:HermesTests -skipPackagePluginValidation -destination 'platform=iOS Simulator,name=iPhone 17'`
- End-to-end UI tests against a live plugin (the token is passed through the environment and never stored):

  ```bash
  cd ios
  TEST_RUNNER_HERMES_UITEST_SERVER="https://my-mac.example.ts.net/app" \
  TEST_RUNNER_HERMES_UITEST_TOKEN="$(grep '^HERMES_APP_TOKEN=' ~/.hermes/.env | cut -d= -f2-)" \
    xcodebuild test -scheme Hermes -only-testing:HermesUITests/HermesE2ETests -skipPackagePluginValidation \
    -destination 'platform=iOS Simulator,name=iPhone 17'
  ```

  The values reach the app only through a Debug-build hook (`HermesApp.seedForUITests`, compiled only under
  `#if DEBUG`): when `HERMES_UITEST_SERVER` / `HERMES_UITEST_TOKEN` are set in the launch environment it saves them into
  the settings before the first screen. Release builds have no such hook. Without the token the UI tests are skipped.
  They create conversations on the server; archive them afterwards
  (`PATCH /app/conversations/<chat_id>` with `{"archived": true}`).

## 7일 만료 자동 재설치 (무료 Apple 계정)

`ios/scripts/resign-install.sh`가 Release 빌드를 다시 서명해 아이폰에 설치한다.

- 연결 확인(빌드 전): 같은 Wi-Fi·USB에서 아이폰이 보이면 직접 설치, 아니면 Tailscale 응답과 아이폰 개발 연결 포트(49152, Wi-Fi일 때만 열림)를 확인해 원격 설치. 안 되면 빌드하지 않고 종료 코드 8로 멈춘다.
- 빌드 전: Hermes 캐시 프로필 만료가 3일 안이면 `old-profiles`로 옮겨(지우지 않음) 새 7일 프로필을 받게 한다.
- 빌드 뒤: 새 앱의 서명 만료가 3일보다 길게 남지 않았으면 설치하지 않는다(곧 만료될 앱을 설치하지 않게).
- `--if-due`: launchd가 매일 실행하고, 설치한 앱의 서명 만료가 2일 안(또는 지남)일 때만 설치한다. 실패하면 다음 날 다시 시도한다.
- 설치: 같은 Wi-Fi 직접 설치, 안 되면 원격 설치 스크립트(`HERMES_REMOTE_INSTALL`, 기기 설정 `HERMES_REMOTE_ENV`)로 한 번 더. 두 값은 환경 변수나 `~/Library/Application Support/hermes-app-resign/config.env`에 둔다.

```bash
# 한 번 직접 실행 (기기 id는 `xcrun devicectl list devices`의 (UDID) 값)
HERMES_DEVICE_ID=<UDID> bash ios/scripts/resign-install.sh

# launchd 등록
sed -e "s#/Users/YOUR_NAME#$HOME#" -e 's/YOUR-DEVICE-UDID/<UDID>/' \
  ios/scripts/app.hermes.resign.plist.example > ~/Library/LaunchAgents/app.hermes.resign.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/app.hermes.resign.plist
```

조건: Xcode에 Apple 계정 로그인, 아이폰이 같은 Wi-Fi에 있고 잠금 해제 가능 상태. 기록: `~/Library/Application Support/hermes-app-resign/resign.log`(서명 만료 포함), 설치한 앱 만료는 같은 폴더 `app-expires`. 재설치해도 앱 데이터와 키체인 토큰은 유지된다.

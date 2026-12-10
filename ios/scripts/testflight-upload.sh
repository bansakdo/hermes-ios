#!/bin/bash
# 스크립트의 구현 목적: Hermes 앱을 배포용으로 아카이브해 App Store Connect(TestFlight)에 올린다.
# 디자인 패턴: 단계마다 종료 코드를 나눈 셸 스크립트. 서명·프로필은 Xcode 계정이 아니라 App Store Connect API 키로 받는다
#   (-authenticationKey*). 그래서 Xcode 계정이 목록에서 빠져도 올릴 수 있다. 키 값은 읽거나 출력하지 않고 경로만 넘긴다.
#   빌드 번호는 올릴 때마다 시각(YYYYMMDDHHMM)으로 정해 겹치지 않게 한다. 맥 화면이 잠겨 있으면 멈춘다(잠긴 채 xcodebuild가
#   키체인을 읽으면 Xcode 계정이 지워지는 11/28 사고 방지).
# usage: ios/scripts/testflight-upload.sh
#        설정: ~/.appstoreconnect/hermes-testflight.env (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH), ios/Config/Local.xcconfig (DEVELOPMENT_TEAM)
#   종료 코드: 0 업로드 완료, 2 설정 없음, 3 프로젝트 생성 실패, 4 아카이브 실패, 5 업로드 실패, 7 Mac 화면 잠김
# 관련 스크립트: resign-install.sh(기기 직접 설치), project.yml
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HERMES_TESTFLIGHT_ENV:-$HOME/.appstoreconnect/hermes-testflight.env}"
STATE_DIR="${HERMES_TESTFLIGHT_STATE_DIR:-$HOME/Library/Application Support/hermes-testflight}"
LOG="$STATE_DIR/testflight.log"
mkdir -p "$STATE_DIR"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }
fail() { log "실패($1): $2"; exit "$1"; }

[ -f "$ENV_FILE" ] || fail 2 "API 키 설정이 없어요($ENV_FILE)"
# shellcheck disable=SC1090
. "$ENV_FILE"
[ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -f "${ASC_KEY_PATH:-}" ] || fail 2 "ASC_KEY_ID·ASC_ISSUER_ID·ASC_KEY_PATH 중 빠진 값이 있어요"
TEAM="$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]+).*/\1/p' "$ROOT/Config/Local.xcconfig" 2>/dev/null | head -1)"
[ -n "$TEAM" ] || fail 2 "Config/Local.xcconfig에 DEVELOPMENT_TEAM이 없어요"

if [ "$(ioreg -n Root -d1 -a 2>/dev/null | plutil -extract IOConsoleLocked raw - 2>/dev/null)" = "true" ]; then
  fail 7 "Mac 화면 잠김 — 잠금을 풀고 다시 올려 주세요"
fi

BUILD="$(date '+%Y%m%d%H%M')"
WORK="$STATE_DIR/work-$BUILD"
ARCHIVE="$WORK/Hermes.xcarchive"
mkdir -p "$WORK"
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

cd "$ROOT" || fail 2 "저장소 폴더로 이동하지 못했어요"
xcodegen generate --quiet > "$WORK/xcodegen.log" 2>&1 || fail 3 "xcodegen generate 실패($WORK/xcodegen.log)"

log "빌드 $BUILD 아카이브 시작"
/usr/bin/caffeinate -di xcodebuild archive \
  -project Hermes.xcodeproj -scheme Hermes -configuration Release \
  -destination "generic/platform=iOS" -archivePath "$ARCHIVE" \
  -skipPackagePluginValidation "${AUTH[@]}" \
  CURRENT_PROJECT_VERSION="$BUILD" DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic \
  > "$WORK/archive.log" 2>&1 || fail 4 "아카이브 실패($WORK/archive.log)"

cat > "$WORK/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST

log "빌드 $BUILD 업로드 시작"
/usr/bin/caffeinate -di xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" -exportOptionsPlist "$WORK/ExportOptions.plist" -exportPath "$WORK/export" \
  "${AUTH[@]}" > "$WORK/upload.log" 2>&1 || fail 5 "업로드 실패($WORK/upload.log)"

rm -rf "$ARCHIVE"   # 용량 절약(기호 파일은 함께 올라감). 로그는 남긴다.
log "성공: 빌드 $BUILD 업로드 완료 — App Store Connect 처리(보통 5~30분) 뒤 TestFlight에 보여요"

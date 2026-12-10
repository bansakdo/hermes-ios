#!/bin/bash
# 스크립트의 구현 목적: 무료 개인 팀 서명(7일 만료) 앱을 다시 서명·빌드해 아이폰에 무선으로 설치한다.
# 디자인 패턴: 단계마다 종료 코드를 나눈 셸 스크립트.
#   - 빌드 전: 캐시 프로필(Hermes 것만) 만료가 3일 안이면 old-profiles로 옮겨(지우지 않음) -allowProvisioningUpdates가
#     새 7일 프로필을 받게 한다. 남은 프로필이 아직 유효하면 Xcode가 그대로 다시 넣기 때문이다.
#   - 빌드 뒤: 새 앱의 서명 만료(embedded.mobileprovision)가 3일보다 길게 남았는지 확인하고, 아니면 설치하지 않는다
#     (곧 만료될 앱을 설치하지 않게 — 11/28 사고: 13:44 설치본이 16:45에 만료).
#   - '--if-due': 설치한 앱의 서명 만료가 2일보다 많이 남았으면 건너뛴다(만료 기록이 없으면 마지막 성공 6일 기준).
#     launchd가 매일 부르므로 실패하면 다음 날 다시 시도한다.
#   - 연결 확인(빌드 전, 설치 사이트 step_connect와 같은 순서): 같은 Wi-Fi·USB에서 직접 보이면 직접 설치,
#     아니면 Tailscale 응답 → 아이폰 개발 연결 포트(RP_PORT, 보통 49152, Wi-Fi일 때만 열림) → 원격 설치 설정을 확인하고
#     안 되면 빌드하지 않고 멈춘다. 직접 설치가 실패하면 원격 설치가 준비됐을 때만 한 번 더.
#   빌드·설치 동안 caffeinate -di로 화면이 꺼지거나 잠기지 않게 한다(이미 잠긴 화면은 위 점검에서 멈춤).
#   비밀번호·토큰을 쓰지 않고 Xcode에 로그인된 계정과 로그인 키체인만 쓴다. 동시에 두 번 돌지 않게 mkdir 잠금을 건다.
# usage: scripts/resign-install.sh [--if-due] [기기 UDID] [구성(Release|Debug)]
#        또는 HERMES_DEVICE_ID·CONFIGURATION(또는 HERMES_CONFIGURATION) 환경 변수.
#        기본 구성은 Release. Debug는 UI 테스트용 설정 주입 훅이 들어 있어 개발할 때만. 기기 id는 `xcrun devicectl list devices`의
#        Identifier 열에 '(UDID)'로 보이는 값(00008…)이다.
#        HERMES_REMOTE_INSTALL: 원격 설치 스크립트 경로(기본 없음, 없으면 건너뜀). HERMES_REMOTE_ENV: 원격 기기 설정 파일
#        (IPHONE_TAILNET_IP, RP_PORT). 둘 다 상태 폴더의 config.env(HERMES_RESIGN_STATE_DIR, git 밖)에 적어 둘 수 있다.
#   종료 코드: 0 성공·건너뜀, 2 설정 없음·형식 오류, 3 프로젝트 생성 실패, 4 빌드·서명 실패(새 서명 만료가 늘지 않음 포함),
#             5 설치 실패, 6 이미 실행 중, 7 Mac 화면 잠김(계정 보호를 위해 빌드 안 함), 8 아이폰 연결 안 됨(빌드 안 함)
# 관련 스크립트: scripts/app.hermes.resign.plist.example, project.yml, Config/Local.xcconfig.example, README.md
set -uo pipefail

IF_DUE=0
if [ "${1:-}" = "--if-due" ]; then IF_DUE=1; shift; fi
DEVICE_ID="${1:-${HERMES_DEVICE_ID:-}}"
CONFIGURATION="${2:-${HERMES_CONFIGURATION:-${CONFIGURATION:-Release}}}"
INTERVAL_DAYS="${HERMES_RESIGN_INTERVAL_DAYS:-6}"
REFRESH_DAYS="${HERMES_RESIGN_REFRESH_DAYS:-3}"   # 캐시 프로필·새 앱 만료가 이 안이면 새 프로필을 받는다 / 설치하지 않는다
AUTO_DAYS="${HERMES_RESIGN_AUTO_DAYS:-2}"         # --if-due: 설치한 앱 만료가 이 안(또는 지남)이면 설치한다
BUNDLE_ID="com.bansakdo.hermes"
TAILSCALE="${HERMES_TAILSCALE:-$(command -v tailscale || echo /opt/homebrew/bin/tailscale)}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="${HERMES_RESIGN_STATE_DIR:-$HOME/Library/Application Support/hermes-app-resign}"
# 이 기계만의 원격 설치 경로(HERMES_REMOTE_INSTALL·HERMES_REMOTE_ENV). 환경 변수가 있으면 그쪽이 먼저다.
# shellcheck disable=SC1091
[ -f "$STATE_DIR/config.env" ] && . "$STATE_DIR/config.env"
REMOTE_INSTALL="${HERMES_REMOTE_INSTALL:-}"
REMOTE_ENV="${HERMES_REMOTE_ENV:-}"   # IPHONE_TAILNET_IP, RP_PORT
LOG="$STATE_DIR/resign.log"
STAMP="$STATE_DIR/last-success"
EXPIRES="$STATE_DIR/app-expires"          # 설치한 앱의 서명 만료(유닉스 초)
OLD_PROFILES="$STATE_DIR/old-profiles"
DERIVED="$STATE_DIR/DerivedData"
LOCK="$STATE_DIR/running.lock"
if [ -n "${HERMES_RESIGN_PROFILE_DIRS:-}" ]; then
  IFS=':' read -r -a PROFILE_DIRS <<< "$HERMES_RESIGN_PROFILE_DIRS"
else
  PROFILE_DIRS=("$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles")
fi
mkdir -p "$STATE_DIR"

# 한 줄 로그(시각 + 결과). 기기 이름·id·팀 id는 남기지 않는다.
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }
fail() { log "실패($1): $2"; exit "$1"; }
fmt() { date -r "$1" '+%m-%d %H:%M'; }

# 프로필 파일 하나의 키(raw 값). 풀지 못하면 실패.
profile_value() {
  local tmp rc
  tmp="$(mktemp)" || return 1
  security cms -D -i "$1" > "$tmp" 2>/dev/null && plutil -extract "$2" raw -o - "$tmp" 2>/dev/null
  rc=$?; rm -f "$tmp"; return $rc
}
# 프로필 만료(유닉스 초).
profile_expiry() {
  local iso
  iso="$(profile_value "$1" ExpirationDate)" || return 1
  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$iso" +%s 2>/dev/null
}
# Hermes 앱·확장의 Xcode 자동 프로필인지: 이름이 'iOS Team Provisioning Profile: com.bansakdo.hermes[.…]'와 정확히 같을 때만.
is_hermes_profile() {
  local name
  name="$(profile_value "$1" Name)" || return 1
  [[ "$name" =~ ^iOS\ Team\ Provisioning\ Profile:\ com\.bansakdo\.hermes(\.[A-Za-z0-9.-]+)?$ ]]
}

# 동시 실행 방지: mkdir은 원자적이라 먼저 만든 쪽만 진행한다. 끝나면(실패 포함) 지운다.
mkdir "$LOCK" 2>/dev/null || fail 6 "이미 실행 중이에요(멈춘 실행이면 $LOCK 폴더를 지워 주세요)"
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

for n in "$INTERVAL_DAYS" "$REFRESH_DAYS" "$AUTO_DAYS"; do
  [[ "$n" =~ ^[0-9]+$ ]] || fail 2 "HERMES_RESIGN_*_DAYS는 숫자여야 해요"
done
NOW=$(date +%s)

# --if-due: 설치한 앱 만료가 AUTO_DAYS보다 많이 남았으면 건너뛴다. 만료 기록이 없으면 마지막 성공 INTERVAL_DAYS 기준.
if [ "$IF_DUE" = 1 ]; then
  exp="$(cat "$EXPIRES" 2>/dev/null)"
  if [[ "$exp" =~ ^[0-9]+$ ]]; then
    if [ $(( exp - NOW )) -gt $(( AUTO_DAYS * 86400 )) ]; then exit 0; fi
    log "설치한 앱 서명 만료 $(fmt "$exp") — ${AUTO_DAYS}일 안이라 다시 설치해요"
  elif [ -f "$STAMP" ]; then
    last="$(cat "$STAMP" 2>/dev/null)"
    if [[ "$last" =~ ^[0-9]+$ ]]; then
      if [ $(( NOW - last )) -lt $(( INTERVAL_DAYS * 86400 )) ]; then exit 0; fi
    else
      log "성공 기록 형식이 달라 무시하고 다시 설치해요"
    fi
  fi
fi

[ -n "$DEVICE_ID" ] || fail 2 "기기 id가 없어요(인자 또는 HERMES_DEVICE_ID)"
[[ "$DEVICE_ID" =~ ^[0-9A-Fa-f-]{20,40}$ ]] || fail 2 "기기 id 형식이 달라요(16진수와 '-' 20~40자)"
[ -f "$ROOT/Config/Local.xcconfig" ] || fail 2 "Config/Local.xcconfig(DEVELOPMENT_TEAM)가 없어요"
case "$CONFIGURATION" in Release|Debug) ;; *) fail 2 "구성은 Release 또는 Debug여야 해요" ;; esac

# 빌드 전: 만료가 REFRESH_DAYS 안인 Hermes 캐시 프로필을 옮겨 새 7일 프로필을 받게 한다(지우지 않는다).
for dir in "${PROFILE_DIRS[@]}"; do
  [ -d "$dir" ] || continue
  for f in "$dir"/*.mobileprovision; do
    [ -f "$f" ] || continue
    is_hermes_profile "$f" || continue
    exp="$(profile_expiry "$f")" || continue
    if [ $(( exp - NOW )) -le $(( REFRESH_DAYS * 86400 )) ]; then
      mkdir -p "$OLD_PROFILES"
      mv "$f" "$OLD_PROFILES/$(date '+%Y%m%d-%H%M%S')-$(basename "$f")" \
        && log "캐시 프로필 만료 $(fmt "$exp") — ${REFRESH_DAYS}일 안이라 새 프로필을 받게 old-profiles로 옮겼어요"
    fi
  done
done

# 맥 화면이 잠겨 있으면 서명 빌드를 하지 않는다: 잠긴 동안 xcodebuild가 Xcode 계정을 읽으면 데이터 보호 키체인을 못 읽어(-25308)
# 계정을 목록에서 지워 버린다(11/28 사고). 잠금 상태를 못 읽으면 막지 않는다.
if [ "$(ioreg -n Root -d1 -a 2>/dev/null | plutil -extract IOConsoleLocked raw - 2>/dev/null)" = "true" ]; then
  fail 7 "Mac 화면 잠김 — 잠금을 풀고 다시 설치해 주세요(잠긴 채 빌드하면 Xcode 계정이 지워져요)"
fi

# 연결 확인(빌드 전): 설치 사이트(installer.py step_connect·judge_connection)와 같은 순서·문구.
# 기기 id·IP는 로그에 남기지 않는다.
device_transport() {   # devicectl 목록에서 이 기기의 transportType(없으면 빈 값)
  local tmp t
  tmp="$(mktemp)" || return 0
  xcrun devicectl list devices --json-output "$tmp" >/dev/null 2>&1 || true
  t="$(python3 - "$tmp" "$DEVICE_ID" <<'EOF' 2>/dev/null
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
for d in data.get("result", {}).get("devices", []):
    hp = d.get("hardwareProperties", {})
    if hp.get("reality") != "physical":
        continue
    if sys.argv[2] in (d.get("identifier"), hp.get("udid")):
        print(d.get("connectionProperties", {}).get("transportType") or "")
        break
EOF
)"
  rm -f "$tmp"; echo "$t"
}
tcp_open() {   # host port → 0이면 열림(6초 제한)
  python3 - "$1" "$2" <<'EOF' 2>/dev/null
import socket, sys
s = socket.socket(); s.settimeout(6)
try:
    s.connect((sys.argv[1], int(sys.argv[2])))
except Exception:
    sys.exit(1)
finally:
    s.close()
EOF
}
INSTALL_MODE=""
transport="$(device_transport)"
if [ "$transport" = "localNetwork" ] || [ "$transport" = "wired" ]; then
  INSTALL_MODE="direct"
  log "아이폰이 맥과 같은 Wi-Fi(또는 USB)에 있어 중계 없이 설치"
else
  IPHONE_TAILNET_IP=""; RP_PORT="49152"
  # shellcheck disable=SC1090
  [ -f "$REMOTE_ENV" ] && . "$REMOTE_ENV"
  ts_ok=0
  if [ -n "$IPHONE_TAILNET_IP" ] && [ -x "$TAILSCALE" ]; then
    out="$("$TAILSCALE" ping --until-direct=false --c 2 --timeout 5s "$IPHONE_TAILNET_IP" 2>&1)" && ts_ok=1
    case "$out" in *"pong from"*) ts_ok=1 ;; esac
  fi
  [ -f "$REMOTE_ENV" ] && [ -n "$IPHONE_TAILNET_IP" ] || fail 8 "원격 설치 설정이 없어요(HERMES_REMOTE_ENV). 집 Wi-Fi에서 원격 설치 도구의 기기 설정을 먼저 만들어 주세요"
  [ "$ts_ok" = 1 ] || fail 8 "Tailscale에 아이폰이 안 보여요. 아이폰에서 Tailscale을 켜 주세요"
  tcp_open "$IPHONE_TAILNET_IP" "$RP_PORT" || fail 8 "아이폰이 Wi-Fi에 연결돼 있지 않아요(셀룰러만이면 설치할 수 없어요). 아무 Wi-Fi나 핫스팟에 연결해 주세요"
  [ -x "$REMOTE_INSTALL" ] || fail 8 "원격 설치 스크립트가 없어요($REMOTE_INSTALL)"
  INSTALL_MODE="remote"
  log "아이폰이 집 밖이라 Tailscale 중계로 설치"
fi

cd "$ROOT" || fail 2 "저장소 폴더로 이동하지 못했어요"
/usr/bin/caffeinate -di xcodegen generate --quiet > "$STATE_DIR/xcodegen.log" 2>&1 || fail 3 "xcodegen generate 실패($STATE_DIR/xcodegen.log)"

# generic 대상: 기기가 지금 안 보여도 빌드·서명은 된다(개인 팀 프로필에 기기가 이미 등록돼 있음).
/usr/bin/caffeinate -di xcodebuild build \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -configuration "$CONFIGURATION" \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED" \
  -skipPackagePluginValidation \
  -allowProvisioningUpdates > "$STATE_DIR/build.log" 2>&1 \
  || fail 4 "빌드·서명 실패: Xcode 계정 로그인을 확인해 주세요($STATE_DIR/build.log)"

APP="$DERIVED/Build/Products/$CONFIGURATION-iphoneos/Hermes.app"
[ -d "$APP" ] || fail 4 "빌드 결과(Hermes.app)를 찾지 못했어요"

# 빌드 뒤: 앱·확장 중 가장 먼저 끝나는 서명 만료가 REFRESH_DAYS보다 길게 남아야 설치한다.
app_exp=""
for p in "$APP/embedded.mobileprovision" "$APP"/PlugIns/*.appex/embedded.mobileprovision; do
  [ -f "$p" ] || continue
  e="$(profile_expiry "$p")" || fail 4 "새 앱의 서명 만료를 읽지 못했어요(embedded.mobileprovision)"
  if [ -z "$app_exp" ] || [ "$e" -lt "$app_exp" ]; then app_exp="$e"; fi
done
[ -n "$app_exp" ] || fail 4 "새 앱의 서명 만료를 읽지 못했어요(embedded.mobileprovision 없음)"
if [ $(( app_exp - NOW )) -le $(( REFRESH_DAYS * 86400 )) ]; then
  fail 4 "새 앱의 서명 만료가 늘지 않았어요(만료 $(fmt "$app_exp")). Xcode 계정 로그인과 프로필 캐시를 확인해 주세요"
fi

remote_ready() { [ -x "$REMOTE_INSTALL" ] && [ -f "$REMOTE_ENV" ]; }
: > "$STATE_DIR/install.log"
if [ "$INSTALL_MODE" = "direct" ] && /usr/bin/caffeinate -di xcrun devicectl device install app --device "$DEVICE_ID" "$APP" >> "$STATE_DIR/install.log" 2>&1; then
  how="같은 Wi-Fi"
elif { [ "$INSTALL_MODE" = "remote" ] || remote_ready; } && /usr/bin/caffeinate -di "$REMOTE_INSTALL" "$APP" "$DEVICE_ID" >> "$STATE_DIR/install.log" 2>&1; then
  how="원격"
else
  fail 5 "설치 실패: 아이폰 잠금을 풀고 다시 시도해 주세요($STATE_DIR/install.log)"
fi

date +%s > "$STAMP"
echo "$app_exp" > "$EXPIRES"
log "성공: $CONFIGURATION 빌드를 다시 서명해 ${how}로 설치했어요(서명 만료 $(fmt "$app_exp"))"

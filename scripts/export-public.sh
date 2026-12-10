#!/usr/bin/env bash
# 스크립트의 구현 목적: 비공개 저장소의 추적 파일 중 공개해도 되는 것만 대상 폴더에 복사하고, 개인 정보가 없는지 검사한다.
# 디자인 패턴: 복사 → 검사 게이트 3개(gitleaks, 금지어, 이미지). 하나라도 걸리면 무엇이 걸렸는지 출력하고 실패 종료한다.
#   - 복사 대상: git ls-files(작업 트리 내용) 중 제외 목록(docs/, AI 작업 지침, .claude/ .omc/ .superpowers/ .github/,
#     Local.xcconfig, 금지어 파일)을 뺀 것. .github(비공개 self-hosted runner CI)는 공개본에 넣지 않는다.
#   - 금지어: scripts/export-denylist.txt(Python 정규식, 공개본에서 빠짐). 파일이 없으면 실패한다.
#   - 이미지: png/jpg/heic 등은 앱 아이콘(AppIcon.appiconset)만 허용한다.
#   대상 폴더에 git init·커밋은 하지 않는다.
# usage: scripts/export-public.sh <대상 폴더>   (없거나 비어 있는 폴더)
# 종료 코드: 0 검사 통과, 1 검사 실패, 2 사용법·환경 오류
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DENYLIST="$ROOT/scripts/export-denylist.txt"
GITLEAKS="${GITLEAKS:-$(command -v gitleaks || echo /opt/homebrew/bin/gitleaks)}"

[ $# -eq 1 ] || { echo "usage: $0 <대상 폴더>" >&2; exit 2; }
[ -f "$DENYLIST" ] || { echo "금지어 파일 없음: $DENYLIST" >&2; exit 2; }
[ -x "$GITLEAKS" ] || { echo "gitleaks 없음(GITLEAKS=경로로 지정)" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 없음" >&2; exit 2; }

mkdir -p "$1"
OUT="$(cd "$1" && pwd)"
case "$OUT/" in "$ROOT/"*) echo "대상 폴더가 저장소 안에 있음: $OUT" >&2; exit 2 ;; esac
[ -z "$(ls -A "$OUT")" ] || { echo "대상 폴더가 비어 있지 않음: $OUT" >&2; exit 2; }

cd "$ROOT"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "주의: 커밋하지 않은 변경이 있다(작업 트리 내용으로 내보냄)" >&2
fi

# 공개본에서 뺄 경로(정규식, 저장소 기준 경로 전체에 맞춘다).
EXCLUDE='^(docs/|\.github/|\.claude/|\.omc/|\.superpowers/|\.cursor/)'
EXCLUDE+='|(^|/)(AGENTS|CLAUDE|GEMINI)\.md$|(^|/)\.(cursorrules|windsurfrules|clinerules)$'
EXCLUDE+='|^ios/Config/Local\.xcconfig$|^scripts/export-denylist\.txt$'

git ls-files -z | python3 -c '
import re, sys
ex = re.compile(sys.argv[1])
for f in sys.stdin.buffer.read().split(b"\0"):
    if f and not ex.search(f.decode()):
        sys.stdout.buffer.write(f + b"\0")
' "$EXCLUDE" | rsync -a --from0 --files-from=- ./ "$OUT/"

COUNT="$(find "$OUT" -type f | wc -l | tr -d ' ')"
echo "복사: ${COUNT}개 파일 → ${OUT}"

FAIL=0

# (a) gitleaks: 비밀 값(토큰·키) 검사.
if ! "$GITLEAKS" detect --no-git --source "$OUT" --redact --no-banner -v --exit-code 1 >"$OUT.gitleaks.log" 2>&1; then
  echo "실패(gitleaks):"; grep -E "RuleID|File|Line" "$OUT.gitleaks.log" || cat "$OUT.gitleaks.log"
  FAIL=1
fi
rm -f "$OUT.gitleaks.log"

# (b) 금지어: 걸린 파일:줄과 패턴을 출력한다(줄 내용은 출력하지 않는다).
if ! python3 - "$DENYLIST" "$OUT" <<'PY'
import os, re, sys
deny, out = sys.argv[1], sys.argv[2]
pats = [(l, re.compile(l)) for l in (x.rstrip("\n") for x in open(deny, encoding="utf-8"))
        if l.strip() and not l.lstrip().startswith("#")]
if not pats:
    print("금지어 파일이 비어 있음"); sys.exit(1)
hits = 0
for d, _, files in os.walk(out):
    for name in files:
        path = os.path.join(d, name)
        rel = os.path.relpath(path, out)
        data = open(path, "rb").read()
        # 바이너리(글꼴 등)는 경로만 본다: 글리프 이름·숫자 열이 금지어처럼 보인다. 이미지는 (c)가 따로 막는다.
        text = "" if b"\0" in data else data.decode("utf-8", "replace")
        for i, line in enumerate([rel] + text.splitlines()):
            for src, rx in pats:
                if rx.search(line):
                    print(f"실패(금지어): {rel}:{i if i else '경로'}: /{src}/")
                    hits += 1
sys.exit(1 if hits else 0)
PY
then
  FAIL=1
fi

# (c) 이미지: 앱 아이콘 외 사진·스크린숏은 넣지 않는다.
IMAGES="$(cd "$OUT" && find . -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.heic' \
  -o -iname '*.heif' -o -iname '*.gif' -o -iname '*.webp' \) ! -path '*/AppIcon.appiconset/*' | sed 's|^\./||')"
if [ -n "$IMAGES" ]; then
  echo "실패(이미지): 앱 아이콘이 아닌 이미지"; echo "$IMAGES"
  FAIL=1
fi

[ "$FAIL" = 0 ] || { echo "검사 실패: ${OUT} 를 공개하지 말 것" >&2; exit 1; }
echo "검사 통과"

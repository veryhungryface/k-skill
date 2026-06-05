#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

EDU_OFFICE="${1:-서울}"
SCHOOL_NAME="${2:-서울미래초등학교}"
FROM_DATE="${3:-2026-04-01}"
TO_DATE="${4:-2026-04-30}"
PORT="${KSKILL_PROXY_PORT:-4020}"
HOST="127.0.0.1"
BASE="http://${HOST}:${PORT}"

say() {
  printf '\n[%s] %s\n' "k-school-calendar-test" "$*"
}

need() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "missing required command: $1" >&2
    exit 1
  fi
}

need node
need npm
need curl
need python3

say "repo: $ROOT"
say "target: ${EDU_OFFICE} / ${SCHOOL_NAME} / ${FROM_DATE}~${TO_DATE}"

if [ ! -d node_modules ]; then
  say "installing npm dependencies"
  npm install
fi

say "running proxy syntax check"
npm run lint --workspace k-skill-proxy

say "running focused NEIS school-search/school-schedule tests"
node --test --test-name-pattern 'neis school-(search|schedule)' packages/k-skill-proxy/test/server.test.js

say "validating skill layout"
./scripts/validate-skills.sh

say "installing skill locally for agents"
for skill_home in "$HOME/.agents/skills" "$HOME/.claude/skills"; do
  mkdir -p "$skill_home"
  rm -rf "$skill_home/k-school-calendar"
  cp -R k-school-calendar "$skill_home/k-school-calendar"
done
printf 'installed:\n- %s/.agents/skills/k-school-calendar\n- %s/.claude/skills/k-school-calendar\n' "$HOME" "$HOME"

if [ -z "${KEDU_INFO_KEY:-}" ]; then
  cat <<'MSG'

[k-school-calendar-test] unit/local install checks passed.

Live NEIS 조회까지 테스트하려면 NEIS Open API 키가 필요합니다.
다음처럼 키를 export한 뒤 다시 실행하세요.

  export KEDU_INFO_KEY='발급받은_NEIS_인증키'
  bash k-school-calendar/scripts/test-local.sh 서울 서울미래초등학교 2026-04-01 2026-04-30

키 발급: https://open.neis.go.kr/
주의: hosted proxy에는 아직 school-schedule 라우트가 배포되지 않아 현재는 로컬 프록시로 테스트합니다.
MSG
  exit 0
fi

say "starting local k-skill-proxy on ${BASE}"
export KSKILL_PROXY_HOST="$HOST"
export KSKILL_PROXY_PORT="$PORT"
node packages/k-skill-proxy/src/server.js > /tmp/k-school-calendar-proxy.log 2>&1 &
proxy_pid=$!
trap 'kill "$proxy_pid" >/dev/null 2>&1 || true' EXIT

for _ in $(seq 1 30); do
  if curl -fsS "${BASE}/health" >/tmp/k-school-calendar-health.json 2>/dev/null; then
    break
  fi
  if ! kill -0 "$proxy_pid" >/dev/null 2>&1; then
    echo "proxy failed to start. log:" >&2
    sed -n '1,120p' /tmp/k-school-calendar-proxy.log >&2 || true
    exit 1
  fi
  sleep 1
done

if ! curl -fsS "${BASE}/health" >/tmp/k-school-calendar-health.json 2>/dev/null; then
  echo "proxy did not become ready. log:" >&2
  sed -n '1,120p' /tmp/k-school-calendar-proxy.log >&2 || true
  exit 1
fi

say "school-search"
curl -fsS --get "${BASE}/v1/neis/school-search" \
  --data-urlencode "educationOffice=${EDU_OFFICE}" \
  --data-urlencode "schoolName=${SCHOOL_NAME}" \
  > /tmp/k-school-calendar-school.json

python3 - <<'PY'
import json
from pathlib import Path
payload = json.loads(Path('/tmp/k-school-calendar-school.json').read_text())
rows = []
if isinstance(payload.get('schoolInfo'), list) and len(payload['schoolInfo']) > 1:
    rows = payload['schoolInfo'][1].get('row') or []
print(f"found schools: {len(rows)}")
for i, row in enumerate(rows[:5], 1):
    print(f"{i}. {row.get('SCHUL_NM')} / {row.get('ORG_RDNMA')} / {row.get('ATPT_OFCDC_SC_CODE')} / {row.get('SD_SCHUL_CODE')}")
if not rows:
    print(payload.get('RESULT') or payload)
    raise SystemExit(2)
PY

read -r ATPT_CODE SCHOOL_CODE RESOLVED_SCHOOL < <(python3 - <<'PY'
import json
from pathlib import Path
payload = json.loads(Path('/tmp/k-school-calendar-school.json').read_text())
rows = payload['schoolInfo'][1].get('row') or []
row = rows[0]
print(row['ATPT_OFCDC_SC_CODE'], row['SD_SCHUL_CODE'], row['SCHUL_NM'])
PY
)

say "school-schedule for ${RESOLVED_SCHOOL} (${ATPT_CODE}/${SCHOOL_CODE})"
curl -fsS --get "${BASE}/v1/neis/school-schedule" \
  --data-urlencode "educationOfficeCode=${ATPT_CODE}" \
  --data-urlencode "schoolCode=${SCHOOL_CODE}" \
  --data-urlencode "from=${FROM_DATE}" \
  --data-urlencode "to=${TO_DATE}" \
  > /tmp/k-school-calendar-schedule.json

python3 - <<'PY'
import json
from pathlib import Path
payload = json.loads(Path('/tmp/k-school-calendar-schedule.json').read_text())
rows = []
if isinstance(payload.get('SchoolSchedule'), list) and len(payload['SchoolSchedule']) > 1:
    rows = payload['SchoolSchedule'][1].get('row') or []
print(f"schedule rows: {len(rows)}")
for row in rows[:20]:
    day = row.get('AA_YMD', '')
    name = row.get('EVENT_NM', '')
    content = row.get('EVENT_CNTNT') or ''
    print(f"- {day}: {name}" + (f" ({content})" if content else ""))
if not rows:
    print(payload.get('RESULT') or payload)
PY

say "done"

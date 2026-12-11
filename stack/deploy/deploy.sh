#!/bin/sh
# Deploy a new version of the integration service, smoke-test it, and roll back automatically if it fails.
# Run on the security host by the GitHub Actions deploy workflow, through Systems Manager (step 14).
#
#   deploy.sh <version> <bucket>
#
# 1. Download the release from S3 and build it as its own image tag. The running version's image is kept,
#    so rolling back needs no download or build.
# 2. Switch the service to the new version.
# 3. Smoke test: is it answering, is login still required, can a user log in, are the 100 devices listed,
#    can events be read? Checks what the service does, not only that it started.
# 4. Pass: keep it. Fail: switch back to the previous version and smoke-test that.
# Every deploy is appended to deploy/deploy-log.csv with its timings.
# Exit codes: 0 deployed, 1 rolled back (site healthy on the old version), 2 rollback failed, 3 nothing changed.
set -u
VERSION="$1"
BUCKET="$2"
SITE=/opt/site-security
LOG="$SITE/deploy/deploy-log.csv"
API=http://127.0.0.1:8000
cd "$SITE" || exit 3

now() { date +%s.%N | cut -c1-14; }
elapsed() { echo "$1 $2" | awk '{printf "%.2f", $2 - $1}'; }
env_get() { grep "^$1=" .env | tail -1 | cut -d= -f2-; }

CURRENT=$(env_get INTEGRATION_VERSION)
CURRENT=${CURRENT:-latest}
[ -f "$LOG" ] || echo "time_utc,version,previous,result,smoke_failure,deploy_s,bad_version_live_s" > "$LOG"
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),$VERSION,$CURRENT,$1,$2,$3,$4" >> "$LOG"; }
echo "running: $CURRENT  deploying: $VERSION"

# 1. Release -> image. A failure here changes nothing.
T0=$(now)
REL="/opt/releases/integration-$VERSION"
rm -rf "$REL" && mkdir -p "$REL"
if ! /snap/bin/aws s3 cp "s3://$BUCKET/site/releases/integration-$VERSION.tar.gz" - --region us-east-2 --only-show-errors | tar -xz -C "$REL"; then
  echo "DOWNLOAD FAILED: nothing changed"; log build_failed download "" ""; exit 3
fi
if ! docker build -q -t "site-security-integration:$VERSION" "$REL" > /dev/null; then
  echo "BUILD FAILED: nothing changed"; log build_failed build "" ""; exit 3
fi

switch_to() {
  sed -i '/^INTEGRATION_VERSION=/d' .env
  echo "INTEGRATION_VERSION=$1" >> .env
  docker compose up -d --no-deps integration > /dev/null 2>&1
}

smoke() {
  i=0
  until curl -sf "$API/health" > /dev/null; do
    i=$((i + 1)); [ $i -gt 60 ] && { echo "not answering"; return 1; }; sleep 1
  done
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$API/devices")" = "401" ] || { echo "devices readable without login"; return 1; }
  pw=$(env_get AUTH_VIEWER_PASSWORD)
  token=$(curl -sf -X POST "$API/token" -H 'Content-Type: application/json' \
    -d "{\"username\":\"viewer\",\"password\":\"$pw\"}" | grep -o '"access_token":"[^"]*"' | cut -d'"' -f4)
  [ -n "$token" ] || { echo "login failed"; return 1; }
  n=$(curl -sf "$API/devices" -H "Authorization: Bearer $token" | grep -o '"device":' | wc -l)
  [ "$n" -ge 100 ] || { echo "devices listed: $n of 100"; return 1; }
  curl -sf "$API/events?limit=5" -H "Authorization: Bearer $token" > /dev/null || { echo "events not readable"; return 1; }
  return 0
}

# 2-3. Switch and test.
switch_to "$VERSION"
LIVE=$(now)
if reason=$(smoke); then
  echo "DEPLOYED $VERSION ($(elapsed "$T0" "$(now)") s)"
  log deployed "" "$(elapsed "$T0" "$(now)")" ""
  exit 0
fi

# 4. Roll back.
echo "SMOKE TEST FAILED: $reason. Rolling back to $CURRENT"
switch_to "$CURRENT"
if smoke > /dev/null; then
  BAD=$(elapsed "$LIVE" "$(now)")
  echo "ROLLED BACK to $CURRENT: the bad version was live for $BAD s"
  log rolled_back "$reason" "$(elapsed "$T0" "$(now)")" "$BAD"
  exit 1
fi
echo "ROLLBACK FAILED: a human is needed"
log rollback_failed "$reason" "$(elapsed "$T0" "$(now)")" ""
exit 2

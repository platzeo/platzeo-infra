#!/usr/bin/env bash
# Calls one cron route of the Platzeo app on this machine.
#
#   platzeo-cron.sh <path-and-query> [max-seconds]
#   platzeo-cron.sh "events?job=push" 55
#
# Installed as /usr/local/bin/platzeo-cron.sh and run by /etc/cron.d/platzeo-app
# as the user platzeo, the only one who can read the app's .env. The secret is
# read from there at each call and passed in the Authorization header; it is
# never written anywhere else. The call goes to the live slot directly
# ([::1]:<port from /opt/platzeo/active-port>), not through nginx, with the
# public host name so that the app answers as on the web.
set -euo pipefail

ENV_FILE=/opt/platzeo/shared/.env
ROUTE=${1:?usage: platzeo-cron.sh <path-and-query> [max-seconds]}
MAX=${2:-120}

SECRET=$(grep -m1 '^CRON_SECRET=' "$ENV_FILE" | cut -d= -f2- | tr -d '"'"'"'\r')
if [ -z "$SECRET" ]; then
  echo "$(date -Is) $ROUTE: CRON_SECRET is not set in $ENV_FILE" >&2
  exit 1
fi

# A 4xx or 5xx answer is an error (exit 22) and ends up in the log, with the
# report that names the part that failed.
if ! OUT=$(curl -sS --fail-with-body -m "$MAX" \
  -H "Host: www.platzeo.de" \
  -H "Authorization: Bearer $SECRET" \
  "http://[::1]:$(cat /opt/platzeo/active-port)/api/cron/$ROUTE" 2>&1); then
  echo "$(date -Is) $ROUTE: FAILED: $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-1500)" >&2
  exit 1
fi

# One line per run that did something: an answer whose counters are all zero
# is not logged (the prune job's "cutoff" date is no counter).
if printf '%s' "$OUT" | sed 's/"cutoff":"[^"]*"//g' | grep -q ':[1-9]'; then
  echo "$(date -Is) $ROUTE: $OUT"
fi

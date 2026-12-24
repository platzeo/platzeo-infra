#!/usr/bin/env bash
# Fills staging with an anonymised copy of production. Run on the main PC in
# Git Bash, WireGuard on. The data is anonymised on the production server in a
# throwaway database (staging/anonymise.sql); only the result leaves it.
#
#   bash staging/refresh.sh
#
# Afterwards every account has the password of the vault item "Platzeo –
# staging accounts". admin@staging.invalid is a platform admin and
# owner@staging.invalid an organisation owner.
set -euo pipefail
cd "$(dirname "$0")"
WEB="ssh -o BatchMode=yes -i $HOME/.ssh/id_colo_ed25519 ubuntu@62.176.249.203"
STAGING="ssh -o BatchMode=yes -i $HOME/.ssh/id_colo_ed25519 ubuntu@10.10.10.91"
PLATZEO_WEB=${PLATZEO_WEB:-C:/Users/info/platzeo-web}
TMP=platzeo-anonymise

HASH=$(vw exec --env PW="vault://Platzeo – staging accounts/password" -- \
  node -e 'process.stdout.write(require(process.argv[1] + "/node_modules/bcryptjs").hashSync(process.env.PW, 10))' "$PLATZEO_WEB")
[[ "$HASH" == \$2* ]] || { echo "no password hash" >&2; exit 1; }

cleanup() { $WEB "sudo docker rm -fv $TMP >/dev/null 2>&1 || true"; }
trap cleanup EXIT
cleanup
$WEB "sudo docker run -d --name $TMP --network none --tmpfs /var/lib/postgresql -e POSTGRES_USER=platzeo -e POSTGRES_DB=platzeo -e POSTGRES_HOST_AUTH_METHOD=trust postgres:18 >/dev/null
  for i in \$(seq 30); do sudo docker exec $TMP pg_isready -q -h 127.0.0.1 -U platzeo && break; sleep 1; done
  sudo docker exec platzeo-db pg_dump -U platzeo -Fc platzeo | sudo docker exec -i $TMP pg_restore -U platzeo -d platzeo --no-owner --exit-on-error"
echo "copied into a throwaway database"
$WEB "sudo docker exec -i $TMP psql -q -U platzeo -d platzeo -v password_hash='$HASH' -f -" < anonymise.sql
echo "anonymised"
$STAGING 'sudo bash -c "systemctl stop platzeo@3600 platzeo@3601; docker exec platzeo-db psql -q -U platzeo -d postgres -c \"DROP DATABASE IF EXISTS platzeo WITH (FORCE)\" -c \"CREATE DATABASE platzeo\""'
$WEB "sudo docker exec $TMP pg_dump -U platzeo -Fc platzeo" | $STAGING "sudo docker exec -i platzeo-db pg_restore -U platzeo -d platzeo --no-owner --exit-on-error"
$STAGING 'sudo bash -c "port=\$(cat /opt/platzeo/active-port 2>/dev/null) && systemctl start platzeo@\$port || true"'
echo "staging has the new data"

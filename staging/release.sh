#!/usr/bin/env bash
# Puts a commit of platzeo-web on staging the way the Deploy workflow puts
# master on production: upload into the slot that is not live, install, migrate,
# activate. The build comes from the CI run of that commit (artifact
# "next-build", kept for three days), so nothing is built on the PC. Run in Git
# Bash, WireGuard on.
#
#   bash staging/release.sh <branch or commit>
set -euo pipefail
REF=${1:?usage: release.sh <branch or commit>}
PLATZEO_WEB=${PLATZEO_WEB:-/c/Users/info/platzeo-web}
REPO=platzeo/platzeo-web
STAGING="ssh -o BatchMode=yes -i $HOME/.ssh/id_colo_ed25519 ubuntu@10.10.10.91"

git -C "$PLATZEO_WEB" fetch -q origin
COMMIT=$(git -C "$PLATZEO_WEB" rev-parse -q --verify "origin/$REF^{commit}" || git -C "$PLATZEO_WEB" rev-parse --verify "$REF^{commit}")
RUN=$(gh run list --repo $REPO --workflow ci.yml --commit "$COMMIT" --status success --limit 1 --json databaseId --jq '.[0].databaseId // empty')
[ -n "$RUN" ] || { echo "no finished CI run for ${COMMIT:0:7}: push it and wait for the checks" >&2; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
gh run download "$RUN" --repo $REPO --name next-build --dir "$TMP"

NEW=$($STAGING 'case "$(sudo cat /opt/platzeo/active-port 2>/dev/null)" in 3600) echo 3601;; *) echo 3600;; esac')
echo "uploading ${COMMIT:0:7} into slot-$NEW ..."
git -C "$PLATZEO_WEB" -c core.autocrlf=false -c core.eol=lf archive --format=tar.gz "$COMMIT" -- . ':!.github' ':!dev' ':!tests' ':!public/uploads' |
  $STAGING "sudo bash -c 'set -e; cd /opt/platzeo; rm -rf slot-$NEW; mkdir slot-$NEW; tar -xzf - -C slot-$NEW --no-same-owner'"
$STAGING "sudo bash -c 'set -e; cd /opt/platzeo; tar -xzf - -C slot-$NEW --no-same-owner
    ln -s /opt/platzeo/shared/.env slot-$NEW/.env; ln -s /opt/platzeo/shared/uploads slot-$NEW/public/uploads
    chown -R platzeo:platzeo slot-$NEW'" < "$TMP/next-build.tar.gz"
$STAGING "sudo -u platzeo bash -c 'cd /opt/platzeo/slot-$NEW && HOME=/opt/platzeo npm ci --omit=dev --no-audit --no-fund >/dev/null' &&
  sudo -u platzeo bash /opt/platzeo/slot-$NEW/scripts/run-migrations.sh | grep -v Skip &&
  sudo DRAIN_SECONDS=1 bash /opt/platzeo/slot-$NEW/scripts/activate-slot.sh $NEW"
echo "staging runs ${COMMIT:0:7}"

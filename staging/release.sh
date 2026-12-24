#!/usr/bin/env bash
# Puts a commit of platzeo-web on staging the way the Deploy workflow puts
# master on production: build, upload into the slot that is not live, install,
# migrate, activate. Run on the main PC in Git Bash, WireGuard on.
#
#   bash staging/release.sh <branch or commit>
set -euo pipefail
REF=${1:?usage: release.sh <branch or commit>}
PLATZEO_WEB=${PLATZEO_WEB:-/c/Users/info/platzeo-web}
TREE=/c/Users/info/worktrees/platzeo-web-staging
STAGING="ssh -o BatchMode=yes -i $HOME/.ssh/id_colo_ed25519 ubuntu@10.10.10.91"

COMMIT=$(git -C "$PLATZEO_WEB" rev-parse --verify "$REF^{commit}")
if [ -d "$TREE" ]; then
  git -C "$TREE" checkout -q --detach "$COMMIT"
else
  git -C "$PLATZEO_WEB" worktree add -q --detach "$TREE" "$COMMIT"
fi
# A link, not a copy. Before the folder goes: cmd //c rmdir node_modules
[ -e "$TREE/node_modules" ] || cmd //c mklink //J "$(cygpath -w "$TREE/node_modules")" "$(cygpath -w "$PLATZEO_WEB/node_modules")" >/dev/null
[ ! -e "$TREE/.env" ] || { echo "$TREE has an .env, which would end up in the build" >&2; exit 1; }
cd "$TREE"
if [ "$(cat .next/built-from 2>/dev/null)" != "$COMMIT" ]; then
  echo "building ${COMMIT:0:7} ..."
  NEXT_TELEMETRY_DISABLED=1 PLATZEO_TEST_BUILD=1 npm run build > /tmp/platzeo-staging-build.log 2>&1 || { tail -30 /tmp/platzeo-staging-build.log; exit 1; }
  echo "$COMMIT" > .next/built-from
fi

NEW=$($STAGING 'case "$(sudo cat /opt/platzeo/active-port 2>/dev/null)" in 3600) echo 3601;; *) echo 3600;; esac')
echo "uploading into slot-$NEW ..."
tar -czf - --exclude=./node_modules --exclude=./.git --exclude=./.github --exclude=./.next/cache --exclude=./.next/dev \
  --exclude=./dev --exclude=./tests --exclude=./public/uploads . |
  $STAGING "sudo bash -c 'set -e; cd /opt/platzeo; rm -rf slot-$NEW; mkdir slot-$NEW; tar -xzf - -C slot-$NEW --no-same-owner
    ln -s /opt/platzeo/shared/.env slot-$NEW/.env; rm -rf slot-$NEW/public/uploads; ln -s /opt/platzeo/shared/uploads slot-$NEW/public/uploads
    chown -R platzeo:platzeo slot-$NEW'"
$STAGING "sudo -u platzeo bash -c 'cd /opt/platzeo/slot-$NEW && HOME=/opt/platzeo npm ci --omit=dev --no-audit --no-fund >/dev/null' &&
  sudo -u platzeo bash /opt/platzeo/slot-$NEW/scripts/run-migrations.sh | grep -v Skip &&
  sudo DRAIN_SECONDS=1 bash /opt/platzeo/slot-$NEW/scripts/activate-slot.sh $NEW"
echo "staging runs ${COMMIT:0:7}"

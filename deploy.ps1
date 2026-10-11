$ErrorActionPreference = "Stop"

# -- Config -----------------------------------------------------------
# Colo web VM (web.rath.li), moved from 1blu on 2026-09-19. The app runs as systemd service
# `platzeo@<port>` (user platzeo) in two slots, /opt/platzeo/slot-3600 and slot-3601, of which
# one is live (/opt/platzeo/active-port); PostgreSQL 18 is the docker container `platzeo-db`
# (127.0.0.1:5432). SSH as ubuntu (key-only) and use sudo; the old deploy logged in as root.
# Previous version of this script: deploy.ps1.bak-1blu-2026-09-19
$Server    = "62.176.249.203"
$SshUser   = "ubuntu"
$SshKey    = "$HOME\.ssh\id_colo_ed25519"
$RemoteBase = "/opt/platzeo"
$Remote    = "$SshUser@$Server"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Step($msg)  { Write-Host "`n> $msg" -ForegroundColor Cyan }
function Ok($msg)    { Write-Host "  OK: $msg" -ForegroundColor Green }
function Fail($msg)  { Write-Host "  FAIL: $msg" -ForegroundColor Red; exit 1 }

function Find-Rsync {
    # Prefer cwrsync — it's the Cygwin-based all-in-one bundle (rsync.exe +
    # ssh.exe + DLLs sitting next to each other), installed via `scoop install cwrsync`.
    $cwrsync = "$env:USERPROFILE\scoop\apps\cwrsync\current\bin\rsync.exe"
    if (Test-Path $cwrsync) { return $cwrsync }
    $cmd = Get-Command rsync -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $gitRsync = "$env:ProgramFiles\Git\usr\bin\rsync.exe"
    if (Test-Path $gitRsync) { return $gitRsync }
    Fail "rsync not found. Install with: scoop install cwrsync"
}

# cwrsync and its bundled ssh are Cygwin tools, so path arguments need the
# /cygdrive/<letter>/... form. Translate "C:\Users\info\.ssh\id_rath"
# -> "/cygdrive/c/Users/info/.ssh/id_rath".
function ConvertTo-CygPath($winPath) {
    if ($winPath -match '^([A-Za-z]):(.*)$') {
        return "/cygdrive/" + $matches[1].ToLower() + ($matches[2] -replace '\\', '/')
    }
    return $winPath -replace '\\', '/'
}

# -- 0. Build locally -------------------------------------------------
# Building locally dates from the 1blu box (8 GB, no swap: Turbopack got OOM-killed there).
# Kept on the web VM: it is shared with many other services, so a build there would compete
# with them. Build here, ship the .next artifact.
Step "Building locally (npm run build)"
Push-Location "$ScriptDir\web"
& npm run build
$buildExit = $LASTEXITCODE
Pop-Location
if ($buildExit -ne 0) { Fail "local build failed" }
Ok "Build complete"

# -- 1. Pick the slot that is not live ------------------------------
# The new build goes into the other slot while the live one keeps serving;
# scripts/activate-slot.sh switches over at the end (step 5).
Step "Finding the live slot"
$Active = (ssh -i $SshKey $Remote "sudo cat $RemoteBase/active-port").Trim()
if ($LASTEXITCODE -ne 0) { Fail "could not read $RemoteBase/active-port" }
switch ($Active) {
    "3600" { $NewPort = "3601" }
    "3601" { $NewPort = "3600" }
    default { Fail "unexpected active port: '$Active'" }
}
$RemoteApp = "$RemoteBase/slot-$NewPort"
Ok "live: $Active, deploying into slot-$NewPort"

# -- 2. Upload --------------------------------------------------------
# Direct rsync over SSH: only changed files (and changed chunks within
# files) are sent, so repeat deploys are fast — most of .next overlaps
# between builds. No local tarball, no extract step on the server.
#
# CRITICAL: --delete will wipe anything on the server that doesn't exist
# locally. Every path that holds server-only state MUST be excluded:
#   - node_modules: installed on the server in step 4
#   - .next/cache: Turbopack incremental state, server-only
#   - .env / .env.local / .env.production: secrets, never in repo
#   - .next/dev, dev/, tests/ and the test configs: local-only (dev server
#     output, docker stack, test suites). Not server state, just never shipped.
#   - .env.*: every other local env file (.env.development.local, ...).
#   - public/uploads: user-uploaded restaurant logos/hero images, written
#     by /api/admin/upload. WIPING THESE BREAKS EVERY RESTAURANT'S BRANDING.
#   - public/platzeo-staff*.apk: the staff app's APK, copied to the server by
#     hand (122 MB, in no repository) and served as /platzeo-staff-<version>.apk.
# In a slot, .env, public/uploads and the APKs are links into
# /opt/platzeo/shared; the excludes keep the links.
# If you add another on-disk persistence path on the server, add it here
# before the next deploy.
Step "Uploading to $Server with rsync"
$Rsync = Find-Rsync
# Use rsync's bundled ssh (Cygwin-built, understands /cygdrive paths) when
# present. The system Win32 OpenSSH wouldn't accept the path form rsync passes.
# Point UserKnownHostsFile at the system OpenSSH known_hosts so Cygwin ssh
# reuses host keys already cached by previous scp/ssh deploys instead of
# bailing out with "Host key verification failed."
$BundledSsh = Join-Path (Split-Path $Rsync -Parent) "ssh.exe"
$SshKeyCyg = ConvertTo-CygPath $SshKey
$KnownHostsCyg = ConvertTo-CygPath "$env:USERPROFILE\.ssh\known_hosts"
if (Test-Path $BundledSsh) {
    $RshCmd = "'$(ConvertTo-CygPath $BundledSsh)' -i '$SshKeyCyg' -o UserKnownHostsFile=$KnownHostsCyg"
} else {
    $RshCmd = "ssh -i '$SshKeyCyg'"
}
Push-Location $ScriptDir
# --rsync-path runs the receiving rsync as root via sudo so it can write into
# /opt/platzeo (owned by the service user) and hand every file to platzeo:platzeo.
& $Rsync -az --delete `
    --rsync-path='sudo rsync' `
    --chown='platzeo:platzeo' `
    --exclude='.git' `
    --exclude='.github' `
    --exclude='node_modules' `
    --exclude='.next/cache' `
    --exclude='.next/dev' `
    --exclude='.env.*' `
    --exclude='/dev' `
    --exclude='/tests' `
    --exclude='/test-results' `
    --exclude='/playwright-report' `
    --exclude='/vitest.config.ts' `
    --exclude='/playwright.config.ts' `
    --exclude='/scripts/test-*.mjs' `
    --exclude='.env' `
    --exclude='.env.local' `
    --exclude='.env.production' `
    --exclude='public/uploads' `
    --exclude='public/platzeo-staff*.apk' `
    -e $RshCmd `
    "web/" "${Remote}:${RemoteApp}/"
$rsyncExit = $LASTEXITCODE
Pop-Location
if ($rsyncExit -ne 0) { Fail "rsync failed" }
Ok "Upload complete"

# -- 3. Install dependencies -----------------------------------------
# Lockfile-exact, production-only install. The build already happened
# locally, so devDependencies (drizzle-kit, tailwind, tsx, eslint) are
# dead weight on the server.
Step "Installing dependencies (npm ci --omit=dev)"
# The cd runs as platzeo too: $RemoteApp is mode 700 and the SSH user cannot enter it.
ssh -i $SshKey $Remote "sudo -u platzeo bash -c 'cd $RemoteApp && HOME=/opt/platzeo npm ci --omit=dev'"
if ($LASTEXITCODE -ne 0) { Fail "npm ci failed" }
Ok "Dependencies installed"

# -- 4. Run SQL migrations -------------------------------------------
# run-migrations.sh applies the hand-written drizzle/*.sql files in order, each
# in its own transaction, tracked idempotently in the _migrations table.
# db:push was removed: it hangs on rename-conflict prompts over non-TTY SSH even
# with --force (which only bypasses data-loss prompts). Schema changes must now
# ship as a drizzle/*.sql file.
Step "Running SQL migrations"
# Runs as platzeo because only that user can read .env (DATABASE_URL -> 127.0.0.1:5432 = platzeo-db).
ssh -i $SshKey $Remote "sudo -u platzeo bash $RemoteApp/scripts/run-migrations.sh"
if ($LASTEXITCODE -ne 0) { Fail "SQL migrations failed" }
Ok "Migrations applied"

# -- 5. Switch to the new slot ---------------------------------------
# activate-slot.sh starts platzeo@<new port>, waits for /api/health, loads
# the home page, the login and one restaurant's booking page, then points
# nginx at the new slot and stops the old one after a short drain. If a
# check fails it stops the new slot again and the old version stays live,
# so a deploy causes no 502.
Step "Switching to slot-$NewPort"
ssh -i $SshKey $Remote "sudo bash $RemoteApp/scripts/activate-slot.sh $NewPort"
if ($LASTEXITCODE -ne 0) { Fail "the new slot failed its checks; slot-$Active is still live" }
Ok "slot-$NewPort is live"

# -- Done -------------------------------------------------------------
Write-Host "`nDeploy complete!" -ForegroundColor Green
Write-Host "  https://www.platzeo.de"

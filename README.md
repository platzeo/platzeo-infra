# platzeo-infra

How Platzeo is put together: the repositories, the servers, the domains,
how each part is deployed, and the server files that belong to no single
app. Start here.

## Repositories

All private, in the [platzeo](https://github.com/platzeo) organisation,
default branch `master`. Check them out next to each other; the folder names
are what the scripts in each repository expect:

| Folder | Repository | What | Deploy |
| --- | --- | --- | --- |
| `./` | [platzeo-infra](https://github.com/platzeo/platzeo-infra) | this overview, `deploy.ps1`, server files in `nginx/`, run notes | files installed by hand |
| `web/` | [platzeo-web](https://github.com/platzeo/platzeo-web) | the web app: booking pages, widget, admin, platform, API, OAuth, MCP (Next.js, PostgreSQL) | workflow "Deploy", started by hand |
| `staff/` | [platzeo-staff-app](https://github.com/platzeo/platzeo-staff-app) | the Android app for restaurant staff (Expo) | workflow "Android release" → Google Play draft |
| `wordpress-plugin/` | [platzeo-wordpress-plugin](https://github.com/platzeo/platzeo-wordpress-plugin) | the WordPress plugin | zip built by hand, served by the web app |
| `status/` | [platzeo-status](https://github.com/platzeo/platzeo-status) | status page and monitoring, status.platzeo.de | every push to master |

```sh
git clone https://github.com/platzeo/platzeo-infra.git platzeo
cd platzeo
git clone https://github.com/platzeo/platzeo-web.git web
git clone https://github.com/platzeo/platzeo-staff-app.git staff
git clone https://github.com/platzeo/platzeo-wordpress-plugin.git wordpress-plugin
git clone https://github.com/platzeo/platzeo-status.git status
```

The app folders are ignored by this repository. Each repository's README
explains how to run and test it.

Working conventions: commits go straight to `master` (no long-lived
branches), Conventional Commit subjects without a scope
(`fix: keep the staged attachment until the upload finishes`), and
releases as `chore: release <version>`.

## How the parts fit

```text
 guests ──► <slug>.platzeo.de, widget on restaurant sites, WordPress plugin ─┐
 restaurants ──► www.platzeo.de/admin, staff app (Android) ───────────────────┤
 partner apps, AI assistants ──► /api/v1, oauth.platzeo.de, mcp.platzeo.de ──┤
                                                                             ▼
                        web VM 62.176.249.203 (colo): nginx ─► Next.js (platzeo@3600|3601)
                                                     └─► PostgreSQL 18 (docker platzeo-db)
                        mail.rath.li (Stalwart) ◄── booking mails from noreply@platzeo.de
                        Stripe, Firebase (push), Apple/Google Wallet ◄── outbound from the app

 netcup1 185.244.195.75 (outside the colo) ──► checks all of the above ──► status.platzeo.de
```

## Domains and DNS

DNS for `platzeo.de` and `platzeo.com` is at INWX.

| Name | Points at | Serves |
| --- | --- | --- |
| `platzeo.de` | web VM | 301 to www |
| `www.platzeo.de` | web VM | marketing site, admin, platform, APIs |
| `*.platzeo.de` | web VM | one booking page per restaurant slug |
| `oauth.platzeo.de` | web VM (wildcard) | OAuth server, own block in `nginx/platzeo.conf` |
| `mcp.platzeo.de` | web VM (wildcard) | MCP server, through the wildcard nginx block |
| `status.platzeo.de` | netcup1 (own A/AAAA) | status page |
| `platzeo.com`, `www.platzeo.com` | web VM | 301 to www.platzeo.de |
| MX `platzeo.de` | `mail.rath.li` | mail for @platzeo.de |

Restaurant slugs that would collide with system names are reserved in
`web/app/api/signup/reserved-slugs.ts`.

**Certificates.** There is no wildcard certificate. One Let's Encrypt
certificate for `platzeo.de` lists the apex, `oauth`, `mcp` and one name per
restaurant slug; `/usr/local/bin/platzeo-cert-sync.sh` on the web VM (cron
`/etc/cron.d/platzeo-cert-sync`, every 10 minutes) reissues it whenever a
restaurant is added or removed. `www.platzeo.de` has its own certificate.
The sync script lives only on the server. Since the DNS moved to INWX, which
has an API, a DNS-01 wildcard would now be possible; it hasn't been set up.

## Servers

**Web VM** (`web.rath.li`, 62.176.249.203 / 2a01:584:3e::10), a VM on the
colo server, shared with other sites. SSH as `ubuntu` with the colo key.

- The app runs in two slots, `/opt/platzeo/slot-3600` and `slot-3601`,
  as systemd `platzeo@<port>`. `/opt/platzeo/active-port` names the live one;
  `/opt/platzeo/web` links to it. nginx's upstream `platzeo_app` points at
  it.
- `/opt/platzeo/shared`: the production `.env` (edited by hand, never
  deployed), uploaded restaurant images, the staff app APKs.
- PostgreSQL 18 in docker `platzeo-db` (compose in `/opt/platzeo-db`),
  127.0.0.1:5432.
- Apple Wallet certificates in `/opt/platzeo/cert`.
- Cron: `/etc/cron.d/platzeo-app` (from `nginx/` here) and the certificate
  sync above.

Details, including every step of a deploy: `web/DEPLOY.md`.

**Staging** (VM 134 `plzstage` on the colo server, 10.10.10.91, WireGuard
only): the same layout as production with an anonymised copy of its data. It
answers under the real names, so nothing in the app has to know about it. To
look at it, start a browser that takes the names from there:

```sh
chrome --user-data-dir=/tmp/platzeo-staging --ignore-certificate-errors \
  --host-resolver-rules="MAP *.platzeo.de 10.10.10.91, MAP platzeo.de 10.10.10.91"
```

- Every answer carries the header `X-Platzeo-Staging`. Mails go nowhere, they
  are at `https://www.platzeo.de/__mail/` in that browser.
- Logins: vault item "Platzeo – staging accounts".
- No keys for Stripe, wallets, push, Google or the helpdesk, and its firewall
  blocks the way to the production servers.
- Not backed up. `staging/setup.sh` makes it again from an empty Ubuntu VM.

**netcup1** (185.244.195.75), a small VPS at netcup, outside the colo on
purpose. Runs the status page (systemd `platzeo-status`) next to the Uptime
Kuma instances for other projects. netcup blocks outgoing SMTP from it, so
its alert mails go out through Stalwart's JMAP API. Details:
`status/README.md`.

**Mail**: Stalwart on `mail.rath.li`. The app sends as `noreply@platzeo.de`
over port 587 with STARTTLS.

## Deploying each part

- **Web app**: GitHub, platzeo-web, Actions → "Deploy" → Run workflow on
  master, type `deploy`. Blue/green: the new version goes into the idle slot
  and only takes traffic after its checks pass, so there's no downtime.
  `deploy.ps1` in this repository does the same from a Windows machine
  (`.\deploy.ps1 | Tee-Object -FilePath <absolute path>`, no `2>&1`).
  Before a deploy with migrations, try it on staging: `bash staging/refresh.sh`
  copies production's data there without names, addresses and secrets,
  `bash staging/release.sh <branch>` builds and activates a version there with
  the scripts of the production deploy.
- **Staff app**: tag `v<version>` or run "Android release" by hand with a
  track. A manual run with a track uploads a draft to Google Play, which is
  then released in the Play Console. The APK on the website is copied to
  `/opt/platzeo/shared` by hand.
- **WordPress plugin**: bump the version, run `build-zip.ps1` (writes the zip
  into the plugin repo and into `web/public/`), commit both, deploy the web
  app.
- **Status page**: push to master. To announce maintenance or explain an
  incident, add a Markdown file to `status/notices/` and push.

## Monitoring

https://status.platzeo.de checks the website, booking pages, widget,
availability API, login, public API, OAuth, MCP, the mail server and the
sending mailbox, ping over IPv4 and IPv6, DNS at all three INWX name
servers, and certificate lifetimes, from outside the colo. When a check goes
down or comes back it mails an alert. `/api/status` returns the same as JSON.

## Secrets: where they are

None are in any repository.

| What | Where |
| --- | --- |
| production app settings (DB, auth, Stripe, SMTP, wallets, FCM, cron secret) | `/opt/platzeo/shared/.env` on the web VM |
| deploy keys for GitHub Actions | repository secrets `DEPLOY_SSH_KEY` / `DEPLOY_KNOWN_HOSTS` in platzeo-web and platzeo-status |
| Android upload keystore, Play service account, `google-services.json` | repository secrets in platzeo-staff-app; originals in the access vault |
| status page mail login and alert address | `/etc/platzeo-status.env` on netcup1 |
| Apple Wallet certificates | `/opt/platzeo/cert` on the web VM, local copies in `cert/` (ignored) |
| server, DNS and mailbox passwords | the access vault on the owner's machine |

## In this repository

- `deploy.ps1`: the Windows deploy described above. Keep its exclude list
  equal to the one in platzeo-web's `deploy.yml`: `public/uploads`, the staff
  APKs and every `.env` must never be overwritten. `deploy.ps1.bak-1blu-2026-09-19`
  is the old script for the retired 1blu server.
- `nginx/`: files installed on the web VM by hand.
  - `platzeo.conf` → `/etc/nginx/sites-available/platzeo`, the server blocks.
  - `platzeo-domain-certs.py` → `/usr/local/bin/`, `platzeo-domain-certs.cron` →
    `/etc/cron.d/platzeo-domain-certs`. Every two minutes: certificates and
    nginx files (`/etc/nginx/platzeo-domains.d/`) for the restaurants' own
    domains. Needs `CERTIFICATE_SECRET` in the shared `.env`. Log:
    `/var/log/platzeo-domain-certs.log`. Refuses names other server blocks of
    this machine have.
  - `platzeo.logrotate` → `/etc/logrotate.d/platzeo`: the logs of the three
    jobs.
  - `platzeo-log.conf` → `/etc/nginx/conf.d/`. Keeps tokens in links out of the
    access log. Every Platzeo server block has `access_log
    /var/log/nginx/access.log platzeo;`.
  - `platzeo-cron.sh` → `/usr/local/bin/`, `platzeo-app.cron` →
    `/etc/cron.d/platzeo-app`. Every minute: push notifications, webhooks
    and mails to restaurants. Every 15 minutes: guest reminders. Hourly and
    at 03:23: billing. At 03:41: clean-up. The helper reads `CRON_SECRET`
    from the shared `.env` and calls the live slot directly. Log:
    `/var/log/platzeo-cron.log`.
  - `oauth.platzeo.de.conf`: the nginx server block for the OAuth host.
  - `platzeo-event-stream.conf`: nginx settings for the live event stream
    (SSE). Not applied anywhere yet; its header says how to install it.
  - `setup-oauth-subdomain.sh`: **outdated**, written for the retired 1blu
    server. Kept for reference only; don't run it.
- `staging/`: `setup.sh` (runs on the VM), `refresh.sh` and `release.sh` (run on
  the PC) and `anonymise.sql`. The last one knows every table: after a
  migration that adds one, `refresh.sh` stops until the table is on a list.
- `deployment_cert.der`: the Play app signing certificate of the staff app
  (public; for checking fingerprints).
- `.github/workflows/ci.yml`: shellcheck on the scripts, `deploy.ps1` must
  parse, its excludes must still be there, and every cron line must call the
  helper as `platzeo`.
- `.full-pass/`: notes from the full test-and-fix pass of October 2026.
  `REPORT.md` (what was done and deployed), `TODO-LATER.md` (still open),
  `DECISIONS.md` (product decisions), findings and verifier reports.
  `LOGINS.md` lists the seed logins of the local docker databases; they don't
  work in production. `STATE.md` stopped being updated on 2026-10-08.
- `TODO-FEATURES.md`: features the product doesn't have yet.

## GitHub Actions minutes

The organisation is on the free plan: private repositories share 2,000
Actions minutes a month. The biggest user is platzeo-web's nightly "Full
suite" (about 20 minutes a run in three jobs, skipped when nothing has
changed); a pull request takes about 5 minutes, an Android release about 30. If the minutes run out, scheduled and
push-triggered runs stop until the next month, the deploy workflows
included.

# Platzeo: infrastructure and run notes

What does not belong to one of the apps. The apps have their own
repositories, checked out next to these files:

| Folder | Repository | What |
| --- | --- | --- |
| `web/` | `rathlinus/web` | the web app (Next.js, Postgres) |
| `staff/` | `rathlinus/staff` | the staff app for Android (Expo) |
| `wordpress-plugin/` | `rathlinus/platzeo-wordpress-plugin` | the WordPress plugin |

## In this repository

- `deploy.ps1`: deploys `web/` from this machine: builds with webpack,
  uploads with rsync, installs production dependencies, applies the SQL
  migrations, restarts the service and waits for the health check. Run it
  from this folder: `.\deploy.ps1 | Tee-Object -FilePath <absolute path>`
  (no `2>&1`). The same steps run from GitHub as the workflow "Deploy" of
  the web repository, started by hand.
- `nginx/`: files that are installed on the server by hand.
  - `platzeo-cron.sh` → `/usr/local/bin/platzeo-cron.sh`, and
    `platzeo-app.cron` → `/etc/cron.d/platzeo-app`: the app's scheduled
    work (mails, webhooks, reminders, billing, nightly clean-up). The
    helper reads `CRON_SECRET` from the app's `.env` on the server.
  - `oauth.platzeo.de.conf`, `setup-oauth-subdomain.sh`,
    `platzeo-event-stream.conf`: nginx configuration.
- `.full-pass/`: the notes of the full test and fix pass of October 2026:
  `REPORT.md` (state, what was deployed, what is open on the server),
  `TODO-LATER.md`, `DECISIONS.md`, the findings and the verifiers' reports.
  Evidence, build copies, snapshots and logs are not in the repository.
- `TODO-FEATURES.md`: features the product does not have yet.

## Not here

`cert/`, every `.env` file, keystores and the server's secrets are in no
repository.

The server: the colo web VM, the app as systemd unit `platzeo` under
`/opt/platzeo/web`, PostgreSQL 18 in the container `platzeo-db`. Before a
deploy that changes existing rows: dump the database and try the new
migrations on a copy (see `web/DEPLOY.md`).

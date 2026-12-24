#!/usr/bin/env bash
# Makes an empty Ubuntu 24.04 VM the Platzeo staging server. Run once as root
# on the VM, from the folder that also holds platzeo@.service (platzeo-web,
# deploy/), platzeo-app.cron and platzeo-cron.sh (nginx/). Safe to run again.
#
# Same layout as production: two slots, the same service, cron and activation
# script. The differences: a certificate of its own, mail goes to Mailpit, no
# keys for Stripe, wallets, push, Google or the helpdesk, and no way to the
# production servers.
set -euo pipefail
cd "$(dirname "$0")"
BASE=/opt/platzeo
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

apt-get install -yq docker.io docker-compose-v2 nginx nodejs postgresql-client jq ufw >/dev/null
id platzeo >/dev/null 2>&1 || useradd --system --create-home --home-dir "$BASE" --shell /usr/sbin/nologin platzeo

random() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-40; }

# ── Database and mail catcher ──
install -d -m 700 /opt/platzeo-db
[ -f /opt/platzeo-db/.env ] || (umask 077; printf 'POSTGRES_USER=platzeo\nPOSTGRES_DB=platzeo\nPOSTGRES_PASSWORD=%s\n' "$(random)" > /opt/platzeo-db/.env)
cat > /opt/platzeo-db/docker-compose.yml <<'Y'
services:
  db:
    image: postgres:18
    container_name: platzeo-db
    restart: unless-stopped
    env_file: .env
    environment:
      TZ: Europe/Berlin
    ports:
      - "127.0.0.1:5432:5432"
    volumes:
      - pgdata:/var/lib/postgresql
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U platzeo -d platzeo"]
      interval: 5s
      retries: 10
  mail:
    image: axllent/mailpit:v1.31.0
    container_name: platzeo-mail
    restart: unless-stopped
    environment:
      MP_SMTP_AUTH_ACCEPT_ANY: "1"
      MP_SMTP_AUTH_ALLOW_INSECURE: "1"
      MP_MAX_MESSAGES: "2000"
    ports:
      - "127.0.0.1:1025:1025"
      - "127.0.0.1:8025:8025"
volumes:
  pgdata:
Y
docker compose -f /opt/platzeo-db/docker-compose.yml up -d --wait --quiet-pull 2>&1 | tail -2

# ── App: shared state and two slots ──
install -d -o platzeo -g platzeo -m 700 "$BASE/shared"
install -d -o platzeo -g platzeo "$BASE/shared/uploads"
if [ ! -f "$BASE/shared/.env" ]; then
  DB_PASSWORD=$(sed -n 's/^POSTGRES_PASSWORD=//p' /opt/platzeo-db/.env)
  (umask 077; cat > "$BASE/shared/.env" <<Y
DATABASE_URL=postgres://platzeo:$DB_PASSWORD@127.0.0.1:5432/platzeo
AUTH_SECRET=$(random)
AUTH_URL=https://www.platzeo.de
NEXT_PUBLIC_APP_URL=https://www.platzeo.de
SMTP_HOST=127.0.0.1
SMTP_PORT=1025
SMTP_SECURE=false
SMTP_USER=staging
SMTP_PASS=staging
SMTP_FROM=noreply@staging.invalid
CRON_SECRET=$(random)
LOYALTY_SHORT_HASH_SECRET=$(random)
TWO_FACTOR_KEY=$(openssl rand -base64 32)
Y
  )
  chown platzeo:platzeo "$BASE/shared/.env"
fi
for slot in 3600 3601; do
  install -d -o platzeo -g platzeo "$BASE/slot-$slot"
done
install -m 644 platzeo@.service /etc/systemd/system/platzeo@.service
systemctl daemon-reload

# ── nginx ──
if [ ! -f /etc/nginx/platzeo-staging.key ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=platzeo staging" \
    -addext "subjectAltName=DNS:platzeo.de,DNS:*.platzeo.de" \
    -keyout /etc/nginx/platzeo-staging.key -out /etc/nginx/platzeo-staging.crt 2>/dev/null
  chmod 600 /etc/nginx/platzeo-staging.key
fi
[ -f /etc/nginx/conf.d/platzeo-upstream.conf ] || printf 'upstream platzeo_app {\n    server [::1]:3600;\n}\n' > /etc/nginx/conf.d/platzeo-upstream.conf
cat > /etc/nginx/sites-available/platzeo <<'Y'
server {
    listen 443 ssl default_server;
    server_name platzeo.de *.platzeo.de;
    ssl_certificate     /etc/nginx/platzeo-staging.crt;
    ssl_certificate_key /etc/nginx/platzeo-staging.key;
    client_max_body_size 10m;
    add_header X-Platzeo-Staging "1" always;

    # The mails staging would have sent.
    location ^~ /__mail/ {
        proxy_pass http://127.0.0.1:8025/;
        proxy_set_header Host $host;
    }
    location / {
        proxy_pass http://platzeo_app;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
Y
ln -sf ../sites-available/platzeo /etc/nginx/sites-enabled/platzeo
rm -f /etc/nginx/sites-enabled/default
nginx -t 2>&1 | tail -1
systemctl reload nginx

# ── Cron, as in production ──
install -m 755 platzeo-cron.sh /usr/local/bin/platzeo-cron.sh
install -m 644 platzeo-app.cron /etc/cron.d/platzeo-app
touch /var/log/platzeo-cron.log && chown platzeo:platzeo /var/log/platzeo-cron.log

# ── The app must never talk to production under its own name ──
grep -q 'platzeo staging' /etc/hosts || echo '127.0.0.1 platzeo.de www.platzeo.de mcp.platzeo.de oauth.platzeo.de support.platzeo.de mail.rath.li # platzeo staging' >> /etc/hosts
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw deny out to 62.176.249.200/29 >/dev/null
for net in 10.66.66.0/24 10.10.10.1; do
  ufw allow from "$net" to any port 22,443 proto tcp >/dev/null
done
ufw --force enable >/dev/null
echo "staging is set up"

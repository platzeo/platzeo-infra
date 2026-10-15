#!/bin/bash
# platzeo-cert-sync: keep the platzeo.de cert covering every restaurant subdomain.
#
# Every restaurant is served at <slug>.platzeo.de (DNS wildcard *.platzeo.de at INWX). Instead of a
# DNS-01 wildcard cert we issue a multi-SAN HTTP-01 cert for the apex + oauth + mcp + every restaurant slug
# and re-expand it whenever a slug is added/removed. certbot renew handles expiry on its own.
#
# Moved from 1blu on 2026-09-19: slugs now come from the docker container platzeo-db, and the dead
# <slug>.platzeo.rbm.systems names (rbm.systems has no DNS any more) are no longer requested.
#
# 2026-10-15 (ACF-02): a renamed restaurant keeps its old address as a redirect until the row in
# restaurant_slug_redirects expires, so the old slugs stay on the cert until then; without them the
# old address shows a certificate error before the redirect can answer.
#
# Installed at /usr/local/bin/platzeo-cert-sync.sh, cron /etc/cron.d/platzeo-cert-sync (every 10 min).
set -euo pipefail

CERT=/etc/letsencrypt/live/platzeo.de/cert.pem

slugs=$(docker exec platzeo-db psql -U platzeo -d platzeo -tAc "
  SELECT slug FROM restaurants
  UNION
  SELECT old_slug FROM restaurant_slug_redirects WHERE expires_at > now()
  ORDER BY 1;")

domains="platzeo.de oauth.platzeo.de mcp.platzeo.de"
for s in $slugs; do
  domains="$domains $s.platzeo.de"
done
want=$(echo "$domains" | tr " " "\n" | sort -u)

have=""
if [ -f "$CERT" ]; then
  have=$(openssl x509 -in "$CERT" -noout -ext subjectAltName \
    | tr "," "\n" | sed -n "s/.*DNS://p" | sort -u)
fi

if [ "$want" = "$have" ]; then
  exit 0
fi

echo "$(date -Is) SAN set changed, reissuing. want: $(echo $want)"
certbot certonly --nginx --cert-name platzeo.de --expand -n --agree-tos \
  --deploy-hook "systemctl reload nginx" \
  $(echo "$want" | sed "s/^/-d /" | tr "\n" " ")
echo "$(date -Is) reissue done"

#!/bin/bash
# Setup script for oauth.platzeo.de on the production server.
# Run this via SSH on 195.90.220.171 after copying the Nginx config.
#
# Prerequisites:
#   - DNS A record for oauth.platzeo.de → 195.90.220.171
#   - certbot and nginx installed

set -euo pipefail

NGINX_CONF="/etc/nginx/sites-available/oauth.platzeo.de"
NGINX_LINK="/etc/nginx/sites-enabled/oauth.platzeo.de"

echo "==> Copying Nginx config"
cp /opt/platzeo/nginx/oauth.platzeo.de.conf "$NGINX_CONF"

echo "==> Enabling site"
ln -sf "$NGINX_CONF" "$NGINX_LINK"

echo "==> Testing Nginx config"
nginx -t

echo "==> Obtaining SSL certificate (standalone for first run)"
# Temporarily stop nginx so certbot can bind to port 80
systemctl stop nginx
certbot certonly --standalone -d oauth.platzeo.de --non-interactive --agree-tos --email admin@platzeo.de
systemctl start nginx

echo "==> Reloading Nginx"
systemctl reload nginx

echo "==> Done! oauth.platzeo.de should now be live."
echo "    Test: curl -I https://oauth.platzeo.de/authorize"

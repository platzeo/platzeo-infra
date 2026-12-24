#!/usr/bin/env python3
"""Certificates and nginx files for the restaurants' own domains.

Asks the app which names need a certificate (/api/custom-domains/certificates),
gets one per name from Let's Encrypt, writes one nginx file per name and tells
the app the result. The app decides when a failed name is tried again.

Installed as /usr/local/bin/platzeo-domain-certs.py, run as root every two
minutes by /etc/cron.d/platzeo-domain-certs. Does nothing while
CERTIFICATE_SECRET is not set in the app's .env.

A name that another server block of this machine already has is refused. Such a
name points to this address too, so the check in the app alone would hand
another project's website to a restaurant.

For a test without the app: PLATZEO_CERTS_API=http://127.0.0.1:<port>,
CERTIFICATE_SECRET and CERTBOT in the environment.
"""
import datetime
import fcntl
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ENV_FILE = Path("/opt/platzeo/shared/.env")
PORT_FILE = Path("/opt/platzeo/active-port")
SITES = Path("/etc/nginx/platzeo-domains.d")
INCLUDE = Path("/etc/nginx/sites-enabled/platzeo-domains")
STATE = Path("/var/lib/platzeo-domain-certs.json")
LIVE = Path("/etc/letsencrypt/live")
WEBROOT = "/var/www/html"
CERTBOT = os.environ.get("CERTBOT", "certbot")
PREFIX = "platzeo-domain-"
# certbot.timer renews 30 days before the end. Whatever is left with less than
# this did not renew, and this job tries it and reports why.
RENEW_BEFORE = datetime.timedelta(days=25)
# A name that is off the list keeps its files this long: a short outage of its
# DNS takes a name off the list too.
KEEP_UNLISTED = datetime.timedelta(days=2)
NEW_PER_RUN = 5
NAME = re.compile(r"(?=.{4,253}\Z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]")


def log(text):
    print(f"{datetime.datetime.now().astimezone().isoformat(timespec='seconds')} {text}", flush=True)


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def moment(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")) if text else None


def run(*command, timeout=60):
    return subprocess.run(command, capture_output=True, text=True, timeout=timeout)


def secret():
    if os.environ.get("CERTIFICATE_SECRET"):
        return os.environ["CERTIFICATE_SECRET"]
    for line in ENV_FILE.read_text().splitlines():
        if line.startswith("CERTIFICATE_SECRET="):
            return line.split("=", 1)[1].strip().strip("\"'")
    return ""


def call(key, body=None):
    base = os.environ.get("PLATZEO_CERTS_API") or f"http://[::1]:{PORT_FILE.read_text().strip()}"
    request = urllib.request.Request(
        f"{base}/api/custom-domains/certificates",
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {key}", "Host": "www.platzeo.de", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=30) as answer:
        return json.load(answer)


def report(key, name, **result):
    """Tells the app. A name it no longer knows is none of our business."""
    try:
        answer = call(key, {"name": name, **result})
        log(f"{name}: {'ok' if result['ok'] else 'failed: ' + result['error']} -> {answer.get('state')}")
    except urllib.error.HTTPError as err:
        log(f"{name}: the app answered {err.code} to {'ok' if result['ok'] else 'a failure'}")


def names_of_others():
    """Every server_name outside of our own files, as (exact, endings, patterns)."""
    config = run("nginx", "-T")
    if config.returncode != 0:
        raise SystemExit(f"nginx -T failed, nothing done: {config.stderr[-300:]}")
    exact, endings, patterns = set(), set(), []
    ours = False
    for line in config.stdout.splitlines():
        file = re.match(r"# configuration file (\S+):$", line)
        if file:
            ours = file[1].startswith(str(SITES))
            continue
        found = re.match(r"\s*server_name\s+([^;]+);", line)
        if not found or ours:
            continue
        for name in found[1].lower().split():
            if name.startswith("~"):
                patterns.append(name.lstrip("~*"))
            elif name.startswith("*."):
                endings.add(name[1:])
            elif name.startswith("."):
                exact.add(name[1:])
                endings.add(name)
            else:
                exact.add(name.strip("\"'"))
    return exact, endings, patterns


def belongs_to_others(name, others):
    exact, endings, patterns = others
    if name in exact or any(name.endswith(end) for end in endings):
        return True
    for pattern in patterns:
        try:
            if re.search(pattern, name):
                return True
        except re.error:
            return True
    return False


def certificate(name):
    """The names on the certificate on disk and when it ends."""
    file = LIVE / f"{PREFIX}{name}" / "cert.pem"
    if not file.exists():
        return set(), None
    text = run("openssl", "x509", "-in", str(file), "-noout", "-ext", "subjectAltName", "-enddate").stdout
    end = re.search(r"notAfter=(.+)", text)
    ends = datetime.datetime.strptime(end[1].strip(), "%b %d %H:%M:%S %Y %Z").replace(tzinfo=datetime.timezone.utc)
    return set(re.findall(r"DNS:([^,\s]+)", text)), ends


def get_certificate(name, names):
    """None, or why it did not work, in one line."""
    command = [
        CERTBOT, "certonly", "--webroot", "-w", WEBROOT, "-n", "--agree-tos",
        "--cert-name", f"{PREFIX}{name}", "--renew-with-new-domains", "--deploy-hook", "systemctl reload nginx",
    ]
    for each in names:
        command += ["-d", each]
    try:
        done = run(*command, timeout=240)
    except subprocess.TimeoutExpired:
        return "Let's Encrypt did not answer in time"
    if done.returncode == 0:
        return None
    output = done.stdout + done.stderr
    reasons = [" ".join(r.split()) for r in re.findall(r"Detail:\s*(.+)", output)]
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    return ("; ".join(dict.fromkeys(reasons)) or (lines[-1] if lines else "certbot failed without a message"))[:1000]


def site(name, names):
    server = " ".join(names)
    path = LIVE / f"{PREFIX}{name}"
    return f"""# Written by platzeo-domain-certs.py. Do not edit by hand.
server {{
    if ($shell_inject) {{ return 403; }}
    access_log /var/log/nginx/access.log platzeo;
    listen 80;
    listen [::]:80;
    server_name {server};
    location /.well-known/acme-challenge/ {{ root {WEBROOT}; }}
    location / {{ return 301 https://$host$request_uri; }}
}}
server {{
    if ($shell_inject) {{ return 403; }}
    access_log /var/log/nginx/access.log platzeo;
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name {server};

    ssl_certificate {path}/fullchain.pem;
    ssl_certificate_key {path}/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;

    gzip on; gzip_vary on; gzip_proxied any; gzip_comp_level 6;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml application/xml+rss text/javascript image/svg+xml;
    client_max_body_size 10m;

    location / {{
        proxy_pass http://platzeo_app;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_cache_bypass $http_upgrade;
    }}
}}
"""


def put_site(name, names):
    """Writes the nginx file and reloads. Takes it back when nginx refuses it."""
    file = SITES / f"{name}.conf"
    before = file.read_text() if file.exists() else None
    text = site(name, names)
    if text == before:
        return None
    file.write_text(text)
    test = run("nginx", "-t")
    if test.returncode != 0:
        file.unlink() if before is None else file.write_text(before)
        return f"nginx refused the configuration: {test.stderr.strip().splitlines()[0][:300]}"
    run("systemctl", "reload", "nginx")
    return None


def served(name, ends):
    """Whether nginx here answers this name with the certificate from the disk."""
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    for _ in range(10):
        try:
            with socket.create_connection(("127.0.0.1", 443), 5) as raw, context.wrap_socket(raw, server_hostname=name) as tls:
                pem = ssl.DER_cert_to_PEM_cert(tls.getpeercert(binary_form=True))
            text = subprocess.run(["openssl", "x509", "-noout", "-ext", "subjectAltName", "-enddate"], input=pem, capture_output=True, text=True).stdout
            if f"DNS:{name}" in text and ends.strftime("%H:%M:%S %Y") in text:
                return True
        except OSError:
            pass
        time.sleep(1)
    return False


def remove_unlisted(listed):
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    gone = {}
    for file in sorted(SITES.glob("*.conf")):
        name = file.stem
        if name in listed:
            continue
        since = moment(state.get(name)) or now()
        if now() - since < KEEP_UNLISTED:
            gone[name] = since.isoformat()
            continue
        file.unlink()
        run("systemctl", "reload", "nginx")
        run(CERTBOT, "delete", "-n", "--cert-name", f"{PREFIX}{name}")
        log(f"{name}: no longer wanted, removed")
    if gone != state:
        STATE.write_text(json.dumps(gone))


def main():
    lock = open("/run/platzeo-domain-certs.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return
    key = secret()
    if not key:
        return
    try:
        wishes = call(key)["domains"]
    except (OSError, ValueError, KeyError) as err:
        raise SystemExit(log(f"the app did not answer, nothing done: {err}") or 1)

    SITES.mkdir(exist_ok=True)
    if not INCLUDE.exists():
        INCLUDE.write_text(f"# The restaurants' own domains, written by platzeo-domain-certs.py.\ninclude {SITES}/*.conf;\n")
    others = names_of_others() if wishes else None

    asked = 0
    for wish in wishes:
        name, names = wish["name"], sorted(wish["names"], key=lambda n: (n != wish["name"], n))
        waits = moment(wish.get("retryAt"))
        waiting = waits is not None and waits > now()
        try:
            if name not in names or not all(NAME.fullmatch(each) for each in names):
                problem = "this is not a domain name"
            elif any(each.endswith(".platzeo.de") or each == "platzeo.de" or belongs_to_others(each, others) for each in names):
                problem = "this name belongs to another website on our server"
            else:
                problem = None
            if problem:
                if not waiting:
                    report(key, name, ok=False, error=problem)
                continue

            has, ends = certificate(name)
            if has != set(names) or ends - now() < RENEW_BEFORE:
                if waiting or asked >= NEW_PER_RUN:
                    continue
                asked += 1
                problem = get_certificate(name, names)
                if problem:
                    report(key, name, ok=False, error=problem)
                    continue
                has, ends = certificate(name)
            problem = put_site(name, names)
            if problem:
                if not waiting:
                    report(key, name, ok=False, error=problem)
                continue
            if wish["state"] == "active" and moment(wish.get("expiresAt")) == ends:
                continue
            if served(name, ends):
                report(key, name, ok=True, expiresAt=ends.strftime("%Y-%m-%dT%H:%M:%SZ"))
            elif not waiting:
                report(key, name, ok=False, error="nginx does not serve the certificate")
        except Exception as err:  # One name must not stop the others.
            log(f"{name}: {type(err).__name__}: {err}")
    remove_unlisted({wish["name"] for wish in wishes})


if __name__ == "__main__":
    sys.exit(main())

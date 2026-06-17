#!/usr/bin/env bash
#
# setup.sh — deploy the Beacon Analytics lab behind an nginx virtual host.
# Target:  Debian 11/12 LXC container on Proxmox.  Run as root.
# Usage:   sudo ./setup.sh           (run from inside the unzipped lab folder)
#          SERVER_NAME=ci.lab.test sudo -E ./setup.sh   (override defaults)
#
set -euo pipefail

### ── configuration (override via env if you like) ──────────────────────────
SERVER_NAME="${SERVER_NAME:-beacon.lab.local}"    # the vhost hostname
APP_DIR="${APP_DIR:-/opt/beacon}"                 # install location
APP_USER="${APP_USER:-beacon}"                    # unprivileged service user
BIND_ADDR="${BIND_ADDR:-127.0.0.1:8000}"          # gunicorn bind (internal only)
WORKERS="${WORKERS:-2}"
FLAG_DEFAULT='CENTIHACK{f1l3n4m3_t0_RCE_br34k1ng_0ut_0f_qu0t3s}'
### ──────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log(){ printf '\033[1;36m[*]\033[0m %s\n' "$*"; }
ok(){  printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
die(){ printf '\033[1;31m[!]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root: sudo ./setup.sh"
[ -f "$SCRIPT_DIR/app.py" ] || die "app.py not found beside setup.sh — run this from the unzipped lab folder."

# ── system packages ─────────────────────────────────────────────────────────
log "Installing system packages…"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip nginx tar gzip >/dev/null
ok "Packages installed."

# ── service user ────────────────────────────────────────────────────────────
log "Ensuring service user '$APP_USER'…"
if ! id "$APP_USER" >/dev/null 2>&1; then
  adduser --system --group --no-create-home --home "$APP_DIR" "$APP_USER" >/dev/null
fi

# ── install app ─────────────────────────────────────────────────────────────
log "Installing app to $APP_DIR…"
mkdir -p "$APP_DIR/exports"
cp -r "$SCRIPT_DIR/app.py" "$SCRIPT_DIR/templates" "$SCRIPT_DIR/static" "$APP_DIR/"

# gunicorn does not run app.py's __main__ block, so ensure the flag exists.
if [ -f "$SCRIPT_DIR/flag.txt" ]; then
  cp "$SCRIPT_DIR/flag.txt" "$APP_DIR/flag.txt"
elif [ ! -f "$APP_DIR/flag.txt" ]; then
  printf '%s\n' "$FLAG_DEFAULT" > "$APP_DIR/flag.txt"
fi

# ── virtualenv + deps ───────────────────────────────────────────────────────
log "Creating virtualenv and installing dependencies…"
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet flask gunicorn

chown -R "$APP_USER:$APP_USER" "$APP_DIR"
chmod -R a+rX "$APP_DIR/static"     # nginx (www-data) must read static assets
ok "App installed."

# ── systemd service ─────────────────────────────────────────────────────────
log "Writing systemd unit…"
cat > /etc/systemd/system/beacon.service <<EOF
[Unit]
Description=Beacon Analytics (command-injection lab)
After=network.target

[Service]
Type=simple
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/venv/bin/gunicorn --workers $WORKERS --bind $BIND_ADDR app:app
Restart=on-failure
RestartSec=2
# light hardening — keep the intentional RCE contained to this user/container.
# (ProtectSystem is intentionally NOT strict, so the export feature can write.)
NoNewPrivileges=true
PrivateTmp=true
ProtectControlGroups=true
ProtectKernelTunables=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now beacon.service >/dev/null
sleep 1
systemctl is-active --quiet beacon.service \
  && ok "Service running (gunicorn on $BIND_ADDR)." \
  || die "Service failed to start — check: journalctl -u beacon -n 40"

# ── nginx vhost ─────────────────────────────────────────────────────────────
log "Configuring nginx vhost for $SERVER_NAME…"
cat > /etc/nginx/sites-available/beacon <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME;

    access_log /var/log/nginx/beacon.access.log;
    error_log  /var/log/nginx/beacon.error.log;

    client_max_body_size 8m;

    location /static/ {
        alias $APP_DIR/static/;
        access_log off;
        expires 1h;
    }

    location / {
        proxy_pass http://$BIND_ADDR;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 30s;
    }
}
EOF

ln -sf /etc/nginx/sites-available/beacon /etc/nginx/sites-enabled/beacon
# make the vhost answer the container's bare IP too
[ -e /etc/nginx/sites-enabled/default ] && rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl reload nginx
ok "nginx vhost live."

# ── summary ─────────────────────────────────────────────────────────────────
CT_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
cat <<EOF

────────────────────────────────────────────────────────────
  Beacon lab deployed.

  vhost      http://$SERVER_NAME
  direct     http://${CT_IP:-<container-ip>}
  status     systemctl status beacon
  logs       journalctl -u beacon -f
  restart    systemctl restart beacon
  app dir    $APP_DIR

  Point the hostname at this container. On your workstation:
      echo "${CT_IP:-<container-ip>}  $SERVER_NAME" | sudo tee -a /etc/hosts

  ⚠  This app has an INTENTIONAL remote-code-execution bug. Keep it on an
     isolated lab bridge / internal VLAN. Do NOT expose it to the internet.
────────────────────────────────────────────────────────────
EOF

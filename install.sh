#!/usr/bin/env bash
# install.sh - install or update ruuvi-kasa as a systemd service.
#
#   sudo bash /opt/ruuvi-kasa/install.sh
#
# Safe to re-run: use it again after every `git pull` to update.
# Touches only: /opt/ruuvi-kasa, /var/lib/ruuvi-kasa, /var/backups/ruuvi-kasa, the 'ruuvi-kasa'
# system user, the ruuvi-kasa systemd units, and installs the 'age' package if missing.
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SVC_USER="ruuvi-kasa"
SVC_NAME="ruuvi-kasa"
ADMIN_USER="${SUDO_USER:-root}"

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run with sudo:  sudo bash $APP_DIR/install.sh"
[[ -f "$APP_DIR/ruuvi_kasa.py" ]] || die "ruuvi_kasa.py not found in $APP_DIR"
command -v python3 >/dev/null || die "python3 is not installed"
python3 -c 'import venv, ensurepip' 2>/dev/null || die "Python venv support missing:  sudo apt install python3-venv"
[[ "$APP_DIR" == "/opt/ruuvi-kasa" ]] || echo "Note: installing from $APP_DIR (expected /opt/ruuvi-kasa)"

say "Service account '$SVC_USER'"
if id "$SVC_USER" >/dev/null 2>&1; then
  echo "exists"
else
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$SVC_USER"
  echo "created (no login, no home directory)"
fi

say "Encryption tool for backups (age)"
if command -v age >/dev/null; then
  echo "installed"
elif command -v apt-get >/dev/null; then
  apt-get install -y -qq age >/dev/null && echo "installed age"
else
  echo "WARNING: install 'age' manually to enable backups"
fi

say "Python environment in $APP_DIR/venv (isolated from system Python and your existing Ruuvi setup)"
[[ -x "$APP_DIR/venv/bin/python" ]] || python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet -r "$APP_DIR/requirements.txt"
"$APP_DIR/venv/bin/python" -c "import requests, aiohttp, ruuvitag_sensor, tplinkcloud" \
  || die "dependency import failed"
echo "dependencies OK"

say "Configuration $APP_DIR/.env"
if [[ -f "$APP_DIR/.env" ]]; then
  echo "exists - left unchanged"
else
  cp "$APP_DIR/.env.example" "$APP_DIR/.env"
  echo "created from .env.example - you need to fill it in"
fi
# Admin (you) can edit it without sudo; the service account can read it; nobody else can.
chown "$ADMIN_USER:$SVC_USER" "$APP_DIR/.env"
chmod 640 "$APP_DIR/.env"

say "Permissions"
# Code stays owned by you so 'git pull' works without sudo; service account only reads it.
chown -R "$ADMIN_USER:$ADMIN_USER" "$APP_DIR/venv"
chmod -R a+rX "$APP_DIR"
chmod 640 "$APP_DIR/.env"
echo "code: $ADMIN_USER (read-only to service) | .env: $ADMIN_USER:$SVC_USER 640 | state: /var/lib/$SVC_NAME"

if [[ "${SKIP_SYSTEMD:-0}" == "1" ]]; then
  say "SKIP_SYSTEMD=1 - not installing the service"; exit 0
fi
command -v systemctl >/dev/null || die "systemd not found"

say "systemd service"
install -m 644 "$APP_DIR/ruuvi-kasa.service" "/etc/systemd/system/$SVC_NAME.service"
systemctl daemon-reload
systemctl enable "$SVC_NAME" >/dev/null 2>&1
echo "installed and enabled (starts on boot)"

say "Nightly encrypted backup"
install -d -m 700 /var/backups/ruuvi-kasa
install -m 644 "$APP_DIR/ruuvi-kasa-backup.service" /etc/systemd/system/ruuvi-kasa-backup.service
install -m 644 "$APP_DIR/ruuvi-kasa-backup.timer"   /etc/systemd/system/ruuvi-kasa-backup.timer
systemctl daemon-reload
if grep -qE "^BACKUP_AGE_RECIPIENT='?age1" "$APP_DIR/.env"; then
  systemctl enable --now ruuvi-kasa-backup.timer >/dev/null 2>&1
  echo "enabled: nightly at ~3:17 AM -> /var/backups/ruuvi-kasa  (run now: sudo bash $APP_DIR/backup.sh)"
else
  systemctl disable --now ruuvi-kasa-backup.timer >/dev/null 2>&1 || true
  echo "not enabled yet: set BACKUP_AGE_RECIPIENT in .env (README: Backups), then re-run install.sh"
fi

if grep -qE "^RUUVI_TOKEN='?paste-token-here'?" "$APP_DIR/.env"; then
  say "Not starting yet: .env still has placeholder values"
  cat <<EOF
Next:
  1. nano $APP_DIR/.env          (token, MAC, Kasa login)
  2. sudo -u $SVC_USER $APP_DIR/venv/bin/python $APP_DIR/ruuvi_kasa.py --check
  3. sudo systemctl start $SVC_NAME
EOF
else
  say "Restarting service"
  systemctl restart "$SVC_NAME"
  sleep 3
  if systemctl is-active --quiet "$SVC_NAME"; then
    echo "running. Logs:  journalctl -u $SVC_NAME -f"
  else
    journalctl -u "$SVC_NAME" -n 20 --no-pager || true
    die "service failed to start - see log above"
  fi
fi

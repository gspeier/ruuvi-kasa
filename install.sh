#!/usr/bin/env bash
# install.sh - install or update ruuvi-kasa as a systemd service.
#
#   sudo bash /opt/ruuvi-kasa/install.sh
#
# Safe to re-run: use it again after every `git pull` to update.
# Touches only: /opt/ruuvi-kasa, /var/lib/ruuvi-kasa, /var/backups/ruuvi-kasa, the 'ruuvi-kasa'
# system user, and the ruuvi-kasa systemd units.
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

say "Python environment in $APP_DIR/venv (isolated from system Python and your existing Ruuvi setup)"
[[ -x "$APP_DIR/venv/bin/python" ]] || python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet -r "$APP_DIR/requirements.txt"
"$APP_DIR/venv/bin/python" -c "import requests, aiohttp, ruuvitag_sensor, tplinkcloud, jwt" \
  || die "dependency import failed"
echo "dependencies OK"

say "Configuration $APP_DIR/.env"
if [[ -f "$APP_DIR/.env" ]]; then
  # Your values are never changed. Settings added in newer versions are appended with their
  # defaults (and explanatory comments), so every setting is visible in .env.
  python3 - "$APP_DIR/.env.example" "$APP_DIR/.env" <<'PY'
import re, sys, datetime
example, env = sys.argv[1], sys.argv[2]
key_re = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=")
have = {m.group(1) for line in open(env) if (m := key_re.match(line))}
blocks, comments = [], []
for line in open(example):
    if line.strip().startswith("#"):
        comments.append(line)
    elif (m := key_re.match(line)):
        if m.group(1) not in have:
            blocks.append("".join(c for c in comments if not c.lstrip().startswith("# ----")) + line)
        comments = []
    else:
        comments = []
if blocks:
    with open(env, "a") as f:
        f.write(f"\n# ---- Added by install.sh {datetime.date.today()} (new settings, defaults shown)\n")
        f.write("\n".join(b.rstrip("\n") for b in blocks) + "\n")
    print(f"exists - added {len(blocks)} new setting(s) with defaults; your values unchanged")
else:
    print("exists - all settings present, left unchanged")
PY
  # Settings from earlier versions that nothing reads any more: comment them out (values kept).
  for old in BACKUP_AGE_RECIPIENT BACKUP_KEEP_DAYS; do
    if grep -qE "^[[:space:]]*$old=" "$APP_DIR/.env"; then
      sed -i -E "s|^[[:space:]]*($old=.*)|# no longer used: \1|" "$APP_DIR/.env"
      echo "commented out $old (no longer used; backups now match vbhub's rclone encryption)"
    fi
  done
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

say "Daily backup"
install -d -m 700 /var/backups/ruuvi-kasa
install -m 644 "$APP_DIR/ruuvi-kasa-backup.service" /etc/systemd/system/ruuvi-kasa-backup.service
install -m 644 "$APP_DIR/ruuvi-kasa-backup.timer"   /etc/systemd/system/ruuvi-kasa-backup.timer
# Backup time comes from BACKUP_TIME in .env (read as text, never executed).
BTIME=$(grep -E "^[[:space:]]*BACKUP_TIME=" "$APP_DIR/.env" | tail -1 | cut -d= -f2- | tr -d "'\" " | cut -d'#' -f1)
BTIME=${BTIME:-03:17}
if [[ "$BTIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
  mkdir -p /etc/systemd/system/ruuvi-kasa-backup.timer.d
  printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %s:00\n' "$BTIME" \
    > /etc/systemd/system/ruuvi-kasa-backup.timer.d/schedule.conf
else
  die "BACKUP_TIME in .env must be HH:MM (24 h), got '$BTIME'"
fi
systemctl daemon-reload
systemctl enable --now ruuvi-kasa-backup.timer >/dev/null 2>&1
echo "enabled: daily at $BTIME (+ up to 10 min) -> /var/backups/ruuvi-kasa"
if grep -qE "^BACKUP_RCLONE_REMOTE='?[^'[:space:]]" "$APP_DIR/.env"; then
  echo "copies go to Google Drive (BACKUP_RCLONE_REMOTE)"
else
  echo "local only for now. For Google Drive, run as pi (no sudo):  bash $APP_DIR/setup-gdrive.sh"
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

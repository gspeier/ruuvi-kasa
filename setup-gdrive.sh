#!/usr/bin/env bash
# One-time setup: copy each daily backup to Google Drive, encrypted on the Pi first.
# Same layout as vbhub: Google Drive remote "gdrive" (drive.file access only) + an encryption
# layer "ruuvi-kasa-crypt" on the folder "ruuvi-kasa-backups".
# Run it on the Pi as pi, without sudo:  bash /opt/ruuvi-kasa/setup-gdrive.sh
# If vbhub already set up Google Drive, this reuses that connection and can reuse vbhub's
# encryption password, so one saved password opens both projects' backups.
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
DRIVE_REMOTE="gdrive"
CRYPT_REMOTE="ruuvi-kasa-crypt"
FOLDER="ruuvi-kasa-backups"
VBHUB_CRYPT="vbhub-crypt"

say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
fail() { printf '\n%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || fail "Run this as pi, without sudo (rclone's settings belong to your user)."
[ -f "$APP_DIR/.env" ] || fail "$APP_DIR/.env not found. Run install.sh first."

# 1. rclone
if ! command -v rclone >/dev/null; then
  say "Installing rclone…"
  sudo apt-get update -qq && sudo apt-get install -y -qq rclone >/dev/null
fi
ver="$(rclone version | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)"
major="${ver%%.*}"; minor="${ver#*.}"
if [ "$major" -lt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -lt 55 ]; }; then
  fail "rclone $ver is too old (need 1.55+). Update Raspberry Pi OS, or see https://rclone.org/install/"
fi

# 2. Google Drive, with access only to files rclone itself creates (drive.file)
if rclone listremotes | grep -qx "${DRIVE_REMOTE}:"; then
  say "Google Drive is already connected (remote '${DRIVE_REMOTE}', shared with vbhub)."
else
  say "Connecting Google Drive. Sign in with the Google account that should hold the backups."
  echo "rclone only gets access to files it creates, not the rest of your Drive."
  if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
    echo
    echo "You're on SSH, so no browser will open here. First open a SECOND terminal on your Mac and run"
    echo "(it installs nothing; it just lets your Mac's browser reach the Pi):"
    echo
    echo "    ssh -L 53682:127.0.0.1:53682 pi@$(hostname).local"
    echo
    echo "Then open the http://127.0.0.1:53682/auth... link printed below in your Mac's browser."
    read -r -p "Press Enter once that tunnel is connected… " _
  fi
  rclone config create "$DRIVE_REMOTE" drive scope=drive.file
fi

# 3. Encryption layer: backups contain your secrets, so Google only ever sees scrambled files
if rclone listremotes | grep -qx "${CRYPT_REMOTE}:"; then
  say "Encryption is already set up (remote '${CRYPT_REMOTE}')."
else
  say "Setting up encryption."
  REUSED=0
  if rclone listremotes | grep -qx "${VBHUB_CRYPT}:"; then
    echo "vbhub's backups are already encrypted with a password you saved."
    read -r -p "Use the same password for ruuvi-kasa (one password opens both)? [Y/n] " ans
    if [ -z "$ans" ] || [[ "$ans" =~ ^[Yy] ]]; then
      # Copy vbhub's stored (already obscured) password values; the plain password is never shown.
      read -r OBS1 OBS2 < <(rclone config dump | python3 -c '
import json, sys
c = json.load(sys.stdin).get(sys.argv[1], {})
print(c.get("password", ""), c.get("password2", "") or "-")' "$VBHUB_CRYPT")
      [ -n "$OBS1" ] || fail "Couldn't read vbhub's encryption settings."
      args=(remote="${DRIVE_REMOTE}:${FOLDER}" filename_encryption=standard password="$OBS1")
      [ "$OBS2" != "-" ] && args+=(password2="$OBS2")
      rclone config create "$CRYPT_REMOTE" crypt "${args[@]}" --no-obscure >/dev/null
      unset OBS1 OBS2
      REUSED=1
      echo "Done: ruuvi-kasa uses the same encryption password as vbhub."
    fi
  fi
  if [ "$REUSED" -eq 0 ]; then
    echo "Press Enter to create a new encryption password, or paste the one you saved earlier"
    echo "(only when restoring onto a new Pi), then press Enter:"
    read -r -s PASS || true
    NEW=0
    if [ -z "${PASS:-}" ]; then
      PASS="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)"
      NEW=1
    fi
    rclone config create "$CRYPT_REMOTE" crypt remote="${DRIVE_REMOTE}:${FOLDER}" \
      password="$PASS" filename_encryption=standard --obscure >/dev/null
    if [ "$NEW" -eq 1 ]; then
      say "SAVE THIS PASSWORD in your password manager now (label it ruuvi-kasa backups):"
      echo
      echo "    $PASS"
      echo
      echo "Without it, the copies on Google Drive can't be opened if this Pi or its SD card dies."
      read -r -p "Press Enter once it's saved… " _
      clear
    fi
    unset PASS
  fi
fi
chmod 600 "$(rclone config file | tail -1)"

# 4. Tell ruuvi-kasa (only the BACKUP_RCLONE_REMOTE line changes)
ENV="$APP_DIR/.env"
if grep -q '^BACKUP_RCLONE_REMOTE=' "$ENV"; then
  sed -i "s|^BACKUP_RCLONE_REMOTE=.*|BACKUP_RCLONE_REMOTE='${CRYPT_REMOTE}:'|" "$ENV"
else
  printf "\n# Off-Pi backups (setup-gdrive.sh)\nBACKUP_RCLONE_REMOTE='%s:'\nBACKUP_REMOTE_KEEP_DAYS=0\n" "$CRYPT_REMOTE" >> "$ENV"
fi

# 5. Schedule, first backup, and proof it arrived
say "Turning on the daily backup and running one now…"
sudo bash "$APP_DIR/install.sh" >/dev/null
sudo bash "$APP_DIR/backup.sh"
say "On Google Drive (decrypted names; in Drive itself they look scrambled, in a folder named ${FOLDER}):"
rclone ls "${CRYPT_REMOTE}:"
say "Done. Backups now go to Google Drive every day (BACKUP_TIME in .env)."
echo "Drive keeps every copy; the Pi keeps the newest ones (BACKUP_KEEP). Failures send a push alert."

#!/usr/bin/env bash
# backup.sh - encrypted backup of ruuvi-kasa configuration and state.
#
#   sudo bash /opt/ruuvi-kasa/backup.sh          # run a backup now
#
# Runs nightly via ruuvi-kasa-backup.timer (installed by install.sh).
#
# Encryption: age with a PUBLIC key (BACKUP_AGE_RECIPIENT in .env). The Pi can create
# backups but cannot decrypt them; only the private key you keep off the Pi can.
#
# Backed up: .env (all settings + secrets), saved overrides (/var/lib/ruuvi-kasa),
# systemd units, Cloudflare tunnel config (if present), and the exact code version
# plus any uncommitted local changes. Code itself and venv are rebuilt from git.
set -euo pipefail
umask 077

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$APP_DIR/.env"

die() { echo "backup: ERROR: $*" >&2; notify_fail "$*"; exit 1; }

# Read one KEY from .env without executing it (the file is user-editable; never `source` it as root).
env_get() {
  local v
  v=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2-) || true
  v="${v%%[[:space:]]#*}"                        # trailing comment on unquoted values
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"   # trim
  if [[ ${#v} -ge 2 && ( ${v:0:1} == "'" || ${v:0:1} == '"' ) && ${v: -1} == "${v:0:1}" ]]; then
    v="${v:1:${#v}-2}"
  fi
  printf '%s' "$v"
}

notify_fail() {
  local url; url=$(env_get NTFY_URL 2>/dev/null || true)
  [[ -n "$url" ]] || return 0
  local auth=(); local tok; tok=$(env_get NTFY_TOKEN 2>/dev/null || true)
  [[ -n "$tok" ]] && auth=(-H "Authorization: Bearer $tok")
  curl -fsS -m 15 -H "Title: ruuvi-kasa backup FAILED" -H "Priority: high" -H "Tags: warning" \
       "${auth[@]}" -d "$(hostname): $1" "$url" >/dev/null 2>&1 || true
}

[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo bash $0" >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found"
command -v age >/dev/null || die "age is not installed (sudo apt install age)"

RECIPIENT=$(env_get BACKUP_AGE_RECIPIENT)
DEST=$(env_get BACKUP_DIR); DEST=${DEST:-/var/backups/ruuvi-kasa}
KEEP=$(env_get BACKUP_KEEP_DAYS); KEEP=${KEEP:-30}
REMOTE=$(env_get BACKUP_RCLONE_REMOTE)

[[ "$RECIPIENT" == age1* ]] || die "BACKUP_AGE_RECIPIENT in .env must be an age public key (age1...). See README."
[[ "$KEEP" =~ ^[0-9]+$ ]] || die "BACKUP_KEEP_DAYS must be a number"

STAMP=$(date +%Y%m%d-%H%M%S)
NAME="ruuvi-kasa-$(hostname)-$STAMP.tar.gz.age"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/ruuvi-kasa-backup"
mkdir -p "$STAGE" "$DEST"
chmod 700 "$DEST"

copy() {  # copy <source> <name-in-backup>, skipping what doesn't exist
  if [[ -e "$1" ]]; then mkdir -p "$STAGE/$(dirname "$2")"; cp -a "$1" "$STAGE/$2"; fi
}
copy "$ENV_FILE"                                   opt/ruuvi-kasa/.env
copy /var/lib/ruuvi-kasa                           var/lib/ruuvi-kasa
copy /etc/systemd/system/ruuvi-kasa.service        etc/systemd/system/ruuvi-kasa.service
copy /etc/systemd/system/ruuvi-kasa-backup.service etc/systemd/system/ruuvi-kasa-backup.service
copy /etc/systemd/system/ruuvi-kasa-backup.timer   etc/systemd/system/ruuvi-kasa-backup.timer
copy /etc/cloudflared                              etc/cloudflared

# Exact code version + any local edits, so a restore reproduces this install.
# (Repo is owned by the admin user; safe.directory lets root read it without changing ownership.)
GIT=(git -c safe.directory="$APP_DIR" -C "$APP_DIR")
if "${GIT[@]}" rev-parse HEAD >/dev/null 2>&1; then
  "${GIT[@]}" rev-parse HEAD                > "$STAGE/git-commit.txt"
  "${GIT[@]}" remote get-url origin         > "$STAGE/git-remote.txt" 2>/dev/null || true
  "${GIT[@]}" diff HEAD                     > "$STAGE/local-changes.patch" || true
  [[ -s "$STAGE/local-changes.patch" ]] || rm -f "$STAGE/local-changes.patch"
else
  echo "backup: note: $APP_DIR is not a git checkout; code version not recorded"
fi

cat > "$STAGE/MANIFEST.txt" <<EOF
ruuvi-kasa backup
host:    $(hostname)
created: $(date -Is)
commit:  $(cat "$STAGE/git-commit.txt" 2>/dev/null || echo unknown)
files:
$(cd "$STAGE" && find . -type f | sort | sed 's/^\.\//  /')
EOF

# Build, sanity-check, then encrypt. Plaintext never leaves $WORK (mode 700, deleted on exit).
tar -C "$WORK" -czf "$WORK/plain.tar.gz" ruuvi-kasa-backup
tar -tzf "$WORK/plain.tar.gz" | grep -q 'ruuvi-kasa-backup/opt/ruuvi-kasa/.env' || die "archive is missing .env"
age -r "$RECIPIENT" -o "$DEST/$NAME.tmp" "$WORK/plain.tar.gz" || die "encryption failed"
mv "$DEST/$NAME.tmp" "$DEST/$NAME"
chmod 600 "$DEST/$NAME"
head -c 21 "$DEST/$NAME" | grep -q '^age-encryption.org/v1' || die "output is not an age file"
SIZE=$(du -h "$DEST/$NAME" | cut -f1)
echo "backup: wrote $DEST/$NAME ($SIZE)"

# Prune old local backups.
find "$DEST" -maxdepth 1 -name 'ruuvi-kasa-*.tar.gz.age' -type f -mtime +"$KEEP" -print -delete \
  | sed 's/^/backup: pruned /'

# Optional off-Pi copy (encrypted file only).
# rclone runs as the admin user (the owner of /opt/ruuvi-kasa) with that user's own rclone config,
# so token refreshes never rewrite their config as root. The file is streamed to it on stdin,
# so the backup directory can stay root-only.
if [[ -n "$REMOTE" ]]; then
  command -v rclone >/dev/null || die "BACKUP_RCLONE_REMOTE is set but rclone is not installed"
  OWNER=$(stat -c %U "$APP_DIR")
  if [[ "$REMOTE" == *: ]]; then TARGET="$REMOTE$NAME"; else TARGET="${REMOTE%/}/$NAME"; fi
  if [[ "$OWNER" == root ]]; then RUN=(); else RUN=(sudo -H -u "$OWNER"); fi
  "${RUN[@]}" rclone rcat "$TARGET" < "$DEST/$NAME" || die "upload to $TARGET failed"
  # Confirm it arrived with the right size.
  REMOTE_SIZE=$("${RUN[@]}" rclone size --json "$TARGET" 2>/dev/null | grep -o '"bytes":[0-9]*' | cut -d: -f2)
  [[ "$REMOTE_SIZE" == "$(stat -c %s "$DEST/$NAME")" ]] || die "uploaded file size mismatch at $TARGET"
  echo "backup: uploaded to $TARGET"
fi

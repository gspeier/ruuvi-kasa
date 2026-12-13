#!/usr/bin/env bash
# restore.sh - inspect or restore an encrypted ruuvi-kasa backup.
#
#   bash restore.sh BACKUP.tar.gz.age KEYFILE            # list contents only (safe)
#   sudo bash restore.sh BACKUP.tar.gz.age KEYFILE --apply  # restore files
#
# KEYFILE is your age private key (AGE-SECRET-KEY-...), kept off the Pi.
# Put it on the Pi only for the restore, then delete it:  shred -u KEYFILE
#
# --apply restores .env, saved overrides, systemd units and Cloudflare config to their
# original paths (existing files are first copied to *.pre-restore), checks out the
# backed-up code version, re-applies any local code changes, and re-runs install.sh.
# On a brand-new Pi: clone the repo to /opt/ruuvi-kasa first (README step 2).
set -euo pipefail
umask 077

[[ $# -ge 2 ]] || { sed -n '2,13p' "$0"; exit 1; }
BACKUP="$1"; KEY="$2"; APPLY="${3:-}"
[[ -f "$BACKUP" ]] || { echo "No such backup: $BACKUP" >&2; exit 1; }
[[ -f "$KEY" ]]    || { echo "No such key file: $KEY" >&2; exit 1; }
command -v age >/dev/null || { echo "Install age first: sudo apt install age" >&2; exit 1; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
age -d -i "$KEY" -o "$WORK/plain.tar.gz" "$BACKUP" || { echo "Decryption failed (wrong key?)" >&2; exit 1; }
tar -C "$WORK" -xzf "$WORK/plain.tar.gz"
SRC="$WORK/ruuvi-kasa-backup"
cat "$SRC/MANIFEST.txt"

if [[ "$APPLY" != "--apply" ]]; then
  echo; echo "Listing only. To restore:  sudo bash $0 $BACKUP $KEY --apply"; exit 0
fi
[[ $EUID -eq 0 ]] || { echo "--apply needs sudo" >&2; exit 1; }
APP_DIR=/opt/ruuvi-kasa
[[ -d "$APP_DIR/.git" ]] || { echo "Clone the repo to $APP_DIR first (README step 2)" >&2; exit 1; }

echo; echo "Restoring..."
cd "$SRC"
while IFS= read -r -d '' f; do
  rel="${f#./}"
  case "$rel" in MANIFEST.txt|git-commit.txt|git-remote.txt|local-changes.patch) continue;; esac
  dst="/$rel"
  if [[ -e "$dst" ]]; then cp -a "$dst" "$dst.pre-restore"; fi
  mkdir -p "$(dirname "$dst")"
  cp -a "$f" "$dst"
  echo "  restored $dst"
done < <(find . -type f -print0)

OWNER=$(stat -c %U "$APP_DIR")
if [[ -f "$SRC/git-commit.txt" ]]; then
  COMMIT=$(cat "$SRC/git-commit.txt")
  sudo -u "$OWNER" git -C "$APP_DIR" fetch --quiet || true
  if sudo -u "$OWNER" git -C "$APP_DIR" checkout --quiet "$COMMIT" 2>/dev/null; then
    echo "  code at backed-up commit $COMMIT (detached; 'git checkout main' to return to latest)"
  else
    echo "  WARNING: commit $COMMIT not found; keeping current code"
  fi
fi
if [[ -f "$SRC/local-changes.patch" ]]; then
  cp "$SRC/local-changes.patch" "$WORK/p.patch"; chmod 644 "$WORK/p.patch"; chmod 755 "$WORK"
  if sudo -u "$OWNER" git -C "$APP_DIR" apply "$WORK/p.patch"; then
    echo "  re-applied local code changes"
  else
    cp "$SRC/local-changes.patch" "$APP_DIR/local-changes.patch"
    echo "  WARNING: local changes did not apply cleanly; saved as $APP_DIR/local-changes.patch"
  fi
fi

bash "$APP_DIR/install.sh"
echo; echo "Restore complete. Now delete the key from this machine:  shred -u $KEY"

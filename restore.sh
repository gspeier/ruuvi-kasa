#!/usr/bin/env bash
# restore.sh - inspect or restore a ruuvi-kasa backup.
#
#   bash restore.sh BACKUP.tar.gz              # show what's inside (changes nothing)
#   sudo bash restore.sh BACKUP.tar.gz --apply # restore it
#
# Get the newest backup from Google Drive (decrypted automatically by the crypt remote):
#   B=$(rclone lsf ruuvi-kasa-crypt: | sort | tail -1); rclone copy "ruuvi-kasa-crypt:$B" ~/
#
# --apply restores .env, saved overrides, systemd units and Cloudflare config to their
# original paths (existing files are first copied to *.pre-restore), checks out the
# backed-up code version, re-applies any local code changes, and re-runs install.sh.
# On a brand-new Pi: clone the repo to /opt/ruuvi-kasa first (README step 2).
set -euo pipefail
umask 077

[[ $# -ge 1 ]] || { sed -n '2,14p' "$0"; exit 1; }
BACKUP="$1"; APPLY="${2:-}"
[[ -f "$BACKUP" ]] || { echo "No such backup: $BACKUP" >&2; exit 1; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
tar -C "$WORK" -xzf "$BACKUP" || { echo "Can't read $BACKUP (not a ruuvi-kasa backup?)" >&2; exit 1; }
SRC="$WORK/ruuvi-kasa-backup"
[[ -f "$SRC/MANIFEST.txt" ]] || { echo "$BACKUP is not a ruuvi-kasa backup" >&2; exit 1; }
cat "$SRC/MANIFEST.txt"

if [[ "$APPLY" != "--apply" ]]; then
  echo; echo "Listing only. To restore:  sudo bash $0 $BACKUP --apply"; exit 0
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
echo; echo "Restore complete."

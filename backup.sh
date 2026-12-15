#!/usr/bin/env bash
# backup.sh - back up ruuvi-kasa's settings and state, and copy it to Google Drive (encrypted).
#
#   sudo bash /opt/ruuvi-kasa/backup.sh          # run a backup now
#
# Runs daily via ruuvi-kasa-backup.timer (BACKUP_TIME in .env). Same pattern as vbhub:
#   - local copy:  BACKUP_DIR (root-only), newest BACKUP_KEEP kept
#   - off-Pi copy: BACKUP_RCLONE_REMOTE, an rclone *crypt* remote (set up by setup-gdrive.sh),
#                  so Google only ever sees scrambled files with scrambled names
#   - result of the last upload: BACKUP_DIR/last-upload.json
#
# Backed up: .env (all settings + secrets), saved overrides (/var/lib/ruuvi-kasa),
# systemd units, Cloudflare tunnel config (if present), and the exact code version
# plus any uncommitted local changes. Code itself and venv are rebuilt from git.
set -euo pipefail
umask 077

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$APP_DIR/.env"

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

# last-upload.json: {ok, at, remote, file, error, last_ok_at}
write_status() {  # write_status <ok:true|false> <file> <error>
  [[ -d "${DEST:-}" ]] || return 0
  python3 - "$DEST/last-upload.json" "$1" "${REMOTE:-}" "$2" "$3" <<'PY'
import json, sys, time, os
path, ok, remote, file, error = sys.argv[1], sys.argv[2] == "true", sys.argv[3], sys.argv[4], sys.argv[5]
try:
    prev = json.load(open(path))
except Exception:
    prev = {}
now = time.time()
json.dump({"ok": ok, "at": now, "remote": remote, "file": file or None, "error": error or None,
           "last_ok_at": now if ok else prev.get("last_ok_at")}, open(path, "w"))
os.chmod(path, 0o600)
PY
}

die() {
  echo "backup: ERROR: $*" >&2
  write_status false "${NAME:-}" "$*" || true
  notify_fail "$*"
  exit 1
}

[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo bash $0" >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found"

DEST=$(env_get BACKUP_DIR);                 DEST=${DEST:-/var/backups/ruuvi-kasa}
KEEP=$(env_get BACKUP_KEEP);                KEEP=${KEEP:-30}
REMOTE=$(env_get BACKUP_RCLONE_REMOTE)
REMOTE_KEEP=$(env_get BACKUP_REMOTE_KEEP_DAYS); REMOTE_KEEP=${REMOTE_KEEP:-0}
[[ "$KEEP" =~ ^[0-9]+$ ]]        || die "BACKUP_KEEP must be a number (0 = keep all)"
[[ "$REMOTE_KEEP" =~ ^[0-9]+$ ]] || die "BACKUP_REMOTE_KEEP_DAYS must be a number (0 = keep forever)"

mkdir -p "$DEST"; chmod 700 "$DEST"
STAMP=$(date +%Y%m%d-%H%M%S)
NAME="ruuvi-kasa-$(hostname)-$STAMP.tar.gz"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/ruuvi-kasa-backup"
mkdir -p "$STAGE"

copy() {  # copy <source> <name-in-backup>, skipping what doesn't exist
  if [[ -e "$1" ]]; then mkdir -p "$STAGE/$(dirname "$2")"; cp -a "$1" "$STAGE/$2"; fi
}
copy "$ENV_FILE"                                   opt/ruuvi-kasa/.env
copy /var/lib/ruuvi-kasa                           var/lib/ruuvi-kasa
copy /etc/systemd/system/ruuvi-kasa.service        etc/systemd/system/ruuvi-kasa.service
copy /etc/systemd/system/ruuvi-kasa-backup.service etc/systemd/system/ruuvi-kasa-backup.service
copy /etc/systemd/system/ruuvi-kasa-backup.timer   etc/systemd/system/ruuvi-kasa-backup.timer
copy /etc/systemd/system/ruuvi-kasa-backup.timer.d etc/systemd/system/ruuvi-kasa-backup.timer.d
copy /etc/cloudflared                              etc/cloudflared

# Exact code version + any local edits, so a restore reproduces this install.
# git runs as the repo's owner (not root) and with GIT_OPTIONAL_LOCKS=0, so it never rewrites
# .git/index; otherwise a root-owned index would break the owner's `git pull` and `git status`.
REPO_OWNER=$(stat -c %U "$APP_DIR")
if [[ "$REPO_OWNER" == root ]]; then
  GIT=(env GIT_OPTIONAL_LOCKS=0 git -C "$APP_DIR")
else
  GIT=(sudo -H -u "$REPO_OWNER" env GIT_OPTIONAL_LOCKS=0 git -C "$APP_DIR")
fi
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

# Local copy: root-only (it contains your passwords and tokens).
tar -C "$WORK" -czf "$DEST/$NAME.tmp" ruuvi-kasa-backup
tar -tzf "$DEST/$NAME.tmp" | grep -q 'ruuvi-kasa-backup/opt/ruuvi-kasa/.env' || die "archive is missing .env"
mv "$DEST/$NAME.tmp" "$DEST/$NAME"
chmod 600 "$DEST/$NAME"
echo "backup: wrote $DEST/$NAME ($(du -h "$DEST/$NAME" | cut -f1))"

# Keep the newest $KEEP local copies (0 = keep all).
if [[ "$KEEP" -gt 0 ]]; then
  ls -1t "$DEST"/ruuvi-kasa-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do
    rm -f "$old"; echo "backup: pruned $old"
  done
fi

if [[ -z "$REMOTE" ]]; then
  echo "backup: local only (run setup-gdrive.sh to add Google Drive)"
  write_status true "$NAME" ""
  exit 0
fi

# Off-Pi copy. rclone runs as the admin user (owner of /opt/ruuvi-kasa) with that user's own rclone
# config, exactly like vbhub's uploads, so token refreshes never rewrite the config as root.
# The file is streamed on stdin so the backup folder can stay root-only.
command -v rclone >/dev/null || die "BACKUP_RCLONE_REMOTE is set but rclone isn't installed (run setup-gdrive.sh)"
OWNER=$(stat -c %U "$APP_DIR")
if [[ "$OWNER" == root ]]; then RUN=(); else RUN=(sudo -H -u "$OWNER"); fi
if [[ "$REMOTE" == *: || "$REMOTE" == */ ]]; then TARGET="$REMOTE"; else TARGET="$REMOTE/"; fi

ERR=$( { "${RUN[@]}" rclone rcat "$TARGET$NAME" < "$DEST/$NAME"; } 2>&1 ) \
  || die "upload to $TARGET failed: $(echo "$ERR" | tail -2 | tr '\n' ' ')"
# Confirm it arrived complete (a crypt remote reports the decrypted size).
REMOTE_SIZE=$("${RUN[@]}" rclone size --json "$TARGET$NAME" 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("bytes",""))' 2>/dev/null || true)
[[ "$REMOTE_SIZE" == "$(stat -c %s "$DEST/$NAME")" ]] || die "uploaded copy at $TARGET$NAME is incomplete"
echo "backup: uploaded to $TARGET$NAME"

# Remote retention: 0 = keep forever (like vbhub); N = delete copies older than N days.
if [[ "$REMOTE_KEEP" -gt 0 ]]; then
  "${RUN[@]}" rclone delete "$TARGET" --min-age "${REMOTE_KEEP}d" --include 'ruuvi-kasa-*.tar.gz' \
    || die "upload worked, but pruning old copies on $TARGET failed"
fi
write_status true "$NAME" ""

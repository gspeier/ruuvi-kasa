# ruuvi-kasa

Freeze protection for a sump-pump discharge line. It turns heat tape on a remote Kasa plug
("Waterpump") on and off based on a RuuviTag inside the backflow valve's insulation, using only
cloud APIs. Nothing at the remote site needs to change.

```
RuuviTag ─BLE─> Ruuvi Gateway ─> Ruuvi Cloud ─HTTPS─> Pi (/opt/ruuvi-kasa) ─HTTPS─> TP-Link cloud ─> HS100
```

**Monitoring and error handling**

| What can fail | How you find out |
|---|---|
| Pi, script or home internet dies | Healthchecks.io: no heartbeat, so it alerts you (email/SMS/app) |
| Valve too cold / too warm | ntfy push alert (urgent) |
| No fresh reading (gateway or site internet down) | ntfy alert + failsafe (tape ON) + heartbeat marked failed |
| Kasa cloud or plug unreachable (3 checks in a row) | ntfy alert + heartbeat marked failed |
| Plug told to switch but didn't | Re-checked after 10 s, ntfy alert if the state didn't change |
| Ruuvi token expired/revoked | Clear error in the log + heartbeat marked failed |
| RuuviTag battery low | ntfy alert |
| Problem clears | "Resolved" push |

**Status page** (optional, through your domain via Cloudflare): temperature, 24 h chart, heat-tape
state, health, recent events, and **Force ON / Force OFF / Auto** buttons that expire automatically.

---

## Layout on the Pi

| Path | What | Owner |
|---|---|---|
| `/opt/ruuvi-kasa/` | Code (git checkout) + `venv/` | you; read-only to the service |
| `/opt/ruuvi-kasa/.env` | **All configuration** | you (edit without sudo), service can read, mode 640 |
| `/var/lib/ruuvi-kasa/` | Saved manual overrides | service account |
| `/var/backups/ruuvi-kasa/` | Daily backups + `last-upload.json` | root, mode 700 |
| `/etc/systemd/system/ruuvi-kasa.service` | Service unit | root |

It runs as a dedicated `ruuvi-kasa` system account with no login. It has its own Python environment
and is sandboxed by systemd: it can't read home directories or write anywhere except `/var/lib/ruuvi-kasa`.
Your existing Ruuvi setup and system Python are not touched.

## 1. Before you start (from your phone)
- **Ruuvi Station:** confirm the tag shows live readings through the gateway.
- **Kasa app (off-site):** confirm you can toggle *Waterpump* remotely. If you can, the cloud route works.
- If your TP-Link account uses two-factor sign-in, unattended login may fail. Step 5 will show you.

## 2. Get the code into /opt/ruuvi-kasa
The repo is public, so no GitHub key is needed. Clone into /opt, owned by you so updates don't need sudo:
```
sudo mkdir -p /opt/ruuvi-kasa
sudo chown "$USER": /opt/ruuvi-kasa
git clone https://github.com/gspeier/ruuvi-kasa.git /opt/ruuvi-kasa
```

## 3. Install
```
sudo bash /opt/ruuvi-kasa/install.sh
```
This creates the `ruuvi-kasa` service account, `/opt/ruuvi-kasa/venv`, and `/opt/ruuvi-kasa/.env`
(from `.env.example`). It also installs and enables the service. It won't start the service while `.env` still has placeholders.

## 4. Configure: everything is in `/opt/ruuvi-kasa/.env`

**Reuse your existing Ruuvi Cloud token** (don't create a new one). Find it in your current setup:
```
sudo grep -rIn --exclude-dir={venv,.cache,ruuvi-kasa} -iE "network\.ruuvi\.com|ruuvi.*token|accesstoken" ~ /etc /opt 2>/dev/null | head
```
It looks like `123456/AbCd...`. If your existing setup reads tags over Bluetooth only and has no
cloud token, get one as in the appendix below. Getting one doesn't affect your existing setup.

```
nano /opt/ruuvi-kasa/.env
```
Fill in `RUUVI_TOKEN`, `RUUVI_MAC`, `KASA_USER`, `KASA_PASS`. Already set: `KASA_PLUG_NAME='Waterpump'`,
on at 33°F, off at 50°F, alerts at 31°F / 60°F, failsafe ON.

## 5. Dry run as the service account (changes nothing)
```
sudo -u ruuvi-kasa /opt/ruuvi-kasa/venv/bin/python /opt/ruuvi-kasa/ruuvi_kasa.py --check
```
Expected: valve temperature, Waterpump ON/OFF, and what the rule would do. If the plug isn't found,
the error lists every device name on the account. Invalid settings are rejected with a clear message.

## 6. Alerts (about 5 minutes, free)
- **Push (ntfy):** install the *ntfy* app and subscribe to a long random topic (e.g. `pump-7f3k9q2xw`).
  Set `NTFY_URL=https://ntfy.sh/pump-7f3k9q2xw`. Anyone who knows the topic can read it, so keep it random.
- **Dead-man's switch (Healthchecks.io):** create a check with Period 5 min and Grace 10 min. Put its ping URL
  in `HEALTHCHECK_URL` and add email/SMS notifications there.
- Test:
  ```
  sudo -u ruuvi-kasa /opt/ruuvi-kasa/venv/bin/python /opt/ruuvi-kasa/ruuvi_kasa.py --test-alert
  ```

## 7. Start
```
sudo systemctl start ruuvi-kasa
journalctl -u ruuvi-kasa -f                  # watch: "Started", then a reading every 2 min
curl -s localhost:8088/api/status | head -c 300
```
Starts on boot and restarts automatically if it crashes. If port 8088 is taken (`ss -ltn | grep 8088`),
set `STATUS_PORT` in `.env`.

## Day-to-day

| Task | Command |
|---|---|
| See every setting in effect | `sudo -u ruuvi-kasa /opt/ruuvi-kasa/venv/bin/python /opt/ruuvi-kasa/ruuvi_kasa.py --show-config` |
| Change a setting | `nano /opt/ruuvi-kasa/.env && sudo systemctl restart ruuvi-kasa` (for `BACKUP_TIME`: `sudo bash install.sh`) |
| Status | `systemctl status ruuvi-kasa` |
| Logs | `journalctl -u ruuvi-kasa -f` (or `--since "1 hour ago"`) |
| Update to latest code | `cd /opt/ruuvi-kasa && git pull && sudo bash install.sh` |
| Stop / disable | `sudo systemctl stop ruuvi-kasa` / `sudo systemctl disable ruuvi-kasa` |
| Back up now | `sudo bash /opt/ruuvi-kasa/backup.sh` |
| Backup history | `journalctl -u ruuvi-kasa-backup --since "7 days ago"` |

`install.sh` is safe to re-run: it never changes your values in `.env`. When an update adds new settings,
it appends them to `.env` with their defaults and comments, so **every setting is always listed in `.env`**.
It also updates dependencies and restarts the service.

## Backups (Google Drive, encrypted, same setup as vbhub)
- **When:** every day at `BACKUP_TIME` (3:17 AM; vbhub's runs at 3:30, so they don't overlap).
- **What:** everything you can't rebuild from git: `.env` (all settings and secrets), saved overrides,
  the systemd units, Cloudflare tunnel config (if any), and the exact code commit plus any local edits.
- **Where:** `/var/backups/ruuvi-kasa/` on the Pi (root-only; newest 30 kept, `BACKUP_KEEP`) and, once set up,
  Google Drive, kept forever (`BACKUP_REMOTE_KEEP_DAYS=0`; a number of days prunes instead).
- **Privacy:** like vbhub, each copy is **encrypted on the Pi before upload** by an rclone *crypt* remote
  (`ruuvi-kasa-crypt`). Google only sees scrambled files with scrambled names, in a folder called
  `ruuvi-kasa-backups`. It uses the same Google Drive connection as vbhub (`gdrive`, "drive.file" access:
  rclone can only see files it created).

**One-time setup** (as pi, no sudo):
```
bash /opt/ruuvi-kasa/setup-gdrive.sh
```
It reuses vbhub's Google Drive connection and asks whether to **use vbhub's encryption password**
(recommended: one saved password opens both projects' backups). Say no to create a separate password,
which it shows once for your password manager. It then sets `BACKUP_RCLONE_REMOTE='ruuvi-kasa-crypt:'`
in `.env`, runs a first backup, and lists what's on Drive. (If Google Drive isn't connected yet, it
walks you through the same sign-in as vbhub's `setup-gdrive.sh`, including the SSH tunnel.)

**Checking on it**
- `rclone ls ruuvi-kasa-crypt:` lists the copies on Drive, with their real names.
- `sudo cat /var/backups/ruuvi-kasa/last-upload.json` shows the last attempt and any error.
- `systemctl list-timers ruuvi-kasa-backup.timer` shows the next run.
- Run one by hand anytime: `sudo bash /opt/ruuvi-kasa/backup.sh`
- Failures send an ntfy push (if `NTFY_URL` is set).

**Restoring onto a new Pi**
1. Set up the Pi and Google Drive as in vbhub's `docs/backups.md` (steps 1–3). Then add ruuvi-kasa's
   encryption layer, pasting the password (vbhub's, if you chose to share it):
   ```
   read -r -s -p "Encryption password: " P; echo
   rclone config create ruuvi-kasa-crypt crypt remote=gdrive:ruuvi-kasa-backups filename_encryption=standard password="$P" --obscure >/dev/null; unset P
   rclone lsf ruuvi-kasa-crypt: | sort | tail -3     # newest backups, readable names
   ```
2. Clone and install (steps 2–3 above).
3. Fetch the newest backup and look inside (changes nothing):
   ```
   B=$(rclone lsf ruuvi-kasa-crypt: | sort | tail -1); rclone copy "ruuvi-kasa-crypt:$B" ~/
   bash /opt/ruuvi-kasa/restore.sh ~/"$B"
   ```
4. Restore and start:
   ```
   sudo bash /opt/ruuvi-kasa/restore.sh ~/"$B" --apply
   sudo systemctl start ruuvi-kasa
   ```
   Existing files are kept as `*.pre-restore`. The code is put at the backed-up commit (detached);
   `cd /opt/ruuvi-kasa && git checkout main && git pull && sudo bash install.sh` moves to the latest.

**Turning it off:** blank `BACKUP_RCLONE_REMOTE=` in `.env`. Local backups continue. To delete the
copies, remove the `ruuvi-kasa-backups` folder in Google Drive.

## 8. Status page on your domain (Cloudflare), optional
This uses the same Cloudflare setup as vbhub: no new tunnel and no new software. You add one
route to vbhub's existing tunnel and one Access app in front of it. Don't run any
`cloudflared tunnel login/create` commands on this Pi: they would set up a second, conflicting tunnel.

The page has heat-tape on/off buttons, so it's locked twice: Cloudflare Access asks for an emailed
code, and ruuvi-kasa itself checks Cloudflare's signature on every request (like vbhub). Until
`CF_TEAM_DOMAIN` and `CF_AUD` are set, it refuses everything that comes through the tunnel, so it's
never exposed in between.

All of this is at **https://one.dash.cloudflare.com** (Cloudflare renames menus; if a label doesn't
match, look one level up or down).

1. **Route.** Networks → Connectors → Cloudflare Tunnels (older: Networks → Tunnels) → open
   **vbhub** → **Routes** → **Add route** → **Published application**:
   subdomain `pump`, your domain, Service URL `http://localhost:8088`.
   Opening `https://pump.YOURDOMAIN` now shows *not set up for Cloudflare Access yet*. That's expected.
2. **Access app.** Access controls → Applications → Create new application → **Self-hosted and
   private** → Add public hostname `pump` + your domain, port blank.
   - Policy: name `Owner`, action **Allow**, Include → **Emails** → your address only.
   - Login methods: turn off "Accept all available identity providers", tick **One-time PIN** only,
     turn on **Instant authentication**.
   - Session duration: 1 month (or shorter if you like).
   - Save, reopen it, copy the **Application Audience (AUD) Tag**. It's a different tag from vbhub's.
3. **Tell ruuvi-kasa.** `sudo nano /opt/ruuvi-kasa/.env`:
   ```
   CF_TEAM_DOMAIN=<team>.cloudflareaccess.com   # same value as VBHUB_CF_TEAM_DOMAIN
   CF_AUD=<the AUD tag from step 2>
   CF_ALLOWED_EMAILS=you@example.com            # optional second check
   ```
   then `sudo systemctl restart ruuvi-kasa`.
4. **Test.** Phone with Wi-Fi off → `https://pump.YOURDOMAIN` → email code → status page.
   Override buttons record your email in the event log.

| Page says | Fix |
|---|---|
| not set up for Cloudflare Access yet | Set `CF_TEAM_DOMAIN` and `CF_AUD`, restart |
| sign in through Cloudflare Access | The Access app doesn't cover this hostname |
| token rejected: Audience doesn't match | `CF_AUD` is wrong (or is vbhub's). Copy it from the *pump* app |
| token rejected: Invalid issuer | `CF_TEAM_DOMAIN` is wrong; copy `VBHUB_CF_TEAM_DOMAIN` from `/opt/vbhub/.env` |
| ... isn't in CF_ALLOWED_EMAILS | Add that address, or leave the setting blank |

The tunnel's token and settings are already in vbhub's nightly backup; ruuvi-kasa's backup has the
`CF_*` values in `.env`.

## Settings reference (all in `.env`)
Every setting lives in `/opt/ruuvi-kasa/.env`; nothing is configured anywhere else. `--show-config`
lists each one, its value, and whether it comes from `.env` or a built-in default.

| Setting | Default | Meaning |
|---|---|---|
| KASA_PLUG_NAME | Waterpump | Exact name in the Kasa app |
| MODE | heat | `heat`: on when cold. `cool`: on when warm |
| ON_AT_F / OFF_AT_F | 33 / 50 | Heat tape on at or below / off at or above |
| FAILSAFE | on | With no fresh data: `on`, `off`, or `hold` |
| STALE_MINUTES | 15 | A reading older than this counts as no data |
| POLL_SECONDS | 120 | Check interval |
| MIN_SWITCH_SECONDS | 300 | Minimum time between automatic switches |
| ALERT_LOW_F / ALERT_HIGH_F | 31 / 60 | Urgent push: tape not keeping up / stuck on (blank = off) |
| ALERT_CLEAR_MARGIN_F | 1 | Degrees past a limit before the "Resolved" push |
| BATTERY_LOW_MV | 2500 | RuuviTag battery alert threshold (0 = off) |
| KASA_FAIL_LOOPS | 3 | Consecutive Kasa failures before alerting |
| REALERT_HOURS | 6 | Repeat interval for unresolved alerts |
| STATUS_PORT | 8088 | Status page port (0 disables it) |
| STATE_FILE | /var/lib/ruuvi-kasa/state.json | Saved manual overrides |
| BACKUP_TIME | 03:17 | Daily backup time, HH:MM (apply with `sudo bash install.sh`) |
| BACKUP_DIR | /var/backups/ruuvi-kasa | Local backups (root-only) |
| BACKUP_KEEP | 30 | Local copies kept, newest first (0 = all) |
| BACKUP_RCLONE_REMOTE | blank | Encrypted Google Drive copy; `setup-gdrive.sh` sets `ruuvi-kasa-crypt:` |
| BACKUP_REMOTE_KEEP_DAYS | 0 | Days to keep Drive copies (0 = forever) |
| CF_TEAM_DOMAIN / CF_AUD | blank | Cloudflare Access check for the status page (step 8) |
| CF_ALLOWED_EMAILS | blank | Optional extra email allow-list on top of Access |
| STATUS_ALLOWED_HOSTS | blank | Extra host names for local access (e.g. a Tailscale name) |

## Appendix: new Ruuvi Cloud token (only if you have no existing one)
```
curl -X POST https://network.ruuvi.com/register \
  -H "Content-Type: application/json" -d '{"email":"YOUR_RUUVI_EMAIL"}'
# a 4-character code arrives by email, then:
curl "https://network.ruuvi.com/verify?token=CODE&email=YOUR_RUUVI_EMAIL"
```
Put `data.accessToken` in `RUUVI_TOKEN`. A token is removed after about 180 days without use; polling keeps it in use.

## Limits
- Depends on internet at both sites plus Ruuvi Cloud and TP-Link cloud.
- The TP-Link cloud API is unofficial and can break if TP-Link changes it. Don't update the HS100's firmware.
- If the site's internet drops, the plug stays in its last state. Nothing off-site can change that.

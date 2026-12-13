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
| `/etc/systemd/system/ruuvi-kasa.service` | Service unit | root |

It runs as a dedicated `ruuvi-kasa` system account with no login. It has its own Python environment
and is sandboxed by systemd: it can't read home directories or write anywhere except `/var/lib/ruuvi-kasa`.
Your existing Ruuvi setup and system Python are not touched.

## 1. Before you start (from your phone)
- **Ruuvi Station:** confirm the tag shows live readings through the gateway.
- **Kasa app (off-site):** confirm you can toggle *Waterpump* remotely. If you can, the cloud route works.
- If your TP-Link account uses two-factor sign-in, unattended login may fail. Step 5 will show you.

## 2. Get the code into /opt/ruuvi-kasa
The repo is private, so the Pi needs GitHub access. If you already `git clone` private repos on
this Pi, skip to the clone. Otherwise, add a read-only **deploy key** (scoped to this repo only):
```
ssh-keygen -t ed25519 -f ~/.ssh/ruuvi-kasa-deploy -N "" -C "pi ruuvi-kasa"
cat ~/.ssh/ruuvi-kasa-deploy.pub
```
On GitHub, open the repo, go to **Settings → Deploy keys → Add deploy key**, paste the key, and leave write access off. Then:
```
cat >> ~/.ssh/config <<'EOF'
Host github-ruuvi-kasa
  HostName github.com
  IdentityFile ~/.ssh/ruuvi-kasa-deploy
EOF
```
Clone into /opt, owned by you so updates don't need sudo:
```
sudo mkdir -p /opt/ruuvi-kasa
sudo chown "$USER": /opt/ruuvi-kasa
git clone git@github-ruuvi-kasa:gspeier/ruuvi-kasa.git /opt/ruuvi-kasa
# (or, if you already have GitHub access: git clone git@github.com:gspeier/ruuvi-kasa.git /opt/ruuvi-kasa)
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
| Change a setting | `nano /opt/ruuvi-kasa/.env && sudo systemctl restart ruuvi-kasa` |
| Status | `systemctl status ruuvi-kasa` |
| Logs | `journalctl -u ruuvi-kasa -f` (or `--since "1 hour ago"`) |
| Update to latest code | `cd /opt/ruuvi-kasa && git pull && sudo bash install.sh` |
| Stop / disable | `sudo systemctl stop ruuvi-kasa` / `sudo systemctl disable ruuvi-kasa` |

`install.sh` is safe to re-run: it never overwrites `.env`, updates dependencies, and restarts the service.

## 8. Status page on your domain (Cloudflare Tunnel + Access), optional
The page listens on 127.0.0.1 only. Cloudflare Tunnel publishes it without opening router ports,
and Cloudflare Access adds an email login. **Don't publish it without Access: it has heat-tape on/off buttons.**
```
# 64-bit Pi OS (use cloudflared-linux-arm.deb for 32-bit)
curl -L -o /tmp/cloudflared.deb https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64.deb
sudo dpkg -i /tmp/cloudflared.deb

cloudflared tunnel login                         # opens a URL: pick your domain
cloudflared tunnel create ruuvi-kasa             # prints the tunnel UUID
cloudflared tunnel route dns ruuvi-kasa pump.YOURDOMAIN.com

sudo mkdir -p /etc/cloudflared
sudo cp ~/.cloudflared/<UUID>.json /etc/cloudflared/
sudo cp /opt/ruuvi-kasa/cloudflared-config.example.yml /etc/cloudflared/config.yml
sudo nano /etc/cloudflared/config.yml            # set UUID path and hostname
sudo cloudflared service install
```
Then in the Cloudflare dashboard go to **Zero Trust → Access → Applications → Add → Self-hosted**: domain `pump.YOURDOMAIN.com`,
policy **Allow** → Emails → your address, login method One-time PIN. Override events record who pressed the button.

## Settings reference (all in `.env`)
| Setting | Default | Meaning |
|---|---|---|
| KASA_PLUG_NAME | Waterpump | Exact name in the Kasa app |
| MODE | heat | `heat`: on when cold. `cool`: on when warm |
| ON_AT_F / OFF_AT_F | 33 / 50 | Heat tape on at or below / off at or above |
| FAILSAFE | on | With no fresh data: `on`, `off`, or `hold` |
| STALE_MINUTES | 15 | A reading older than this counts as no data |
| POLL_SECONDS | 120 | Check interval |
| MIN_SWITCH_SECONDS | 300 | Minimum time between automatic switches |
| ALERT_LOW_F / ALERT_HIGH_F | 31 / 60 | Urgent push: tape not keeping up / stuck on |
| KASA_FAIL_LOOPS | 3 | Consecutive Kasa failures before alerting |
| REALERT_HOURS | 6 | Repeat interval for unresolved alerts |
| STATUS_PORT | 8088 | Status page port (0 disables it) |
| STATE_FILE | /var/lib/ruuvi-kasa/state.json | Saved manual overrides |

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

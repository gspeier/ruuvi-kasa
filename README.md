# ruuvi-kasa

Freeze protection for a sump-pump discharge line: turns heat tape on a remote Kasa plug ("Waterpump")
on and off based on a RuuviTag inside the backflow valve's insulation,
using only cloud APIs. Nothing at the remote site needs to change.

```
RuuviTag ─BLE─> Ruuvi Gateway ─> Ruuvi Cloud ─HTTPS─> Pi (this script) ─HTTPS─> TP-Link cloud ─> HS100
```

**Monitoring and error handling**

| What can fail | How you find out |
|---|---|
| Pi, script or home internet dies | Healthchecks.io: no heartbeat, so it alerts you (email/SMS/app) |
| Temperature below/above your limits | ntfy push alert (urgent) |
| No fresh reading (gateway or site internet down) | ntfy alert + failsafe applied + heartbeat marked failed |
| Kasa cloud or plug unreachable (3 checks in a row) | ntfy alert + heartbeat marked failed |
| Plug told to switch but didn't | Re-checked after 10 s, ntfy alert if the state didn't change |
| Ruuvi token expired/revoked | Clear error in the log + heartbeat marked failed |
| RuuviTag battery low | ntfy alert |
| Problem clears | "Resolved" push |

Unresolved alerts repeat every `REALERT_HOURS` (default 6), so you don't get one every 2 minutes.

**Status page** (optional, through your domain via Cloudflare): current temperature, 24 h chart,
heat-tape state, health, recent events, and **Force ON / Force OFF / Auto** buttons with an automatic
expiry. Overrides survive restarts.

---

## 1. Before you start (from your phone)
- **Ruuvi Station:** confirm the tag shows live readings through the gateway, and note its MAC.
- **Kasa app (off-site):** confirm you can toggle *Waterpump* remotely. If you can, the cloud route works.
- If your TP-Link account uses two-factor sign-in, unattended login may fail. Step 4 will show you.

## 2. Install on the Pi
```
cd ~ && git clone https://github.com/gspeier/ruuvi-kasa.git && cd ruuvi-kasa
python3 -m venv venv
venv/bin/pip install -r requirements.txt
cp .env.example .env && chmod 600 .env
```

## 3. Get a Ruuvi Cloud API token
```
curl -X POST https://network.ruuvi.com/register \
  -H "Content-Type: application/json" -d '{"email":"YOUR_RUUVI_EMAIL"}'
# a 4-character code arrives by email, then:
curl "https://network.ruuvi.com/verify?token=CODE&email=YOUR_RUUVI_EMAIL"
```
Put `data.accessToken` into `RUUVI_TOKEN` in `.env`. A token is removed after about 180 days without use;
the script's polling keeps it in use.

## 4. Configure and dry-run (changes nothing)
All settings (device name, temperatures, alerts, timing) live in `.env`. The script reads it
directly. Restart the service after editing it.
```
nano .env
venv/bin/python ruuvi_kasa.py --check
```
Bad combinations (e.g. a low alert above the turn-on temperature) are rejected at startup with a clear message.
If the plug isn't found, the error lists every device name on the account.

## 5. Set up alerts (about 5 minutes, free)
- **Push alerts (ntfy):** install the *ntfy* app and subscribe to a long random topic,
  e.g. `pump-7f3k9q2xw`. Set `NTFY_URL=https://ntfy.sh/pump-7f3k9q2xw`.
  Anyone who knows the topic can read it, so keep it random. For a reserved/private topic, use an ntfy
  account and `NTFY_TOKEN`.
- **Dead-man's switch (Healthchecks.io):** create a check with *Period* = 5 min and *Grace* = 10 min,
  and paste its ping URL into `HEALTHCHECK_URL` in `.env`. Add email/SMS/app notifications in Healthchecks.
- Test both:
  ```
  venv/bin/python ruuvi_kasa.py --test-alert
  ```

## 6. Run as a service
Edit `User=` and the paths in `ruuvi-kasa.service` if your user isn't `pi`. After changing `.env`: `sudo systemctl restart ruuvi-kasa`.
```
sudo cp ruuvi-kasa.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now ruuvi-kasa
journalctl -u ruuvi-kasa -f
curl -s localhost:8088/api/status | head -c 400
```

## 7. Status page on your domain (Cloudflare Tunnel + Access)
The page binds to 127.0.0.1 only. Cloudflare Tunnel publishes it without opening router ports,
and Cloudflare Access puts a login (your email, one-time code) in front of it.
**Don't publish it without Access: it has heat-tape on/off buttons.**

```
# install cloudflared (64-bit Pi OS; use cloudflared-linux-arm for 32-bit)
curl -L -o cloudflared.deb https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64.deb
sudo dpkg -i cloudflared.deb

cloudflared tunnel login                       # opens a URL: pick your domain
cloudflared tunnel create ruuvi-kasa           # prints the tunnel UUID
cloudflared tunnel route dns ruuvi-kasa pump.YOURDOMAIN.com

sudo mkdir -p /etc/cloudflared
sudo cp ~/.cloudflared/<UUID>.json /etc/cloudflared/
sudo cp cloudflared-config.example.yml /etc/cloudflared/config.yml
sudo nano /etc/cloudflared/config.yml          # set the UUID path and hostname
sudo cloudflared service install
```

Then in the Cloudflare dashboard go to **Zero Trust → Access → Applications → Add → Self-hosted**:
- Domain: `pump.YOURDOMAIN.com`
- Policy: **Allow**, Include → Emails → your email (add anyone else who should have access)
- Login method: One-time PIN (default)

Open `https://pump.YOURDOMAIN.com` on your phone and add it to your home screen.
Override events record who pressed the button (from the Access login).

## Settings (all in `.env`)
| Setting | Default | Meaning |
|---|---|---|
| MODE | heat | `heat`: on when cold. `cool`: on when warm |
| ON_AT_F / OFF_AT_F | 33 / 50 | Heat tape on at or below / off at or above |
| FAILSAFE | on | With no fresh data: `off`, `on`, or `hold` the current state |
| STALE_MINUTES | 15 | A reading older than this counts as no data |
| POLL_SECONDS | 120 | Check interval |
| MIN_SWITCH_SECONDS | 300 | Minimum time between automatic switches |
| ALERT_LOW_F / ALERT_HIGH_F | 31 / 60 | Urgent push: tape not keeping up / stuck on |
| KASA_FAIL_LOOPS | 3 | Consecutive Kasa failures before alerting |
| REALERT_HOURS | 6 | Repeat interval for unresolved alerts |

## Endpoints
- `GET /`: status page
- `GET /api/status`: JSON
- `GET /healthz`: 200 if healthy, 503 if not
- `POST /api/override` with `{"mode":"on|off|auto","hours":4}`

## Limits
- Depends on internet at both sites plus Ruuvi Cloud and TP-Link cloud.
- The TP-Link cloud API is unofficial and can break if TP-Link changes it. Don't update the HS100's firmware.
- If the site's internet drops, the plug stays in whatever state it was last set to. Nothing off-site can change that.

# Sik Connect

Reach your local T3 Code from your phone or another computer through **your own Cloudflare tunnel**, with no T3 Connect account.

## How it works

```
phone / browser ──https──▶ Cloudflare edge ◀──outbound 7844── cloudflared (this PC) ──▶ 127.0.0.1:3773 (T3 server)
```

- `cloudflared` on this machine makes an outbound connection to Cloudflare, so no router port forwarding is needed.
- Your hostname (e.g. `t3.example.com`) is a CNAME to that tunnel.
- A new device opens a one-time pairing link (`https://t3.example.com/pair#token=…`) and T3 stores a session for it.
- T3's official T3 Connect also adds a hosted relay (account sign-in, tunnel provisioning, limits). Sik Connect leaves that out.

## Requirements

- `cloudflared`, `jq`, `curl`, and the `t3` CLI (`~/.t3/bin/t3`)
- A domain on Cloudflare (or use `quick` for a temporary URL)
- A running T3 server: the desktop app, or `t3 serve`

## Usage

```bash
./sik-connect init t3.example.com   # login, create tunnel, add DNS record
./sik-connect service install       # run the tunnel in the background (systemd --user)
./sik-connect pair                  # print a one-time pairing link (+ QR if qrencode is installed)
./sik-connect status
```

Then on the phone or browser: **Settings → Environments → Add environment → paste the link**.

Other commands: `up` (foreground), `quick` (no-domain trycloudflare URL), `down` (delete the tunnel).

## Windows

Use `sik-connect.cmd` (it runs `sik-connect.ps1` with Windows PowerShell 5.1 or later). It has the same commands. You need `cloudflared` (`winget install --id Cloudflare.cloudflared`) and the `t3` CLI. You do not need `jq` or `curl`.

```bat
sik-connect init t3.example.com
sik-connect service install    &:: Scheduled Task "Sik Connect", starts at logon
sik-connect pair
sik-connect status
```

- Config and the cloudflared log are in `%APPDATA%\sik-connect` (override with `SIK_CONNECT_HOME`).
- `service install` uses a Scheduled Task instead of systemd. It waits for the T3 server and restarts the tunnel when it stops.
- Show the log: `Get-Content -Wait $env:APPDATA\sik-connect\cloudflared.log`

## Security

A tunnel makes the T3 server reachable from the whole internet, and T3 can run terminals and edit files. Keep it safe:

- Pairing links are single-use and expire after 5 minutes by default. Treat them like passwords.
- Limit what a device can do: `./sik-connect pair --scope orchestration:read --scope orchestration:operate`
- Revoke devices with `t3 auth session list` / `t3 auth session revoke <id>`.
- Optional: add a Cloudflare Access policy for the hostname. This works for browsers, but the native mobile app can't complete an Access login unless you use a service token.

# Self-Hosted Jitsi Meet Deployment (`https://kachat.app/jitsi/`)

This directory holds reproducible deployment templates (no secrets) for the Jitsi Meet stack running behind nginx on `kachat.app` at `/jitsi/`.

## Architecture

- `jitsi-prosody` (`jitsi/prosody:stable-9823`): XMPP server (`meet.jitsi`, `muc.meet.jitsi`, `focus.meet.jitsi`, `auth.meet.jitsi`), anonymous guest access (`ENABLE_AUTH=0`, `ENABLE_GUESTS=1`), BOSH + XMPP WebSocket enabled.
- `jitsi-jicofo` (`jitsi/jicofo:stable-9823`): Jitsi Conference Focus orchestrating Jingle sessions.
- `jitsi-jvb` (`jitsi/jvb:stable-9823`): Jitsi Videobridge bound to UDP port `10000` advertising the public IP (`JVB_ADVERTISE_IPS`) with Colibri WebSocket enabled.
- `jitsi-web` (`jitsi/web:stable-9823`): Bound to `127.0.0.1:8480` with `custom-config.js` setting `bosh`, `websocket`, and `flags.sourceNameSignaling`.
- Host `nginx` terminates TLS for `kachat.app`, rewrites `<base href="/" />` to `<base href="/jitsi/" />`, and proxies `/jitsi/http-bind`, `/jitsi/xmpp-websocket`, `/jitsi/colibri-ws/`, and `/jitsi/`.

## Usage

1. Copy `.env.example` values into `/opt/jitsi-meet/.env` and generate random `JICOFO_AUTH_PASSWORD` and `JVB_AUTH_PASSWORD`.
2. Copy `custom-config.js` to `/opt/jitsi-meet/web/custom-config.js` and `start.example.sh` to `/opt/jitsi-meet/start.sh`.
3. Add `nginx-jitsi-snippet.conf` inside the `server_name kachat.app;` HTTPS block, then run `nginx -t && systemctl reload nginx`.
4. Run `/opt/jitsi-meet/start.sh`.

## DNS Note for Apple Clients (`iOS` / `macOS`)

If `kachat.app` has a DNS `TYPE65` (`HTTPS` / SVCB) record pointing to Cloudflare while its `A` record points directly to the origin nginx host (`46.225.51.10`), Apple `CFNetwork` (`URLSession`) may prefer the `HTTPS` RR IP hints instead of the `A` record and receive `404` from Cloudflare. Remove or update the stale `HTTPS` / Cloudflare Pages DNS record so all clients resolve directly to `46.225.51.10`.

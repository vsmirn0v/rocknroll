#!/usr/bin/env bash
set -euo pipefail
cd /opt/jitsi-meet
set -a
source /opt/jitsi-meet/.env
set +a

docker network inspect jitsi-net >/dev/null 2>&1 || docker network create jitsi-net

for c in jitsi-web jitsi-jvb jitsi-jicofo jitsi-prosody; do
  docker rm -f "$c" >/dev/null 2>&1 || true
done

docker run -d \
  --name jitsi-prosody \
  --restart unless-stopped \
  --network jitsi-net \
  --hostname xmpp.meet.jitsi \
  --network-alias xmpp.meet.jitsi \
  --env-file /opt/jitsi-meet/.env \
  -v /opt/jitsi-meet/config/prosody/config:/config:Z \
  -v /opt/jitsi-meet/config/prosody/prosody-plugins-custom:/prosody-plugins-custom:Z \
  "jitsi/prosody:${JITSI_IMAGE_TAG}"

sleep 3

docker run -d \
  --name jitsi-jicofo \
  --restart unless-stopped \
  --network jitsi-net \
  --env-file /opt/jitsi-meet/.env \
  -v /opt/jitsi-meet/config/jicofo:/config:Z \
  "jitsi/jicofo:${JITSI_IMAGE_TAG}"

docker run -d \
  --name jitsi-jvb \
  --restart unless-stopped \
  --network jitsi-net \
  --env-file /opt/jitsi-meet/.env \
  -p 10000:10000/udp \
  -v /opt/jitsi-meet/config/jvb:/config:Z \
  "jitsi/jvb:${JITSI_IMAGE_TAG}"

docker run -d \
  --name jitsi-web \
  --restart unless-stopped \
  --network jitsi-net \
  --env-file /opt/jitsi-meet/.env \
  -p 127.0.0.1:8480:80 \
  -v /opt/jitsi-meet/config/web:/config:Z \
  -v /opt/jitsi-meet/web/custom-config.js:/config/custom-config.js:ro \
  "jitsi/web:${JITSI_IMAGE_TAG}"

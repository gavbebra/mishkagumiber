#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
fail(){ echo "[!] $*" >&2; exit 1; }
step(){ printf '\n[+] %s\n' "$*"; }
DOMAIN='' SECRET_KEY='' NODE_PORT=2222 CADDY_PORT=9443 TEMPLATE=2
while (($#)); do
 case "$1" in
 --help|-h) echo 'Usage: bash install-remnanode.sh [--domain DOMAIN] [--secret-key KEY | --secret-file FILE] [--node-port 2222] [--caddy-port 9443] [--template 2]'; exit 0;;
 --domain|--secret-key|--secret-file|--node-port|--caddy-port|--template)
 (($# >= 2)) || fail "Missing value: $1"
 case "$1" in
 --domain) DOMAIN="$2";; --secret-key) SECRET_KEY="$2";; --secret-file) SECRET_KEY=$(cat -- "$2");; --node-port) NODE_PORT="$2";; --caddy-port) CADDY_PORT="$2";; --template) TEMPLATE="$2";; esac; shift 2;;
 *) fail "Unknown option: $1";; esac
done
[[ $EUID == 0 ]] || fail 'Run as root'
[[ -n $DOMAIN ]] || read -r -p 'Selfsteal domain: ' DOMAIN </dev/tty
[[ -n $SECRET_KEY ]] || { read -r -s -p 'SECRET_KEY: ' SECRET_KEY </dev/tty; echo; }
[[ $DOMAIN =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,63}$ ]] || fail 'Invalid domain'
[[ -n $SECRET_KEY && $SECRET_KEY != *$'\n'* && $SECRET_KEY != *$'\r'* ]] || fail 'Invalid SECRET_KEY (single line required)'
for p in "$NODE_PORT" "$CADDY_PORT"; do [[ $p =~ ^[1-9][0-9]{0,4}$ ]] && ((p<=65535)) || fail 'Invalid port'; done
[[ $NODE_PORT != "$CADDY_PORT" && $NODE_PORT != 80 && $NODE_PORT != 443 && $CADDY_PORT != 80 && $CADDY_PORT != 443 ]] || fail 'Port conflict'
[[ $TEMPLATE =~ ^([1-9]|10|11)$ ]] || fail 'Invalid template'
[[ ! -e /opt/remnanode/docker-compose.yml && ! -e /opt/caddy/docker-compose.yml ]] || fail 'Existing installation detected; refusing to overwrite'
command -v apt-get >/dev/null || fail 'Debian/Ubuntu required'
step 'Installing dependencies'
apt-get update
apt-get install -y curl ca-certificates iproute2
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
 curl -fsSL https://get.docker.com -o /tmp/remna-docker-install.sh
 sh /tmp/remna-docker-install.sh
 rm -f /tmp/remna-docker-install.sh
fi
systemctl enable --now docker
docker info >/dev/null
for p in 80 443 "$NODE_PORT" "$CADDY_PORT"; do [[ -z $(ss -H -ltn "sport = :$p") ]] || fail "TCP port $p is already occupied"; done
if docker container inspect remnanode >/dev/null 2>&1; then fail 'Container remnanode already exists'; fi
getent ahosts "$DOMAIN" >/dev/null || fail 'Domain does not resolve'
step 'Installing Caddy Selfsteal'
TMP=$(mktemp -d); trap 'rm -rf -- "$TMP"' EXIT
curl -fsSL https://raw.githubusercontent.com/DigneZzZ/remnawave-scripts/main/selfsteal.sh -o "$TMP/selfsteal.sh"
bash "$TMP/selfsteal.sh" --force --domain "$DOMAIN" --port "$CADDY_PORT" --template "$TEMPLATE" install
step 'Creating Remnanode configuration'
install -d -m 700 /opt/remnanode
# Compose reads the key from a protected env file; single quotes preserve dollar signs.
ESCAPED=${SECRET_KEY//\'/\\\'}
printf "SECRET_KEY='%s'\nNODE_PORT=%s\n" "$ESCAPED" "$NODE_PORT" > /opt/remnanode/.env
unset SECRET_KEY ESCAPED
cat > /opt/remnanode/docker-compose.yml <<'YAML'
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    environment:
      NODE_PORT: ${NODE_PORT:?required}
      SECRET_KEY: ${SECRET_KEY:?required}
    volumes:
      - /dev/shm:/dev/shm
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
cd /opt/remnanode
docker compose config -q
docker compose up -d
step 'Checking services'
for ((i=0;i<30;i++)); do
 if [[ $(docker inspect -f '{{.State.Running}}' remnanode) == true ]] && [[ -n $(ss -H -ltn "sport = :$NODE_PORT") ]]; then break; fi
 sleep 2
done
[[ $(docker inspect -f '{{.State.Running}}' remnanode) == true && -n $(ss -H -ltn "sport = :$NODE_PORT") ]] || fail 'Node not ready; check docker logs remnanode'
docker compose ps
printf '\nDomain: %s\nNode port: %s\nREALITY target: 127.0.0.1:%s\nserverNames: [%s]\n' "$DOMAIN" "$NODE_PORT" "$CADDY_PORT" "$DOMAIN"
if curl --noproxy '*' --resolve "$DOMAIN:$CADDY_PORT:127.0.0.1" --connect-timeout 5 --max-time 15 -fsS "https://$DOMAIN:$CADDY_PORT/" -o /dev/null; then
 echo '[OK] Caddy HTTPS verified'
else
 echo '[!] Caddy HTTPS not verified; check DNS, certificate and Caddy logs.' >&2
 exit 1
fi
echo '[OK] Local checks passed. Configure the node in the panel and restrict NODE_PORT to panel IP.'

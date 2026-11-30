#!/usr/bin/env bash
# Runs ON the Oracle VM (as root), from the repository copy in /opt/atlas. deploy/oracle.sh calls it.
#
#   [PROFILE=full|micro] ATLAS_HOST=1-2-3-4.sslip.io [MODEL_MAIN=...] [CORS_ORIGINS='["https://x"]'] bash deploy/oracle/setup.sh
#
# Installs Docker, opens ports 80/443 in the VM firewall, writes .env (keeps generated secrets and the
# chosen model across redeploys), then starts the stack behind Caddy. full builds everything on the VM;
# micro runs the API + sandbox from images that deploy/oracle.sh already loaded (database on Neon).
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${ATLAS_HOST:?ATLAS_HOST is required}"
PROFILE=${PROFILE:-full}

step() { printf '\n== %s\n' "$*"; }

step "Docker"
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker >/dev/null

if [ "$PROFILE" = micro ] && ! swapon --show | grep -q /swapfile; then
  step "Swap (2 GB, the micro VM has only 1 GB of RAM)"
  [ -f /swapfile ] || { fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null; }
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  sysctl -q vm.swappiness=20 && echo 'vm.swappiness=20' > /etc/sysctl.d/99-atlas.conf
fi

step "VM firewall (Oracle's Ubuntu images reject everything except SSH)"
for rule in "-p tcp --dport 80" "-p tcp --dport 443" "-p udp --dport 443"; do
  # shellcheck disable=SC2086
  iptables -C INPUT $rule -j ACCEPT 2>/dev/null || iptables -I INPUT 1 $rule -j ACCEPT
done
if command -v netfilter-persistent >/dev/null 2>&1; then netfilter-persistent save >/dev/null 2>&1 || true; fi

step "Configuration (.env)"
touch .env && chmod 600 .env
get() { sed -n "s/^$1=//p" .env | tail -1; }
put() {  # replace or append KEY=VALUE without ever echoing the value
  local k=$1 v=$2
  grep -v "^$k=" .env > .env.tmp || true
  printf '%s=%s\n' "$k" "$v" >> .env.tmp
  mv .env.tmp .env && chmod 600 .env
}
rand() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$1"; }

[ -n "$(get JWT_SECRET)" ] || put JWT_SECRET "$(rand 64)"
[ -n "$(get SANDBOX_TOKEN)" ] || put SANDBOX_TOKEN "$(rand 32)"
put ATLAS_HOST "$ATLAS_HOST"
put ENVIRONMENT prod
[ -n "${GOOGLE_CLIENT_ID:-}" ] && put GOOGLE_CLIENT_ID "$GOOGLE_CLIENT_ID"  # public value, enables Sign in with Google
[ -n "${PASSWORD_LOGIN:-}" ] && put PASSWORD_LOGIN "$PASSWORD_LOGIN"  # false = Google is the only sign-in
[ -n "${CORS_ORIGINS:-}" ] && put CORS_ORIGINS "$CORS_ORIGINS"  # where the UI is served from (micro: Vercel)

SECRETS=deploy/oracle/.secrets  # uploaded by deploy/oracle.sh over stdin, removed right after use
if [ -f "$SECRETS" ]; then
  key=$(sed -n 's/^OPENROUTER_API_KEY=//p' "$SECRETS")
  [ -n "$key" ] && put OPENROUTER_API_KEY "$key"
  db=$(sed -n 's/^DATABASE_URL=//p' "$SECRETS")
  [ -n "$db" ] && put DATABASE_URL "$db"
  rm -f "$SECRETS"
fi
if [ "$PROFILE" = micro ] && [ -z "$(get DATABASE_URL)" ]; then
  echo "ERROR: the micro profile needs DATABASE_URL (Neon). Set NEON_DATABASE_URL in your local .env."; exit 1
fi

if [ -n "$(get OPENROUTER_API_KEY)" ]; then
  put LLM_MODE live
  [ -n "${MODEL_MAIN:-}" ] && put MODEL_MAIN "$MODEL_MAIN"
  [ -n "${MODEL_PLANNER:-}" ] && put MODEL_PLANNER "$MODEL_PLANNER"
  [ -n "$(get MODEL_MAIN)" ] || put MODEL_MAIN openrouter/deepseek/deepseek-v4.1-flash
  [ -n "$(get MODEL_PLANNER)" ] || put MODEL_PLANNER openrouter/deepseek/deepseek-v4.1-flash
  if [ -n "${MODEL_MAIN:-}" ] || [ -z "$(get MODEL_FALLBACKS)" ]; then
    fb=$(get MODEL_PLANNER); [ "$fb" = "$(get MODEL_MAIN)" ] && fb=openrouter/deepseek/deepseek-v4-flash
    put MODEL_FALLBACKS "[\"$fb\"]"
  fi
  echo "Live model: $(get MODEL_MAIN) (planner $(get MODEL_PLANNER), fallbacks $(get MODEL_FALLBACKS))"
else
  put LLM_MODE fake
  echo "No OpenRouter key: running the offline demo model."
fi

if [ "$PROFILE" = micro ]; then
  step "Start API + sandbox + Caddy (images were uploaded, nothing is built here)"
  COMPOSE=(docker compose --env-file .env -f deploy/oracle/docker-compose.micro.yml)
  "${COMPOSE[@]}" up -d --no-build --remove-orphans
else
  step "Build and start (first build on 2 ARM cores takes ~10 minutes)"
  COMPOSE=(docker compose -f docker-compose.yml -f deploy/oracle/docker-compose.oracle.yml)
  "${COMPOSE[@]}" up -d --build --remove-orphans
fi
docker image prune -f >/dev/null 2>&1 || true

step "Smoke test"
for _ in $(seq 1 60); do
  if curl -fsS "https://$ATLAS_HOST/readyz" >/dev/null 2>&1; then break; fi
  sleep 5
done
curl -fsS "https://$ATLAS_HOST/readyz" && echo || { echo "Not ready yet. Logs: sudo ${COMPOSE[*]} logs --tail 50"; exit 1; }
curl -fsS "https://$ATLAS_HOST/v1/info" && echo

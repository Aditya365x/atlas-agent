#!/usr/bin/env bash
# One-command deploy of Atlas to Oracle Cloud's Always Free tier ($0/month). Two profiles:
#
#   full  (default)  one Ampere A1 arm64 VM (2 OCPU / 12 GB) runs everything: Postgres + pgvector, Redis, API,
#                    arq worker, code sandbox and the Next.js UI, behind Caddy on https://<ip>.sslip.io.
#   micro            one AMD micro VM (1 GB, the free shape that is rarely out of capacity) runs only the API +
#                    code sandbox behind Caddy. The database is Neon (NEON_DATABASE_URL) and the UI is on Vercel
#                    (WEB_ORIGIN). Images are built on this machine and uploaded; the tiny VM never builds.
#
#   ./deploy/oracle.sh                                    # full: create everything or ship new code
#   PROFILE=micro ./deploy/oracle.sh --vm-only            # micro: create the network + VM only
#   PROFILE=micro ./deploy/oracle.sh                      # micro: build, upload and start (needs NEON_DATABASE_URL)
#   SKIP_IMAGES=1 PROFILE=micro ./deploy/oracle.sh        # micro: settings-only change (e.g. WEB_ORIGIN), ~1 min
#   MODEL_MAIN=openrouter/openai/gpt-5-mini ./deploy/oracle.sh   # switch model (validated first)
#   ./deploy/oracle.sh --ssh | --destroy                  # shell on the VM / delete this profile's VM
#
# Needs: the OCI CLI configured (~/.oci/config), ssh, tar, curl, python (+ docker for micro). Works from Git Bash.
# Secrets (OpenRouter key, database URL) come from the environment or the local .env and are sent over SSH
# stdin, never as command arguments. Generated secrets stay on the VM in /opt/atlas/.env.
main() {
set -euo pipefail
export SUPPRESS_LABEL_WARNING=True PYTHONIOENCODING=utf-8
cd "$(dirname "$0")/.."

PROFILE=${PROFILE:-full}
case "$PROFILE" in
  full)  NAME=${NAME:-atlas};     SHAPE=VM.Standard.A1.Flex;   STATE=deploy/.oracle-state ;;
  micro) NAME=${NAME:-atlas-api}; SHAPE=VM.Standard.E2.1.Micro; STATE=deploy/.oracle-micro-state ;;
  *) echo "ERROR: PROFILE must be full or micro"; exit 1 ;;
esac
OCI=${OCI:-oci}
[ -f "$STATE" ] && . "$STATE"  # resource ids, git-ignored
TENANCY=$(sed -n 's/^tenancy *= *//p' "$HOME/.oci/config" | head -1 | tr -d '\r')
COMPARTMENT=${COMPARTMENT:-$TENANCY}
NET=${NET:-atlas}  # VCN / gateway / subnet names, shared by both profiles
OCPUS=${OCPUS:-2}
MEMORY_GB=${MEMORY_GB:-12}
BOOT_GB=${BOOT_GB:-50}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/atlas_oci}
CAPACITY_RETRIES=${CAPACITY_RETRIES:-20}  # free capacity is often exhausted; retry every 90 s
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o ServerAliveInterval=30)
MICRO_COMPOSE=deploy/oracle/docker-compose.micro.yml

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
q() { "$OCI" "$@" --raw-output 2>/dev/null | tr -d '\r'; }
dotenv() { [ -f .env ] && sed -n "s/^ *$1 *= *//p" .env | tail -1 | tr -d '\r"'"'" || true; }
save() {
  cat > "$STATE" <<EOF
VCN_ID=${VCN_ID:-}
SUBNET_ID=${SUBNET_ID:-}
IGW_ID=${IGW_ID:-}
INSTANCE_ID=${INSTANCE_ID:-}
PUBLIC_IP=${PUBLIC_IP:-}
ATLAS_HOST=${ATLAS_HOST:-}
EOF
}

case "${1:-}" in
  --ssh)
    exec ssh "${SSH_OPTS[@]}" "ubuntu@${PUBLIC_IP:?run ./deploy/oracle.sh first}" ;;
  --destroy)  # deletes this profile's VM; the shared network is kept (delete it in the console if unused)
    step "Deleting VM $NAME"
    [ -n "${INSTANCE_ID:-}" ] && "$OCI" compute instance terminate --instance-id "$INSTANCE_ID" --preserve-boot-volume false --force --wait-for-state TERMINATED >/dev/null
    rm -f "$STATE"
    echo "Deleted."
    exit 0 ;;
esac
VM_ONLY=false; [ "${1:-}" = "--vm-only" ] && VM_ONLY=true

step "Model, key and settings"
KEY=${OPENROUTER_API_KEY:-$(dotenv OPENROUTER_API_KEY)}
if [ -z "$KEY" ] && [ -z "${INSTANCE_ID:-}" ] && [ -t 0 ]; then
  read -r -s -p "OpenRouter API key (input hidden; blank = offline demo model): " KEY; echo
fi
KEY=$(printf '%s' "$KEY" | sed 's/\x1b\[[0-9;]*[~A-Za-z]//g' | tr -d '[:cntrl:][:space:]"'"'")
if [ -n "$KEY" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $KEY" https://openrouter.ai/api/v1/key)
  [ "$code" = "200" ] || { echo "ERROR: OpenRouter rejected the key (HTTP $code)."; exit 1; }
  echo "OpenRouter key verified."
fi
for m in ${MODEL_MAIN:-} ${MODEL_PLANNER:-}; do  # Atlas needs a chat model that supports tool calling
  case "$m" in
    openrouter/*) ;;
    */*/*|gemini/*|openai/*|anthropic/*) continue ;;
    *) echo "ERROR: '$m' needs a provider prefix, e.g. openrouter/$m"; exit 1 ;;
  esac
  curl -fsS https://openrouter.ai/api/v1/models | python -c "
import json, sys
want = sys.argv[1].removeprefix('openrouter/')
models = {m['id']: m for m in json.load(sys.stdin)['data']}
if want not in models:
    sys.exit(f'ERROR: unknown OpenRouter model {want}')
if 'tools' not in (models[want].get('supported_parameters') or []):
    sys.exit(f'ERROR: {want} does not support tool calling, which Atlas needs (classifier models like Llama Guard cannot run an agent).')
print(f'Model OK: {want}')
" "$m"
done
GOOGLE_CLIENT_ID=${GOOGLE_CLIENT_ID:-$(dotenv GOOGLE_CLIENT_ID)}
PASSWORD_LOGIN=${PASSWORD_LOGIN:-$(dotenv PASSWORD_LOGIN)}
case "$PASSWORD_LOGIN" in ""|true|false) ;; *) echo "ERROR: PASSWORD_LOGIN must be true or false"; exit 1 ;; esac
case "$GOOGLE_CLIENT_ID" in *[!A-Za-z0-9.-]*) echo "ERROR: GOOGLE_CLIENT_ID looks malformed"; exit 1 ;; esac
DB_URL="" WEB_ORIGIN=${WEB_ORIGIN:-$(dotenv WEB_ORIGIN)}
if [ "$PROFILE" = micro ] && [ "$VM_ONLY" = false ]; then
  DB_URL=${NEON_DATABASE_URL:-$(dotenv NEON_DATABASE_URL)}
  case "$DB_URL" in *-pooler.*)  # Neon's pooled host (PgBouncer); the API keeps its own pool, so use the direct host
    DB_URL=${DB_URL/-pooler./.}; echo "Using Neon's direct endpoint (removed -pooler from the host)." ;;
  esac
  case "$DB_URL" in
    postgres://*|postgresql://*) echo "Database: ${DB_URL%%:*}://…@${DB_URL#*@}" | sed 's/?.*//' ;;
    *) echo "ERROR: set NEON_DATABASE_URL in .env (Neon > Connect > direct connection string, postgresql://...)"; exit 1 ;;
  esac
  case "$WEB_ORIGIN" in
    "") echo "Note: WEB_ORIGIN (the Vercel URL, e.g. https://atlas-agent.vercel.app) is not set yet; browsers will be refused by CORS until it is." ;;
    https://*) case "${WEB_ORIGIN#https://}" in *[!A-Za-z0-9.:-]*) echo "ERROR: WEB_ORIGIN must be just an origin like https://name.vercel.app"; exit 1 ;; esac ;;
    *) echo "ERROR: WEB_ORIGIN must start with https://"; exit 1 ;;
  esac
  command -v docker >/dev/null && docker info >/dev/null 2>&1 || { echo "ERROR: micro images are built locally: start Docker first"; exit 1; }
fi

if [ -z "${INSTANCE_ID:-}" ] || [ "$(q compute instance get --instance-id "$INSTANCE_ID" --query 'data."lifecycle-state"')" != "RUNNING" ]; then
  step "Network (own VCN $NET-vcn, nothing else in the tenancy is touched)"
  VCN_ID=$(q network vcn list -c "$COMPARTMENT" --display-name "$NET-vcn" --lifecycle-state AVAILABLE --query 'data[0].id')
  if [ -z "$VCN_ID" ] || [ "$VCN_ID" = "null" ]; then
    VCN_ID=$(q network vcn create -c "$COMPARTMENT" --cidr-block 10.42.0.0/16 --display-name "$NET-vcn" --dns-label "$NET" --wait-for-state AVAILABLE --query data.id)
  fi
  IGW_ID=$(q network internet-gateway list -c "$COMPARTMENT" --vcn-id "$VCN_ID" --query 'data[0].id')
  if [ -z "$IGW_ID" ] || [ "$IGW_ID" = "null" ]; then
    IGW_ID=$(q network internet-gateway create -c "$COMPARTMENT" --vcn-id "$VCN_ID" --is-enabled true --display-name "$NET-igw" --wait-for-state AVAILABLE --query data.id)
  fi
  RT=$(q network vcn get --vcn-id "$VCN_ID" --query 'data."default-route-table-id"')
  "$OCI" network route-table update --rt-id "$RT" --force \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" >/dev/null
  SL=$(q network vcn get --vcn-id "$VCN_ID" --query 'data."default-security-list-id"')
  tcp() { printf '{"source":"0.0.0.0/0","protocol":"6","tcpOptions":{"destinationPortRange":{"min":%s,"max":%s}}}' "$1" "$1"; }
  "$OCI" network security-list update --security-list-id "$SL" --force \
    --ingress-security-rules "[$(tcp 22),$(tcp 80),$(tcp 443),{\"source\":\"0.0.0.0/0\",\"protocol\":\"17\",\"udpOptions\":{\"destinationPortRange\":{\"min\":443,\"max\":443}}},{\"source\":\"0.0.0.0/0\",\"protocol\":\"1\",\"icmpOptions\":{\"type\":3,\"code\":4}}]" \
    --egress-security-rules '[{"destination":"0.0.0.0/0","protocol":"all"}]' >/dev/null
  SUBNET_ID=$(q network subnet list -c "$COMPARTMENT" --vcn-id "$VCN_ID" --display-name "$NET-public" --query 'data[0].id')
  if [ -z "$SUBNET_ID" ] || [ "$SUBNET_ID" = "null" ]; then
    SUBNET_ID=$(q network subnet create -c "$COMPARTMENT" --vcn-id "$VCN_ID" --cidr-block 10.42.0.0/24 --display-name "$NET-public" --dns-label pub --wait-for-state AVAILABLE --query data.id)
  fi
  save

  [ -f "$SSH_KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "atlas-oci" -f "$SSH_KEY"
  AD=$(q iam availability-domain list -c "$COMPARTMENT" --query 'data[0].name')
  if [ "$PROFILE" = micro ]; then
    step "VM $NAME (AMD micro: 1/8 OCPU burstable, 1 GB, Ubuntu 24.04 x86_64, Always Free)"
    IMAGE=$(q compute image list -c "$COMPARTMENT" --operating-system "Canonical Ubuntu" --operating-system-version 24.04 \
      --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --all --query "data[?!contains(\"display-name\",'aarch64')] | [0].id")
    SHAPE_ARGS=(--shape "$SHAPE")
  else
    step "VM $NAME ($OCPUS OCPU / $MEMORY_GB GB Ampere A1, Ubuntu 24.04 arm64, Always Free)"
    IMAGE=$(q compute image list -c "$COMPARTMENT" --operating-system "Canonical Ubuntu" --operating-system-version 24.04 \
      --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --limit 1 --query 'data[0].id')
    SHAPE_ARGS=(--shape "$SHAPE" --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEMORY_GB}")
  fi
  INSTANCE_ID=$(q compute instance list -c "$COMPARTMENT" --display-name "$NAME" --query "data[?\"lifecycle-state\"!='TERMINATED' && \"lifecycle-state\"!='TERMINATING'] | [0].id")
  if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "null" ]; then
    INSTANCE_ID=""
    for attempt in $(seq 1 "$CAPACITY_RETRIES"); do
      if out=$("$OCI" compute instance launch -c "$COMPARTMENT" --availability-domain "$AD" --display-name "$NAME" \
          "${SHAPE_ARGS[@]}" --image-id "$IMAGE" --boot-volume-size-in-gbs "$BOOT_GB" --subnet-id "$SUBNET_ID" \
          --assign-public-ip true --ssh-authorized-keys-file "$SSH_KEY.pub" --wait-for-state RUNNING \
          --query data.id --raw-output 2>&1); then
        INSTANCE_ID=$(printf '%s' "$out" | grep -o 'ocid1\.instance[^" ]*' | tail -1)
        break
      fi
      if printf '%s' "$out" | grep -qiE "capacity|TooManyRequests|\"status\": 429"; then
        # capacity shortages show up as "Out of host capacity" or as 429 throttling of launch_instance
        echo "  attempt $attempt/$CAPACITY_RETRIES: no free capacity right now ($(printf '%s' "$out" | grep -oE 'Out of host capacity|TooManyRequests' | head -1)), retrying in 90s"
        sleep 90
      else
        echo "$out" | tail -20; exit 1
      fi
    done
    [ -n "$INSTANCE_ID" ] || { echo "ERROR: no capacity after $CAPACITY_RETRIES tries. Run again later (state is kept)."; exit 1; }
  fi
  PUBLIC_IP=$(q compute instance list-vnics --instance-id "$INSTANCE_ID" --query 'data[0]."public-ip"')
  ATLAS_HOST=${ATLAS_HOST:-$(printf '%s' "$PUBLIC_IP" | tr . -).sslip.io}
  save
fi
echo "VM: $PUBLIC_IP  host: $ATLAS_HOST"

step "Waiting for SSH"
for _ in $(seq 1 40); do ssh "${SSH_OPTS[@]}" -o BatchMode=yes "ubuntu@$PUBLIC_IP" true 2>/dev/null && break; sleep 6; done
if [ "$VM_ONLY" = true ]; then
  printf '\nVM ready: %s (%s). Run again without --vm-only to install Atlas.\n' "$PUBLIC_IP" "$ATLAS_HOST"
  exit 0
fi

step "Ship code"
TMP=$(mktemp -d)
git ls-files -co --exclude-standard -z | tar --null -T - -czf "$TMP/atlas.tgz"
scp "${SSH_OPTS[@]}" -q "$TMP/atlas.tgz" "ubuntu@$PUBLIC_IP:/tmp/atlas.tgz"
ssh "${SSH_OPTS[@]}" "ubuntu@$PUBLIC_IP" 'set -e
  sudo rm -rf /opt/atlas.new && sudo mkdir -p /opt/atlas.new && sudo tar -xzf /tmp/atlas.tgz -C /opt/atlas.new && rm -f /tmp/atlas.tgz
  sudo find /opt/atlas.new -name "*.sh" -exec sed -i "s/\r$//" {} +
  [ -f /opt/atlas/.env ] && sudo cp -p /opt/atlas/.env /opt/atlas.new/.env || true
  sudo rm -rf /opt/atlas && sudo mv /opt/atlas.new /opt/atlas'
{
  [ -n "$KEY" ] && printf 'OPENROUTER_API_KEY=%s\n' "$KEY"
  [ -n "$DB_URL" ] && printf 'DATABASE_URL=%s\n' "$DB_URL"
  true
} | ssh "${SSH_OPTS[@]}" "ubuntu@$PUBLIC_IP" 'sudo install -m 600 /dev/stdin /opt/atlas/deploy/oracle/.secrets'

if [ "$PROFILE" = micro ] && [ -n "${SKIP_IMAGES:-}" ]; then
  echo "SKIP_IMAGES: keeping the images already on the VM (settings-only change)"
elif [ "$PROFILE" = micro ]; then
  step "Build images here (x86_64) and upload them (the 1 GB VM never builds)"
  docker compose -f "$MICRO_COMPOSE" build 2>&1 | grep -vE "variable is not set|^#" | tail -5 || true
  docker save atlas-micro-api:latest atlas-micro-sandbox:latest | gzip -1 > "$TMP/images.tgz"
  echo "  uploading $(du -h "$TMP/images.tgz" | cut -f1) of images"
  ssh "${SSH_OPTS[@]}" "ubuntu@$PUBLIC_IP" 'command -v docker >/dev/null || curl -fsSL https://get.docker.com | sudo sh >/dev/null'
  scp "${SSH_OPTS[@]}" -q "$TMP/images.tgz" "ubuntu@$PUBLIC_IP:/tmp/images.tgz"
  ssh "${SSH_OPTS[@]}" "ubuntu@$PUBLIC_IP" 'gunzip -c /tmp/images.tgz | sudo docker load && rm -f /tmp/images.tgz'
fi
rm -rf "$TMP"

step "Install and start on the VM"
CORS=""; [ -n "$WEB_ORIGIN" ] && CORS="[\"$WEB_ORIGIN\"]"
[ -n "$GOOGLE_CLIENT_ID" ] && echo "Google sign-in: add ${WEB_ORIGIN:-https://$ATLAS_HOST} to the client's Authorized JavaScript origins"
ssh "${SSH_OPTS[@]}" "ubuntu@$PUBLIC_IP" \
  "sudo PROFILE='$PROFILE' ATLAS_HOST='$ATLAS_HOST' MODEL_MAIN='${MODEL_MAIN:-}' MODEL_PLANNER='${MODEL_PLANNER:-}' GOOGLE_CLIENT_ID='$GOOGLE_CLIENT_ID' PASSWORD_LOGIN='$PASSWORD_LOGIN' CORS_ORIGINS='$CORS' bash /opt/atlas/deploy/oracle/setup.sh"

if [ "$PROFILE" = micro ]; then
  printf '\nAtlas API is live\n  API: https://%s/docs\n  MCP: https://%s/mcp\n  UI:  set NEXT_PUBLIC_API_URL=https://%s on Vercel (root directory: frontend)\n' "$ATLAS_HOST" "$ATLAS_HOST" "$ATLAS_HOST"
else
  printf '\nAtlas is live\n  App: https://%s\n  API: https://%s/docs\n  MCP: https://%s/mcp\n  SSH: ./deploy/oracle.sh --ssh\n' "$ATLAS_HOST" "$ATLAS_HOST" "$ATLAS_HOST"
fi
}
main "$@"

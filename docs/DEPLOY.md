# Deploying Atlas

Atlas needs four things in production: the API, at least one worker, Postgres with pgvector, and Redis. The frontend is a static-friendly Next.js app that can live anywhere.

Before any deploy:

- Set a long random `JWT_SECRET` (`python -c "import secrets;print(secrets.token_urlsafe(48))"`). The API refuses to start in `ENVIRONMENT=prod` with the default.
- Set `CORS_ORIGINS` to your frontend URL, e.g. `["https://atlas.example.com"]`.
- Set at least one model key and `MODEL_MAIN`. Gemini's free tier is enough to demo.
- Build the frontend with `NEXT_PUBLIC_API_URL` pointing at the public API URL.
- Optional, Sign in with Google: in Google Cloud Console create an OAuth client ID of type *Web application*, add the UI's URL under *Authorized JavaScript origins*, and set `GOOGLE_CLIENT_ID`. No frontend rebuild is needed; the UI reads it from `/v1/info`.

## Option F: free, on Oracle Cloud's Always Free tier (what the live demo uses)

```bash
pip install oci-cli && oci setup config      # once: API key for your Oracle account
./deploy/oracle.sh                           # creates the network + VM, ships the code, starts the stack (~20 min first time)
./deploy/oracle.sh                           # later: ship new code (keeps secrets, model and data)
MODEL_MAIN=openrouter/openai/gpt-5-mini ./deploy/oracle.sh   # switch model (checked for tool support first)
./deploy/oracle.sh --ssh                     # shell on the VM;  --destroy deletes the VM and network
```

One Ampere A1 VM (arm64, Ubuntu 24.04; 2 OCPU / 12 GB by default, set `OCPUS`/`MEMORY_GB` if your free allowance is larger) runs the full `docker compose` stack: Postgres + pgvector, Redis, the API, an arq worker, the network-isolated code sandbox and the Next.js app. [deploy/oracle/docker-compose.oracle.yml](../deploy/oracle/docker-compose.oracle.yml) puts Caddy in front, which gets a TLS certificate automatically and serves the UI and the API from one origin, `https://<public-ip>.sslip.io` (set `ATLAS_HOST` to use your own domain). The script creates its own VCN with ports 22/80/443 open, opens the same ports in the VM's firewall, reads the OpenRouter key from `OPENROUTER_API_KEY` or the local `.env`, and sends it over SSH stdin. Generated secrets stay in `/opt/atlas/.env` on the VM. Free A1 capacity is often exhausted; the script retries the launch every minute (`CAPACITY_RETRIES`).

Compared with the Azure setup, the code sandbox here is the hardened container (no network, read-only, no capabilities) rather than a subprocess inside the worker, and Redis persists to disk. It is one VM, so there is no redundancy.

## Option 0: one command on Azure Container Apps

```bash
az login
GEMINI_API_KEY=... ./deploy/azure.sh          # optional: TAVILY_API_KEY, EMBEDDING_MODEL, LOCATION, MODEL_MAIN
```

Creates a resource group `atlas-rg` with a Basic container registry, Postgres Flexible Server B1ms (pgvector allow-listed), a Container Apps environment, `atlas-api` (API + arq worker + Redis as three containers on one replica, sharing localhost) and `atlas-web`. Images are built in the cloud with `az acr build`. Generated secrets (`JWT_SECRET`, Postgres password) live in the git-ignored `deploy/.azure-state` and as Container Apps secrets. Re-run the script to ship new code; without a key it deploys the offline model and keeps whatever key is already stored. Tear down with `az group delete -n atlas-rg`.

Redis as a sidecar keeps the demo cheap but is not durable across replica restarts (in-flight runs are marked failed by stale-run recovery). For real traffic, swap it for Azure Cache for Redis and scale `atlas-api` and the worker separately.

## Option A: Render (blueprint included)

[`render.yaml`](../render.yaml) defines the API, worker, frontend, Postgres and Redis.

1. Push the repo to GitHub.
2. In Render: New, Blueprint, pick the repo.
3. Fill the secret env vars it asks for (`GEMINI_API_KEY`, optional `TAVILY_API_KEY`).
4. After the first deploy, set `NEXT_PUBLIC_API_URL` on `atlas-web` to the API's URL and `CORS_ORIGINS` on `atlas-api` to the web URL, then redeploy both.

Render's managed Postgres supports the `vector` extension, which Atlas enables on startup, and Atlas converts Render's `postgres://` URL to the async driver itself. The blueprint runs code with `SANDBOX_BACKEND=local` (an rlimited subprocess inside the worker container). For a public deployment switch to `SANDBOX_BACKEND=e2b` and set `E2B_API_KEY`, so user code never runs next to your secrets.

## Option B: Azure Container Apps

```bash
RG=atlas-rg; LOC=centralindia; ACR=atlasacr$RANDOM; ENV=atlas-env
az group create -n $RG -l $LOC
az acr create -g $RG -n $ACR --sku Basic --admin-enabled true
az acr build -r $ACR -t atlas-api:1 ./backend
az acr build -r $ACR -t atlas-sandbox:1 -f sandbox/Dockerfile .
az containerapp env create -g $RG -n $ENV -l $LOC

# Postgres Flexible Server (enable the extension once): az postgres flexible-server parameter set ... --name azure.extensions --value VECTOR
# Azure Cache for Redis, or a Redis container app with internal ingress

az containerapp create -g $RG -n atlas-sandbox --environment $ENV --image $ACR.azurecr.io/atlas-sandbox:1 \
  --ingress internal --target-port 8080 --env-vars SANDBOX_TOKEN=secretref:sandbox-token
az containerapp create -g $RG -n atlas-api --environment $ENV --image $ACR.azurecr.io/atlas-api:1 \
  --ingress external --target-port 8000 --min-replicas 1 \
  --env-vars ENVIRONMENT=prod QUEUE_BACKEND=arq SANDBOX_BACKEND=http SANDBOX_URL=http://atlas-sandbox \
             DATABASE_URL=secretref:db-url REDIS_URL=secretref:redis-url JWT_SECRET=secretref:jwt GEMINI_API_KEY=secretref:gemini
az containerapp create -g $RG -n atlas-worker --environment $ENV --image $ACR.azurecr.io/atlas-api:1 \
  --command arq --args app.worker.WorkerSettings --min-replicas 1 --env-vars (same as api)
```

Scale workers on queue depth with a KEDA Redis scaler if traffic grows.

## Frontend on Vercel

Import the repo, set the root directory to `frontend`, add `NEXT_PUBLIC_API_URL`, deploy. Add the Vercel URL to the API's `CORS_ORIGINS`.

## After deploying

- `GET /readyz` should return `{"status":"ready","redis":true,"database":true}`.
- Point Prometheus (or Grafana Cloud's agent) at `/metrics`. Useful panels: `atlas_run_seconds` p95, `atlas_time_to_first_token_seconds`, `rate(atlas_llm_cost_usd_total[1h])`, `atlas_tool_calls_total{status!="ok"}`, `atlas_guard_flags_total`.
- Set `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY` and `LANGFUSE_HOST` for per-call traces.
- Run the live eval suite against the deployment: `python evals/run_evals.py --api https://your-api --judge-model gemini/gemini-2.5-flash`.

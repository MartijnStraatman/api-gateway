# API Gateway — Apache APISIX Demo

A minimal Docker Compose setup that demonstrates [Apache APISIX](https://apisix.apache.org/) as an API gateway, featuring two backends with different client-facing and backend authentication methods.

## Services

| Service    | Image                                | Purpose                    | Port(s)         |
|------------|--------------------------------------|----------------------------|-----------------|
| apisix     | apache/apisix:3.16.0-debian          | Gateway / proxy            | 9080 (HTTP), 9443 (HTTPS), 9180 (Admin API), 9091 (Prometheus) |
| dashboard  | apache/apisix-dashboard:3.0.0-centos | Web UI                     | 9000            |
| etcd       | gcr.io/etcd-development/etcd:v3.5.7  | Config store               | 2379 (internal) |
| httpbin    | kennethreitz/httpbin                 | Backend A — HTTP toolkit   | 80 (internal)   |
| whoami     | traefik/whoami                       | Backend B — request mirror | 80 (internal)   |
| keycloak   | quay.io/keycloak/keycloak:24.0.3     | Identity provider (OIDC)   | 8080 (admin/admin) |
| prometheus | prom/prometheus:v2.53.0              | Metrics collection         | 9090 (internal) |
| grafana    | grafana/grafana:11.1.0               | Metrics dashboard          | 3000 (admin/admin) |

## Prerequisites

- Docker ≥ 24
- Docker Compose v2 (`docker compose` command)
- Add the local domain to `/etc/hosts`:

```
127.0.0.1   api.demo.local
```

All demo curl commands use `http://api.demo.local:9080`. APISIX responds to any hostname on port 9080 — this is purely a DNS convenience so the URL looks like a real API endpoint.

## Start

```bash
docker compose up -d
```

Wait ~10 seconds for APISIX to connect to etcd:

```bash
docker compose logs -f apisix
# Ready when you see: "apisix worker process running"
```

## Routing and auth demo

Four routes demonstrate independent client-facing and backend authentication:

| Route | Backend | Client auth | Notes |
|-------|---------|-------------|-------|
| `/httpbin/*` | httpbin | `key-auth` (apikey header) | Injects `X-Internal-Token` to backend |
| `/whoami` | whoami | `basic-auth` | Replaces `Authorization` with Bearer token |
| `/api/v1/vm/*` | httpbin | `openid-connect` (Keycloak JWT) | Strips `/api/v1/vm` prefix before forward |
| `/api/v1/k8s/*` | whoami | `openid-connect` (Keycloak JWT) | Strips `/api/v1/k8s` prefix before forward |

APISIX validates the client credential, then **strips it** and **injects the backend token** before forwarding — the backend never sees the client's key or password.

```
Client                     APISIX                          Backend
  │                           │                               │
  ├─ apikey: alice-secret ───▶│  ✓ validates key-auth         │
  │                           ├─ X-Internal-Token: httpbin-…─▶│
  │                           │  (apikey header removed)      │
  ◀─ 200 ────────────────────│◀──────────────────────────────│
```

### Test route 1 — httpbin, key-auth

```bash
# Authorised — note: no apikey in forwarded headers, X-Internal-Token is present
curl http://api.demo.local:9080/httpbin/get -H 'apikey: alice-secret'

# No key → 401
curl http://api.demo.local:9080/httpbin/get
```

### Test route 2 — whoami, basic-auth

```bash
# Authorised — Authorization header is replaced with Bearer token for backend
curl http://api.demo.local:9080/whoami -u bob:bob-secret

# No credentials → 401
curl http://api.demo.local:9080/whoami
```

### Test route 3 — VM API (/api/v1/vm/*) — Keycloak OIDC

```bash
# 1. Get a JWT from Keycloak
TOKEN=$(curl -s -X POST http://localhost:8080/realms/demo/protocol/openid-connect/token \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "client_id=apisix&client_secret=apisix-secret&username=alice&password=alice-password&grant_type=password" \
  | jq -r .access_token)

# 2. Call the API — prefix stripped: /api/v1/vm/get → /get on httpbin
curl http://api.demo.local:9080/api/v1/vm/get -H "Authorization: Bearer $TOKEN"

# No token → 401
curl http://api.demo.local:9080/api/v1/vm/get
```

### Test route 4 — Kubernetes API (/api/v1/k8s/*) — Keycloak OIDC

```bash
# 1. Get a JWT from Keycloak
TOKEN=$(curl -s -X POST http://localhost:8080/realms/demo/protocol/openid-connect/token \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "client_id=apisix&client_secret=apisix-secret&username=bob&password=bob-password&grant_type=password" \
  | jq -r .access_token)

# 2. Call the API — prefix stripped: /api/v1/k8s/ → / on whoami
curl http://api.demo.local:9080/api/v1/k8s/ -H "Authorization: Bearer $TOKEN"

# No token → 401
curl http://api.demo.local:9080/api/v1/k8s/
```

Routes 1 and 2 inject `X-Consumer-Username` so the backend knows who called without receiving the raw credential. Routes 3 and 4 use Keycloak JWTs — APISIX validates the token signature locally via Keycloak's JWKS and forwards the request if valid.

## Configure routes

Run these commands once after `docker compose up -d` (or after `docker compose down -v`).

> Routes take effect immediately — no restart needed.

```bash
ADMIN="http://localhost:9180/apisix/admin"
KEY="X-API-KEY: edd1c9f034335f136f87ad84b625c8f1"

# Upstreams
curl -sX PUT $ADMIN/upstreams/1 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{"type":"roundrobin","nodes":{"httpbin:80":1}}'

curl -sX PUT $ADMIN/upstreams/2 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{"type":"roundrobin","nodes":{"whoami:80":1}}'

# Route 1: /httpbin/* → httpbin, key-auth
# proxy-rewrite: strip /httpbin prefix, remove apikey header, inject backend token
curl -sX PUT $ADMIN/routes/1 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/httpbin/*",
    "upstream_id": "1",
    "plugins": {
      "key-auth": {},
      "proxy-rewrite": {
        "regex_uri": ["^/httpbin/(.*)", "/$1"],
        "headers": {
          "set":    {"X-Internal-Token": "httpbin-backend-secret"},
          "remove": ["apikey"]
        }
      }
    }
  }'

# Route 2: /whoami → whoami, basic-auth
# proxy-rewrite: replace client Authorization with backend Bearer token
curl -sX PUT $ADMIN/routes/2 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/whoami",
    "upstream_id": "2",
    "plugins": {
      "basic-auth": {},
      "proxy-rewrite": {
        "headers": {
          "set": {
            "Authorization":    "Bearer whoami-service-token",
            "X-Internal-Token": "whoami-backend-secret"
          }
        }
      }
    }
  }'

# Consumer: alice (key-auth)
curl -sX PUT $ADMIN/consumers/alice -H "$KEY" -H 'Content-Type: application/json' \
  -d '{"username":"alice","plugins":{"key-auth":{"key":"alice-secret"}}}'

# Consumer: bob (basic-auth)
curl -sX PUT $ADMIN/consumers/bob -H "$KEY" -H 'Content-Type: application/json' \
  -d '{"username":"bob","plugins":{"basic-auth":{"username":"bob","password":"bob-secret"}}}'

# Route 3: /api/v1/vm/* → httpbin, Keycloak OIDC, strip prefix
curl -sX PUT $ADMIN/routes/3 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/api/v1/vm/*",
    "upstream_id": "1",
    "plugins": {
      "openid-connect": {
        "client_id": "apisix",
        "client_secret": "apisix-secret",
        "discovery": "http://keycloak:8080/realms/demo/.well-known/openid-configuration",
        "bearer_only": true,
        "realm": "demo"
      },
      "proxy-rewrite": {
        "regex_uri": ["^/api/v1/vm/(.*)", "/$1"]
      }
    }
  }'

# Route 4: /api/v1/k8s/* → whoami, Keycloak OIDC, strip prefix
curl -sX PUT $ADMIN/routes/4 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/api/v1/k8s/*",
    "upstream_id": "2",
    "plugins": {
      "openid-connect": {
        "client_id": "apisix",
        "client_secret": "apisix-secret",
        "discovery": "http://keycloak:8080/realms/demo/.well-known/openid-configuration",
        "bearer_only": true,
        "realm": "demo"
      },
      "proxy-rewrite": {
        "regex_uri": ["^/api/v1/k8s/(.*)", "/$1"]
      }
    }
  }'
```

## Dashboard (UI)

Open **http://localhost:9000** and log in with `admin` / `admin`.

The dashboard lets you inspect and edit routes, upstreams, consumers, and plugins without the Admin API. Changes are written directly to etcd and take effect immediately. Credentials live in `dashboard_conf/conf.yaml`.

## Keycloak (identity provider)

Open **http://localhost:8080** and log in with `admin` / `admin`.

The `demo` realm is auto-imported on first startup from `keycloak_conf/realm-demo.json`. It contains:
- Client `apisix` (secret: `apisix-secret`) — used by APISIX to validate tokens
- Users `alice` (`alice-password`) and `bob` (`bob-password`)

Get a token:
```bash
curl -s -X POST http://localhost:8080/realms/demo/protocol/openid-connect/token \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "client_id=apisix&client_secret=apisix-secret&username=alice&password=alice-password&grant_type=password" \
  | jq .access_token
```

> **Note:** Keycloak uses an in-memory database in dev mode — users and realm config are reset on every container restart. Re-importing the realm JSON happens automatically, but any changes made via the UI are lost.

## Grafana (metrics dashboard)

Open **http://localhost:3000** and log in with `admin` / `admin`.

The "Apache APISIX" dashboard is pre-provisioned — no manual import needed. It shows request rates, latency (P90/P95/P99), bandwidth, connection state, and etcd health. Data is persisted in the `grafana_data` Docker volume.

## Prometheus metrics

```bash
curl http://localhost:9091/apisix/prometheus/metrics
```

## Stop

```bash
docker compose down      # keeps etcd volume — routes survive restart
docker compose down -v   # full reset, etcd wiped
```

## Configuration files

| File | Purpose |
|------|---------|
| `apisix_conf/config.yaml` | APISIX static config: admin key, etcd host, Prometheus export |
| `dashboard_conf/conf.yaml` | Dashboard: etcd host, login credentials |
| `keycloak_conf/realm-demo.json` | Keycloak realm auto-imported on startup: realm, client, users |
| `prometheus_conf/prometheus.yml` | Prometheus scrape config (scrapes APISIX metrics every 15s) |
| `grafana_conf/provisioning/` | Grafana datasource + pre-provisioned APISIX dashboard |

**Admin API key** (`deployment.admin.admin_key[].key` in `apisix_conf/config.yaml`) — change this before any non-local deployment.

## Improvement: clean URL via Caddy

Currently the proxy is reachable at `http://api.demo.local:9080` — the port is visible. To serve on port 80 without the number, add a [Caddy](https://caddyserver.com/) reverse proxy to `docker-compose.yml`:

```yaml
  caddy:
    image: caddy:2-alpine
    ports:
      - "80:80"
    volumes:
      - ./caddy/Caddyfile:/etc/caddy/Caddyfile:ro
    networks:
      - apisix
```

`caddy/Caddyfile`:
```
api.demo.local {
    reverse_proxy apisix:9080
}
```

Add `127.0.0.1 api.demo.local` to `/etc/hosts` (already required) and requests to `http://api.demo.local/httpbin/get` will reach APISIX with no port number. Caddy also handles automatic HTTPS if you point a real domain at the host.

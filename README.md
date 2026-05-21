# API Gateway — Apache APISIX Demo

A minimal Docker Compose setup that demonstrates [Apache APISIX](https://apisix.apache.org/) as an API gateway, featuring two backends with different client-facing and backend authentication methods.

## Services

| Service   | Image                                | Purpose                    | Port(s)         |
|-----------|--------------------------------------|----------------------------|-----------------|
| apisix    | apache/apisix:3.16.0-debian          | Gateway / proxy            | 9080 (HTTP), 9443 (HTTPS), 9180 (Admin API), 9091 (Prometheus) |
| dashboard | apache/apisix-dashboard:3.0.0-centos | Web UI                     | 9000            |
| etcd      | gcr.io/etcd-development/etcd:v3.5.7  | Config store               | 2379 (internal) |
| httpbin   | kennethreitz/httpbin                 | Backend A — HTTP toolkit   | 80 (internal)   |
| whoami    | traefik/whoami                       | Backend B — request mirror | 80 (internal)   |

## Prerequisites

- Docker ≥ 24
- Docker Compose v2 (`docker compose` command)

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
| `/api/v1/vm/*` | httpbin | `key-auth` (apikey header) | Strips `/api/v1/vm` prefix before forward |
| `/api/v1/k8s/*` | whoami | `basic-auth` | Strips `/api/v1/k8s` prefix before forward |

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
curl http://localhost:9080/httpbin/get -H 'apikey: alice-secret'

# No key → 401
curl http://localhost:9080/httpbin/get
```

### Test route 2 — whoami, basic-auth

```bash
# Authorised — Authorization header is replaced with Bearer token for backend
curl http://localhost:9080/whoami -u bob:bob-secret

# No credentials → 401
curl http://localhost:9080/whoami
```

### Test route 3 — VM API (/api/v1/vm/*)

```bash
# Prefix stripped: /api/v1/vm/get → /get on httpbin
curl http://localhost:9080/api/v1/vm/get -H 'apikey: alice-secret'

# No key → 401
curl http://localhost:9080/api/v1/vm/get
```

### Test route 4 — Kubernetes API (/api/v1/k8s/*)

```bash
# Prefix stripped: /api/v1/k8s/ → / on whoami
curl http://localhost:9080/api/v1/k8s/ -u bob:bob-secret

# No credentials → 401
curl http://localhost:9080/api/v1/k8s/
```

Both routes return `X-Consumer-Username` (injected by APISIX) so the backend can see *who* called, without receiving the raw credential.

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

# Route 3: /api/v1/vm/* → httpbin, key-auth, strip prefix
curl -sX PUT $ADMIN/routes/3 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/api/v1/vm/*",
    "upstream_id": "1",
    "plugins": {
      "key-auth": {},
      "proxy-rewrite": {
        "regex_uri": ["^/api/v1/vm/(.*)", "/$1"]
      }
    }
  }'

# Route 4: /api/v1/k8s/* → whoami, basic-auth, strip prefix
curl -sX PUT $ADMIN/routes/4 -H "$KEY" -H 'Content-Type: application/json' \
  -d '{
    "uri": "/api/v1/k8s/*",
    "upstream_id": "2",
    "plugins": {
      "basic-auth": {},
      "proxy-rewrite": {
        "regex_uri": ["^/api/v1/k8s/(.*)", "/$1"]
      }
    }
  }'
```

## Dashboard (UI)

Open **http://localhost:9000** and log in with `admin` / `admin`.

The dashboard lets you inspect and edit routes, upstreams, consumers, and plugins without the Admin API. Changes are written directly to etcd and take effect immediately. Credentials live in `dashboard_conf/conf.yaml`.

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

**Admin API key** (`deployment.admin.admin_key[].key` in `apisix_conf/config.yaml`) — change this before any non-local deployment.

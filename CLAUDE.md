# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

A demo of [Apache APISIX](https://apisix.apache.org/) as an API gateway, run via Docker Compose. The repo contains no application source code — all gateway behaviour is configured at runtime through the APISIX Admin API.

## Stack

| Component | Image | Role |
|-----------|-------|------|
| Apache APISIX 3.16 | apache/apisix:3.16.0-debian | Gateway / proxy |
| APISIX Dashboard 3.0 | apache/apisix-dashboard:3.0.0-centos | Web UI — http://localhost:9000 (admin/admin) |
| etcd 3.5 | gcr.io/etcd-development/etcd:v3.5.7 | Config store (APISIX reads/writes all routes, upstreams, plugins here) |
| httpbin | kennethreitz/httpbin | Backend A — full HTTP testing toolkit |
| whoami | traefik/whoami | Backend B — lightweight request mirror |
| Keycloak 24 | quay.io/keycloak/keycloak:24.0.3 | Identity provider — OIDC token issuer — http://localhost:8080 (admin/admin) |
| Prometheus 2.53 | prom/prometheus:v2.53.0 | Metrics collection (scrapes APISIX every 15s) |
| Grafana 11.1 | grafana/grafana:11.1.0 | Metrics dashboard — http://localhost:3000 (admin/admin) |

## Running the stack

```bash
docker compose up -d          # start all services
docker compose logs -f apisix # watch startup; ready when "worker process running"
docker compose down           # stop (keeps etcd volume)
docker compose down -v        # stop + wipe etcd (full reset)
```

## Admin API

All gateway config (routes, upstreams, plugins, consumers) is managed through the APISIX Admin API on port `9180`. The default admin key is `edd1c9f034335f136f87ad84b625c8f1` (see `apisix_conf/config.yaml`).

```bash
# List routes
curl http://localhost:9180/apisix/admin/routes \
  -H 'X-API-KEY: edd1c9f034335f136f87ad84b625c8f1'
```

See `README.md` for the full setup script and test commands.

## Demo routing scenario

| Route | Backend | Auth | Credentials |
|-------|---------|------|-------------|
| `/httpbin/*` | httpbin | `key-auth` (`apikey` header) | alice / `alice-secret` |
| `/whoami` | whoami | `basic-auth` | bob / `bob-secret` |
| `/api/v1/vm/*` | httpbin | `openid-connect` (Keycloak JWT) | alice / `alice-password` via Keycloak |
| `/api/v1/k8s/*` | whoami | `openid-connect` (Keycloak JWT) | bob / `bob-password` via Keycloak |

Run the "Configure routes" block in `README.md` once after a fresh `docker compose up -d` (or after `down -v`).

### Keycloak networking note
Keycloak is configured with `KC_HOSTNAME_URL=http://keycloak:8080` so all issued JWTs carry `iss: http://keycloak:8080/realms/demo`. APISIX resolves `keycloak` via Docker DNS and validates token signatures locally using Keycloak's JWKS. External clients call `http://localhost:8080` to obtain tokens — the issuer in the token is always the Docker-internal URL regardless of which hostname was used to request it.

## Key files

- `docker-compose.yml` — service definitions and port mappings
- `apisix_conf/config.yaml` — APISIX static config (admin key, etcd host, Prometheus export)
- `dashboard_conf/conf.yaml` — Dashboard etcd connection and login credentials
- `keycloak_conf/realm-demo.json` — Keycloak realm imported on startup (realm, client `apisix`, users alice/bob)
- `prometheus_conf/prometheus.yml` — Prometheus scrape config
- `grafana_conf/provisioning/` — Grafana datasource and pre-provisioned APISIX dashboard

## Ports

| Port | Service |
|------|---------|
| 9080 | APISIX HTTP proxy (client traffic) |
| 9443 | APISIX HTTPS proxy |
| 9180 | APISIX Admin API |
| 9091 | Prometheus metrics export |
| 9000 | APISIX Dashboard (UI) |
| 8080 | Keycloak (identity provider) |
| 3000 | Grafana (metrics dashboard) |

## Config format (APISIX 3.x)

APISIX 3.x uses a `deployment` top-level section for etcd and admin settings — the older flat `etcd:` key is no longer valid. Structure:

```yaml
deployment:
  role: traditional
  role_traditional:
    config_provider: etcd
  etcd:
    host: [...]
  admin:
    admin_key: [...]
```

## Architecture note

APISIX is stateless — all config lives in etcd. Routes and plugins take effect immediately after an Admin API call with no restart. Changes to `apisix_conf/config.yaml` require a container restart.

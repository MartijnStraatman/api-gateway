#!/usr/bin/env bash
# shellcheck disable=SC2016  # $1/$2 in single-quoted JSON strings are regex captures, not bash vars
set -euo pipefail

# ── colours ────────────────────────────────────────────────────────────────────
BOLD='\033[1m'
DIM='\033[2m'
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
WHITE='\033[0;37m'
RESET='\033[0m'

# ── helpers ────────────────────────────────────────────────────────────────────
header()  { echo; echo -e "${BOLD}${CYAN}━━━  $*  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"; echo; }
step()    { echo -e "${BOLD}${WHITE}▶  $*${RESET}"; }
info()    { echo -e "${DIM}   $*${RESET}"; }
ok()      { echo -e "${GREEN}   ✔  $*${RESET}"; }
fail()    { echo -e "${RED}   ✘  $*${RESET}"; }
cmd()     { echo -e "${YELLOW}   \$  $*${RESET}"; }

explain() {
  echo
  echo -e "  ${BOLD}${WHITE}What happens:${RESET}"
  while IFS= read -r line; do
    echo -e "  ${DIM}${line}${RESET}"
  done <<< "$1"
  echo
}

pause() {
  echo -e "  ${BOLD}${YELLOW}  ↵  Press ENTER to run  ─────────────────────────────${RESET}"
  IFS= read -rs
  echo
}

show_logs() {
  sleep 0.4
  echo -e "${DIM}   ── APISIX access log ─────────────────────────────────────────${RESET}"
  docker compose logs --tail=8 --no-log-prefix apisix 2>/dev/null \
    | grep -E '"(GET|POST|PUT|DELETE|PATCH) ' \
    | tail -2 \
    | while IFS= read -r line; do echo -e "   ${DIM}${line}${RESET}"; done || true
  echo
}

show_response() {
  local label="$1" body="$2" http_code="$3"
  if [[ "$http_code" == 2* ]]; then
    ok "HTTP $http_code — $label"
  else
    fail "HTTP $http_code — $label"
  fi
  echo -e "${DIM}$(echo "$body" | head -6)${RESET}"
}

wait_http() {
  local label="$1"; shift
  step "Waiting for $label …"
  local i=0
  until "$@" > /dev/null 2>&1; do
    sleep 3
    i=$((i+3))
    echo -ne "\r${DIM}   ${i}s elapsed…${RESET}"
  done
  echo
  ok "$label is ready"
}

PROXY="http://api.demo.local:9080"
ADMIN="http://localhost:9180/apisix/admin"
APISIX_KEY="X-API-KEY: edd1c9f034335f136f87ad84b625c8f1"
KC="http://localhost:8080"
KC_REALM="$KC/realms/demo/protocol/openid-connect/token"

# ══════════════════════════════════════════════════════════════════════════════
echo
echo -e "${BOLD}${CYAN}"
echo "  ╔═══════════════════════════════════════════╗"
echo "  ║      Apache APISIX — Full Stack Demo      ║"
echo "  ╚═══════════════════════════════════════════╝"
echo -e "${RESET}"
echo -e "  ${DIM}Routes · Auth · OIDC · Metrics${RESET}"
echo

# ══════════════════════════════════════════════════════════════════════════════
header "0 · Prerequisites"

if ! grep -q "api.demo.local" /etc/hosts 2>/dev/null; then
  fail "api.demo.local not found in /etc/hosts"
  echo
  echo -e "  Add the following line to ${BOLD}/etc/hosts${RESET} and re-run:"
  echo -e "  ${YELLOW}  127.0.0.1   api.demo.local${RESET}"
  echo
  exit 1
fi
ok "api.demo.local → 127.0.0.1  (found in /etc/hosts)"

# ══════════════════════════════════════════════════════════════════════════════
header "1 · Starting the stack"

step "Running: docker compose up -d"
docker compose up -d
ok "All containers started"

wait_http "APISIX Admin API"  curl -sf http://localhost:9180/apisix/admin/routes -H "X-API-KEY: edd1c9f034335f136f87ad84b625c8f1"
wait_http "Keycloak (realm: demo)"  curl -sf "$KC/realms/demo/.well-known/openid-configuration"

# ══════════════════════════════════════════════════════════════════════════════
header "2 · Configuring APISIX"

step "Creating upstreams"
curl -so /dev/null -X PUT $ADMIN/upstreams/1 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
  -d '{"type":"roundrobin","nodes":{"httpbin:80":1}}'
ok "Upstream 1 → httpbin:80"

curl -so /dev/null -X PUT $ADMIN/upstreams/2 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
  -d '{"type":"roundrobin","nodes":{"whoami:80":1}}'
ok "Upstream 2 → whoami:80"

step "Creating consumers"
curl -so /dev/null -X PUT $ADMIN/consumers/alice -H "$APISIX_KEY" -H 'Content-Type: application/json' \
  -d '{"username":"alice","plugins":{"key-auth":{"key":"alice-secret"}}}'
ok "Consumer: alice (key-auth)"

curl -so /dev/null -X PUT $ADMIN/consumers/bob -H "$APISIX_KEY" -H 'Content-Type: application/json' \
  -d '{"username":"bob","plugins":{"basic-auth":{"username":"bob","password":"bob-secret"}}}'
ok "Consumer: bob (basic-auth)"

step "Creating routes"

curl -so /dev/null -X PUT $ADMIN/routes/1 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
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
ok "Route 1 — /httpbin/*  →  httpbin  [key-auth]"

curl -so /dev/null -X PUT $ADMIN/routes/2 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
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
ok "Route 2 — /whoami  →  whoami  [basic-auth]"

curl -so /dev/null -X PUT $ADMIN/routes/3 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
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
      "proxy-rewrite": {"regex_uri": ["^/api/v1/vm/(.*)", "/$1"]}
    }
  }'
ok "Route 3 — /api/v1/vm/*  →  httpbin  [openid-connect]"

curl -so /dev/null -X PUT $ADMIN/routes/4 -H "$APISIX_KEY" -H 'Content-Type: application/json' \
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
      "proxy-rewrite": {"regex_uri": ["^/api/v1/k8s/(.*)", "/$1"]}
    }
  }'
ok "Route 4 — /api/v1/k8s/*  →  whoami  [openid-connect]"

# ══════════════════════════════════════════════════════════════════════════════
echo
echo -e "${BOLD}${GREEN}"
echo "  ╔═══════════════════════════════════════════╗"
echo "  ║        Stack is bootstrapped  ✔           ║"
echo "  ║                                           ║"
echo "  ║   All services running                    ║"
echo "  ║   All routes and consumers configured     ║"
echo "  ╚═══════════════════════════════════════════╝"
echo -e "${RESET}"
echo -e "  ${DIM}The demo will walk through each route and auth method."
echo -e "  Press ENTER before each call to run it.${RESET}"
echo
echo -e "  ${BOLD}${YELLOW}  ↵  Press ENTER to start the demo  ────────────────────${RESET}"
IFS= read -rs
echo

# ══════════════════════════════════════════════════════════════════════════════
header "3 · key-auth  (/httpbin/*)"

# ── call 1: authorised ──────────────────────────────────────────────────────
explain "Alice sends her API key in the 'apikey' header.
APISIX looks up the key in etcd, validates it, then:
  - strips the apikey header so the backend never sees it
  - injects X-Internal-Token as a service-to-service credential
  - forwards the request to httpbin"

cmd "curl $PROXY/httpbin/get -H 'apikey: alice-secret'"
pause
body=$(curl -s  $PROXY/httpbin/get -H 'apikey: alice-secret')
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/httpbin/get -H 'apikey: alice-secret')
show_response "alice's request reached httpbin" "$body" "$code"
echo -e "${DIM}   Injected backend token, client key stripped:${RESET}"
echo "$body" | grep -E '"X-Internal-Token"|"Apikey"' | sed 's/^/   /'
show_logs

# ── call 2: no key ──────────────────────────────────────────────────────────
explain "Same route, no API key in the request.
APISIX rejects immediately — the backend never receives the request."

cmd "curl $PROXY/httpbin/get"
pause
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/httpbin/get)
fail "HTTP $code — blocked at the gateway"
show_logs

# ══════════════════════════════════════════════════════════════════════════════
header "4 · basic-auth  (/whoami)"

# ── call 3: authorised ──────────────────────────────────────────────────────
explain "Bob authenticates with HTTP Basic Auth (username:password).
APISIX validates the credentials, then rewrites the outbound request:
  - replaces the client's Authorization header with a backend Bearer token
  - adds X-Internal-Token for the service layer
The backend sees a service identity, not Bob's password."

cmd "curl $PROXY/whoami -u bob:bob-secret"
pause
body=$(curl -s  $PROXY/whoami -u bob:bob-secret)
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/whoami -u bob:bob-secret)
show_response "bob's request reached whoami" "$body" "$code"
echo -e "${DIM}   Backend receives a service token, not bob's password:${RESET}"
echo "$body" | grep "Authorization" | sed 's/^/   /'
show_logs

# ── call 4: no credentials ──────────────────────────────────────────────────
explain "Same route, no credentials provided.
APISIX returns 401 — whoami is never contacted."

cmd "curl $PROXY/whoami"
pause
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/whoami)
fail "HTTP $code — blocked at the gateway"
show_logs

# ══════════════════════════════════════════════════════════════════════════════
header "5 · OIDC — VM API  (/api/v1/vm/*)"

# ── call 5: fetch token ─────────────────────────────────────────────────────
explain "OIDC is a two-step flow. First the client authenticates directly
with Keycloak and receives a signed JWT. APISIX is not involved in
this step — it's purely between the client and the identity provider."

cmd "curl -X POST $KC_REALM -d 'client_id=apisix&...&username=alice&password=alice-password&grant_type=password'"
pause
TOKEN=$(curl -s -X POST "$KC_REALM" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "client_id=apisix&client_secret=apisix-secret&username=alice&password=alice-password&grant_type=password" \
  | jq -r .access_token)
ok "JWT obtained from Keycloak  ${DIM}(${TOKEN:0:40}…)${RESET}"
_jwt_payload() { python3 -c "import sys,base64,json; p=sys.argv[1].split('.')[1]; p+='='*(-len(p)%4); print(json.dumps(json.loads(base64.urlsafe_b64decode(p))))" "$1" 2>/dev/null; }
_payload=$(_jwt_payload "$TOKEN")
info "Issuer:  $(echo "$_payload" | jq -r .iss 2>/dev/null)"
info "Subject: $(echo "$_payload" | jq -r .preferred_username 2>/dev/null)"
info "Expires: $(echo "$_payload" | jq -r '.exp | todate' 2>/dev/null)"

# ── call 6: authorised ──────────────────────────────────────────────────────
explain "Alice presents the JWT as a Bearer token.
APISIX fetches Keycloak's public keys (JWKS) once and caches them.
It verifies the token signature locally — no round-trip to Keycloak
per request. Valid token → request forwarded to httpbin."

cmd "curl $PROXY/api/v1/vm/get -H 'Authorization: Bearer \$TOKEN'"
pause
body=$(curl -s  $PROXY/api/v1/vm/get -H "Authorization: Bearer $TOKEN")
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/api/v1/vm/get -H "Authorization: Bearer $TOKEN")
show_response "alice's request reached httpbin" "$(echo "$body" | jq '{url,headers:{Host:.headers.Host}}' 2>/dev/null || echo "$body")" "$code"
show_logs

# ── call 7: no token ────────────────────────────────────────────────────────
explain "No Authorization header in the request.
APISIX rejects with 401 before the request reaches the backend."

cmd "curl $PROXY/api/v1/vm/get"
pause
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/api/v1/vm/get)
fail "HTTP $code — no token, blocked at the gateway"
show_logs

# ── call 8: forged token ────────────────────────────────────────────────────
explain "A token with a tampered payload and forged signature.
APISIX verifies the signature against Keycloak's public key — it
doesn't match. The request is rejected without involving Keycloak."

cmd "curl $PROXY/api/v1/vm/get -H 'Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.fake.sig'"
pause
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/api/v1/vm/get -H "Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.fake.sig")
fail "HTTP $code — forged token rejected"
show_logs

# ══════════════════════════════════════════════════════════════════════════════
header "6 · OIDC — Kubernetes API  (/api/v1/k8s/*)"

# ── call 9: fetch token ─────────────────────────────────────────────────────
explain "Bob authenticates with Keycloak using his own credentials.
Each user gets their own token — the gateway can distinguish callers
via the token's 'sub' and 'preferred_username' claims."

cmd "curl -X POST $KC_REALM -d '...&username=bob&password=bob-password&grant_type=password'"
pause
BOB_TOKEN=$(curl -s -X POST "$KC_REALM" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "client_id=apisix&client_secret=apisix-secret&username=bob&password=bob-password&grant_type=password" \
  | jq -r .access_token)
ok "JWT obtained for bob  ${DIM}(${BOB_TOKEN:0:40}…)${RESET}"
_bob_payload=$(_jwt_payload "$BOB_TOKEN")
info "Subject: $(echo "$_bob_payload" | jq -r .preferred_username 2>/dev/null)"
info "Expires: $(echo "$_bob_payload" | jq -r '.exp | todate' 2>/dev/null)"

# ── call 10: authorised ─────────────────────────────────────────────────────
explain "Bob presents his JWT. APISIX validates it with the cached
Keycloak JWKS — same mechanism as the VM route, different user
and a different backend (whoami)."

cmd "curl $PROXY/api/v1/k8s/ -H 'Authorization: Bearer \$BOB_TOKEN'"
pause
body=$(curl -s  $PROXY/api/v1/k8s/ -H "Authorization: Bearer $BOB_TOKEN")
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/api/v1/k8s/ -H "Authorization: Bearer $BOB_TOKEN")
show_response "bob's request reached whoami" "$body" "$code"
show_logs

# ── call 11: no token ───────────────────────────────────────────────────────
explain "No token — same protection on every OIDC-protected route."

cmd "curl $PROXY/api/v1/k8s/"
pause
code=$(curl -so /dev/null -w "%{http_code}" $PROXY/api/v1/k8s/)
fail "HTTP $code — blocked at the gateway"
show_logs

# ══════════════════════════════════════════════════════════════════════════════
header "7 · Stack summary"

echo -e "  ${BOLD}Service endpoints:${RESET}"
echo
echo -e "  ${GREEN}●${RESET} APISIX proxy          ${BOLD}$PROXY${RESET}"
echo -e "  ${GREEN}●${RESET} APISIX Admin API      ${BOLD}http://localhost:9180${RESET}  ${DIM}(key: edd1c9f034335f136f87ad84b625c8f1)${RESET}"
echo -e "  ${GREEN}●${RESET} APISIX Dashboard      ${BOLD}http://localhost:9000${RESET}  ${DIM}(admin / admin)${RESET}"
echo -e "  ${GREEN}●${RESET} Keycloak              ${BOLD}http://localhost:8080${RESET}  ${DIM}(admin / admin)${RESET}"
echo -e "  ${GREEN}●${RESET} Grafana               ${BOLD}http://localhost:3000${RESET}  ${DIM}(admin / admin)${RESET}"
echo -e "  ${GREEN}●${RESET} Prometheus metrics    ${BOLD}http://localhost:9091/apisix/prometheus/metrics${RESET}"
echo
echo -e "  ${BOLD}Routes configured:${RESET}"
echo
echo -e "  ${CYAN}/httpbin/*${RESET}     →  httpbin  ${DIM}[key-auth]         alice / alice-secret${RESET}"
echo -e "  ${CYAN}/whoami${RESET}        →  whoami   ${DIM}[basic-auth]       bob / bob-secret${RESET}"
echo -e "  ${CYAN}/api/v1/vm/*${RESET}   →  httpbin  ${DIM}[openid-connect]   alice / alice-password (Keycloak)${RESET}"
echo -e "  ${CYAN}/api/v1/k8s/*${RESET}  →  whoami   ${DIM}[openid-connect]   bob / bob-password (Keycloak)${RESET}"
echo
echo -e "  ${DIM}Stop:  docker compose down${RESET}"
echo -e "  ${DIM}Reset: docker compose down -v${RESET}"
echo

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/.env" ] && source "$SCRIPT_DIR/.env" 2>/dev/null || true

CONTAINER="n8n-instance"
N8N_DIR="./workflows"
# Path inside the container (mounted via docker-compose volume)
CONTAINER_N8N="/workflows"
BASE_URL="http://localhost:${N8N_PORT:-5678}"
HEALTH_URL="${BASE_URL}/healthz"
MAX_RETRIES=60
RETRY_INTERVAL=2

# Owner credentials (from .env or defaults)
OWNER_EMAIL="${N8N_OWNER_EMAIL:-admin@example.com}"
OWNER_PASSWORD="${N8N_OWNER_PASSWORD:-Changeme123}"
OWNER_FIRST="${N8N_OWNER_FIRST_NAME:-Admin}"
OWNER_LAST="${N8N_OWNER_LAST_NAME:-User}"

# ── Colors ──────────────────────────────────────────────
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }

# ═══════════════════════════════════════════════════════
# Shared functions
# ═══════════════════════════════════════════════════════

wait_for_health() {
  local retries="${1:-$MAX_RETRIES}"
  info "Waiting for n8n to be ready..."
  for i in $(seq 1 "$retries"); do
    if curl -sf "$HEALTH_URL" > /dev/null 2>&1; then
      info "n8n is ready."
      return 0
    fi
    if [ "$i" -eq "$retries" ]; then
      error "n8n did not respond after $((retries * RETRY_INTERVAL))s."
      return 1
    fi
    sleep "$RETRY_INTERVAL"
  done
}

check_container_running() {
  if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
    error "Container '${CONTAINER}' is not running."
    error "Use './manager.sh init' to create a new instance."
    exit 1
  fi
}

register_owner() {
  info "Registering owner user..."
  local setup_ok=false
  for i in $(seq 1 10); do
    local resp
    resp=$(mktemp)
    local http_code
    http_code=$(curl -s -o "$resp" -w "%{http_code}" \
      -X POST "${BASE_URL}/rest/owner/setup" \
      -H "Content-Type: application/json" \
      -d "{
        \"email\": \"${OWNER_EMAIL}\",
        \"password\": \"${OWNER_PASSWORD}\",
        \"firstName\": \"${OWNER_FIRST}\",
        \"lastName\": \"${OWNER_LAST}\"
      }")

    if [ "$http_code" -eq 200 ] || [ "$http_code" -eq 201 ]; then
      info "Owner user created: ${OWNER_EMAIL}"
      setup_ok=true
      rm -f "$resp"
      break
    else
      local body
      body=$(cat "$resp" 2>/dev/null || echo "")
      warn "Attempt $i/10 — HTTP $http_code — $body"
      rm -f "$resp"
      sleep 3
    fi
  done

  if [ "$setup_ok" = false ]; then
    error "Failed to create owner user after 10 attempts."
    exit 1
  fi
}

# Import a JSON file via the n8n CLI inside the container.
# Reads directly from the mounted volume — no docker cp needed.
# Handles both single-object and array JSON files.
# Usage: container_import <workflow|credentials> <container_path>
container_import() {
  local type="$1"         # "workflow" or "credentials"
  local cpath="$2"        # path inside the container, e.g. /workflows/foo.json

  docker exec "$CONTAINER" sh -c "
    first=\$(head -c 1 \"$cpath\")
    if [ \"\$first\" = \"[\" ]; then
      n8n import:$type --input=\"$cpath\"
    else
      { echo '['; cat \"$cpath\"; echo ']'; } > /tmp/_import.json
      n8n import:$type --input=/tmp/_import.json
      rm -f /tmp/_import.json
    fi
  "
}

# Walk n8n/<module>/ folders, import workflow.json + credentials/*.json
# Returns "wf_count:cred_count"
import_all() {
  local wf_count=0
  local cred_count=0

  for module_dir in "$N8N_DIR"/*/; do
    [ -d "$module_dir" ] || continue
    local module
    module=$(basename "$module_dir")
    info "── $module ──"

    # Import workflow(s)
    for wf_file in "$module_dir"*.json; do
      [ -e "$wf_file" ] || continue
      local filename
      filename=$(basename "$wf_file")
      info "  Workflow: $filename"
      container_import "workflow" "${CONTAINER_N8N}/${module}/${filename}"
      wf_count=$((wf_count + 1))
    done

    # Import credentials
    if [ -d "$module_dir/credentials" ]; then
      for cred_file in "$module_dir"credentials/*.json; do
        [ -e "$cred_file" ] || continue
        local filename
        filename=$(basename "$cred_file")
        info "  Credential: $filename"
        container_import "credentials" "${CONTAINER_N8N}/${module}/credentials/${filename}"
        cred_count=$((cred_count + 1))
      done
    fi
  done

  echo "${wf_count}:${cred_count}"
}

print_summary() {
  local wf_count="$1"
  local cred_count="$2"
  local label="${3:-Setup complete}"

  echo ""
  info "═══════════════════════════════════════"
  info "  $label"
  info "  Workflows imported:      $wf_count"
  info "  Credentials imported:    $cred_count"
  info "  URL: ${BASE_URL}"
  info "═══════════════════════════════════════"
}

auto_login() {
  info "Logging in via API..."

  local login_headers
  login_headers=$(mktemp)
  curl -s -D "$login_headers" -o /dev/null \
    -X POST "${BASE_URL}/rest/login" \
    -H "Content-Type: application/json" \
    -d "{\"emailOrLdapLoginId\":\"${OWNER_EMAIL}\",\"password\":\"${OWNER_PASSWORD}\"}"

  local auth_cookie
  auth_cookie=$(grep -i '^set-cookie:' "$login_headers" | head -1 | sed 's/^[Ss]et-[Cc]ookie: //' | tr -d '\r' || true)
  rm -f "$login_headers"

  if [ -n "$auth_cookie" ]; then
    local proxy_port=19876
    N8N_URL="$BASE_URL" COOKIE="$auth_cookie" python3 -c "
import http.server, os, threading
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(302)
        self.send_header('Set-Cookie', os.environ['COOKIE'])
        self.send_header('Location', os.environ['N8N_URL'])
        self.end_headers()
        threading.Thread(target=self.server.shutdown).start()
    def log_message(self, *a): pass
http.server.HTTPServer(('localhost', ${proxy_port}), H).serve_forever()
" &
    local proxy_pid=$!
    sleep 1

    if command -v open &>/dev/null; then
      open "http://localhost:${proxy_port}"
    elif command -v xdg-open &>/dev/null; then
      xdg-open "http://localhost:${proxy_port}"
    fi
    wait "$proxy_pid" 2>/dev/null || true
  else
    warn "Could not get session cookie. Opening manual login..."
    info "  Email:    ${OWNER_EMAIL}"
    info "  Password: ${OWNER_PASSWORD}"
    if command -v open &>/dev/null; then
      open "${BASE_URL}/signin"
    elif command -v xdg-open &>/dev/null; then
      xdg-open "${BASE_URL}/signin"
    fi
  fi
}

# ═══════════════════════════════════════════════════════
# Commands
# ═══════════════════════════════════════════════════════

cmd_init() {
  info "Cleaning up previous instance..."
  docker compose down -v 2>/dev/null || true
  info "Starting n8n..."
  docker compose up -d

  wait_for_health || exit 1
  register_owner

  local counts wf_count cred_count
  counts=$(import_all)
  wf_count="${counts%%:*}"
  cred_count="${counts##*:}"

  print_summary "$wf_count" "$cred_count" "Init complete"
  auto_login
}

cmd_update() {
  check_container_running
  wait_for_health 10 || exit 1

  local counts wf_count cred_count
  counts=$(import_all)
  wf_count="${counts%%:*}"
  cred_count="${counts##*:}"

  print_summary "$wf_count" "$cred_count" "Update complete"
}

usage() {
  echo ""
  echo -e "${BOLD}Usage:${NC} ./manager.sh <command>"
  echo ""
  echo "Commands:"
  echo "  init     Destroy existing instance, create fresh one, import everything,"
  echo "           register owner, and auto-login in browser."
  echo "  update   Import workflows and credentials into a running instance."
  echo "           Does NOT destroy data or restart the container."
  echo ""
  echo "Examples:"
  echo "  ./manager.sh init        # Fresh start from scratch"
  echo "  ./manager.sh update      # Add/update workflows + credentials"
  echo ""
}

# ═══════════════════════════════════════════════════════
# Main
# ═══════════════════════════════════════════════════════
case "${1:-}" in
  init)    cmd_init ;;
  update)  cmd_update ;;
  -h|--help) usage ;;
  *)
    if [ -n "${1:-}" ]; then error "Unknown command: $1"; fi
    usage
    exit 1
    ;;
esac

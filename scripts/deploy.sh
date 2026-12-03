#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA_DIR="$ROOT_DIR/infra"
BACKEND_INFRA_DIR="$(cd "$ROOT_DIR/../springboot-dashboard-backend/infra" 2>/dev/null && pwd || true)"

# ── Deployment note ───────────────────────────────────────────────────────────
# This React frontend deploys to Cloud Run alongside springboot-dashboard-backend (BACKEND_RUNTIME=cr).
# The Next.js frontend (dashboard-nextjs) is a separate repo that uses the same backend.
# ─────────────────────────────────────────────────────────────────────────────

_TARGET=""
DEPLOY_MODE="${DEPLOY_MODE:-}"
DEPLOY_TARGET=""
ENV_FILE=""
FRONTEND_ENV_FILE=""
GCP_PROJECT=""
GCP_REGION=""
ACTIVE_ACCOUNT=""
BACKEND_URL=""
FRONTEND_URL=""
TAG=""
IMAGE=""
_FE_PREFIX=""
REGISTRY=""
cd "$ROOT_DIR"

# ── Load modules ──────────────────────────────────────────────────────────────
source "$ROOT_DIR/scripts/deploy/cloudbuild.sh"
source "$ROOT_DIR/scripts/deploy/cloudrun.sh"

# ── Helpers ───────────────────────────────────────────────────────────────────

_pulumi_stack_count() {
  local stack="$1"
  ( cd "$INFRA_DIR" 2>/dev/null && \
    pulumi stack ls --json 2>/dev/null | python3 -c "
import json,sys
try:
    data=json.load(sys.stdin)
    for s in data:
        if s.get('name')=='$stack':
            print(s.get('resourceCount',0))
            sys.exit(0)
    print(0)
except Exception:
    print(0)
" 2>/dev/null ) || printf '0'
}

_shasum() { shasum -a 256 "$@" 2>/dev/null || sha256sum "$@" 2>/dev/null; }

_pulumi_up_robust() {
  local log_file attempt rc conflicts
  log_file="$(mktemp)"
  attempt=0 rc=0

  while (( attempt < 5 )); do
    attempt=$(( attempt + 1 ))
    set +e
    pulumi up --yes 2>&1 | tee "$log_file"
    rc="${PIPESTATUS[0]}"
    set -e

    [[ "$rc" == "0" ]] && { rm -f "$log_file"; return 0; }

    conflicts=$(python3 - "${log_file}" <<'PYEOF'
import re, sys
content = open(sys.argv[1]).read()
lines = content.split('\n')
seen = set()
for i, line in enumerate(lines):
    m = re.match(r'\s+(gcp:[^(]+)\(([^)]+)\):', line)
    if m:
        type_display = m.group(1).strip()
        logical_name = m.group(2).strip()
        for j in range(i, min(i+8, len(lines))):
            id_m = re.search(r"'([^']+)' already exists", lines[j])
            if id_m:
                key = f'{type_display}|{logical_name}|{id_m.group(1)}'
                if key not in seen:
                    seen.add(key)
                    print(key)
                break
PYEOF
    2>/dev/null || true)

    if [[ -z "$conflicts" ]]; then
      rm -f "$log_file"
      printf '[deploy] pulumi up failed with no importable conflicts — cannot auto-recover.\n' >&2
      return 1
    fi

    printf '[deploy] Auto-importing conflicting resources (attempt %d)...\n' "$attempt"
    local type_display logical_name gcp_id module type_name import_type
    while IFS='|' read -r type_display logical_name gcp_id; do
      [[ -z "$type_display" ]] && continue
      module=$(printf '%s' "$type_display" | cut -d: -f2)
      type_name=$(printf '%s' "$type_display" | cut -d: -f3)
      import_type="gcp:${module}/${type_name,}:${type_name}"
      printf '  importing: %s %s = %s\n' "$import_type" "$logical_name" "$gcp_id"
      pulumi import "$import_type" "$logical_name" "$gcp_id" --yes 2>/dev/null || true
    done <<< "$conflicts"
  done

  rm -f "$log_file"
  printf '[deploy] pulumi up failed after %d attempts.\n' "$attempt" >&2
  return 1
}

# ── Menu ──────────────────────────────────────────────────────────────────────

_prompt_menu() {
  local _local_running=0
  local _full_count=0
  lsof -ti:3006 >/dev/null 2>&1 && _local_running=1 || true
  if command -v pulumi >/dev/null 2>&1 && pulumi whoami >/dev/null 2>&1; then
    _full_count=$(_pulumi_stack_count full)
  fi

  if [[ -n "${DEPLOY_MODE:-}" ]]; then
    _TARGET="remote"
    printf '\n  (DEPLOY_MODE=%s — skipping menu)\n' "$DEPLOY_MODE"
    return
  fi

  printf '\n=== dashboard-frontend-gcp ===\n\n'
  printf '  [1] Local  — Vite dev server on localhost (no GCP cost)'
  (( _local_running )) && printf ' [running]' || printf ' [not detected]'
  printf '\n'
  printf '  [2] Full   — GCP: Cloud Run (scales to zero) ~4M orders [React + Spring Boot card]'
  (( _full_count > 0 )) && printf ' [%s resources active]' "$_full_count" || printf ' [not deployed]'
  printf '\n'
  printf '\nChoice [1/2, default 2]: '
  read -r _MODE
  case "$_MODE" in
    1) _TARGET="local";  DEPLOY_MODE=""    ;;
    *) _TARGET="remote"; DEPLOY_MODE="full" ;;
  esac
}

# ── Load env file ─────────────────────────────────────────────────────────────

_load_env() {
  if [[ "$_TARGET" == "remote" ]]; then
    ENV_FILE="$ROOT_DIR/../springboot-dashboard-backend/.env.gcp.${DEPLOY_MODE}"
    FRONTEND_ENV_FILE="$ROOT_DIR/.env.gcp.${DEPLOY_MODE}"
    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" || true
  fi
}

# ── Local ─────────────────────────────────────────────────────────────────────

_deploy_local() {
  command -v node >/dev/null 2>&1 || { printf 'Node.js not found — install Node 20+\n' >&2; exit 1; }

  printf '\nInstalling deps...\n'
  npm install --prefer-offline 2>/dev/null || npm install

  printf '\nFreeing port 3006...\n'
  "$ROOT_DIR/scripts/free-port.sh" 3006

  BACKEND_URL="${BACKEND_URL:-http://localhost:8080}"
  printf 'Starting Vite dev server on :3006 (BACKEND_URL=%s)...\n' "$BACKEND_URL"
  printf 'Override: BACKEND_URL=http://other-host:port ./scripts/deploy.sh\n\n'

  BACKEND_URL="$BACKEND_URL" npm run dev
}

# ── gcloud auth ───────────────────────────────────────────────────────────────

_check_gcloud_auth() {
  if ! command -v gcloud >/dev/null 2>&1; then
    printf '\ngcloud CLI not found.\n'
    if command -v brew >/dev/null 2>&1; then
      printf 'Installing via Homebrew...\n'
      brew install --cask google-cloud-sdk
      source "$(brew --prefix)/share/google-cloud-sdk/path.bash.inc" 2>/dev/null || true
    else
      printf 'Install it from: https://cloud.google.com/sdk/docs/install\nThen re-run this script.\n'
      exit 1
    fi
  fi

  ACTIVE_ACCOUNT=$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null | head -1 || true)
  if [[ -z "$ACTIVE_ACCOUNT" ]]; then
    printf '\nNot authenticated — logging in...\n'
    gcloud auth login
    ACTIVE_ACCOUNT=$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null | head -1 || true)
    [[ -n "$ACTIVE_ACCOUNT" ]] || { printf 'Login did not complete.\n' >&2; exit 1; }
  fi
  printf 'Auth: %s\n' "$ACTIVE_ACCOUNT"

  printf '\n=== deployment config ===\n'

  local _CONFIG_PROJECT _CONFIG_REGION
  _CONFIG_PROJECT=$(gcloud config get-value project 2>/dev/null || true)
  GCP_PROJECT="${_CONFIG_PROJECT:-${GCP_PROJECT:-}}"
  [[ -n "$GCP_PROJECT" ]] || { printf '\nNo GCP project detected. Run: gcloud config set project <id>\n' >&2; exit 1; }

  _CONFIG_REGION=$(gcloud config get-value compute/region 2>/dev/null || true)
  GCP_REGION="${_CONFIG_REGION:-${GCP_REGION:-us-central1}}"

  printf '  Project: %s  Region: %s\n' "$GCP_PROJECT" "$GCP_REGION"
}

# ── Resolve deploy target ─────────────────────────────────────────────────────

_resolve_deploy_target() {
  TAG=$(find "$ROOT_DIR/src" "$ROOT_DIR/Dockerfile" \
      "$ROOT_DIR/index.html" "$ROOT_DIR/package.json" "$ROOT_DIR/vite.config"* \
      "$ROOT_DIR/nginx.conf.template" \
      -type f 2>/dev/null | sort | xargs cat 2>/dev/null \
    | _shasum | cut -c1-16 || true)
  TAG="${TAG:-$(date +%Y%m%d%H%M%S)}"

  DEPLOY_TARGET="cloudrun"
  _FE_PREFIX=$([[ "$DEPLOY_MODE" == "lite" ]] && printf 'dash-react-lite' || printf 'dash-react')
  REGISTRY="${_FE_PREFIX}-frontend-repo"
}

# ── Resolve backend URL ───────────────────────────────────────────────────────

_resolve_backend_url() {
  BACKEND_URL="${BACKEND_URL:-}"
  [[ -n "$BACKEND_URL" ]] && return

  if [[ -n "$BACKEND_INFRA_DIR" && -d "$BACKEND_INFRA_DIR" ]] && command -v pulumi >/dev/null 2>&1; then
    BACKEND_URL=$(cd "$BACKEND_INFRA_DIR" && \
      pulumi stack select "$DEPLOY_MODE" 2>/dev/null && \
      pulumi stack output backendUrl 2>/dev/null || true)
  fi

  if [[ -z "$BACKEND_URL" ]]; then
    if [[ ! -t 0 ]]; then
      printf '\nCould not resolve backend URL — non-interactive, aborting.\n' >&2; exit 1
    fi
    printf '\nCould not resolve backend URL automatically.\n'
    printf 'Enter backend URL (or press Enter to abort): '
    local _MANUAL_URL
    read -r _MANUAL_URL
    [[ -n "$_MANUAL_URL" ]] || { printf 'Aborted.\n'; exit 1; }
    BACKEND_URL="$_MANUAL_URL"
  fi
}

# ── Build image ───────────────────────────────────────────────────────────────

_build_image() {
  local DEMO_SCALE
  DEMO_SCALE="$( [[ "$DEPLOY_MODE" == "full" ]] && printf '~4M demo orders' || printf '~500K demo orders' )"

  if ! gcloud artifacts repositories describe "$REGISTRY" \
        --project="$GCP_PROJECT" --location="$GCP_REGION" >/dev/null 2>&1; then
    printf '  Creating repo "%s"...\n' "$REGISTRY"
    gcloud artifacts repositories create "$REGISTRY" \
      --repository-format=docker \
      --location="$GCP_REGION" \
      --project="$GCP_PROJECT"
  fi

  IMAGE="${GCP_REGION}-docker.pkg.dev/${GCP_PROJECT}/${REGISTRY}/frontend:${TAG}"

  local _IMG_EXISTS
  _IMG_EXISTS=$(gcloud artifacts docker tags list \
    "${GCP_REGION}-docker.pkg.dev/${GCP_PROJECT}/${REGISTRY}/frontend" \
    --filter="tag=${TAG}" \
    --format="value(tag)" \
    --project "$GCP_PROJECT" 2>/dev/null | head -1 || true)

  printf 'VITE_DEMO_SCALE=%s\n' "$DEMO_SCALE" > "$ROOT_DIR/.env.production"

  if [[ -n "$_IMG_EXISTS" ]]; then
    printf '  Image %s exists — skipping build.\n' "$TAG"
  else
    printf 'Building: %s\n' "$IMAGE"
    if docker info >/dev/null 2>&1; then
      gcloud auth configure-docker "${GCP_REGION}-docker.pkg.dev" --quiet
      docker build --platform linux/amd64 -t "$IMAGE" "$ROOT_DIR"
      docker push "$IMAGE"
    else
      _cloudbuild_submit "$IMAGE" "$GCP_PROJECT" "$ROOT_DIR"
    fi
  fi
  rm -f "$ROOT_DIR/.env.production"
}

# ── Main ──────────────────────────────────────────────────────────────────────

_prompt_menu
_load_env
if [[ "$_TARGET" == "local" ]]; then
  _deploy_local
else
  _check_gcloud_auth
  _resolve_deploy_target
  _resolve_backend_url
  _build_image
  _deploy_cloudrun
fi

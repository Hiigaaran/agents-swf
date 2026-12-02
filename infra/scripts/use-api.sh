#!/usr/bin/env bash
# =============================================================================
# use-api.sh — Prepara el gateway del PERFIL API (modelos comerciales).
#
#   ./scripts/use-api.sh
#   docker compose -f gateway/docker-compose.gateway.api.yml up -d
#
# Lee las claves de infra/.env y escribe gateway/.env.api (no se sube a git).
# Para volver al perfil local/arriendo: baja este compose y levanta el original.
# =============================================================================
source "$(dirname "$0")/lib.sh"
need openssl
load_env

: "${ANTHROPIC_API_KEY:?Define ANTHROPIC_API_KEY en .env}"
: "${LITELLM_MASTER_KEY:?Define LITELLM_MASTER_KEY en .env}"
if [[ -z "${DEEPSEEK_API_KEY:-}" ]]; then
  echo "AVISO: sin DEEPSEEK_API_KEY. Los nombres 'codigo' y 'qa' fallarán;" >&2
  echo "       usa el modo 'solo Anthropic' en gateway/litellm_config.api.yaml." >&2
fi

ENV_API="$ROOT/gateway/.env.api"
DB_PASS="${LITELLM_DB_PASSWORD:-}"
if [[ -z "$DB_PASS" && -f "$ENV_API" ]]; then
  DB_PASS="$(grep -E '^LITELLM_DB_PASSWORD=' "$ENV_API" | cut -d= -f2- || true)"
fi
[[ -n "$DB_PASS" ]] || DB_PASS="$(openssl rand -hex 16)"   # se conserva entre ejecuciones

umask 077
cat > "$ENV_API" <<EOF
# Generado por use-api.sh — $(date -Iseconds). NO subir a git.
ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY
DEEPSEEK_API_KEY=${DEEPSEEK_API_KEY:-}
LITELLM_MASTER_KEY=$LITELLM_MASTER_KEY
LITELLM_DB_PASSWORD=$DB_PASS
EOF
# Docker Compose interpola variables desde gateway/.env
grep -q '^LITELLM_DB_PASSWORD=' "$ROOT/gateway/.env" 2>/dev/null \
  && sed -i.bak "s/^LITELLM_DB_PASSWORD=.*/LITELLM_DB_PASSWORD=$DB_PASS/" "$ROOT/gateway/.env" \
  || echo "LITELLM_DB_PASSWORD=$DB_PASS" >> "$ROOT/gateway/.env"
rm -f "$ROOT/gateway/.env.bak"

log "gateway/.env.api listo (perfil API)."
log "Levanta el gateway: docker compose -f gateway/docker-compose.gateway.api.yml up -d"
log "Tope de gasto mensual: litellm_settings.max_budget en gateway/litellm_config.api.yaml"

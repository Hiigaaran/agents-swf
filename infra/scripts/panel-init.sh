#!/usr/bin/env bash
# =============================================================================
# panel-init.sh — Prepara la base del panel de seguimiento (infra/panel).
#
#   ./scripts/panel-init.sh            # base "swf", roles y esquema
#   ./scripts/panel-init.sh --demo     # además, datos de ejemplo (proyecto broker-demo)
#
# Usa el PostgreSQL del gateway del perfil API (contenedor fabrica-litellm-db),
# que debe estar arriba. Es idempotente: se puede volver a correr tras cambiar sql/.
# Escribe panel/.env con las contraseñas de los roles (no se sube a git):
#   swf_panel        solo lectura, lo usa el panel
#   swf_orquestador  escritura, lo usa el orquestador (SWF_DATABASE_URL)
# =============================================================================
source "$(dirname "$0")/lib.sh"
need docker openssl

DB_CONT="${DB_CONT:-fabrica-litellm-db}"
PANEL="$ROOT/panel"
ENV_PANEL="$PANEL/.env"
DEMO=false
[[ "${1:-}" == "--demo" ]] && DEMO=true

docker inspect -f '{{.State.Running}}' "$DB_CONT" 2>/dev/null | grep -q true \
  || die "El contenedor $DB_CONT no está corriendo (levanta gateway/docker-compose.gateway.api.yml)"

leer() { [[ -f "$ENV_PANEL" ]] && grep -E "^$1=" "$ENV_PANEL" | cut -d= -f2- || true; }
PASS_PANEL="$(leer SWF_PANEL_PASSWORD)";   [[ -n "$PASS_PANEL" ]] || PASS_PANEL="$(openssl rand -hex 16)"
PASS_ORQ="$(leer SWF_ORQUESTADOR_PASSWORD)"; [[ -n "$PASS_ORQ" ]] || PASS_ORQ="$(openssl rand -hex 16)"

psql_db() {  # psql_db BASE  (lee SQL de stdin)
  docker exec -i -e PGOPTIONS="-c client_min_messages=warning" "$DB_CONT" \
    psql -U litellm -d "$1" -v ON_ERROR_STOP=1 -q
}

log "Base de datos swf"
docker exec "$DB_CONT" psql -U litellm -d litellm -tAc "SELECT 1 FROM pg_database WHERE datname = 'swf'" \
  | grep -q 1 || docker exec "$DB_CONT" psql -U litellm -d litellm -qc "CREATE DATABASE swf"

log "Roles swf_panel y swf_orquestador"
psql_db swf <<EOF
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'swf_panel') THEN CREATE ROLE swf_panel LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'swf_orquestador') THEN CREATE ROLE swf_orquestador LOGIN; END IF;
END \$\$;
ALTER ROLE swf_panel PASSWORD '$PASS_PANEL';
ALTER ROLE swf_orquestador PASSWORD '$PASS_ORQ';
GRANT CONNECT ON DATABASE swf TO swf_panel, swf_orquestador;
EOF

for f in "$PANEL"/sql/0*.sql; do
  log "Aplicando $(basename "$f")"
  psql_db swf < "$f"
done
if $DEMO; then
  log "Cargando datos de ejemplo (broker-demo)"
  psql_db swf < "$PANEL/sql/90_demo.sql"
fi

umask 077
cat > "$ENV_PANEL" <<EOF
# Generado por scripts/panel-init.sh — no subir a git.
SWF_PANEL_PASSWORD=$PASS_PANEL
SWF_ORQUESTADOR_PASSWORD=$PASS_ORQ
# Para el orquestador (dentro de la red docker "fabrica"):
SWF_DATABASE_URL=postgresql://swf_orquestador:$PASS_ORQ@litellm-db:5432/swf
EOF

log "Listo. Siguiente paso:"
echo "    docker compose -f panel/docker-compose.panel.yml up -d --build"
echo "    abrir http://localhost:8090"

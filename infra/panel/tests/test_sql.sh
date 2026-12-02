#!/usr/bin/env bash
# Prueba el esquema del panel contra un PostgreSQL temporal (sin Docker).
#   PG_BIN=/usr/lib/postgresql/16/bin ./tests/test_sql.sh
set -euo pipefail
cd "$(dirname "$0")/.."

PG_BIN="${PG_BIN:-$(dirname "$(command -v pg_ctl 2>/dev/null || echo /usr/lib/postgresql/16/bin/pg_ctl)")}"
PORT="${PORT:-54329}"
TMP="$(mktemp -d)"
trap '"$PG_BIN/pg_ctl" -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT

"$PG_BIN/initdb" -D "$TMP/data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$TMP/data" -o "-p $PORT -k $TMP -c listen_addresses=''" -l "$TMP/log" -w start >/dev/null

export PGOPTIONS="-c client_min_messages=warning"
PSQL=(psql -h "$TMP" -p "$PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)
q() { "${PSQL[@]}" -c "$1"; }

"${PSQL[@]}" -c "CREATE ROLE swf_panel LOGIN; CREATE ROLE swf_orquestador LOGIN;"
for f in sql/01_schema.sql sql/02_registro.sql sql/03_panel.sql sql/04_permisos.sql \
         sql/01_schema.sql sql/02_registro.sql sql/03_panel.sql sql/04_permisos.sql; do
    "${PSQL[@]}" -f "$f"            # dos veces: los scripts deben ser idempotentes
done
"${PSQL[@]}" -f sql/90_demo.sql
"${PSQL[@]}" -f sql/90_demo.sql   # la demo también se puede recargar

fallas=0
check() {  # check "descripción" "consulta" "esperado"
    local got; got="$(q "$2")"
    if [[ "$got" == "$3" ]]; then echo "ok   $1"; else echo "FALLA $1: esperado [$3], obtuvo [$got]"; fallas=$((fallas+1)); fi
}
P="swf.panel('broker-demo')"

check "82 specs y 31 terminados"   "SELECT ($P->'proyecto'->>'specs_total') || '/' || ($P->'proyecto'->>'specs_terminados')" "82/31"
check "puntos totales (S1 M2 L4)"  "SELECT $P->'proyecto'->>'puntos_total'" "176"
check "puntos terminados"          "SELECT $P->'proyecto'->>'puntos_terminados'" "51"
check "progreso ponderado"         "SELECT $P->'proyecto'->>'progreso_pct'" "29.0"
check "puntos en curso (tope 0,9 por spec)" \
      "SELECT $P->'proyecto'->>'en_curso_pct'" "2.8"
check "estados de los 6 agentes" \
      "SELECT string_agg(a->>'id' || '=' || (a->>'estado'), ',' ORDER BY ord) FROM jsonb_array_elements($P->'agentes') WITH ORDINALITY x(a, ord)" \
      "req=esperando,arq=activo,lider=activo,dev-1=activo,dev-2=escalado,qa=activo"
check "dev-2 escalado: intento 2 con Sonnet y excedido" \
      "SELECT a->>'intento' || ' ' || (a->>'modelo') || ' ' || (a->>'excedido') FROM jsonb_array_elements($P->'agentes') a WHERE a->>'id' = 'dev-2'" \
      "2 claude-sonnet-5-5 true"
check "avance de tarea de dev-1 (1,14M de 2,1M)" \
      "SELECT a->>'avance_pct' FROM jsonb_array_elements($P->'agentes') a WHERE a->>'id' = 'dev-1'" "54.3"
check "esperando persona y escalados" \
      "SELECT ($P->'proyecto'->>'esperando_persona') || ' ' || ($P->'proyecto'->>'escalados')" "1 1"
check "12 épicas, Design system al 100 %" \
      "SELECT jsonb_array_length($P->'epicas') || ' ' || ($P->'epicas'->10->>'avance_pct')" "12 100.0"
check "costo real del proyecto" "SELECT $P->'proyecto'->>'costo_real_usd'" \
      "$(q "SELECT round(sum(costo_usd), 2) FROM swf.asignacion WHERE proyecto_id = 'broker-demo'")"
check "proyecto inexistente devuelve null" "SELECT swf.panel('no-existe') IS NULL" "t"

# Ciclo completo de una tarea, como lo haría el orquestador.
A="$(q "SELECT swf.iniciar_tarea('dev-1', 'broker-demo', 'SPEC-016', 'SPEC-016', 'prueba', 'implementando')")"
check "iniciar otra tarea reemplaza la abierta" \
      "SELECT count(*) FROM swf.asignacion WHERE agente_id = 'dev-1' AND cerrada IS NULL" "1"
check "el spec pasa a en curso" "SELECT estado FROM swf.spec WHERE id = 'SPEC-016'" "en_curso"
q "SELECT swf.registrar_consumo($A, 'deepseek-v4-pro', 1000, 800, 100, 0.01)" >/dev/null
q "SELECT swf.cerrar_tarea($A, 'terminada'); SELECT swf.terminar_spec('SPEC-016')" >/dev/null
check "dev-1 queda libre" \
      "SELECT a->>'estado' FROM jsonb_array_elements($P->'agentes') a WHERE a->>'id' = 'dev-1'" "libre"
check "el spec quedó terminado y hay evento" \
      "SELECT s.estado || ' ' || (SELECT tipo FROM swf.evento WHERE spec_id = 'SPEC-016' ORDER BY id DESC LIMIT 1) FROM swf.spec s WHERE id = 'SPEC-016'" \
      "terminado spec_terminado"
q "UPDATE swf.asignacion SET ultima_senal = now() - interval '10 minutes' WHERE agente_id = 'arq' AND cerrada IS NULL" >/dev/null
check "sin latido = sin respuesta" \
      "SELECT a->>'estado' FROM jsonb_array_elements($P->'agentes') a WHERE a->>'id' = 'arq'" "sin_respuesta"

# Permisos: el panel lee pero no escribe.
check "swf_panel puede leer el panel" \
      "SET ROLE swf_panel; SELECT (swf.panel('broker-demo') IS NOT NULL)::text" "true"
if q "SET ROLE swf_panel; SELECT swf.senal(1)" >/dev/null 2>&1; then
    echo "FALLA swf_panel no debería poder registrar"; fallas=$((fallas+1))
else echo "ok   swf_panel no puede registrar"; fi

# LISTEN/NOTIFY: un registro avisa al panel.
got="$( { echo "LISTEN swf_panel;"; echo "SELECT swf.senal((SELECT min(id) FROM swf.asignacion WHERE cerrada IS NULL));"; echo "SELECT 1;"; } | "${PSQL[@]}" 2>&1 | grep -c 'notification "swf_panel"' || true)"
if [[ "$got" -ge 1 ]]; then echo "ok   NOTIFY swf_panel"; else echo "FALLA NOTIFY swf_panel"; fallas=$((fallas+1)); fi

if [[ $fallas -gt 0 ]]; then echo "$fallas fallas"; exit 1; fi
echo "Todo OK"

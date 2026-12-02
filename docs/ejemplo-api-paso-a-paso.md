# Ejemplo paso a paso — Perfil API

Recorrido completo de una funcionalidad real por la fábrica usando modelos comerciales
(perfil `api`). Sirve como guion para la primera prueba y como referencia para
implementar el orquestador.

> **Estado:** el gateway del perfil API y la composición de roles
> (`infra/agents/roles.yaml`) están listos. El orquestador que encadena los pasos
> está pendiente: este documento describe lo que hará.

## 0. Composición técnica

```
                         ┌────────────────────────────────────────────────┐
  pedido.md ──▶ Orquestador (Python, lee infra/agents/roles.yaml)          │
                │   - arma el contexto de cada rol desde git                │
                │   - aplica puertas, reintentos, escalamiento y presupuesto│
                └──────────────┬──────────────────────────────┬────────────┘
                               │ OpenAI-compatible            │ MCP
                               ▼                              ▼
              Gateway LiteLLM :4000  (+ PostgreSQL de gasto)  GitHub MCP · Postgres MCP
                 │                 │
        Anthropic API        DeepSeek API
     Opus 5.5 · Sonnet 5.5   V4 Pro · V4 Flash
                               ▲
                               │ mismo gateway, modelo `codigo`
              OpenHands (sandbox Docker) ── ejecuta tests y CI local
```

| Rol | Nombre lógico | Modelo | Escribe |
|---|---|---|---|
| Requerimientos | `planificacion` | Claude Sonnet 5.5 | `docs/requirements.md` |
| Arquitecto | `arquitecto` | Claude Opus 5.5 | `docs/adr/ADR-*.md` |
| Líder de desarrollo | `planificacion` | Claude Sonnet 5.5 | `specs/SPEC-*.md` |
| QA (tests primero) | `qa` | DeepSeek V4 Flash | `tests/` |
| Desarrollador | `codigo` | DeepSeek V4 Pro | `src/` |
| QA (verificación) | `qa` | DeepSeek V4 Flash | `reportes/QA-*.md` |
| Escalamiento | `escalamiento` | Claude Sonnet 5.5 | `src/` |

## 1. Puesta en marcha

```bash
cd infra
cp .env.example .env        # ANTHROPIC_API_KEY, DEEPSEEK_API_KEY, LITELLM_MASTER_KEY=sk-...
docker network create fabrica
./scripts/use-api.sh
docker compose -f gateway/docker-compose.gateway.api.yml up -d
./scripts/smoke-test.sh
python3 bench/run_bench.py --label api-equilibrada
```

Antes de gastar en serio: define un tope en la consola de cada proveedor y en
`litellm_settings.max_budget`.

## 2. El pedido

`pedido.md` (lo escribe la persona):

> Necesito que un administrador pueda desactivar usuarios sin borrarlos, para conservar
> su historial. Los usuarios desactivados no pueden iniciar sesión. API en Python con
> PostgreSQL.

## 3. Requerimientos — Sonnet 5.5

**Entrada:** `pedido.md` + system prompt del rol (plantilla fija, se cachea).
**Llamada** (así llama el orquestador al gateway; igual para todos los roles):

```bash
curl -s http://localhost:4000/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H "Content-Type: application/json" \
  -d '{"model":"planificacion","max_tokens":8000,
       "messages":[{"role":"system","content":"<prompt del rol Requerimientos>"},
                   {"role":"user","content":"<contenido de pedido.md>"}]}'
```

**Salida:** `docs/requirements.md`

```markdown
## REQ-001 Desactivación lógica de usuarios
Como administrador quiero desactivar usuarios sin borrarlos, para conservar su historial.
- AC-001: PATCH /users/{id}/deactivate marca al usuario como inactivo y registra fecha y autor.
- AC-002: Un usuario inactivo recibe 403 al iniciar sesión.
- AC-003: GET /users excluye inactivos por defecto; ?include_inactive=true los incluye.
- AC-004: Solo el rol admin puede desactivar o reactivar (403 para el resto).
- AC-005: PATCH /users/{id}/reactivate revierte la desactivación.
```

**Tokens / costo estimado:** ~30K entrada, ~6K salida → **≈ US$0,10**

## 4. Arquitecto — Opus 5.5

**Entrada:** `docs/requirements.md` + ADRs existentes. Herramienta MCP
`postgres_readonly` para mirar el esquema actual de `users`, si existe.
**Salida:** `docs/adr/ADR-001-stack.md` (FastAPI + SQLAlchemy + Alembic),
`ADR-002-soft-delete.md` (columnas `deactivated_at` y `deactivated_by`, índice parcial
`WHERE deactivated_at IS NULL`, nada de `DELETE`), `ADR-003-authz.md`.

**Tokens / costo estimado:** ~60K entrada, ~10K salida → **≈ US$0,37**

### 🔒 Puerta humana 1
Revisas `requirements.md` y los ADRs. Si algo no calza, se corrige aquí: es el
cambio más barato de todo el flujo.

## 5. Líder de desarrollo — Sonnet 5.5

**Entrada:** requerimientos + ADRs.
**Salida:** specs pequeños, cada uno ≈ 1 PR, y un issue por spec (GitHub MCP):

| Spec | Contenido | AC que cubre |
|---|---|---|
| `SPEC-001` | Migración Alembic: columnas + índice parcial | AC-001 |
| `SPEC-002` | Endpoints deactivate/reactivate + autorización | AC-001, AC-004, AC-005 |
| `SPEC-003` | Bloqueo de login y filtro en listado | AC-002, AC-003 |

Cada spec trae: archivos a tocar, contrato de la API, casos borde y su
*Definition of Done* (tests verdes, lint, tipos, migración reversible).

**Tokens / costo estimado:** ~120K entrada, ~25K salida → **≈ US$0,38**

## 6. QA escribe los tests primero — V4 Flash

**Entrada:** `SPEC-002` + requerimientos.
**Salida:** `tests/test_deactivate.py`, donde cada test referencia su AC:

```python
def test_admin_puede_desactivar_usuario(client, admin_token, user):  # AC-001
    r = client.patch(f"/users/{user.id}/deactivate", headers=auth(admin_token))
    assert r.status_code == 200 and r.json()["deactivated_at"] is not None

def test_no_admin_recibe_403(client, user_token, user):              # AC-004
    assert client.patch(f"/users/{user.id}/deactivate",
                        headers=auth(user_token)).status_code == 403
```

**Puerta automática:** los tests deben **fallar** (rojo) antes de implementar. Si pasan,
no están probando nada nuevo.

**Tokens / costo estimado:** ~80K entrada, ~15K salida → **≈ US$0,02–0,03**

## 7. Desarrollador — V4 Pro en OpenHands

OpenHands corre en un sandbox Docker con el repo del proyecto y usa el gateway:

| Ajuste de OpenHands | Valor |
|---|---|
| Base URL | `http://fabrica-gateway:4000/v1` (red `fabrica`) |
| Modelo | `openai/codigo` |
| API key | `LITELLM_MASTER_KEY` |

El agente lee `SPEC-002`, los ADRs y los tests; implementa; corre `pytest`, `ruff` y
`mypy`; itera hasta verde o hasta `max_iteraciones`. La BD es efímera
(`postgres_dev`). Al terminar abre el PR vía GitHub MCP.

Aquí se concentra el volumen: ~30 llamadas que releen casi el mismo contexto.
Con caché (≈85 % de aciertos), la mayor parte del input se cobra a tarifa de caché.

**Tokens / costo estimado:** ~1,5M entrada, ~80K salida → **≈ US$0,34** (horario valle) / **≈ US$0,67** (hora punta)

## 8. QA verifica — V4 Flash + CI

La CI decide (tests, lint, tipos). El modelo solo lee la salida de CI y el diff para
escribir `reportes/QA-SPEC-002.md`: qué AC pasan y, si algo falla, la causa probable.

- **Verde:** pasa al merge.
- **Rojo:** el reporte vuelve al Desarrollador (hasta 2 veces).
- **Sigue rojo:** `escalamiento` (Sonnet 5.5) toma el spec (≈ US$0,34 extra).
- **Aún rojo:** issue para revisión humana.

**Tokens / costo estimado:** ~520K entrada, ~15K salida → **≈ US$0,02–0,04**

### 🔒 Puerta humana 2
Revisas el PR (diff + reporte de QA) y haces merge. Se repiten los pasos 6–8 para
`SPEC-001` y `SPEC-003`.

## 9. Resumen de costo

| Paso | Modelo | Costo estimado (USD) |
|---|---|---|
| Requerimientos | Sonnet 5.5 | 0,10 |
| Arquitecto | Opus 5.5 | 0,37 |
| Líder de desarrollo | Sonnet 5.5 | 0,38 |
| QA tests | V4 Flash | 0,02–0,03 |
| Desarrollador | V4 Pro | 0,34–0,67 |
| QA verificación | V4 Flash | 0,02–0,04 |
| **Total por funcionalidad** | | **≈ 1,22–1,59** |
| Escalamiento (si ocurre) | Sonnet 5.5 | +0,34 |

Son estimaciones con los supuestos indicados (tokens por paso y 85 % de caché en los
ciclos). El gasto real queda registrado por modelo en el panel del gateway
(`http://localhost:4000/ui`): úsalo para ajustar esta tabla tras la primera prueba.

## 10. Qué medir en la primera prueba

- Costo real por paso y por spec (panel de LiteLLM).
- Tasa de aciertos de caché (`cached_tokens` en la respuesta de cada llamada).
- Cuántos specs pasan sin escalar y cuántos terminan en revisión humana.
- Calidad: ¿los ADRs y specs requirieron muchas correcciones en la puerta 1?

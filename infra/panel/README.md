# Panel de seguimiento de agentes

Página web para ver qué hace la fábrica en este momento:

- **cada agente**: su rol, el modelo que lo atiende, su estado (activo, esperando a una persona, escalado, sin respuesta o sin tarea), la tarea actual con una descripción breve, el paso en que va y lo consumido frente a lo estimado;
- **el proyecto actual**: el progreso ponderado según la estimación de la propia fábrica, los specs terminados y el costo real frente al estimado;
- **el progreso por épica** y la **actividad reciente**.

Diseño de referencia: el lienzo "Panel de seguimiento de agentes — SWF" en Claude.

## Cómo funciona

```
orquestador ──(swf_registro.py / funciones SQL)──► PostgreSQL, base "swf"
                                                       │  NOTIFY swf_panel
panel (FastAPI) ◄──── swf.panel(proyecto) ─────────────┘
   │  GET /api/proyectos/{id}/panel   (JSON)
   └─ GET /api/proyectos/{id}/stream  (Server-Sent Events, en vivo)
navegador ◄── http://localhost:8090
```

- **La base es la fuente de verdad.** El orquestador registra cada paso con las funciones de `sql/02_registro.sql`; el panel solo lee (rol `swf_panel`, sin permisos de escritura).
- **La lógica vive en SQL** (`sql/03_panel.sql`): estado de cada agente, progreso y costos salen de `swf.panel()`. El servicio Python solo la expone y la empuja en vivo.
- **En vivo:** cada registro dispara `NOTIFY swf_panel` y el panel reenvía el estado del proyecto por SSE en menos de un segundo. Además reenvía cada 15 s, porque un latido vencido cambia el estado a "sin respuesta" sin que nadie escriba.
- Usa el PostgreSQL que ya levanta el gateway del perfil API (`fabrica-litellm-db`), en una base aparte (`swf`).

### Qué significa cada estado

| Estado | Regla |
|---|---|
| Activo | Tiene una tarea abierta y dio un latido hace menos de `UMBRAL_SEGUNDOS` (120 s). |
| Esperando persona | Está en una puerta humana u otra espera (`esperar_persona`). |
| Escalado | La regla de escalamiento lo pasó a otro modelo (`escalar`). |
| Sin respuesta | Tiene una tarea abierta pero no da latidos: el proceso murió o se colgó. |
| Sin tarea | No tiene tarea abierta. |

### Progreso según lo estimado por la fábrica

- El Líder asigna a cada spec un tamaño y los tokens estimados de Dev + QA para todo su ciclo.
- Cada spec vale **S = 1, M = 2, L = 4 puntos**. El progreso del proyecto es puntos terminados / puntos totales.
- Un spec cuenta como **terminado** solo con CI en verde y la verificación de QA (`terminar_spec`).
- Lo **en curso** se muestra aparte (barra clara): puntos × tokens consumidos / tokens estimados, con tope de 0,9. Así nada parece casi listo antes de pasar QA, y un spec que se pasa de lo estimado no infla el avance.
- El **avance de cada tarea** es tokens consumidos / tokens estimados. La barra se pone roja cuando la tarea se excede.

## Puesta en marcha

Requiere el gateway del perfil API arriba (ver `../README.md`).

```bash
cd infra
./scripts/panel-init.sh --demo        # base swf, roles, esquema y datos de ejemplo
docker compose -f panel/docker-compose.panel.yml up -d --build
# abrir http://localhost:8090
```

- `panel-init.sh` es idempotente: vuelve a correrlo después de cambiar `sql/`. Sin `--demo` no carga datos de ejemplo.
- Escribe `panel/.env` (no se sube a git) con las contraseñas y la `SWF_DATABASE_URL` que usa el orquestador.
- El panel escucha solo en `127.0.0.1:8090` y no tiene login. Para verlo desde otro equipo, ponlo detrás de Tailscale o de un proxy con autenticación.

## Registrar desde el orquestador

`swf_registro.py` envuelve las funciones SQL (requiere `psycopg`):

```python
from swf_registro import Registro

reg = Registro(os.environ["SWF_DATABASE_URL"])

# Planificación (Líder): la estimación de cada spec.
reg.spec("SPEC-043", "broker", "ord", "Validar saldo antes de enviar una orden límite",
         tamano="M", tokens_estimados=2_100_000, costo_estimado_usd=0.96)

# Ejecución (Desarrollador).
with reg.tarea("dev-1", "broker", spec="SPEC-043", paso="implementando",
               descripcion="Validar saldo antes de enviar una orden límite",
               tokens_estimados=2_100_000) as t:
    raw = cliente.chat.completions.with_raw_response.create(
        model="codigo", messages=msgs,
        extra_body={"metadata": {"tags": t.etiquetas}})
    t.consumo_litellm(raw)        # tokens + costo (cabecera x-litellm-response-cost)
    t.paso("corriendo tests")     # latido: al menos uno por minuto
    # si falla 2 veces: t.escalar("escalamiento", "falló 2 veces con codigo")
    # en una puerta humana: t.esperar_persona("Puerta 2: revisión del PR") ... t.reanudar()

reg.terminar_spec("SPEC-043")     # solo con CI verde + verificación de QA
```

Las etiquetas `swf-*` en la metadata permiten cruzar el registro de gasto de LiteLLM (`http://localhost:4000/ui`) con cada tarea si hace falta auditar el costo.

## Archivos

| Archivo | Qué es |
|---|---|
| `sql/01_schema.sql` | Tablas: proyecto, épica, spec, agente, asignación, consumo, evento. |
| `sql/02_registro.sql` | Funciones para el orquestador y los avisos `NOTIFY`. |
| `sql/03_panel.sql` | Estado de agentes, progreso ponderado y `swf.panel()`. |
| `sql/04_permisos.sql` | `swf_panel` solo lee; `swf_orquestador` escribe. |
| `sql/90_demo.sql` | La app de corretaje a mitad de construcción (82 specs). |
| `app/` | Servicio FastAPI y la página (HTML, CSS y JS sin compilación). |
| `swf_registro.py` | Cliente Python para el orquestador. |
| `tests/test_sql.sh` | Prueba el esquema contra un PostgreSQL temporal, sin Docker. |

## Pruebas

```bash
PG_BIN=/usr/lib/postgresql/16/bin ./tests/test_sql.sh   # como usuario normal, no root
```

Crea un PostgreSQL temporal y comprueba:
- que los scripts sean idempotentes;
- el progreso ponderado, los estados de los agentes, el escalamiento y la detección de agentes sin latido;
- el ciclo completo de una tarea;
- los permisos de cada rol;
- que cada registro dispare `NOTIFY`.

-- =============================================================================
-- Panel de seguimiento de la fábrica (SWF) — esquema de datos.
--
-- El orquestador escribe aquí el estado de cada agente y tarea a través de las
-- funciones de 02_registro.sql. El panel solo lee, a través de 03_panel.sql.
-- Idempotente: se puede aplicar varias veces.
-- =============================================================================
CREATE SCHEMA IF NOT EXISTS swf;

-- Proyecto que la fábrica está construyendo.
CREATE TABLE IF NOT EXISTS swf.proyecto (
    id                  text PRIMARY KEY,
    nombre              text        NOT NULL,
    fase                text        NOT NULL DEFAULT 'planificación',
    configuracion       text,                        -- p. ej. "Equilibrada" (docs/proyeccion)
    costo_estimado_usd  numeric(12,2),               -- estimación total del proyecto
    activo              boolean     NOT NULL DEFAULT true,
    creado              timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS swf.epica (
    id          text PRIMARY KEY,
    proyecto_id text    NOT NULL REFERENCES swf.proyecto(id) ON DELETE CASCADE,
    nombre      text    NOT NULL,
    orden       int     NOT NULL DEFAULT 0,
    sensible    boolean NOT NULL DEFAULT false        -- recibe revisión de seguridad
);

-- Un spec es la unidad que estima el Líder de desarrollo (tamaño S/M/L).
CREATE TABLE IF NOT EXISTS swf.spec (
    id                  text PRIMARY KEY,
    proyecto_id         text    NOT NULL REFERENCES swf.proyecto(id) ON DELETE CASCADE,
    epica_id            text    REFERENCES swf.epica(id) ON DELETE SET NULL,
    titulo              text    NOT NULL,
    tamano              char(1) NOT NULL CHECK (tamano IN ('S','M','L')),
    tokens_estimados    bigint  NOT NULL CHECK (tokens_estimados > 0),  -- Dev + QA, todo el ciclo
    costo_estimado_usd  numeric(10,4),
    estado              text    NOT NULL DEFAULT 'pendiente'
                        CHECK (estado IN ('pendiente','en_curso','terminado','descartado')),
    terminado_en        timestamptz
);
CREATE INDEX IF NOT EXISTS spec_proyecto_idx ON swf.spec (proyecto_id, epica_id);

-- Un agente es una instancia de un rol (puede haber varios Desarrolladores).
CREATE TABLE IF NOT EXISTS swf.agente (
    id      text PRIMARY KEY,                         -- p. ej. "dev-1"
    rol     text NOT NULL CHECK (rol IN
            ('requerimientos','arquitecto','lider','desarrollador','qa')),
    nombre  text NOT NULL,                            -- "Desarrollador 1"
    modelo  text NOT NULL,                            -- nombre lógico o real por defecto
    orden   int  NOT NULL DEFAULT 0
);

-- Lo que un agente está haciendo. Una sola asignación abierta por agente.
CREATE TABLE IF NOT EXISTS swf.asignacion (
    id                 bigserial PRIMARY KEY,
    agente_id          text        NOT NULL REFERENCES swf.agente(id),
    proyecto_id        text        NOT NULL REFERENCES swf.proyecto(id) ON DELETE CASCADE,
    spec_id            text        REFERENCES swf.spec(id) ON DELETE SET NULL,
    epica_id           text        REFERENCES swf.epica(id) ON DELETE SET NULL,
    referencia         text        NOT NULL,          -- "SPEC-043", "ADR-014", "REQ-ORD-02"
    descripcion        text        NOT NULL,
    paso               text        NOT NULL DEFAULT 'iniciando',
    modelo             text        NOT NULL,          -- modelo que la atiende ahora
    intento            int         NOT NULL DEFAULT 1,
    escalado           boolean     NOT NULL DEFAULT false,
    esperando_persona  boolean     NOT NULL DEFAULT false,
    motivo_espera      text,
    tokens_estimados   bigint      CHECK (tokens_estimados IS NULL OR tokens_estimados > 0),
    tokens_consumidos  bigint      NOT NULL DEFAULT 0,
    costo_usd          numeric(12,6) NOT NULL DEFAULT 0,
    iniciada           timestamptz NOT NULL DEFAULT now(),
    ultima_senal       timestamptz NOT NULL DEFAULT now(),
    cerrada            timestamptz,
    resultado          text        CHECK (resultado IS NULL OR resultado IN
                       ('terminada','fallida','cancelada','reemplazada'))
);
CREATE UNIQUE INDEX IF NOT EXISTS asignacion_una_abierta_por_agente
    ON swf.asignacion (agente_id) WHERE cerrada IS NULL;
CREATE INDEX IF NOT EXISTS asignacion_spec_idx ON swf.asignacion (spec_id);
CREATE INDEX IF NOT EXISTS asignacion_proyecto_idx ON swf.asignacion (proyecto_id);

-- Detalle de cada llamada al modelo (para auditar el costo).
CREATE TABLE IF NOT EXISTS swf.consumo (
    id               bigserial PRIMARY KEY,
    asignacion_id    bigint      NOT NULL REFERENCES swf.asignacion(id) ON DELETE CASCADE,
    modelo           text        NOT NULL,
    tokens_entrada   bigint      NOT NULL DEFAULT 0,
    tokens_cache     bigint      NOT NULL DEFAULT 0,  -- parte de la entrada leída de caché
    tokens_salida    bigint      NOT NULL DEFAULT 0,
    costo_usd        numeric(12,6) NOT NULL DEFAULT 0,
    ts               timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS swf.evento (
    id          bigserial PRIMARY KEY,
    proyecto_id text        NOT NULL REFERENCES swf.proyecto(id) ON DELETE CASCADE,
    agente_id   text        REFERENCES swf.agente(id),
    spec_id     text        REFERENCES swf.spec(id) ON DELETE SET NULL,
    tipo        text        NOT NULL,
    texto       text        NOT NULL,
    ts          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS evento_proyecto_ts_idx ON swf.evento (proyecto_id, ts DESC);

-- Puntos de un spec según el tamaño que asignó el Líder.
CREATE OR REPLACE FUNCTION swf.puntos(t char) RETURNS int
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE t WHEN 'S' THEN 1 WHEN 'M' THEN 2 WHEN 'L' THEN 4 END
$$;

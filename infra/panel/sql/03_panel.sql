-- =============================================================================
-- Lectura para el panel: estado de agentes, progreso ponderado y eventos.
--
-- Progreso según lo estimado por la propia fábrica:
--   * cada spec vale swf.puntos(tamaño): S = 1, M = 2, L = 4;
--   * un spec terminado (CI verde + verificación QA) aporta todos sus puntos;
--   * uno en curso aporta puntos × min(0,9; tokens consumidos / tokens estimados),
--     así nada aparece "casi listo" antes de pasar QA.
-- =============================================================================

-- Avance de cada spec (0 a 1) según su estado y lo consumido frente a lo estimado.
CREATE OR REPLACE VIEW swf.v_spec_avance AS
SELECT s.*,
       swf.puntos(s.tamano)                         AS puntos,
       coalesce(c.tokens, 0)                        AS tokens_consumidos,
       coalesce(c.costo, 0)                         AS costo_usd,
       CASE s.estado
           WHEN 'terminado' THEN 1.0
           WHEN 'en_curso'  THEN least(0.9, coalesce(c.tokens, 0)::numeric / s.tokens_estimados)
           ELSE 0.0
       END                                          AS fraccion
  FROM swf.spec s
  LEFT JOIN (SELECT spec_id, sum(tokens_consumidos) AS tokens, sum(costo_usd) AS costo
               FROM swf.asignacion GROUP BY spec_id) c ON c.spec_id = s.id
 WHERE s.estado <> 'descartado';

CREATE OR REPLACE VIEW swf.v_epicas AS
SELECT e.proyecto_id, e.id, e.nombre, e.orden, e.sensible,
       count(s.id)                                                     AS specs_total,
       count(s.id) FILTER (WHERE s.estado = 'terminado')               AS specs_terminados,
       count(s.id) FILTER (WHERE s.estado = 'en_curso')                AS specs_en_curso,
       coalesce(sum(s.puntos), 0)                                      AS puntos_total,
       coalesce(sum(s.puntos) FILTER (WHERE s.estado = 'terminado'), 0) AS puntos_terminados,
       coalesce(sum(s.puntos * s.fraccion) FILTER (WHERE s.estado = 'en_curso'), 0) AS puntos_en_curso,
       (SELECT coalesce(sum(a.costo_usd), 0) FROM swf.asignacion a
         WHERE a.epica_id = e.id)                                       AS costo_real_usd,
       coalesce(sum(s.costo_estimado_usd), 0)                          AS costo_estimado_usd
  FROM swf.epica e
  LEFT JOIN swf.v_spec_avance s ON s.epica_id = e.id
 GROUP BY e.proyecto_id, e.id, e.nombre, e.orden, e.sensible;

-- Estado de cada agente. Un latido más viejo que p_umbral cuenta como "sin respuesta".
CREATE OR REPLACE FUNCTION swf.agentes(p_umbral interval DEFAULT interval '2 minutes')
RETURNS TABLE (
    id text, rol text, nombre text, modelo text, estado text,
    asignacion_id bigint, proyecto_id text, spec_id text, tamano char(1),
    referencia text, descripcion text, paso text, intento int, motivo_espera text,
    tokens_estimados bigint, tokens_consumidos bigint, avance_pct numeric, excedido boolean,
    costo_usd numeric, iniciada timestamptz, ultima_senal timestamptz, orden int)
LANGUAGE sql STABLE AS $$
    SELECT g.id, g.rol, g.nombre, coalesce(a.modelo, g.modelo),
           CASE
               WHEN a.id IS NULL                          THEN 'libre'
               WHEN a.esperando_persona                   THEN 'esperando'
               WHEN a.ultima_senal < now() - p_umbral     THEN 'sin_respuesta'
               WHEN a.escalado                            THEN 'escalado'
               ELSE 'activo'
           END,
           a.id, a.proyecto_id, a.spec_id, s.tamano,
           a.referencia, a.descripcion, a.paso, a.intento, a.motivo_espera,
           a.tokens_estimados, a.tokens_consumidos,
           CASE WHEN a.tokens_estimados IS NOT NULL
                THEN round(least(100, a.tokens_consumidos * 100.0 / a.tokens_estimados), 1) END,
           coalesce(a.tokens_consumidos > a.tokens_estimados, false),
           a.costo_usd, a.iniciada, a.ultima_senal, g.orden
      FROM swf.agente g
      LEFT JOIN swf.asignacion a ON a.agente_id = g.id AND a.cerrada IS NULL
      LEFT JOIN swf.spec s ON s.id = a.spec_id
$$;

CREATE OR REPLACE FUNCTION swf.proyectos()
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'id', id, 'nombre', nombre, 'fase', fase, 'activo', activo)
             ORDER BY activo DESC, creado DESC), '[]'::jsonb)
      FROM swf.proyecto
$$;

-- Todo lo que dibuja el panel, en un solo documento JSON.
CREATE OR REPLACE FUNCTION swf.panel(p_proyecto text,
                                     p_umbral interval DEFAULT interval '2 minutes',
                                     p_eventos int DEFAULT 20)
RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH e AS (SELECT * FROM swf.v_epicas WHERE proyecto_id = p_proyecto),
     tot AS (
        SELECT sum(specs_total) AS specs_total, sum(specs_terminados) AS specs_terminados,
               sum(specs_en_curso) AS specs_en_curso,
               sum(puntos_total) AS pt, sum(puntos_terminados) AS ph, sum(puntos_en_curso) AS pc
          FROM e),
     ag AS (SELECT * FROM swf.agentes(p_umbral))
SELECT CASE WHEN p.id IS NULL THEN NULL ELSE jsonb_build_object(
    'generado', now(),
    'proyecto', jsonb_build_object(
        'id', p.id, 'nombre', p.nombre, 'fase', p.fase, 'configuracion', p.configuracion,
        'epicas', (SELECT count(*) FROM e),
        'specs_total', coalesce(t.specs_total, 0),
        'specs_terminados', coalesce(t.specs_terminados, 0),
        'specs_en_curso', coalesce(t.specs_en_curso, 0),
        'puntos_total', coalesce(t.pt, 0),
        'puntos_terminados', coalesce(t.ph, 0),
        'progreso_pct', CASE WHEN t.pt > 0 THEN round(t.ph * 100.0 / t.pt, 1) ELSE 0 END,
        'en_curso_pct', CASE WHEN t.pt > 0 THEN round(t.pc * 100.0 / t.pt, 1) ELSE 0 END,
        'costo_real_usd', (SELECT round(coalesce(sum(costo_usd), 0), 2)
                             FROM swf.asignacion WHERE proyecto_id = p.id),
        'costo_estimado_usd', p.costo_estimado_usd,
        'esperando_persona', (SELECT count(*) FROM ag WHERE ag.proyecto_id = p.id AND estado = 'esperando'),
        'escalados', (SELECT count(*) FROM ag WHERE ag.proyecto_id = p.id AND estado = 'escalado'),
        'sin_respuesta', (SELECT count(*) FROM ag WHERE ag.proyecto_id = p.id AND estado = 'sin_respuesta')),
    'agentes', (SELECT coalesce(jsonb_agg(to_jsonb(ag) - 'orden' ORDER BY ag.orden, ag.id), '[]')
                  FROM ag),
    'epicas', (SELECT coalesce(jsonb_agg(jsonb_build_object(
                    'id', id, 'nombre', nombre, 'sensible', sensible,
                    'specs_total', specs_total, 'specs_terminados', specs_terminados,
                    'specs_en_curso', specs_en_curso,
                    'avance_pct', CASE WHEN puntos_total > 0
                                  THEN round(puntos_terminados * 100.0 / puntos_total, 1) ELSE 0 END,
                    'en_curso_pct', CASE WHEN puntos_total > 0
                                  THEN round(puntos_en_curso * 100.0 / puntos_total, 1) ELSE 0 END,
                    'costo_real_usd', round(costo_real_usd, 2),
                    'costo_estimado_usd', round(costo_estimado_usd, 2))
                  ORDER BY orden, id), '[]') FROM e),
    'eventos', (SELECT coalesce(jsonb_agg(jsonb_build_object(
                    'ts', ts, 'tipo', tipo, 'texto', texto, 'agente_id', agente_id)
                  ORDER BY ts DESC, id DESC), '[]')
                  FROM (SELECT * FROM swf.evento WHERE proyecto_id = p.id
                         ORDER BY ts DESC, id DESC LIMIT p_eventos) ev)
) END
  FROM (SELECT 1) uno
  LEFT JOIN swf.proyecto p ON p.id = p_proyecto
  CROSS JOIN tot t
$$;

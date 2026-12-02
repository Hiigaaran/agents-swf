-- =============================================================================
-- Datos de ejemplo: la app móvil de corretaje a mitad de construcción
-- (docs/proyeccion-app-broker: 12 épicas, 82 specs, configuración Equilibrada).
-- Solo para probar el panel. Borra y recrea el proyecto "broker-demo".
--   psql ... -f sql/90_demo.sql
-- =============================================================================
BEGIN;
DELETE FROM swf.evento     WHERE proyecto_id = 'broker-demo';
DELETE FROM swf.asignacion WHERE proyecto_id = 'broker-demo';
DELETE FROM swf.spec       WHERE proyecto_id = 'broker-demo';
DELETE FROM swf.epica      WHERE proyecto_id = 'broker-demo';
DELETE FROM swf.proyecto   WHERE id = 'broker-demo';

INSERT INTO swf.proyecto (id, nombre, fase, configuracion, costo_estimado_usd)
VALUES ('broker-demo', 'App móvil de corretaje (demo)', 'construcción', 'Equilibrada', 121.03);

INSERT INTO swf.agente (id, rol, nombre, modelo, orden) VALUES
    ('req',   'requerimientos', 'Requerimientos',      'claude-sonnet-5-5', 1),
    ('arq',   'arquitecto',     'Arquitecto',          'claude-opus-5-5',   2),
    ('lider', 'lider',          'Líder de desarrollo', 'claude-sonnet-5-5', 3),
    ('dev-1', 'desarrollador',  'Desarrollador 1',     'deepseek-v4-pro',   4),
    ('dev-2', 'desarrollador',  'Desarrollador 2',     'deepseek-v4-pro',   5),
    ('qa',    'qa',             'QA',                  'deepseek-v4-flash', 6)
ON CONFLICT (id) DO UPDATE SET rol = EXCLUDED.rol, nombre = EXCLUDED.nombre,
                               modelo = EXCLUDED.modelo, orden = EXCLUDED.orden;

-- Épicas: tamaños S/M/L y cuántos specs ya están terminados.
CREATE TEMP TABLE demo_epica (orden int, id text, nombre text, s int, m int, l int,
                              sensible bool, hechos int) ON COMMIT DROP;
INSERT INTO demo_epica VALUES
    ( 1, 'kyc',   'Onboarding y KYC',                    2, 4, 2, true,  4),
    ( 2, 'auth',  'Autenticación y seguridad',           2, 3, 2, true,  6),
    ( 3, 'pagos', 'Depósitos y retiros',                 1, 3, 2, true,  0),
    ( 4, 'mkt',   'Datos de mercado en tiempo real',     2, 4, 2, false, 3),
    ( 5, 'ord',   'Órdenes y trading',                   2, 4, 4, true,  1),
    ( 6, 'port',  'Portafolio y rendimiento',            2, 3, 1, false, 2),
    ( 7, 'watch', 'Watchlists y alertas',                2, 3, 0, false, 0),
    ( 8, 'rep',   'Reportes y cumplimiento',             1, 3, 2, true,  0),
    ( 9, 'news',  'Noticias e investigación',            2, 2, 0, false, 0),
    (10, 'bo',    'Back-office',                         2, 3, 1, true,  0),
    (11, 'ds',    'Design system y UI móvil',            4, 5, 1, false, 10),
    (12, 'plat',  'Plataforma, CI/CD y observabilidad',  2, 3, 1, false, 5);

INSERT INTO swf.epica (id, proyecto_id, nombre, orden, sensible)
SELECT 'demo-' || id, 'broker-demo', nombre, orden, sensible FROM demo_epica;

-- Specs: tokens estimados de Dev + QA por tamaño (docs: S 1,15M · M 2,1M · L 4,15M)
-- y costo estimado con la configuración Equilibrada y retrabajo 1,3.
INSERT INTO swf.spec (id, proyecto_id, epica_id, titulo, tamano, tokens_estimados,
                      costo_estimado_usd, estado, terminado_en)
SELECT format('SPEC-%s', lpad(row_number() OVER (ORDER BY e.orden, x.n)::text, 3, '0')),
       'broker-demo', 'demo-' || e.id,
       format('%s · spec %s', e.nombre, x.n), x.t,
       CASE x.t WHEN 'S' THEN 1150000 WHEN 'M' THEN 2100000 ELSE 4150000 END,
       CASE x.t WHEN 'S' THEN 0.50 WHEN 'M' THEN 0.96 ELSE 1.91 END,
       CASE WHEN x.n <= e.hechos THEN 'terminado' ELSE 'pendiente' END,
       CASE WHEN x.n <= e.hechos THEN now() - (x.n || ' hours')::interval END
  FROM demo_epica e
  CROSS JOIN LATERAL (
      SELECT row_number() OVER () AS n, t FROM (
          SELECT 'S' AS t FROM generate_series(1, e.s)
          UNION ALL SELECT 'M' FROM generate_series(1, e.m)
          UNION ALL SELECT 'L' FROM generate_series(1, e.l)) z) x;

-- Lo que ya consumieron los specs terminados (una tarea cerrada por spec).
INSERT INTO swf.asignacion (agente_id, proyecto_id, spec_id, epica_id, referencia, descripcion,
                            paso, modelo, tokens_estimados, tokens_consumidos, costo_usd,
                            iniciada, ultima_senal, cerrada, resultado)
SELECT 'dev-1', proyecto_id, id, epica_id, id, titulo, 'terminado', 'deepseek-v4-pro',
       tokens_estimados, (tokens_estimados * 1.05)::bigint, costo_estimado_usd * 1.05,
       terminado_en - interval '50 minutes', terminado_en, terminado_en, 'terminada'
  FROM swf.spec WHERE proyecto_id = 'broker-demo' AND estado = 'terminado';

-- Trabajo en curso, con las funciones que usa el orquestador.
DO $$
DECLARE
    v_ord_m text; v_ord_s text; v_mkt_l text; a bigint;
BEGIN
    SELECT id INTO v_ord_m FROM swf.spec WHERE epica_id = 'demo-ord' AND tamano = 'M'
       AND estado = 'pendiente' ORDER BY id LIMIT 1;
    SELECT id INTO v_ord_s FROM swf.spec WHERE epica_id = 'demo-ord' AND tamano = 'S'
       AND estado = 'pendiente' ORDER BY id LIMIT 1;
    SELECT id INTO v_mkt_l FROM swf.spec WHERE epica_id = 'demo-mkt' AND tamano = 'L'
       AND estado = 'pendiente' ORDER BY id LIMIT 1;
    UPDATE swf.spec SET titulo = 'Validar saldo disponible antes de enviar una orden límite' WHERE id = v_ord_m;
    UPDATE swf.spec SET titulo = 'Cancelar una orden pendiente' WHERE id = v_ord_s;
    UPDATE swf.spec SET titulo = 'Reconexión del stream de cotizaciones' WHERE id = v_mkt_l;

    a := swf.iniciar_tarea('req', 'broker-demo', NULL, 'REQ-ORD-02',
        'Historias de órdenes stop y stop-limit con criterios de aceptación.',
        'redactando', NULL, 48000, 'demo-ord');
    PERFORM swf.registrar_consumo(a, 'claude-sonnet-5-5', 40000, 20000, 8000, 0.09);
    PERFORM swf.esperar_persona(a, 'Puerta humana 1: aprobar requisitos');

    a := swf.iniciar_tarea('arq', 'broker-demo', NULL, 'ADR-014',
        'Canal WebSocket para cotizaciones: reconexión, backpressure y límites por usuario.',
        'redactando ADR', NULL, 92000, 'demo-mkt');
    PERFORM swf.registrar_consumo(a, 'claude-opus-5-5', 64000, 32000, 8000, 0.21);

    a := swf.iniciar_tarea('lider', 'broker-demo', NULL, 'Épica Órdenes y trading',
        'Desglosando la épica en specs con criterios de aceptación y tamaño S/M/L.',
        'spec 6 de 10', NULL, 720000, 'demo-ord');
    PERFORM swf.registrar_consumo(a, 'claude-sonnet-5-5', 380000, 190000, 52000, 0.31);

    a := swf.iniciar_tarea('dev-1', 'broker-demo', v_ord_m, v_ord_m,
        'Validar saldo disponible antes de enviar una orden límite y mostrar el error en la UI.',
        'implementando', NULL, 2100000);
    PERFORM swf.registrar_consumo(a, 'deepseek-v4-pro', 1080000, 920000, 60000, 0.42);

    a := swf.iniciar_tarea('dev-2', 'broker-demo', v_mkt_l, v_mkt_l,
        'Reconexión del stream de cotizaciones tras perder la red.',
        'implementando', NULL, 4150000);
    PERFORM swf.registrar_consumo(a, 'deepseek-v4-pro', 3200000, 2700000, 170000, 0.88);
    PERFORM swf.escalar(a, 'claude-sonnet-5-5', 'falló 2 veces con V4 Pro');
    PERFORM swf.registrar_consumo(a, 'claude-sonnet-5-5', 900000, 760000, 40000, 0.24);
    PERFORM swf.senal(a, 'reintentando con Sonnet');

    a := swf.iniciar_tarea('qa', 'broker-demo', v_ord_s, v_ord_s,
        'Escribiendo los tests antes del código: cancelar una orden pendiente y su estado final.',
        'tests primero', NULL, 1150000);
    PERFORM swf.registrar_consumo(a, 'deepseek-v4-flash', 200000, 170000, 10000, 0.02);
END $$;
COMMIT;

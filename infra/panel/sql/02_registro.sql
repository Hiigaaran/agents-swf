-- =============================================================================
-- Funciones que usa el orquestador para registrar lo que hace la fábrica.
-- (infra/panel/swf_registro.py las envuelve en Python.)
--
-- Ciclo típico de un spec:
--   a := swf.iniciar_tarea('dev-1', 'broker', 'SPEC-043', 'SPEC-043', '...', 'implementando', 'codigo', 1500000)
--   swf.registrar_consumo(a, 'codigo', 42000, 36000, 900, 0.012)   -- tras cada llamada
--   swf.senal(a, 'corriendo tests')                                 -- latido / cambio de paso
--   swf.escalar(a, 'escalamiento', 'falló 2 veces')                 -- regla de escalamiento
--   swf.esperar_persona(a, 'puerta 2: revisión del PR') / swf.reanudar(a)
--   swf.cerrar_tarea(a, 'terminada')
--   swf.terminar_spec('SPEC-043')                                   -- CI verde + verificación QA
-- =============================================================================

CREATE OR REPLACE FUNCTION swf._evento(p_proyecto text, p_agente text, p_spec text,
                                       p_tipo text, p_texto text)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO swf.evento (proyecto_id, agente_id, spec_id, tipo, texto)
    VALUES (p_proyecto, p_agente, p_spec, p_tipo, p_texto)
$$;

-- Abre una tarea para un agente. Si tenía otra abierta, la cierra como "reemplazada".
CREATE OR REPLACE FUNCTION swf.iniciar_tarea(
    p_agente text, p_proyecto text, p_spec text, p_referencia text, p_descripcion text,
    p_paso text DEFAULT 'iniciando', p_modelo text DEFAULT NULL,
    p_tokens_estimados bigint DEFAULT NULL, p_epica text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    v_id bigint;
    v_modelo text;
    v_epica text := p_epica;
    v_nombre text;
BEGIN
    SELECT coalesce(p_modelo, modelo), nombre INTO v_modelo, v_nombre
      FROM swf.agente WHERE id = p_agente;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agente % no existe', p_agente;
    END IF;

    UPDATE swf.asignacion SET cerrada = now(), resultado = 'reemplazada'
     WHERE agente_id = p_agente AND cerrada IS NULL;

    IF p_spec IS NOT NULL THEN
        SELECT coalesce(v_epica, epica_id) INTO v_epica FROM swf.spec WHERE id = p_spec;
        UPDATE swf.spec SET estado = 'en_curso'
         WHERE id = p_spec AND estado = 'pendiente';
    END IF;

    INSERT INTO swf.asignacion (agente_id, proyecto_id, spec_id, epica_id, referencia,
                                descripcion, paso, modelo, tokens_estimados)
    VALUES (p_agente, p_proyecto, p_spec, v_epica, p_referencia,
            p_descripcion, p_paso, v_modelo, p_tokens_estimados)
    RETURNING id INTO v_id;

    PERFORM swf._evento(p_proyecto, p_agente, p_spec, 'tarea_iniciada',
        format('%s tomó %s: %s', v_nombre, p_referencia, p_descripcion));
    RETURN v_id;
END $$;

-- Latido. Con p_paso, además cambia el paso que muestra el panel.
CREATE OR REPLACE FUNCTION swf.senal(p_asignacion bigint, p_paso text DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    UPDATE swf.asignacion
       SET ultima_senal = now(), paso = coalesce(p_paso, paso)
     WHERE id = p_asignacion AND cerrada IS NULL
$$;

-- Suma el consumo de una llamada al modelo. También cuenta como latido.
CREATE OR REPLACE FUNCTION swf.registrar_consumo(
    p_asignacion bigint, p_modelo text, p_tokens_entrada bigint, p_tokens_cache bigint,
    p_tokens_salida bigint, p_costo_usd numeric)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO swf.consumo (asignacion_id, modelo, tokens_entrada, tokens_cache,
                             tokens_salida, costo_usd)
    VALUES (p_asignacion, p_modelo, p_tokens_entrada, p_tokens_cache,
            p_tokens_salida, p_costo_usd);
    UPDATE swf.asignacion
       SET tokens_consumidos = tokens_consumidos + p_tokens_entrada + p_tokens_salida,
           costo_usd = costo_usd + p_costo_usd,
           ultima_senal = now()
     WHERE id = p_asignacion;
END $$;

-- Regla de escalamiento: nuevo intento con otro modelo.
CREATE OR REPLACE FUNCTION swf.escalar(p_asignacion bigint, p_modelo text, p_motivo text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE a swf.asignacion;
BEGIN
    UPDATE swf.asignacion
       SET escalado = true, modelo = p_modelo, intento = intento + 1,
           ultima_senal = now()
     WHERE id = p_asignacion AND cerrada IS NULL
    RETURNING * INTO a;
    IF a.id IS NULL THEN RAISE EXCEPTION 'asignación % no está abierta', p_asignacion; END IF;
    PERFORM swf._evento(a.proyecto_id, a.agente_id, a.spec_id, 'escalada',
        format('%s escalado a %s (intento %s): %s', a.referencia, p_modelo, a.intento, p_motivo));
END $$;

-- Puerta humana u otra espera por una persona.
CREATE OR REPLACE FUNCTION swf.esperar_persona(p_asignacion bigint, p_motivo text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE a swf.asignacion;
BEGIN
    UPDATE swf.asignacion
       SET esperando_persona = true, motivo_espera = p_motivo, paso = p_motivo,
           ultima_senal = now()
     WHERE id = p_asignacion AND cerrada IS NULL
    RETURNING * INTO a;
    IF a.id IS NULL THEN RAISE EXCEPTION 'asignación % no está abierta', p_asignacion; END IF;
    PERFORM swf._evento(a.proyecto_id, a.agente_id, a.spec_id, 'espera_persona',
        format('%s espera a una persona: %s', a.referencia, p_motivo));
END $$;

CREATE OR REPLACE FUNCTION swf.reanudar(p_asignacion bigint, p_paso text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE a swf.asignacion;
BEGIN
    UPDATE swf.asignacion
       SET esperando_persona = false, motivo_espera = NULL,
           paso = coalesce(p_paso, paso), ultima_senal = now()
     WHERE id = p_asignacion AND cerrada IS NULL
    RETURNING * INTO a;
    IF a.id IS NULL THEN RAISE EXCEPTION 'asignación % no está abierta', p_asignacion; END IF;
    PERFORM swf._evento(a.proyecto_id, a.agente_id, a.spec_id, 'reanudada',
        format('%s continúa.', a.referencia));
END $$;

CREATE OR REPLACE FUNCTION swf.cerrar_tarea(p_asignacion bigint, p_resultado text DEFAULT 'terminada')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE a swf.asignacion;
BEGIN
    UPDATE swf.asignacion
       SET cerrada = now(), resultado = p_resultado, esperando_persona = false
     WHERE id = p_asignacion AND cerrada IS NULL
    RETURNING * INTO a;
    IF a.id IS NULL THEN RAISE EXCEPTION 'asignación % no está abierta', p_asignacion; END IF;
    PERFORM swf._evento(a.proyecto_id, a.agente_id, a.spec_id, 'tarea_' || p_resultado,
        format('%s: %s (%s).', a.referencia, p_resultado, to_char(a.costo_usd, 'FM990.00') || ' USD'));
END $$;

-- Un spec cuenta como terminado solo con CI en verde y la verificación de QA.
CREATE OR REPLACE FUNCTION swf.terminar_spec(p_spec text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE s swf.spec;
BEGIN
    UPDATE swf.spec SET estado = 'terminado', terminado_en = now()
     WHERE id = p_spec AND estado <> 'terminado'
    RETURNING * INTO s;
    IF s.id IS NULL THEN RETURN; END IF;
    PERFORM swf._evento(s.proyecto_id, NULL, s.id, 'spec_terminado',
        format('%s pasó CI y la verificación de QA: %s', s.id, s.titulo));
END $$;

-- Aviso en vivo al panel (LISTEN swf_panel). El payload es el id del proyecto.
CREATE OR REPLACE FUNCTION swf._notificar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('swf_panel', NEW.proyecto_id);
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS notificar ON swf.asignacion;
CREATE TRIGGER notificar AFTER INSERT OR UPDATE ON swf.asignacion
    FOR EACH ROW EXECUTE FUNCTION swf._notificar();
DROP TRIGGER IF EXISTS notificar ON swf.spec;
CREATE TRIGGER notificar AFTER INSERT OR UPDATE ON swf.spec
    FOR EACH ROW EXECUTE FUNCTION swf._notificar();
DROP TRIGGER IF EXISTS notificar ON swf.evento;
CREATE TRIGGER notificar AFTER INSERT ON swf.evento
    FOR EACH ROW EXECUTE FUNCTION swf._notificar();

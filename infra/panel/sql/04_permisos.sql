-- =============================================================================
-- Permisos: el panel solo lee; el orquestador escribe.
-- Los roles los crea scripts/panel-init.sh (con sus contraseñas).
-- =============================================================================
GRANT USAGE ON SCHEMA swf TO swf_panel, swf_orquestador;

GRANT SELECT ON ALL TABLES IN SCHEMA swf TO swf_panel;
GRANT EXECUTE ON FUNCTION swf.panel(text, interval, int), swf.proyectos(),
                          swf.agentes(interval), swf.puntos(char) TO swf_panel;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA swf TO swf_orquestador;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA swf TO swf_orquestador;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA swf TO swf_orquestador;

-- Las funciones nuevas no quedan abiertas a todos.
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA swf FROM PUBLIC;
GRANT EXECUTE ON FUNCTION swf.panel(text, interval, int), swf.proyectos(),
                          swf.agentes(interval), swf.puntos(char) TO swf_panel;

"""Cliente de registro para el orquestador de la fábrica.

Envuelve las funciones SQL de sql/02_registro.sql. Requiere `psycopg` (v3).

    from swf_registro import Registro

    reg = Registro(os.environ["SWF_DATABASE_URL"])   # rol swf_orquestador
    with reg.tarea("dev-1", "broker", spec="SPEC-043",
                   descripcion="Validar saldo antes de enviar una orden límite",
                   paso="implementando", tokens_estimados=2_100_000) as t:
        raw = cliente.chat.completions.with_raw_response.create(
            model="codigo", messages=msgs,
            extra_body={"metadata": {"tags": t.etiquetas}})   # cruza con el gasto de LiteLLM
        t.consumo_litellm(raw)          # tokens y costo de la llamada
        t.paso("corriendo tests")       # latido + paso visible en el panel
        ...
    # al salir sin error: tarea "terminada"; con excepción: "fallida".
    reg.terminar_spec("SPEC-043")       # solo con CI verde + verificación de QA

Las escrituras usan autocommit: el panel ve cada cambio al instante.
"""
from __future__ import annotations

import json
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Any, Iterator

import psycopg


class Registro:
    def __init__(self, dsn: str) -> None:
        self._conn = psycopg.connect(dsn, autocommit=True)

    def close(self) -> None:
        self._conn.close()

    def _f(self, sql: str, *args: Any) -> Any:
        fila = self._conn.execute(sql, args).fetchone()
        return fila[0] if fila else None

    # --- planificación (la escriben Líder y Arquitecto al desglosar) -------------
    def proyecto(self, id: str, nombre: str, *, fase: str = "planificación",
                 configuracion: str | None = None, costo_estimado_usd: float | None = None) -> None:
        self._conn.execute(
            """INSERT INTO swf.proyecto (id, nombre, fase, configuracion, costo_estimado_usd)
               VALUES (%s, %s, %s, %s, %s)
               ON CONFLICT (id) DO UPDATE SET nombre = EXCLUDED.nombre, fase = EXCLUDED.fase,
                   configuracion = EXCLUDED.configuracion,
                   costo_estimado_usd = EXCLUDED.costo_estimado_usd""",
            (id, nombre, fase, configuracion, costo_estimado_usd))

    def agente(self, id: str, rol: str, nombre: str, modelo: str, orden: int = 0) -> None:
        self._conn.execute(
            """INSERT INTO swf.agente (id, rol, nombre, modelo, orden) VALUES (%s, %s, %s, %s, %s)
               ON CONFLICT (id) DO UPDATE SET rol = EXCLUDED.rol, nombre = EXCLUDED.nombre,
                   modelo = EXCLUDED.modelo, orden = EXCLUDED.orden""",
            (id, rol, nombre, modelo, orden))

    def epica(self, id: str, proyecto: str, nombre: str, *, orden: int = 0,
              sensible: bool = False) -> None:
        self._conn.execute(
            """INSERT INTO swf.epica (id, proyecto_id, nombre, orden, sensible)
               VALUES (%s, %s, %s, %s, %s)
               ON CONFLICT (id) DO UPDATE SET nombre = EXCLUDED.nombre, orden = EXCLUDED.orden,
                   sensible = EXCLUDED.sensible""",
            (id, proyecto, nombre, orden, sensible))

    def spec(self, id: str, proyecto: str, epica: str | None, titulo: str, tamano: str,
             tokens_estimados: int, costo_estimado_usd: float | None = None) -> None:
        """La estimación del Líder: tamaño S/M/L y tokens de Dev + QA para todo el ciclo."""
        self._conn.execute(
            """INSERT INTO swf.spec (id, proyecto_id, epica_id, titulo, tamano,
                                     tokens_estimados, costo_estimado_usd)
               VALUES (%s, %s, %s, %s, %s, %s, %s)
               ON CONFLICT (id) DO UPDATE SET titulo = EXCLUDED.titulo, tamano = EXCLUDED.tamano,
                   tokens_estimados = EXCLUDED.tokens_estimados,
                   costo_estimado_usd = EXCLUDED.costo_estimado_usd""",
            (id, proyecto, epica, titulo, tamano, tokens_estimados, costo_estimado_usd))

    def terminar_spec(self, spec: str) -> None:
        self._f("SELECT swf.terminar_spec(%s)", spec)

    # --- ejecución ----------------------------------------------------------------
    def iniciar(self, agente: str, proyecto: str, *, descripcion: str, spec: str | None = None,
                referencia: str | None = None, paso: str = "iniciando", modelo: str | None = None,
                tokens_estimados: int | None = None, epica: str | None = None) -> "Tarea":
        ref = referencia or spec
        if not ref:
            raise ValueError("indica spec o referencia (p. ej. 'ADR-014')")
        id_ = self._f("SELECT swf.iniciar_tarea(%s, %s, %s, %s, %s, %s, %s, %s, %s)",
                      agente, proyecto, spec, ref, descripcion, paso, modelo,
                      tokens_estimados, epica)
        return Tarea(self, id_, agente, proyecto, spec, ref)

    @contextmanager
    def tarea(self, agente: str, proyecto: str, **kw: Any) -> Iterator["Tarea"]:
        t = self.iniciar(agente, proyecto, **kw)
        try:
            yield t
        except BaseException:
            t.cerrar("fallida")
            raise
        else:
            if not t.cerrada:
                t.cerrar("terminada")


@dataclass
class Tarea:
    reg: Registro
    id: int
    agente: str
    proyecto: str
    spec: str | None
    referencia: str
    cerrada: bool = field(default=False)

    @property
    def etiquetas(self) -> list[str]:
        """Etiquetas para la metadata de LiteLLM: cruzan su registro de gasto con la tarea."""
        tags = [f"swf-proyecto:{self.proyecto}", f"swf-agente:{self.agente}",
                f"swf-asignacion:{self.id}"]
        if self.spec:
            tags.append(f"swf-spec:{self.spec}")
        return tags

    def paso(self, paso: str | None = None) -> None:
        """Latido. Llamarlo al menos cada minuto mientras el agente trabaja."""
        self.reg._f("SELECT swf.senal(%s, %s)", self.id, paso)

    def consumo(self, modelo: str, tokens_entrada: int, tokens_salida: int,
                costo_usd: float, tokens_cache: int = 0) -> None:
        self.reg._f("SELECT swf.registrar_consumo(%s, %s, %s, %s, %s, %s)",
                    self.id, modelo, tokens_entrada, tokens_cache, tokens_salida, costo_usd)

    def consumo_litellm(self, raw: Any) -> None:
        """Registra una respuesta cruda del cliente OpenAI apuntado al gateway
        (`client.chat.completions.with_raw_response.create(...)`).
        LiteLLM informa el costo en la cabecera x-litellm-response-cost."""
        cuerpo = raw.parse()
        u = cuerpo.usage
        detalles = getattr(u, "prompt_tokens_details", None)
        cache = getattr(detalles, "cached_tokens", 0) or 0
        costo = float(raw.headers.get("x-litellm-response-cost") or 0)
        self.consumo(cuerpo.model, u.prompt_tokens, u.completion_tokens, costo, cache)

    def escalar(self, modelo: str, motivo: str) -> None:
        self.reg._f("SELECT swf.escalar(%s, %s, %s)", self.id, modelo, motivo)

    def esperar_persona(self, motivo: str) -> None:
        self.reg._f("SELECT swf.esperar_persona(%s, %s)", self.id, motivo)

    def reanudar(self, paso: str | None = None) -> None:
        self.reg._f("SELECT swf.reanudar(%s, %s)", self.id, paso)

    def cerrar(self, resultado: str = "terminada") -> None:
        if not self.cerrada:
            self.reg._f("SELECT swf.cerrar_tarea(%s, %s)", self.id, resultado)
            self.cerrada = True


if __name__ == "__main__":  # diagnóstico rápido: python swf_registro.py <dsn> <proyecto>
    import sys
    r = Registro(sys.argv[1])
    print(json.dumps(r._f("SELECT swf.panel(%s)", sys.argv[2]), indent=2, ensure_ascii=False,
                     default=str))

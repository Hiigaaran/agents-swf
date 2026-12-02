"""Panel de seguimiento de la fábrica de agentes (SWF).

Solo lee el esquema `swf` (ver ../sql). Toda la lógica de estado y progreso vive en
SQL (`swf.panel()`), así este servicio queda delgado:

  GET /api/proyectos                    lista de proyectos
  GET /api/proyectos/{id}/panel         todo lo que dibuja el panel (JSON)
  GET /api/proyectos/{id}/stream        lo mismo, en vivo por Server-Sent Events
  GET /healthz                          estado del servicio y la base de datos
  GET /                                 la página (static/)

Variables de entorno:
  DATABASE_URL       postgresql://swf_panel:...@litellm-db:5432/swf
  UMBRAL_SEGUNDOS    sin latido por más de esto => "sin respuesta" (por defecto 120)
  REFRESCO_SEGUNDOS  el stream reenvía al menos cada tantos segundos (por defecto 15)
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
from contextlib import asynccontextmanager
from datetime import timedelta
from pathlib import Path

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from psycopg import AsyncConnection
from psycopg_pool import AsyncConnectionPool

log = logging.getLogger("swf.panel")

DATABASE_URL = os.environ["DATABASE_URL"]
UMBRAL = timedelta(seconds=int(os.environ.get("UMBRAL_SEGUNDOS", "120")))
REFRESCO = float(os.environ.get("REFRESCO_SEGUNDOS", "15"))
ESTATICOS = Path(__file__).with_name("static")


class Avisos:
    """Escucha NOTIFY swf_panel y despierta a los streams del proyecto afectado."""

    def __init__(self) -> None:
        self._colas: dict[str, set[asyncio.Queue[None]]] = {}
        self._tarea: asyncio.Task[None] | None = None

    def suscribir(self, proyecto: str) -> asyncio.Queue[None]:
        cola: asyncio.Queue[None] = asyncio.Queue(maxsize=1)
        self._colas.setdefault(proyecto, set()).add(cola)
        return cola

    def desuscribir(self, proyecto: str, cola: asyncio.Queue[None]) -> None:
        self._colas.get(proyecto, set()).discard(cola)

    def _avisar(self, proyecto: str) -> None:
        for cola in self._colas.get(proyecto, ()):
            if cola.empty():  # varios avisos seguidos se juntan en uno
                cola.put_nowait(None)

    async def _escuchar(self) -> None:
        while True:
            try:
                async with await AsyncConnection.connect(DATABASE_URL, autocommit=True) as conn:
                    await conn.execute("LISTEN swf_panel")
                    log.info("escuchando swf_panel")
                    async for aviso in conn.notifies():
                        self._avisar(aviso.payload)
            except asyncio.CancelledError:
                raise
            except Exception:  # la base se reinició, la red se cortó, etc.
                log.exception("LISTEN se cayó; reintento en 5 s")
                await asyncio.sleep(5)

    def iniciar(self) -> None:
        self._tarea = asyncio.create_task(self._escuchar())

    async def detener(self) -> None:
        if self._tarea:
            self._tarea.cancel()
            try:
                await self._tarea
            except asyncio.CancelledError:
                pass


pool = AsyncConnectionPool(DATABASE_URL, min_size=1, max_size=5, open=False)
avisos = Avisos()


@asynccontextmanager
async def ciclo_de_vida(_: FastAPI):
    await pool.open()
    avisos.iniciar()
    yield
    await avisos.detener()
    await pool.close()


app = FastAPI(title="Panel SWF", lifespan=ciclo_de_vida)
app.mount("/static", StaticFiles(directory=ESTATICOS), name="static")


async def leer_panel(proyecto: str) -> dict | None:
    async with pool.connection() as conn:
        cur = await conn.execute("SELECT swf.panel(%s, %s)", (proyecto, UMBRAL))
        (panel,) = await cur.fetchone()
        return panel


@app.get("/", include_in_schema=False)
async def inicio() -> FileResponse:
    return FileResponse(ESTATICOS / "index.html")


@app.get("/healthz")
async def salud() -> JSONResponse:
    try:
        async with pool.connection() as conn:
            await conn.execute("SELECT 1")
        return JSONResponse({"ok": True})
    except Exception as e:  # noqa: BLE001
        return JSONResponse({"ok": False, "error": type(e).__name__}, status_code=503)


@app.get("/api/proyectos")
async def proyectos() -> list[dict]:
    async with pool.connection() as conn:
        cur = await conn.execute("SELECT swf.proyectos()")
        (lista,) = await cur.fetchone()
        return lista


@app.get("/api/proyectos/{proyecto}/panel")
async def panel(proyecto: str) -> dict:
    datos = await leer_panel(proyecto)
    if datos is None:
        raise HTTPException(404, f"no existe el proyecto {proyecto}")
    return datos


@app.get("/api/proyectos/{proyecto}/stream")
async def stream(proyecto: str, request: Request) -> StreamingResponse:
    if await leer_panel(proyecto) is None:
        raise HTTPException(404, f"no existe el proyecto {proyecto}")

    async def emitir():
        cola = avisos.suscribir(proyecto)
        try:
            while not await request.is_disconnected():
                datos = await leer_panel(proyecto)
                yield f"event: panel\ndata: {json.dumps(datos, ensure_ascii=False)}\n\n"
                try:
                    # Un aviso de la base o, si no hay, el refresco periódico
                    # (los latidos vencidos cambian el estado sin que nadie escriba).
                    await asyncio.wait_for(cola.get(), timeout=REFRESCO)
                    await asyncio.sleep(0.5)  # junta ráfagas de registros
                except asyncio.TimeoutError:
                    pass
        finally:
            avisos.desuscribir(proyecto, cola)

    return StreamingResponse(
        emitir(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )

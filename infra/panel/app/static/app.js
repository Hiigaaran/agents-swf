// Panel SWF: dibuja lo que devuelve /api/proyectos/{id}/panel y se mantiene al día por SSE.
"use strict";

const ESTADOS = {
  activo: "Activo",
  esperando: "Esperando persona",
  escalado: "Escalado",
  sin_respuesta: "Sin respuesta",
  libre: "Sin tarea",
};
const FILTROS = [
  ["todos", "Todos"],
  ["activo", "Activos"],
  ["esperando", "Esperando"],
  ["escalado", "Escalados"],
  ["sin_respuesta", "Sin respuesta"],
];

const num = new Intl.NumberFormat("es-CL", { maximumFractionDigits: 1 });
const usd = (v) => "US$" + new Intl.NumberFormat("es-CL", { minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(v || 0));
const tokens = (v) => {
  v = Number(v || 0);
  if (v >= 1e6) return num.format(v / 1e6) + "M";
  if (v >= 1e3) return num.format(Math.round(v / 1e3)) + "K";
  return String(v);
};
const hora = (ts) => new Date(ts).toLocaleTimeString("es-CL", { hour: "2-digit", minute: "2-digit", hour12: false });
function hace(ts) {
  const s = Math.max(0, (Date.now() - new Date(ts).getTime()) / 1000);
  if (s < 60) return "hace " + Math.round(s) + " s";
  if (s < 3600) return "hace " + Math.round(s / 60) + " min";
  const h = Math.floor(s / 3600);
  return "hace " + h + " h " + Math.round((s % 3600) / 60) + " min";
}

// Crea elementos sin innerHTML: todo lo que viene de la base se trata como texto.
function el(tag, attrs, ...hijos) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k === "class") n.className = v;
    else if (k === "style") n.style.cssText = v;
    else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else n.setAttribute(k, v === true ? "" : v);
  }
  for (const h of hijos.flat()) if (h !== null && h !== undefined) n.append(h);
  return n;
}
const $ = (id) => document.getElementById(id);

let filtro = "todos";
let ultimo = null;
let fuente = null;

function barra(pct, clase, extraPct, extraClase) {
  return el("div", { class: "barra" },
    el("div", { class: clase || "", style: `width:${Math.min(100, pct)}%` }),
    extraPct ? el("div", { class: extraClase || "en-curso", style: `width:${Math.min(100 - pct, extraPct)}%` }) : null);
}

function dibujarResumen(p) {
  $("p-nombre").textContent = p.nombre;
  $("p-detalle").textContent =
    `Fase: ${p.fase} · ${p.epicas} épicas · ${p.specs_total} specs` +
    (p.configuracion ? ` · configuración ${p.configuracion}` : "");
  $("p-pct").textContent = num.format(p.progreso_pct) + " %";
  $("p-barra").style.width = Math.min(100, p.progreso_pct) + "%";
  $("p-barra-curso").style.width = Math.min(100 - p.progreso_pct, p.en_curso_pct) + "%";
  $("p-barra-aria").setAttribute("aria-label",
    `${num.format(p.progreso_pct)} % terminado y ${num.format(p.en_curso_pct)} % en curso`);
  $("p-puntos").textContent =
    `${num.format(p.puntos_terminados)} de ${num.format(p.puntos_total)} puntos (S = 1, M = 2, L = 4, según el tamaño que asignó el Líder)` +
    ` · en curso: ${num.format(p.en_curso_pct)} % más`;

  $("c-specs").replaceChildren(String(p.specs_terminados), el("small", {}, ` / ${p.specs_total}`));
  $("c-costo").textContent = usd(p.costo_real_usd);
  $("c-costo-det").textContent = p.costo_estimado_usd
    ? `de ${usd(p.costo_estimado_usd)} (${num.format((p.costo_real_usd * 100) / p.costo_estimado_usd)} %) · progreso ${num.format(p.progreso_pct)} %`
    : "sin estimación de costo";
  const atencion = p.esperando_persona + p.escalados + p.sin_respuesta;
  $("c-atencion").textContent = String(atencion);
  $("c-atencion").classList.toggle("alerta", atencion > 0);
  $("c-atencion-det").textContent =
    `${p.esperando_persona} esperando persona · ${p.escalados} escalados · ${p.sin_respuesta} sin respuesta`;
}

function dibujarFiltros(agentes) {
  const cuenta = (e) => (e === "todos" ? agentes.length : agentes.filter((a) => a.estado === e).length);
  $("filtros").replaceChildren(...FILTROS.map(([id, etiqueta]) =>
    el("button", {
      type: "button",
      "aria-pressed": String(filtro === id),
      onclick: () => { filtro = id; if (ultimo) dibujar(ultimo); },
    }, `${etiqueta} (${cuenta(id)})`)));
}

function tarjetaAgente(a, proyecto) {
  const enOtro = a.proyecto_id && a.proyecto_id !== proyecto;
  let cuerpo;
  if (!a.asignacion_id) {
    cuerpo = el("p", { class: "vacio" }, "Sin tarea asignada.");
  } else {
    const pct = a.avance_pct === null ? null : Number(a.avance_pct);
    cuerpo = [
      el("div", {},
        el("div", { class: "ref" }, a.referencia + (a.tamano ? ` · tamaño ${a.tamano}` : "") + (enOtro ? ` · proyecto ${a.proyecto_id}` : "")),
        el("p", { class: "desc" }, a.descripcion)),
      el("div", { class: "progreso" },
        el("div", { class: "fila sutil" },
          el("span", {}, a.paso + (a.intento > 1 ? ` · intento ${a.intento}` : "")),
          el("span", {}, a.tokens_estimados
            ? `${tokens(a.tokens_consumidos)} de ${tokens(a.tokens_estimados)} tokens`
            : `${tokens(a.tokens_consumidos)} tokens`)),
        pct === null ? null : barra(pct, a.excedido ? "excedida" : "")),
      el("div", { class: "pie" },
        el("span", {}, `Inició ${hace(a.iniciada)}`),
        el("span", {}, `Último latido ${hace(a.ultima_senal)}`),
        el("span", {}, `Costo de la tarea: ${usd(a.costo_usd)}`)),
    ];
  }
  return el("article", { class: "agente" },
    el("div", { class: "cab" },
      el("div", {}, el("h3", {}, a.nombre), el("div", { class: "modelo" }, a.modelo)),
      el("span", { class: `estado ${a.estado}` }, ESTADOS[a.estado] || a.estado)),
    cuerpo);
}

function dibujarAgentes(agentes, proyecto) {
  dibujarFiltros(agentes);
  const visibles = agentes.filter((a) => filtro === "todos" || a.estado === filtro);
  $("agentes").replaceChildren(...(visibles.length
    ? visibles.map((a) => tarjetaAgente(a, proyecto))
    : [el("p", { class: "vacio" }, "Ningún agente en este estado.")]));
}

function dibujarEpicas(epicas) {
  $("epicas").replaceChildren(...epicas.map((e) => {
    const pct = Number(e.avance_pct);
    return el("tr", {},
      el("td", {}, e.nombre),
      el("td", { class: "mono" }, `${e.specs_terminados} / ${e.specs_total}`),
      el("td", {}, el("div", { class: "avance" },
        barra(pct, pct >= 100 ? "completa" : "", Number(e.en_curso_pct)),
        el("span", {}, num.format(pct) + " %"))),
      el("td", { class: "der mono" }, `${usd(e.costo_real_usd)} / ${usd(e.costo_estimado_usd)}`));
  }));
}

function dibujarEventos(eventos) {
  $("eventos").replaceChildren(...(eventos.length
    ? eventos.map((ev) => el("li", {}, el("time", { datetime: ev.ts }, hora(ev.ts)), el("span", {}, ev.texto)))
    : [el("li", { class: "vacio" }, "Todavía no hay actividad.")]));
}

function dibujar(panel) {
  ultimo = panel;
  dibujarResumen(panel.proyecto);
  dibujarAgentes(panel.agentes, panel.proyecto.id);
  dibujarEpicas(panel.epicas);
  dibujarEventos(panel.eventos);
  $("actualizado").textContent = `Actualizado a las ${hora(panel.generado)} · en vivo`;
}

function conectar(proyecto) {
  if (fuente) fuente.close();
  const url = `/api/proyectos/${encodeURIComponent(proyecto)}/stream`;
  fuente = new EventSource(url);
  fuente.addEventListener("panel", (e) => dibujar(JSON.parse(e.data)));
  fuente.onerror = () => {
    $("actualizado").textContent = "Sin conexión con el panel; reintentando…";
  };
}

async function iniciar() {
  const r = await fetch("/api/proyectos");
  if (!r.ok) {
    $("actualizado").textContent = "No se pudo leer la lista de proyectos.";
    return;
  }
  const proyectos = await r.json();
  const sel = $("proyecto");
  if (!proyectos.length) {
    sel.replaceChildren(el("option", {}, "Sin proyectos"));
    $("actualizado").textContent = "La fábrica todavía no registra proyectos.";
    return;
  }
  const pedido = new URLSearchParams(location.search).get("proyecto");
  sel.replaceChildren(...proyectos.map((p) => el("option", { value: p.id }, p.nombre + (p.activo ? "" : " (inactivo)"))));
  if (pedido && proyectos.some((p) => p.id === pedido)) sel.value = pedido;
  sel.addEventListener("change", () => {
    history.replaceState(null, "", `?proyecto=${encodeURIComponent(sel.value)}`);
    conectar(sel.value);
  });
  conectar(sel.value);
  // Los "hace N min" envejecen aunque no llegue nada nuevo.
  setInterval(() => { if (ultimo) dibujarAgentes(ultimo.agentes, ultimo.proyecto.id); }, 30000);
}

iniciar();

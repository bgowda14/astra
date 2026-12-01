"""The Second Brain map: a live, interactive view of everything Astra knows.

    http://<laptop's Tailscale address>:8000/brain

Only devices on your own Tailscale network can open it. (The building's
networks also use 100.x addresses, so we check against the actual list of
your Tailscale devices rather than the address range.)
"""

import json
import re
import subprocess
import time

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse

from . import config, knowledge

router = APIRouter()
# Set by main.py at startup. (Importing main here would get a fresh, empty copy
# of it, because the server runs as `python -m astra_core.main`.)
brain_source = lambda: None  # noqa: E731

PEOPLE = {"sir": config.OWNER_NAME, "ma'am": config.PARTNER_NAME, "household": "Home"}
_allowed: tuple[float, set[str]] = (0.0, set())


def _tailnet_ips() -> set[str]:
    """IP addresses of your own Tailscale devices (refreshed every minute)."""
    global _allowed
    stamp, ips = _allowed
    if time.time() - stamp < 60 and ips:
        return ips
    ips = {"127.0.0.1", "::1"}
    try:
        status = json.loads(subprocess.run(["tailscale", "status", "--json"], capture_output=True,
                                           text=True, timeout=5).stdout)
        for node in [status.get("Self", {}), *status.get("Peer", {}).values()]:
            ips.update(node.get("TailscaleIPs") or [])
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    _allowed = (time.time(), ips)
    return ips


def _private(request: Request) -> None:
    if (request.client.host if request.client else "") not in _tailnet_ips():
        raise HTTPException(status_code=404)


def parse_profile(text: str) -> list[dict]:
    """profile.md -> [{"person": "Alex", "topic": "Hobbies", "fact": "..."}]."""
    facts, person, topic = [], None, None
    for line in text.splitlines():
        if line.startswith("## "):
            head = line[3:].strip()
            person = head.split(":", 1)[1].strip() if ":" in head else head
            topic = None
        elif line.startswith("### "):
            topic = line[4:].strip()
        elif line.startswith("- ") and person:
            fact = re.sub(r"\*\*|`", "", line[2:].strip())
            facts.append({"person": person, "topic": topic or "About", "fact": fact})
    return facts


def build(brain) -> dict:
    """Nodes and links for the map, plus counts."""
    nodes = [{"id": "astra", "label": "Astra", "kind": "core"}]
    links = []

    seen: set[str] = {"astra"}

    def add(node_id, label, kind, parent, text=""):
        if node_id in seen:          # each node (and its link) only once
            return
        seen.add(node_id)
        nodes.append({"id": node_id, "label": label, "kind": kind, "text": text})
        links.append({"source": parent, "target": node_id})

    profile = parse_profile(knowledge.load())
    for name in PEOPLE.values():
        add(f"p:{name}", name, "person", "astra")
    for i, f in enumerate(profile):
        person = f["person"] if f["person"] in PEOPLE.values() else "Home"
        topic_id = f"t:{person}:{f['topic']}"
        add(topic_id, f["topic"], "topic", f"p:{person}")
        label = f["fact"] if len(f["fact"]) <= 48 else f["fact"][:46].rstrip() + "…"
        add(f"f:{i}", label, "fact", topic_id, f["fact"])

    learned = []
    if brain is not None:
        for owner, name in PEOPLE.items():
            for m in brain.all_for([owner], limit=500):
                learned.append({"person": name, "text": m.text, "when": m.created[:10], "source": m.source})
                add(f"m:{m.id}", m.text if len(m.text) <= 48 else m.text[:46].rstrip() + "…", "memory",
                    f"p:{name}", f"{m.text}\n\nLearned {m.created[:10]} ({'you told me' if m.source == 'told' else 'from a conversation'}).")
        for r in brain.upcoming(["sir", "ma'am", "household"], limit=20):
            add(f"r:{r.id}", f"⏰ {r.text}", "reminder", "astra", f"Reminder for {r.due:%a %b %d, %I:%M %p}: {r.text}")
    stats = brain.stats() if brain is not None else {}
    return {"nodes": nodes, "links": links, "learned": learned, "profile_facts": len(profile), "stats": stats}


@router.get("/brain/data")
async def brain_data(request: Request) -> JSONResponse:
    _private(request)
    return JSONResponse(build(brain_source()))


@router.get("/brain")
async def brain_page(request: Request) -> HTMLResponse:
    _private(request)
    lobes = {f"p:{name}": slot for slot, name in enumerate(PEOPLE.values())}
    return HTMLResponse(PAGE.replace("__LOBES__", json.dumps(lobes).replace("<", "\\u003c")))


PAGE = """<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Astra · Second Brain</title>
<script src="https://cdnjs.cloudflare.com/ajax/libs/d3/7.9.0/d3.min.js"></script>
<style>
  :root { --bg:#05060f; --panel:rgba(255,255,255,.06); --line:rgba(255,255,255,.10); --text:#eef2ff;
          --dim:rgba(238,242,255,.55); --cyan:#66d9ff; --violet:#9466ff; --pink:#f562db; --mint:#66f2bf; --amber:#ffb84d; }
  * { box-sizing:border-box } html,body { margin:0; height:100%; background:var(--bg); color:var(--text);
      font:15px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif; overflow:hidden }
  body::before { content:""; position:fixed; inset:0; pointer-events:none;
      background:radial-gradient(60% 50% at 30% 30%,rgba(60,80,255,.18),transparent),
                 radial-gradient(50% 50% at 75% 70%,rgba(180,60,220,.14),transparent) }
  header { position:fixed; top:18px; left:22px; z-index:2 }
  h1 { margin:0; font-size:26px; font-weight:700; letter-spacing:.2px }
  .sub { color:var(--cyan); font-size:11px; font-weight:600; letter-spacing:2px; text-transform:uppercase }
  .stats { margin-top:6px; color:var(--dim); font-size:13px }
  #search { position:fixed; top:20px; right:22px; z-index:2; width:min(260px,60vw); padding:9px 14px; border-radius:999px;
      border:1px solid var(--line); background:var(--panel); color:var(--text); backdrop-filter:blur(20px); outline:none }
  .legend { position:fixed; bottom:18px; left:22px; z-index:2; display:flex; gap:14px; flex-wrap:wrap; color:var(--dim); font-size:12px }
  .legend i { display:inline-block; width:9px; height:9px; border-radius:50%; margin-right:6px; vertical-align:middle }
  #panel { position:fixed; right:22px; bottom:22px; z-index:2; width:min(360px,calc(100vw - 44px)); max-height:45vh; overflow:auto;
      padding:16px 18px; border-radius:22px; border:1px solid var(--line); background:rgba(15,18,40,.72); backdrop-filter:blur(24px);
      display:none; white-space:pre-wrap }
  #panel .k { color:var(--cyan); font-size:11px; font-weight:600; letter-spacing:1.6px; text-transform:uppercase; margin-bottom:6px }
  svg { width:100vw; height:100vh; display:block }
  text { fill:var(--text); font-size:11px; pointer-events:none; paint-order:stroke; stroke:var(--bg); stroke-width:3px }
  @media (max-width:600px) { h1 { font-size:20px } .legend { bottom:auto; top:96px } }
</style></head><body>
<header><div class="sub">Astra</div><h1>Second Brain</h1><div class="stats" id="stats">Loading…</div></header>
<input id="search" placeholder="Search what Astra knows…" autocomplete="off">
<div class="legend">
  <span><i style="background:var(--cyan)"></i>People & home</span><span><i style="background:var(--violet)"></i>Topics</span>
  <span><i style="background:rgba(238,242,255,.55)"></i>From your profile</span><span><i style="background:var(--mint)"></i>Learned by Astra</span>
  <span><i style="background:var(--amber)"></i>Reminders</span></div>
<div id="panel"><div class="k" id="pk"></div><div id="pt"></div></div>
<svg id="map"></svg>
<script>
const colour = {core:"#ffffff", person:"#66d9ff", topic:"#9466ff", fact:"rgba(238,242,255,.55)", memory:"#66f2bf", reminder:"#ffb84d"};
const radius = {core:22, person:15, topic:8, fact:4.5, memory:7, reminder:6};
const kindName = {core:"Astra", person:"Person", topic:"Topic", fact:"From your profile", memory:"Learned by Astra", reminder:"Reminder"};
fetch("/brain/data").then(r => r.json()).then(data => {
  const s = data.stats || {};
  document.getElementById("stats").textContent =
    `${data.profile_facts} profile facts · ${data.learned.length} learned memories · ${s.conversations ?? 0} conversations`;
  const svg = d3.select("#map"), g = svg.append("g");
  const W = innerWidth, H = innerHeight;
  const zoom = d3.zoom().scaleExtent([0.15, 4]).on("zoom", e => g.attr("transform", e.transform));
  svg.call(zoom);
  // Three lobes: Astra in the middle; the two people and Home each get their own
  // direction, with their topics, facts and memories fanning out around them.
  const parent = {};
  data.links.forEach(l => { parent[l.target] = l.source; });
  const personOf = id => { while (id && !id.startsWith("p:")) id = parent[id]; return id; };
  const angle = Object.fromEntries(Object.entries(__LOBES__).map(([id, slot]) => [id, -Math.PI / 2 + slot * 2 * Math.PI / 3]));
  const ring = {core: 0, reminder: 90, person: 150, memory: 230, topic: 260, fact: 360};
  data.nodes.forEach(d => {
    const a = angle[personOf(d.id)] ?? 0;
    d.tx = W / 2 + ring[d.kind] * Math.cos(a);
    d.ty = H / 2 + ring[d.kind] * Math.sin(a);
    d.x = d.tx + (Math.random() - .5) * 60;
    d.y = d.ty + (Math.random() - .5) * 60;
  });
  const core = data.nodes.find(d => d.kind === "core");
  core.fx = W / 2; core.fy = H / 2;          // Astra stays in the middle
  const sim = d3.forceSimulation(data.nodes)
    .force("link", d3.forceLink(data.links).id(d => d.id).distance(l => l.target.kind === "fact" ? 34 : l.target.kind === "topic" ? 80 : 130).strength(0.5))
    .force("charge", d3.forceManyBody().strength(d => d.kind === "fact" ? -30 : -180))
    .force("x", d3.forceX(d => d.tx).strength(d => d.kind === "fact" ? 0.08 : 0.3))
    .force("y", d3.forceY(d => d.ty).strength(d => d.kind === "fact" ? 0.08 : 0.3))
    .force("collide", d3.forceCollide().radius(d => radius[d.kind] + 4));
  const link = g.append("g").selectAll("line").data(data.links).join("line")
    .attr("stroke", "rgba(255,255,255,.12)").attr("stroke-width", 1);
  const node = g.append("g").selectAll("circle").data(data.nodes).join("circle")
    .attr("r", d => radius[d.kind]).attr("fill", d => colour[d.kind])
    .attr("stroke", d => d.kind === "memory" ? "rgba(102,242,191,.5)" : "none").attr("stroke-width", 6)
    .style("cursor", "pointer")
    .call(d3.drag().on("start", (e, d) => { if (!e.active) sim.alphaTarget(.3).restart(); d.fx = d.x; d.fy = d.y; })
                   .on("drag", (e, d) => { d.fx = e.x; d.fy = e.y; })
                   .on("end", (e, d) => { if (!e.active) sim.alphaTarget(0); d.fx = null; d.fy = null; }))
    .on("click", (e, d) => show(d));
  const label = g.append("g").selectAll("text").data(data.nodes.filter(d => d.kind !== "fact")).join("text")
    .text(d => d.label).attr("dx", d => radius[d.kind] + 5).attr("dy", 4)
    .style("font-size", d => d.kind === "person" || d.kind === "core" ? "14px" : "11px")
    .style("font-weight", d => d.kind === "person" || d.kind === "core" ? 700 : 400);
  // Once the map settles, zoom so all of it fits on screen.
  sim.on("end", fit);
  setTimeout(fit, 2500);
  function fit() {
    const xs = data.nodes.map(d => d.x), ys = data.nodes.map(d => d.y);
    const x0 = Math.min(...xs) - 40, x1 = Math.max(...xs) + 160, y0 = Math.min(...ys) - 40, y1 = Math.max(...ys) + 40;
    const top = 90, k = Math.min(W / (x1 - x0), (H - top - 40) / (y1 - y0), 1.6);
    const t = d3.zoomIdentity.translate((W - k * (x0 + x1)) / 2, top + (H - top - k * (y0 + y1)) / 2).scale(k);
    svg.transition().duration(700).call(zoom.transform, t);
  }
  sim.on("tick", () => {
    link.attr("x1", d => d.source.x).attr("y1", d => d.source.y).attr("x2", d => d.target.x).attr("y2", d => d.target.y);
    node.attr("cx", d => d.x).attr("cy", d => d.y);
    label.attr("x", d => d.x).attr("y", d => d.y);
  });
  function show(d) {
    const p = document.getElementById("panel");
    document.getElementById("pk").textContent = kindName[d.kind];
    let body = d.text || d.label;
    const kids = n => data.links.filter(l => l.source.id === n.id).map(l => l.target);
    const line = k => "• " + (k.text || k.label).split("\\n")[0];
    if (d.kind === "topic") body = kids(d).map(line).join("\\n");
    if (d.kind === "person") {
      const parts = [];
      const learned = kids(d).filter(k => k.kind === "memory");
      if (learned.length) parts.push("LEARNED BY ASTRA\\n" + learned.map(line).join("\\n"));
      kids(d).filter(k => k.kind === "topic").forEach(t =>
        parts.push((t.label === "About" ? "ABOUT " + d.label : t.label).toUpperCase() + "\\n" + kids(t).map(line).join("\\n")));
      body = parts.join("\\n\\n");
    }
    document.getElementById("pt").textContent = body;
    p.style.display = "block";
  }
  document.getElementById("search").addEventListener("input", e => {
    const q = e.target.value.trim().toLowerCase();
    node.attr("opacity", d => !q || (d.text || d.label).toLowerCase().includes(q) ? 1 : .12);
    label.attr("opacity", d => !q || (d.text || d.label).toLowerCase().includes(q) ? 1 : .12);
    link.attr("opacity", q ? .25 : 1);
  });
});
</script></body></html>"""

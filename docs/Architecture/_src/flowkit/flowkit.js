/* flowkit:js:begin — 由 _src/flowkit/sync.py 从 flowkit.js 同步,别在页面里手改这一段 */
var FlowKit = (function () {
  "use strict";
  var KINDS = {
    island: { name: "岛(Swift)", color: "--accent" },
    kernel: { name: "内核(Rust)", color: "--k-kernel" },
    model:  { name: "模型调用", color: "--k-model" },
    store:  { name: "落盘", color: "--k-store" },
    det:    { name: "确定性代码", color: "--k-det" },
    ext:    { name: "外部", color: "--k-ext" },
    sensor: { name: "传感器", color: "--k-sensor" },
    user:   { name: "用户", color: "--k-user" },
    decide: { name: "判断", color: "--k-dec" },
    main:   { name: "主会话", color: "--accent" }
  };
  var STYLE_NAMES = { dashed: "异步或回流", dotted: "触发" };
  var NS = "http://www.w3.org/2000/svg";

  function textWidth(s, cjk, latin) {
    var w = 0;
    Array.from(String(s || "")).forEach(function (ch) { w += /[⺀-￿]/.test(ch) ? cjk : latin; });
    return w;
  }
  function kindOf(spec, k) {
    var base = KINDS[k] || { name: k, color: "--k-store" };
    var name = spec.kinds && spec.kinds[k] ? spec.kinds[k] : base.name;
    return { name: name, color: base.color };
  }

  // ---------- 流程图布局 ----------
  function layoutFlow(spec) {
    var nw = spec.nodeW || 156, nh = spec.nodeH || 56;
    var cw = spec.colW || nw + 64, rh = spec.rowH || 104;
    var padL = spec.bands ? 46 : 20, padT = 22;
    var warns = [], byId = {}, nodes = [], maxX = 0, maxY = 0;
    spec.nodes.forEach(function (n) {
      if (byId[n.id]) warns.push("重复节点 id " + n.id);
      var w = n.w || nw, h = n.h || nh;
      var cx = padL + n.c * cw + nw / 2, cy = padT + n.r * rh + nh / 2;
      var g = { id: n.id, n: n, cx: cx, cy: cy, w: w, h: h, x: cx - w / 2, y: cy - h / 2 };
      byId[n.id] = g; nodes.push(g);
      maxX = Math.max(maxX, g.x + w); maxY = Math.max(maxY, g.y + h);
      var lw = textWidth(n.label, 13.2, 7.6), sw = textWidth(n.sub, 10.6, 6.5);
      if (lw > w - 14) warns.push("节点 " + n.id + " 标题超宽(" + Math.round(lw) + " > " + (w - 14) + ")");
      if (sw > w - 12) warns.push("节点 " + n.id + " 副标题超宽(" + Math.round(sw) + " > " + (w - 12) + ")");
      if (!KINDS[n.kind]) warns.push("节点 " + n.id + " 未知 kind " + n.kind);
    });
    for (var i = 0; i < nodes.length; i++) for (var j = i + 1; j < nodes.length; j++) {
      var a = nodes[i], b = nodes[j];
      if (a.x < b.x + b.w + 8 && b.x < a.x + a.w + 8 && a.y < b.y + b.h + 8 && b.y < a.y + a.h + 8)
        warns.push("节点重叠或过近 " + a.id + " / " + b.id);
    }
    function port(g, side, off) {
      off = off || 0;
      if (side === "t") return [g.cx + off, g.y];
      if (side === "b") return [g.cx + off, g.y + g.h];
      if (side === "l") return [g.x, g.cy + off];
      return [g.x + g.w, g.cy + off];
    }
    var seen = {}, edges = [];
    spec.edges.forEach(function (e) {
      var a = byId[e.from], b = byId[e.to];
      if (!a || !b) { warns.push("连线端点不存在 " + e.from + ">" + e.to); return; }
      var id = e.id || e.from + ">" + e.to;
      if (seen[id]) id += "#" + (++seen[id]); else seen[id] = 1;
      var pts;
      if (e.pts) pts = e.pts;
      else {
        var dc = b.n.c - a.n.c, dr = b.n.r - a.n.r, out = e.out, inn = e.in;
        if (!out || !inn) {
          var o, t;
          if (dr === 0) { o = dc > 0 ? "r" : "l"; t = dc > 0 ? "l" : "r"; }
          else if (dc === 0) { o = dr > 0 ? "b" : "t"; t = dr > 0 ? "t" : "b"; }
          else if (e.route === "h") { o = dc > 0 ? "r" : "l"; t = dr > 0 ? "t" : "b"; }
          else { o = dr > 0 ? "b" : "t"; t = dr > 0 ? "t" : "b"; }
          out = out || o; inn = inn || t;
        }
        var p0 = port(a, out, e.ox), p1 = port(b, inn, e.ix);
        var oV = out === "t" || out === "b", iV = inn === "t" || inn === "b";
        if (oV && iV) {
          if (Math.abs(p0[0] - p1[0]) < 0.5 && out !== inn) pts = [p0, p1];
          else {
            var my = e.mid != null ? e.mid : out === inn ? (out === "b" ? Math.max(p0[1], p1[1]) + 26 : Math.min(p0[1], p1[1]) - 26) : (p0[1] + p1[1]) / 2;
            pts = [p0, [p0[0], my], [p1[0], my], p1];
          }
        } else if (!oV && !iV) {
          if (Math.abs(p0[1] - p1[1]) < 0.5 && out !== inn) pts = [p0, p1];
          else {
            var mx = e.mid != null ? e.mid : out === inn ? (out === "r" ? Math.max(p0[0], p1[0]) + 26 : Math.min(p0[0], p1[0]) - 26) : (p0[0] + p1[0]) / 2;
            pts = [p0, [mx, p0[1]], [mx, p1[1]], p1];
          }
        } else if (!oV) pts = [p0, [p1[0], p0[1]], p1];
        else pts = [p0, [p0[0], p1[1]], p1];
      }
      // 标签:放在最长那段的中点
      var best = 0, bi = 0;
      for (var k = 0; k < pts.length - 1; k++) {
        var len = Math.hypot(pts[k + 1][0] - pts[k][0], pts[k + 1][1] - pts[k][1]);
        if (len > best + 0.5) { best = len; bi = k; }
      }
      if (e.seg != null) bi = e.seg;
      var s0 = pts[bi], s1 = pts[bi + 1], lx, ly, anchor;
      var horiz = Math.abs(s1[1] - s0[1]) < Math.abs(s1[0] - s0[0]);
      if (horiz) { lx = (s0[0] + s1[0]) / 2; ly = s0[1] - 7; anchor = "middle"; }
      else { lx = s0[0] + 7; ly = (s0[1] + s1[1]) / 2 + 4; anchor = "start"; }
      if (e.lx != null) lx = e.lx;
      if (e.ly != null) ly = e.ly;
      if (e.anchor) anchor = e.anchor;
      var ed = { id: id, e: e, pts: pts, lx: lx, ly: ly, anchor: anchor };
      edges.push(ed);
      pts.forEach(function (p) { maxX = Math.max(maxX, p[0]); maxY = Math.max(maxY, p[1]); });
      // 自检:连线不穿过别的节点
      for (var s = 0; s < pts.length - 1; s++) {
        var q0 = pts[s], q1 = pts[s + 1], L = Math.hypot(q1[0] - q0[0], q1[1] - q0[1]), steps = Math.max(2, Math.ceil(L / 3));
        for (var u = 0; u <= steps; u++) {
          var px = q0[0] + (q1[0] - q0[0]) * u / steps, py = q0[1] + (q1[1] - q0[1]) * u / steps;
          var hit = nodes.filter(function (g) { return g.id !== e.from && g.id !== e.to && px > g.x + 1 && px < g.x + g.w - 1 && py > g.y + 1 && py < g.y + g.h - 1; });
          if (hit.length) { warns.push("连线 " + id + " 穿过节点 " + hit[0].id); s = pts.length; break; }
        }
      }
      if (e.label) {
        var tw = textWidth(e.label, 11.2, 6.4), bx = anchor === "middle" ? lx - tw / 2 : anchor === "end" ? lx - tw : lx;
        var box = { x: bx, y: ly - 10, w: tw, h: 13 };
        maxX = Math.max(maxX, box.x + box.w);
        nodes.forEach(function (g) {
          if (box.x < g.x + g.w && g.x < box.x + box.w && box.y < g.y + g.h && g.y < box.y + box.h)
            warns.push("连线 " + id + " 的标签压住节点 " + g.id);
        });
      }
    });
    var W = Math.ceil(spec.width || maxX + 20), H = Math.ceil(maxY + 22);
    var bands = (spec.bands || []).map(function (bd) {
      return { name: bd.name, y0: padT + bd.r0 * rh - (rh - nh) / 2 + 4, y1: padT + bd.r1 * rh + nh + (rh - nh) / 2 - 4 };
    });
    if (bands.length) { bands[0].y0 = Math.max(4, bands[0].y0); H = Math.max(H, Math.ceil(bands[bands.length - 1].y1 + 6)); }
    return { W: W, H: H, nodes: nodes, byId: byId, edges: edges, bands: bands, warns: warns };
  }

  // ---------- 时序图布局 ----------
  function layoutSeq(spec) {
    var aw = spec.nodeW || 140, ah = 46, cw = spec.colW || 190, rh = spec.rowH || 40;
    var padL = 20, padT = 18, warns = [], byId = {}, nodes = [];
    spec.actors.forEach(function (a, i) {
      var cx = padL + i * cw + aw / 2;
      var g = { id: a.id, n: a, cx: cx, cy: padT + ah / 2, w: aw, h: ah, x: cx - aw / 2, y: padT };
      byId[a.id] = g; nodes.push(g);
      if (textWidth(a.label, 13.2, 7.6) > aw - 12) warns.push("角色 " + a.id + " 标题超宽");
      if (textWidth(a.sub, 10.6, 6.5) > aw - 10) warns.push("角色 " + a.id + " 副标题超宽");
    });
    var y = padT + ah + 34, msgs = [];
    spec.msgs.forEach(function (m, i) {
      var a = byId[m.from], b = byId[m.to];
      if (!a || !b) { warns.push("消息端点不存在 " + m.from + ">" + m.to); return; }
      if (m.gap) y += m.gap;
      var self = a === b, pts, lx, ly, anchor;
      if (self) {
        pts = [[a.cx, y - 6], [a.cx + 34, y - 6], [a.cx + 34, y + 10], [a.cx + 4, y + 10]];
        lx = a.cx + 42; ly = y + 6; anchor = "start";
        if (textWidth(m.label, 11.2, 6.4) > cw - 50 && byId[spec.actors[Math.min(spec.actors.length - 1, spec.actors.indexOf(a.n) + 1)].id] !== a) warns.push("消息 " + (i + 1) + " 自环标签可能压到右侧生命线");
        y += 16;
      } else {
        var dir = b.cx > a.cx ? 1 : -1;
        pts = [[a.cx, y], [b.cx - dir * 3, y]];
        lx = (a.cx + b.cx) / 2; ly = y - 6; anchor = "middle";
        if (textWidth(m.label, 11.2, 6.4) > Math.abs(b.cx - a.cx) - 16) warns.push("消息 " + (i + 1) + " 标签比箭头长");
      }
      msgs.push({ i: i, m: m, pts: pts, lx: lx, ly: ly, anchor: anchor, y: y });
      y += rh;
    });
    var frames = (spec.frames || []).map(function (f) {
      var ms = msgs.slice(f.from, f.to + 1);
      if (!ms.length) { warns.push("frame " + f.label + " 范围为空"); return null; }
      var xs = [];
      ms.forEach(function (mm) { xs.push(byId[mm.m.from].cx, byId[mm.m.to].cx + (mm.m.from === mm.m.to ? 34 : 0)); });
      if (f.actors) f.actors.forEach(function (id) { xs.push(byId[id].cx); });
      var x0 = Math.min.apply(null, xs) - 56, x1 = Math.max.apply(null, xs) + 56;
      return { label: f.label, x: x0, y: ms[0].y - 30, w: x1 - x0, h: ms[ms.length - 1].y - ms[0].y + 44 };
    }).filter(Boolean);
    var W = padL + (spec.actors.length - 1) * cw + aw + 40, H = y + 6;
    frames.forEach(function (f) { W = Math.max(W, f.x + f.w + 8); });
    return { W: Math.ceil(W), H: Math.ceil(H), nodes: nodes, byId: byId, msgs: msgs, frames: frames, warns: warns, lifeEnd: y - rh + 20 };
  }

  function layout(spec) { return spec.type === "seq" ? layoutSeq(spec) : layoutFlow(spec); }

  // ---------- 渲染 ----------
  function el(tag, attrs, parent) {
    var e = document.createElementNS(NS, tag);
    for (var k in attrs) e.setAttribute(k, attrs[k]);
    if (parent) parent.appendChild(e);
    return e;
  }
  function v(name) { return "var(" + name + ")"; }
  function esc(s) { return String(s).replace(/[&<>]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;" }[c]; }); }
  function rich(s) { return esc(s).replace(/`([^`]+)`/g, "<code>$1</code>"); }
  function pathFor(pts) {
    if (pts.length === 2) return "M" + pts[0] + "L" + pts[1];
    var d = "M" + pts[0][0] + "," + pts[0][1];
    for (var i = 1; i < pts.length - 1; i++) {
      var p = pts[i - 1], c = pts[i], n = pts[i + 1];
      var l1 = Math.hypot(c[0] - p[0], c[1] - p[1]) || 1, l2 = Math.hypot(n[0] - c[0], n[1] - c[1]) || 1;
      var a1 = Math.min(10, l1 / 2), a2 = Math.min(10, l2 / 2);
      d += "L" + (c[0] - (c[0] - p[0]) / l1 * a1) + "," + (c[1] - (c[1] - p[1]) / l1 * a1);
      d += "Q" + c[0] + "," + c[1] + " " + (c[0] + (n[0] - c[0]) / l2 * a2) + "," + (c[1] + (n[1] - c[1]) / l2 * a2);
    }
    var last = pts[pts.length - 1];
    return d + "L" + last[0] + "," + last[1];
  }
  function drawNode(svg, spec, g) {
    var n = g.n, k = kindOf(spec, n.kind);
    var grp = el("g", { class: "node", "data-id": g.id, tabindex: "0", role: "button", "aria-label": n.label + "," + k.name }, svg);
    var stroke = v(k.color), fill = n.kind === "main" ? v("--accent-soft") : v("--surface");
    var shape;
    if (n.kind === "decide") {
      var x = g.x, y = g.y, w = g.w, h = g.h, c = 14;
      shape = el("path", { class: "shape", d: "M" + (x + c) + "," + y + "H" + (x + w - c) + "L" + (x + w) + "," + (y + h / 2) + "L" + (x + w - c) + "," + (y + h) + "H" + (x + c) + "L" + x + "," + (y + h / 2) + "Z", fill: fill, stroke: stroke, "stroke-width": 1.6 }, grp);
    } else {
      var r = n.kind === "model" ? g.h / 2 : n.kind === "store" ? 3 : 7;
      shape = el("rect", { class: "shape", x: g.x, y: g.y, width: g.w, height: g.h, rx: r, fill: fill, stroke: stroke, "stroke-width": n.kind === "main" || n.kind === "user" ? 2 : 1.6 }, grp);
      if (n.kind === "ext") shape.setAttribute("stroke-dasharray", "5 3");
      if (n.kind === "store") el("line", { x1: g.x, y1: g.y + 7, x2: g.x + g.w, y2: g.y + 7, stroke: stroke, "stroke-width": 1.2 }, grp);
      if (n.kind === "kernel") el("rect", { x: g.x + 3.5, y: g.y + 3.5, width: g.w - 7, height: g.h - 7, rx: 5, fill: "none", stroke: stroke, "stroke-width": 1 }, grp);
    }
    var dy = n.kind === "store" ? 3 : 0;
    var l = el("text", { class: "label", x: g.cx, y: n.sub ? g.cy - 3 + dy : g.cy + 5 + dy / 2, "text-anchor": "middle" }, grp);
    l.textContent = n.label;
    if (n.sub) { var s = el("text", { class: "sub", x: g.cx, y: g.cy + 14 + dy, "text-anchor": "middle" }, grp); s.textContent = n.sub; }
    return grp;
  }

  function mountOne(fig, spec) {
    var L = layout(spec);
    if (L.warns.length && window.console) console.warn("[flowkit] " + fig.dataset.graph + "\n  " + L.warns.join("\n  "));
    fig.classList.add("graph-card");
    fig.innerHTML = "";
    var top = document.createElement("div"); top.className = "graph-top"; fig.appendChild(top);
    var title = document.createElement("div"); title.className = "graph-title"; title.textContent = spec.title || ""; top.appendChild(title);
    var legend = document.createElement("div"); legend.className = "legend"; top.appendChild(legend);
    var scroll = document.createElement("div"); scroll.className = "graph-scroll"; fig.appendChild(scroll);
    var svg = el("svg", { class: "fk", viewBox: "0 0 " + L.W + " " + L.H, role: "img", "aria-label": spec.title || "流程图" });
    svg.style.minWidth = Math.round(Math.min(L.W, 980) * 0.78) + "px";
    svg.style.maxWidth = L.W * 1.15 + "px";
    scroll.appendChild(svg);
    var defs = el("defs", {}, svg), uid = "fk-" + fig.dataset.graph;
    [["a", "--edge"], ["al", "--accent"]].forEach(function (m) {
      var mk = el("marker", { id: uid + "-" + m[0], viewBox: "0 0 10 10", refX: "9", refY: "5", markerWidth: "7", markerHeight: "7", orient: "auto-start-reverse" }, defs);
      el("path", { d: "M0,0 L10,5 L0,10 z", fill: v(m[1]) }, mk);
    });
    var ARROW = "url(#" + uid + "-a)", ARROW_LIT = "url(#" + uid + "-al)";
    var edgeEls = {}, nodeEls = {}, usedKinds = [], usedStyles = {};
    var isSeq = spec.type === "seq";

    if (!isSeq) {
      L.bands.forEach(function (b, i) {
        el("rect", { x: 0, y: b.y0, width: L.W, height: b.y1 - b.y0, fill: i % 2 ? "transparent" : v("--band"), rx: 6 }, svg);
        var chars = Array.from(b.name), st = 15;
        var t = el("text", { class: "band-label", x: 16, y: (b.y0 + b.y1) / 2 - (chars.length - 1) * st / 2, "text-anchor": "middle", "dominant-baseline": "central" }, svg);
        chars.forEach(function (ch, i) { var ts = el("tspan", { x: 16, dy: i === 0 ? 0 : st }, t); ts.textContent = ch; });
      });
      L.edges.forEach(function (ed) {
        var e = ed.e;
        if (e.style) usedStyles[e.style] = 1;
        var g = el("g", { class: "edge" + (e.style ? " " + e.style : ""), "data-id": ed.id }, svg);
        var p = el("path", { d: pathFor(ed.pts) }, g);
        if (!e.noArrow) p.setAttribute("marker-end", ARROW);
        if (e.label) { var t = el("text", { x: ed.lx, y: ed.ly, "text-anchor": ed.anchor }, g); t.textContent = e.label; }
        edgeEls[ed.id] = { g: g, from: e.from, to: e.to };
      });
    } else {
      L.nodes.forEach(function (g) { el("line", { class: "life", x1: g.cx, y1: g.y + g.h, x2: g.cx, y2: L.lifeEnd }, svg); });
      L.frames.forEach(function (f) {
        var g = el("g", { class: "frame" }, svg);
        el("rect", { x: f.x, y: f.y, width: f.w, height: f.h, rx: 6 }, g);
        var t = el("text", { x: f.x + 8, y: f.y + 14 }, g); t.textContent = f.label;
      });
      L.msgs.forEach(function (mm) {
        var m = mm.m;
        if (m.style) usedStyles[m.style] = 1;
        var g = el("g", { class: "msg edge" + (m.style ? " " + m.style : ""), "data-id": "m" + mm.i }, svg);
        var p = el("path", { d: pathFor(mm.pts) }, g);
        p.setAttribute("marker-end", ARROW);
        var t = el("text", { x: mm.lx, y: mm.ly, "text-anchor": mm.anchor }, g);
        t.textContent = m.label;
        var nx = m.from === m.to ? mm.pts[0][0] - 8 : Math.min(mm.pts[0][0], mm.pts[1][0]) - 0;
        var num = el("text", { class: "num", x: m.from === m.to ? nx : mm.pts[0][0] + (mm.pts[1][0] > mm.pts[0][0] ? 4 : -4), y: mm.y + 13, "text-anchor": m.from === m.to ? "end" : mm.pts[1][0] > mm.pts[0][0] ? "start" : "end" }, g);
        num.textContent = String(mm.i + 1);
        edgeEls["m" + mm.i] = { g: g, from: m.from, to: m.to };
      });
    }
    L.nodes.forEach(function (g) {
      nodeEls[g.id] = drawNode(svg, spec, g);
      if (usedKinds.indexOf(g.n.kind) < 0) usedKinds.push(g.n.kind);
    });

    // 图例
    usedKinds.forEach(function (key) {
      var k = kindOf(spec, key), span = document.createElement("span");
      var sw = document.createElementNS(NS, "svg");
      sw.setAttribute("width", "22"); sw.setAttribute("height", "14"); sw.setAttribute("aria-hidden", "true");
      var fill = key === "main" ? v("--accent-soft") : v("--surface");
      var shp = key === "decide"
        ? el("path", { d: "M5,1H17L21,7L17,13H5L1,7Z", fill: fill, stroke: v(k.color), "stroke-width": 1.6 }, sw)
        : el("rect", { x: 1, y: 1, width: 20, height: 12, rx: key === "model" ? 6 : key === "store" ? 1 : 3, fill: fill, stroke: v(k.color), "stroke-width": 1.6 }, sw);
      if (key === "ext") shp.setAttribute("stroke-dasharray", "3 2");
      span.appendChild(sw); span.appendChild(document.createTextNode(k.name)); legend.appendChild(span);
    });
    Object.keys(usedStyles).forEach(function (st) {
      var span = document.createElement("span"), sw = document.createElementNS(NS, "svg");
      sw.setAttribute("width", "26"); sw.setAttribute("height", "10"); sw.setAttribute("aria-hidden", "true");
      el("line", { x1: 1, y1: 5, x2: 25, y2: 5, stroke: v("--edge"), "stroke-width": st === "dotted" ? 1.8 : 1.4, "stroke-dasharray": st === "dotted" ? "1.5 3.5" : "5 4", "stroke-linecap": "round" }, sw);
      span.appendChild(sw);
      span.appendChild(document.createTextNode((spec.styleNames && spec.styleNames[st]) || STYLE_NAMES[st] || st));
      legend.appendChild(span);
    });

    // 步进与详情
    var steps = spec.steps;
    if (isSeq && !steps) steps = L.msgs.map(function (mm) {
      return { text: mm.m.note || mm.m.label, nodes: [mm.m.from, mm.m.to], edges: ["m" + mm.i], key: mm.m.to };
    });
    var caption = null, stepIdx = -1;
    var intro = spec.intro || (steps && steps.length ? "按「下一步」沿流程走一遍,或点任一节点看它做什么、代码在哪。" : "点任一节点看它做什么、代码在哪。");
    if (steps && steps.length) {
      var bar = document.createElement("div"); bar.className = "steps"; fig.appendChild(bar);
      var prev = document.createElement("button"); prev.type = "button"; prev.textContent = "上一步"; bar.appendChild(prev);
      var next = document.createElement("button"); next.type = "button"; next.textContent = "下一步"; bar.appendChild(next);
      var reset = document.createElement("button"); reset.type = "button"; reset.textContent = "全部显示"; bar.appendChild(reset);
      caption = document.createElement("div"); caption.className = "step-caption"; caption.setAttribute("aria-live", "polite"); bar.appendChild(caption);
      caption.textContent = intro;
      next.addEventListener("click", function () { showStep(stepIdx + 1); });
      prev.addEventListener("click", function () { showStep(stepIdx < 0 ? steps.length - 1 : stepIdx - 1); });
      reset.addEventListener("click", function () { highlight(null, null); stepIdx = -1; caption.textContent = intro; clearSel(); });
    }
    var detail = document.createElement("div"); detail.className = "detail"; fig.appendChild(detail);
    function clearSel() { Object.keys(nodeEls).forEach(function (k) { nodeEls[k].classList.remove("sel"); }); }
    function showDetail(id) {
      var g = L.byId[id]; if (!g) return;
      var n = g.n;
      Object.keys(nodeEls).forEach(function (k) { nodeEls[k].classList.toggle("sel", k === id); });
      detail.innerHTML = "<h3>" + esc(n.label) + '<span class="kind-tag">' + esc(kindOf(spec, n.kind).name) + "</span></h3>" +
        (n.what && n.what.length ? "<ul>" + n.what.map(function (w) { return "<li>" + rich(w) + "</li>"; }).join("") + "</ul>" : "") +
        (n.refs && n.refs.length ? '<div class="refs">' + n.refs.map(esc).map(function (r) { return "<span>" + r + "</span>"; }).join("") + "</div>" : "");
    }
    function highlight(nodes, edges) {
      var all = !nodes;
      Object.keys(nodeEls).forEach(function (k) { nodeEls[k].classList.toggle("dim", !all && nodes.indexOf(k) < 0); });
      Object.keys(edgeEls).forEach(function (k) {
        var on = !all && edges.indexOf(k) >= 0, g = edgeEls[k].g;
        g.classList.toggle("dim", !all && !on);
        g.classList.toggle("lit", on);
        var p = g.querySelector("path");
        if (p.hasAttribute("marker-end")) p.setAttribute("marker-end", on ? ARROW_LIT : ARROW);
      });
    }
    function edgesAmong(nodes) {
      return Object.keys(edgeEls).filter(function (k) { return nodes.indexOf(edgeEls[k].from) >= 0 && nodes.indexOf(edgeEls[k].to) >= 0; });
    }
    function showStep(i) {
      stepIdx = (i + steps.length) % steps.length;
      var s = steps[stepIdx];
      highlight(s.nodes, s.edges || edgesAmong(s.nodes));
      caption.innerHTML = '<b class="mono">' + (stepIdx + 1) + "/" + steps.length + "</b> " + rich(s.text);
      showDetail(s.key || s.nodes[s.nodes.length - 1]);
    }
    function focusNode(id) {
      var es = Object.keys(edgeEls).filter(function (k) { return edgeEls[k].from === id || edgeEls[k].to === id; });
      var ns = [id];
      es.forEach(function (k) { ns.push(edgeEls[k].from, edgeEls[k].to); });
      highlight(ns, es);
      showDetail(id);
      stepIdx = -1;
      if (caption) caption.textContent = "已选中「" + L.byId[id].n.label + "」,亮起的是它的进出连线。";
    }
    Object.keys(nodeEls).forEach(function (id) {
      var g = nodeEls[id];
      g.addEventListener("click", function () { focusNode(id); });
      g.addEventListener("keydown", function (ev) { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); focusNode(id); } });
    });
    var start = spec.start || (L.nodes[0] && L.nodes[0].id);
    showDetail(start); clearSel();
  }

  function mount(graphs) {
    document.querySelectorAll("figure[data-graph]").forEach(function (fig) {
      var spec = graphs[fig.dataset.graph];
      if (!spec) { console.warn("[flowkit] 缺图 " + fig.dataset.graph); return; }
      try { mountOne(fig, spec); } catch (err) { console.error("[flowkit] " + fig.dataset.graph, err); }
    });
  }
  return { mount: mount, layout: layout, KINDS: KINDS };
})();
/* flowkit:js:end */

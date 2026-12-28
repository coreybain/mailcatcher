#if os(macOS)
// Runs in the app's own content world. The email's page has no scripts and
// can't see or call any of this.
enum CanvasScript {
    static let source = #"""
    (() => {
      if (window.mc) return;
      const post = (kind, value) => window.webkit.messageHandlers.canvas.postMessage({kind, value});
      const SKIP = "mc-layer";
      // Privacy and Images Off add elements of their own. Paths never count them.
      const ours = e => e.tagName.startsWith("MC-");
      const kids = e => [...e.children].filter(c => !ours(c));
      const find = path => {
        let e = document.body;
        if (path) for (const n of path.split(".")) { e = e && kids(e)[+n]; }
        return e || null;
      };
      const pathOf = e => {
        const out = [];
        while (e && e !== document.body) {
          const p = e.parentElement; if (!p) return null;
          out.unshift(kids(p).indexOf(e)); e = p;
        }
        return e ? out.join(".") : null;
      };
      const round = n => Math.round(n * 100) / 100;
      // Older WebKit reports sizes inside a zoomed body in the body's own units.
      const unit = () => { const w = document.body.getBoundingClientRect().width; return (w ? document.documentElement.getBoundingClientRect().width / w : 1) / state.scale; };
      const onPage = r => { const u = unit(); return {x: round(r.left * u + scrollX), y: round(r.top * u + scrollY), width: round(r.width * u), height: round(r.height * u)}; };
      // The email's own width, whatever size it is drawn at.
      const across = () => state.layout || innerWidth;
      const rectOf = e => onPage(e.getBoundingClientRect());

      // Colours
      const parse = s => { const m = (s || "").match(/[\d.]+/g); return m ? [+m[0], +m[1], +m[2], m.length > 3 ? +m[3] : 1] : [0, 0, 0, 0]; };
      const over = (a, b) => { const t = a[3]; return [0, 1, 2].map(i => a[i] * t + b[i] * (1 - t)).concat(1); };
      const lum = c => { const f = c.slice(0, 3).map(x => { x /= 255; return x <= .04045 ? x / 12.92 : ((x + .055) / 1.055) ** 2.4; }); return .2126 * f[0] + .7152 * f[1] + .0722 * f[2]; };
      const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p); return (x + .05) / (y + .05); };
      const hex = c => "#" + c.slice(0, 3).map(x => Math.round(x).toString(16).padStart(2, "0")).join("");
      const toHSL = ([r, g, b]) => { r /= 255; g /= 255; b /= 255; const hi = Math.max(r, g, b), lo = Math.min(r, g, b), l = (hi + lo) / 2, d = hi - lo; if (!d) return [0, 0, l]; const s = d / (1 - Math.abs(2 * l - 1)); const h = hi === r ? ((g - b) / d) % 6 : hi === g ? (b - r) / d + 2 : (r - g) / d + 4; return [h * 60, s, l]; };
      const fromHSL = ([h, s, l]) => { const c = (1 - Math.abs(2 * l - 1)) * s, x = c * (1 - Math.abs((((h / 60) % 2) + 2) % 2 - 1)), m = l - c / 2, k = Math.floor(((h % 360) + 360) % 360 / 60); return [[c, x, 0], [x, c, 0], [0, c, x], [0, x, c], [x, 0, c], [c, 0, x]][k].map(v => (v + m) * 255).concat(1); };
      const behind = e => {
        const layers = []; let known = true;
        for (let n = e; n; n = n.parentElement) {
          const s = getComputedStyle(n);
          if (s.backgroundImage !== "none") known = false;
          const c = parse(s.backgroundColor); if (c[3] > 0) layers.push(c); if (c[3] === 1) break;
        }
        return {color: layers.reverse().reduce((under, c) => over(c, under), [255, 255, 255, 1]), known};
      };
      const passing = (fg, bg, need) => {
        const [h, s, l] = toHSL(fg), down = lum(bg) > .18;
        for (let i = 0; i <= 100; i++) { const t = down ? l - i / 100 : l + i / 100; if (t < 0 || t > 1) break; const c = fromHSL([h, s, t]).map(Math.round); if (contrast(c, bg) >= need) return hex(c); }
        return down ? "#000000" : "#ffffff";
      };
      const settle = () => document.getAnimations().forEach(a => a.finish());
      const measure = path => {
        const e = find(path); if (!e) return null; settle();
        const s = getComputedStyle(e), size = parseFloat(s.fontSize), bold = +s.fontWeight >= 700, need = size >= 24 || (bold && size >= 18.66) ? 3 : 4.5;
        const bg = behind(e), fg = over(parse(s.color), bg.color);
        return {ratio: round(contrast(fg, bg.color)), need, size, color: hex(fg), background: hex(bg.color), known: bg.known, suggested: passing(fg, bg.color, need)};
      };

      // Dark mode, the way many mail apps do it: light backgrounds go dark, dark
      // text on them goes light, pictures stay. Original values are kept aside.
      const kept = new Map();
      // Each touched element's own style text. Setting a style rewrites its colours.
      const written = new Map();
      const keep = (e, prop) => { if (!written.has(e)) written.set(e, e.getAttribute("style")); const k = kept.get(e) || {}; if (!(prop in k)) k[prop] = [e.style.getPropertyValue(prop), e.style.getPropertyPriority(prop)]; kept.set(e, k); };
      const put = (e, prop, value) => { keep(e, prop); e.style.setProperty(prop, value, "important"); };
      const restore = () => { for (const [e, k] of kept) for (const p in k) k[p][0] ? e.style.setProperty(p, k[p][0], k[p][1]) : e.style.removeProperty(p); kept.clear(); };
      // White becomes #18191c and a pale panel stays a little lighter than it.
      const night = c => { const [h, s, l] = toHSL(c), t = .102 + Math.min(.25, (1 - l) * 1.8); return hex(fromHSL(s < .02 || l > .99 ? [225, .08, t] : [h, Math.min(s, .5) * (l > .93 ? .3 : 1), t])); };
      const lit = c => { const [h, s, l] = toHSL(c); return hex(fromHSL([h, Math.min(s, .6), Math.min(.95, 1.06 - .9 * l)])); };
      // An email with dark rules of its own gets exactly those, as in Apple Mail.
      const nightRules = document.querySelector("style[data-mail=dark]");
      const darken = () => {
        if (nightRules) { for (const [k, v] of [["background", "#18191c"], ["color", "#e8e9ec"], ["color-scheme", "dark"]]) document.documentElement.style.setProperty(k, v, "important"); return; }
        settle();
        const all = [document.body, ...document.body.querySelectorAll("*")].filter(e => !ours(e));
        const seen = all.map(e => { const s = getComputedStyle(e); return {e, bg: parse(s.backgroundColor), fg: parse(s.color), line: {top: [s.borderTopColor, s.borderTopWidth], right: [s.borderRightColor, s.borderRightWidth], bottom: [s.borderBottomColor, s.borderBottomWidth], left: [s.borderLeftColor, s.borderLeftWidth]}}; });
        document.documentElement.style.setProperty("background", "#18191c", "important");
        for (const {e, bg, fg, line} of seen) {
          if (e.tagName === "IMG") continue;
          const lightBg = bg[3] > 0 && toHSL(bg)[2] > .6, own = bg[3] > 0;
          if (e === document.body && !own) put(e, "background-color", "#18191c");
          if (lightBg) put(e, "background-color", night(bg));
          // Text on a panel that went dark gets lighter. Text on a coloured button stays.
          if (own) e.setAttribute("data-mc-bg", lightBg ? "light" : "dark");
          const under = e.closest("[data-mc-bg]");
          if (under?.dataset.mcBg !== "dark" && toHSL(fg)[2] <= .8) put(e, "color", lit(fg));
          // Each side on its own. Putting back a shorthand would drop the email's
          // own colour from the sides it did set.
          for (const side of ["top", "right", "bottom", "left"]) if (parseFloat(line[side][1]) > 0 && toHSL(parse(line[side][0]))[2] > .6) put(e, `border-${side}-color`, "#34373e");
        }
        document.querySelectorAll("[data-mc-bg]").forEach(e => e.removeAttribute("data-mc-bg"));
      };

      let state = {dark: false, images: true, zoom: 100, privacy: false, fixes: {}, marks: [], pick: false, still: false, layout: 0, scale: 1}, ready = false;
      const before = new Map();
      const css = document.createElement("style");
      const sheet = () => {
        document.head.contains(css) || document.head.append(css);
        // Important rules in a layer beat every rule the email brings.
        css.textContent = `@layer mc{
          html{position:relative!important${state.still ? ";overflow:hidden!important" : ""}${state.layout ? `;width:${state.layout}px!important;max-width:none!important;transform:scale(${state.scale})!important;transform-origin:0 0!important` : ""}}
          ${SKIP}{all:initial!important;position:absolute!important;inset:0!important;overflow:clip!important;z-index:2147483000!important;pointer-events:none!important}
          ${state.fade ? "body,body *{transition:background-color .3s,color .3s!important}" : ""}
          ${state.images ? "" : "img{display:none!important}"}
          ${state.pick ? "html,html *{cursor:crosshair!important} a,button,input,form{pointer-events:auto!important}" : ""}
          ${state.privacy ? "html{-webkit-user-select:none!important} img{filter:grayscale(1) brightness(.4) contrast(.05) brightness(1.7)!important;color:transparent!important} img[data-mc-small]{filter:none!important;opacity:.15!important} mc-w{color:transparent!important;background:rgba(120,125,135,.42)!important;border-radius:3px;-webkit-box-decoration-break:clone;box-decoration-break:clone;pointer-events:auto!important} mc-w[data-bare]{background:none!important} mc-w[data-peek]{color:inherit!important;background:rgba(0,122,255,.11)!important}" : ""}}`;
        if (nightRules) nightRules.media = state.dark ? "all" : "not all";
        widths();
      };
      // A canvas drawn smaller is narrower than the email it lays out, so the
      // email's phone rules would answer for the wrong width.
      const asked = new Map();
      const fits = q => q.split(",").some(part => [...part.matchAll(/(min|max)-width:\s*([\d.]+)px/g)].every(([, k, n]) => k === "max" ? across() <= +n : across() >= +n));
      const widths = () => {
        for (const block of document.querySelectorAll("style[data-mail]")) for (const rule of block.sheet?.cssRules || []) {
          if (!rule.media) continue;
          if (!asked.has(rule)) asked.set(rule, rule.media.mediaText);
          const was = asked.get(rule), next = state.layout ? fits(was) ? "all" : "not all" : was;
          if (rule.media.mediaText !== next) rule.media.mediaText = next;
        }
      };
      const altBoxes = () => {
        document.querySelectorAll("mc-alt").forEach(e => e.remove());
        if (state.images) return;
        document.querySelectorAll("img").forEach(img => { const r = document.createElement("mc-alt"); r.style.cssText = "display:block;border:1px solid rgba(128,134,145,.35);border-radius:6px;padding:26px 12px;color:rgba(110,116,128,1);font-size:12px;text-align:center"; r.style.setProperty("margin-top", getComputedStyle(img).marginTop); r.textContent = img.alt || "Picture"; const w = img.getAttribute("width"); if (!w || w.includes("%") || +w > 60) img.after(r); });
      };
      // Privacy wraps each run of text so its colour and layout stay the same.
      // Tooltips would show what the mask hides, so they wait outside the page.
      const tips = new Map();
      const mask = on => {
        document.querySelectorAll("mc-w").forEach(w => w.replaceWith(...w.childNodes)); document.body.normalize();
        for (const [e, t] of tips) e.setAttribute("title", t); tips.clear();
        document.querySelectorAll("[data-mc-small]").forEach(e => e.removeAttribute("data-mc-small"));
        if (!on) return;
        document.querySelectorAll("[title]").forEach(e => { tips.set(e, e.getAttribute("title")); e.removeAttribute("title"); });
        document.querySelectorAll("img").forEach(e => { if (e.getBoundingClientRect().height <= 48) e.setAttribute("data-mc-small", ""); });
        const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), list = [];
        while (walk.nextNode()) if (walk.currentNode.data.trim()) list.push(walk.currentNode);
        // A button keeps its colour and loses its words. Anything else shows a bar.
        for (const t of list) { const w = document.createElement("mc-w"), a = t.parentElement.closest("a"); if (a && parse(getComputedStyle(a).backgroundColor)[3] > 0) w.setAttribute("data-bare", ""); t.replaceWith(w); w.append(t); }
      };

      // A canvas as tall as its email has no window height to measure against, so
      // "100vh" would grow with it for ever. Use a typical window instead.
      const VIEW = 720, sized = new Map();
      const steady = () => { for (const e of document.body.querySelectorAll("[style*=v]")) { const was = e.getAttribute("style"), now = was.replace(/([\d.]+)(?:[dsl]?v(?:h|b|max))\b/gi, (_, n) => +n * VIEW / 100 + "px").replace(/([\d.]+)[dsl]?vmin\b/gi, "$1vw"); if (now !== was) { sized.set(e, was); e.setAttribute("style", now); } } };

      // Outlines
      // They live in a shadow tree, where the email's own rules can't reach them.
      const holder = document.createElement(SKIP), root = holder.attachShadow({mode: "open"});
      root.innerHTML = "<style>@keyframes mc-in{from{opacity:0;transform:scale(1.05)}} @media (prefers-reduced-motion:reduce){*{animation:none!important}}</style><div></div>";
      const layer = root.lastChild; let shown = new Set(), landing;
      const box = (r, color, label, place, fresh) => {
        const d = document.createElement("div"); d.style.cssText = `position:absolute;left:${r.x - 5}px;top:${r.y - 4}px;width:${r.width + 10}px;height:${r.height + 8}px;box-sizing:border-box;border:2px solid ${color};border-radius:7px;box-shadow:0 0 0 4px ${color}38;pointer-events:none${fresh ? ";animation:mc-in .32s" : ""}`;
        if (label) { const s = document.createElement("div"); const at = place === "inside" ? "top:50%;left:46%;transform:translate(-50%,-50%)" : place === "beside" ? "top:50%;left:calc(100% + 9px);transform:translateY(-50%)" : r.y < 18 ? "left:-2px;top:calc(100% + 4px)" : `left:-2px;top:${Math.max(-21, 2 - r.y)}px`; s.style.cssText = `position:absolute;${at};height:19px;padding:0 7px;border-radius:5px;background:${color};color:#fff;font:600 11px/19px -apple-system;white-space:nowrap`; s.textContent = label; d.append(s); }
        return d;
      };
      const pin = (r, color, label, n) => {
        const d = document.createElement("div"), x = Math.max(3, Math.min(r.x + r.width - 11 - n * 24, rectOf(document.documentElement).width - 25)), y = Math.max(3, r.y - 11);
        d.style.cssText = `position:absolute;left:${x}px;top:${y}px;width:18px;height:18px;border-radius:11px;border:2px solid #fff;background:${color};color:#fff;font:700 11px/18px -apple-system;text-align:center;box-shadow:0 1px 4px #0006;pointer-events:none`;
        d.textContent = label; return d;
      };
      const draw = () => {
        document.documentElement.contains(holder) || document.documentElement.append(holder);
        const seen = shown; shown = new Set();
        layer.replaceChildren();
        // Pins would show up in a picture of the part, so they hide while someone chooses.
        const pins = new Map();
        if (!state.pick) for (const m of state.marks) { const e = m.place === "pin" && find(m.path); if (!e) continue; const n = pins.get(m.path) || 0; pins.set(m.path, n + 1); layer.append(pin(rectOf(e), m.color, m.label, n)); }
        for (const m of state.marks) {
          if (m.place === "pin") continue;
          const e = m.path && find(m.path); if (!e) continue;
          let label = m.label; if (m.contrast) { const v = measure(m.path); label = v ? (Math.floor(v.ratio * 10 + 1e-6) / 10).toFixed(1) + ":1" : ""; }
          const r = rectOf(e), row = /^(TR|TBODY)$/.test(e.tagName); if (!r.width && !r.height) continue;
          // Rows touch, so a label above one would cover its neighbour. Only a
          // button has clear space beside it.
          const d = box(r, m.color, label, row ? "inside" : m.place === "beside" && e.tagName !== "A" ? "above" : m.place, !seen.has(m.path)); layer.append(d); shown.add(m.path);
          const s = d.firstChild; if (!s) continue;
          if (m.place === "beside" && e.tagName === "A" && r.x + r.width + 14 + s.offsetWidth > across()) s.style.cssText = s.style.cssText.replace("top: 50%", "top: -21px").replace("left: calc(100% + 9px)", "left: -2px").replace("translateY(-50%)", "none");
          else if (!row && r.x + s.offsetWidth > across()) { s.style.left = "auto"; s.style.right = "-2px"; }
        }
        // A window in the background doesn't advance animations. Never leave an
        // outline waiting at its first, invisible frame.
        clearTimeout(landing); landing = setTimeout(() => layer.getAnimations({subtree: true}).forEach(a => a.finish()), 400);
        if (state.pick) drawPick();
      };

      // Picking
      let hover = null, drag = null, chosen = null, trail = [], late = 0;
      const drawPick = () => { if (drag) layer.append(box(drag, "#007aff", "", "")); else if (chosen) layer.append(box(chosen.rect, "#007aff", "", "")); else if (hover) layer.append(box(rectOf(hover), "#007aff", hover.tagName === "IMG" ? "Picture" : "", "")); };
      const selector = e => { const out = []; for (let n = e; n && n !== document.body && out.length < 6; n = n.parentElement) { const same = [...n.parentElement.children].filter(c => c.tagName === n.tagName); out.unshift(n.tagName.toLowerCase() + (same.length > 1 ? `:nth-of-type(${same.indexOf(n) + 1})` : "")); } return "body > " + out.join(" > "); };
      const STYLES = ["color", "background-color", "font-family", "font-size", "font-weight", "line-height", "letter-spacing", "text-align", "padding", "margin", "border", "border-radius", "width", "height", "max-width", "min-width", "display"];
      // Dark mode and Preview Fix write inline styles. Put the email's own back
      // in the copy, so nobody is told to fix a colour that isn't there.
      const original = e => { const c = e.cloneNode(true), now = [c, ...c.querySelectorAll("*")]; [e, ...e.querySelectorAll("*")].forEach((n, i) => { if (!written.has(n)) return; const was = written.get(n); was === null ? now[i].removeAttribute("style") : now[i].setAttribute("style", was); }); return c; };
      const clean = e => { const c = original(e); c.querySelectorAll("mc-w").forEach(w => w.replaceWith(...w.childNodes)); c.querySelectorAll("mc-alt," + SKIP).forEach(w => w.remove()); [c, ...c.querySelectorAll("*")].forEach(x => x.removeAttribute("data-mc-small")); [e, ...e.querySelectorAll("*")].filter(x => !ours(x)).forEach((x, i) => { if (sized.has(x)) [c, ...c.querySelectorAll("*")][i].setAttribute("style", sized.get(x)); }); return c.outerHTML.replace(/src="data:[^"]{200,}"/g, 'src="data:…"').slice(0, 20000); };
      const describe = e => { const s = getComputedStyle(e); return {path: pathOf(e), selector: selector(e), text: (e.innerText || e.alt || "").trim().slice(0, 4000), html: clean(e), styles: Object.fromEntries(STYLES.map(k => [k, s.getPropertyValue(k)]).filter(x => x[1])), rect: rectOf(e)}; };
      const target = (x, y) => { let e = document.elementFromPoint(x, y); if (e?.tagName === "MC-ALT") e = e.previousElementSibling; while (e && ours(e)) e = e.parentElement; return e && e !== document.documentElement ? e : null; };
      const choose = e => { clearTimeout(late); chosen = {kind: "element", ...describe(e)}; draw(); post("picked", chosen); };
      const same = (a, b) => { const x = rectOf(a), y = rectOf(b); return ["x", "y", "width", "height"].every(k => Math.abs(x[k] - y[k]) < 1.5); };
      // From the keyboard or the card. Wrappers of the same size count as one step.
      const step = how => {
        if (!state.pick) return;
        const from = chosen ? find(chosen.path) : hover; let e = from;
        if (!from) e = kids(document.body)[0];
        else if (how === "up") { while (e.parentElement && e !== document.body && (e === from || same(e, from))) e = e.parentElement; if (e !== from) trail.push(from); }
        else if (how === "down") { e = trail.pop(); if (!e) { e = from; while (kids(e).length && (e === from || same(e, from))) e = kids(e)[0]; } }
        else if (how === "before" || how === "after") { const row = kids(from.parentElement || from); e = row[row.indexOf(from) + (how === "after" ? 1 : -1)] || from; trail = []; }
        if (!e || e.tagName === "HTML") return;
        if (how === "choose" || chosen) choose(e); else { hover = e; draw(); }
      };
      const inside = r => { const out = []; for (const e of document.body.querySelectorAll("*")) { if (ours(e)) continue; const b = rectOf(e); if (b.width && b.x >= r.x - 2 && b.y >= r.y - 2 && b.x + b.width <= r.x + r.width + 2 && b.y + b.height <= r.y + r.height + 2 && !out.some(o => o.contains(e))) out.push(e); } return out; };
      let start = null; const spot = ev => ({x: ev.pageX / state.scale, y: ev.pageY / state.scale});
      addEventListener("mousemove", ev => { if (!state.pick) return; if (start) { const {x, y} = spot(ev); if (Math.hypot(x - start.x, y - start.y) > 5) { drag = {x: Math.min(x, start.x), y: Math.min(y, start.y), width: Math.abs(x - start.x), height: Math.abs(y - start.y)}; chosen = null; draw(); } return; } const e = target(ev.clientX, ev.clientY); if (e !== hover && !chosen) { hover = e; trail = []; draw(); } }, true);
      addEventListener("mousedown", ev => { if (state.privacy) { const w = ev.target.closest?.("mc-w"); if (w) { w.setAttribute("data-peek", ""); addEventListener("mouseup", () => w.removeAttribute("data-peek"), {once: true}); } } if (!state.pick || ev.button) return; clearTimeout(late); if (ev.detail < 2) { ev.preventDefault(); start = spot(ev); } }, true);
      addEventListener("mouseup", ev => {
        if (!state.pick) return;
        const text = getSelection(); start = null;
        if (drag && drag.width > 6 && drag.height > 6) {
          const list = inside(drag), common = list.length === 1 ? list[0] : list.reduce((a, b) => { while (a && !a.contains(b)) a = a.parentElement; return a; }, list[0]) || target((drag.x + drag.width / 2) * state.scale - scrollX, (drag.y + drag.height / 2) * state.scale - scrollY) || document.body;
          chosen = {kind: "area", ...describe(common), text: list.map(e => (e.innerText || e.alt || "").trim()).filter(Boolean).join("\n").slice(0, 4000), rect: drag, within: list.slice(0, 40).map(pathOf)}; drag = null; draw(); post("picked", chosen); return;
        }
        drag = null;
        if (text && !text.isCollapsed && text.toString().trim()) { const range = text.getRangeAt(0), b = range.getBoundingClientRect(); let e = range.commonAncestorContainer; if (e.nodeType !== 1) e = e.parentElement; while (e.tagName === "MC-W") e = e.parentElement; chosen = {kind: "text", ...describe(e), text: text.toString().trim().slice(0, 4000), rect: onPage(b)}; draw(); post("picked", chosen); return; }
        const e = target(ev.clientX, ev.clientY); // Outline it now, but wait to see whether this click becomes a double-click.
        if (e) { trail = []; chosen = {kind: "element", ...describe(e)}; draw(); clearTimeout(late); late = setTimeout(() => choose(e), 260); }
      }, true);
      addEventListener("click", ev => { if (state.pick) ev.preventDefault(); }, true);

      // What is too wide: whichever element asks for the most room. Pictures
      // shrink to fit, so only a fixed minimum makes one the cause.
      const cause = () => {
        const edge = across() + 1, px = v => /^\d+(\.\d+)?(px)?$/.test(v || "") ? parseFloat(v) : 0; let most = 0, e = null;
        for (const n of document.body.querySelectorAll("table,td,div,img,a,p,span")) {
          const least = px(n.style.minWidth) || px(getComputedStyle(n).minWidth), asks = n.tagName === "IMG" ? least : Math.max(least, px(n.style.width), px(n.getAttribute("width")));
          if (asks > most) { const r = rectOf(n); if (r.x + r.width > edge) { most = asks; e = n; } }
        }
        if (!e) return "part"; if (e.tagName === "IMG") return "picture"; if (e.tagName === "A") return "button";
        if (e.tagName !== "TABLE" || e.textContent.length > document.body.textContent.length * .6) return "part";
        return (e.textContent.match(/[$€£¥]\s?\d|\d\s?(?:USD|EUR|GBP|AUD|NZD)\b/g) || []).length > 1 ? "price" : "table";
      };
      // The html box holds every margin and doesn't grow with the view. Body
      // units differ between WebKit versions, so compare it with the html box.
      const size = () => {
        const root = document.documentElement, body = document.body, u = body.offsetWidth ? root.offsetWidth / body.offsetWidth : 1;
        const w = Math.ceil(body.scrollWidth * u), wide = w > across() + 1;
        post("size", {height: Math.ceil(root.getBoundingClientRect().height / state.scale), width: across(), needs: wide ? w : 0, cut: wide ? cause() : ""});
      };
      new ResizeObserver(() => { draw(); size(); }).observe(document.documentElement);
      addEventListener("load", () => { draw(); size(); }, true);

      window.mc = {
        apply(next) {
          const was = state; state = {...state, ...next, fade: ready && state.dark !== next.dark};
          restore(); before.clear(); for (const k of ["background", "color", "color-scheme"]) document.documentElement.style.removeProperty(k);
          if (!ready && state.still) steady(); sheet(); if (state.fade) setTimeout(() => { settle(); state.fade = false; sheet(); }, 340);
          if (was.images !== state.images) altBoxes();
          // Alt text appears with Images Off, so the mask goes on again after it.
          if (was.privacy !== state.privacy || state.privacy && was.images !== state.images) mask(state.privacy);
          document.body.style.zoom = state.zoom === 100 ? "" : state.zoom / 100;
          if (state.dark) darken();
          for (const path in state.fixes) {
            const e = find(path); if (!e) continue; const v = measure(path); before.set(path, v);
            for (const k in state.fixes[path]) put(e, k, state.dark && k === "color" ? v.suggested : state.fixes[path][k]);
          }
          if (!state.pick) { clearTimeout(late); hover = drag = chosen = start = null; trail = []; getSelection()?.removeAllRanges(); }
          draw(); size(); ready = true;
        },
        clear() { clearTimeout(late); chosen = hover = drag = null; trail = []; getSelection()?.removeAllRanges(); draw(); },
        step,
        reveal(path) { const e = find(path); if (!e) return false; const r = e.getBoundingClientRect(); if (r.top < 40 || r.bottom > innerHeight - 40) scrollTo({top: scrollY + r.top - innerHeight / 2 + r.height / 2, behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "instant" : "smooth"}); return true; },
        rect(path) { const e = find(path); return e ? rectOf(e) : null; },
        describe(path) { const e = find(path); return e ? describe(e) : null; },
        element: find,
        fit(next) { if (next.layout === state.layout && next.scale === state.scale) return; Object.assign(state, next); sheet(); draw(); size(); },
        measure,
        original(path) { return before.get(path) || measure(path); },
        scroll() { return {x: scrollX, y: scrollY}; }
      };
      sheet(); draw(); size();
    })();
    """#
}
#endif

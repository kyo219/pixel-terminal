// Pixel Terminal ↔ Pixel Agents web UI bridge. Injected at document start into the
// unmodified Pixel Agents build (Vendor/pixel-agents-webview). Everything we customise
// lives in this file: transport, asset boot, frame-rate cap, trimmed chrome, fit-to-pane zoom.
(function () {
  'use strict';
  const post = (m) => window.webkit.messageHandlers.pt.postMessage(m);

  // ── Frame-rate cap + pause ────────────────────────────────────────────────
  // requestAnimationFrame is re-routed through a timer so the page wakes only FPS times per
  // second (the game loop clamps dt, so walking speed is unchanged). Paused: nothing runs.
  const FPS = 10, FRAME = 1000 / FPS;
  const nativeRaf = window.requestAnimationFrame.bind(window);
  const nativeCancel = window.cancelAnimationFrame.bind(window);
  const pending = new Map();
  let seq = 0, last = 0, paused = false;
  function schedule(id) {
    const p = pending.get(id);
    if (!p || p.t || p.r) return;
    const wait = Math.max(0, last + FRAME - performance.now());
    p.t = setTimeout(() => {
      p.t = 0;
      if (paused) return;
      p.r = nativeRaf((ts) => { pending.delete(id); last = ts; p.cb(ts); });
    }, wait);
  }
  window.requestAnimationFrame = (cb) => { const id = ++seq; pending.set(id, { cb, t: 0, r: 0 }); if (!paused) schedule(id); return id; };
  window.cancelAnimationFrame = (id) => {
    const p = pending.get(id);
    if (!p) return;
    if (p.t) clearTimeout(p.t);
    if (p.r) nativeCancel(p.r);
    pending.delete(id);
  };
  window.__ptSetPaused = (v) => {
    paused = !!v;
    for (const [id, p] of pending) {
      if (paused) { if (p.t) clearTimeout(p.t); if (p.r) nativeCancel(p.r); p.t = 0; p.r = 0; }
      else schedule(id);
    }
  };

  // ── Transport: the UI picks its postMessage transport when this exists ────
  window.acquireVsCodeApi = () => ({ postMessage: post, getState: () => null, setState: () => {} });
  const dispatch = (data) => window.dispatchEvent(new MessageEvent('message', { data }));
  window.__ptRecv = (msgs) => { for (const m of msgs) dispatch(m); };

  // ── Chrome trimmed to an office view (no source patches: CSS + a DOM sweep) ──
  const css = `
    .z-30.h-full.shrink-0.flex-col.overflow-y-auto { display: none !important; } /* agent card column */
    [data-pt-hidden] { display: none !important; }
    [data-testid="agent-overlay"] span { font-size: 13px !important; }
    [data-testid="agent-overlay"] .pixel-panel { padding: 1px 5px 3px !important; gap: 4px !important; }  /* labels sized for a side pane */
    canvas { image-rendering: pixelated; }
    /* Blend with the terminal: its background everywhere the floor isn't. */
    :root { --vignette: none !important; }
    html, body, #root, div:has(> canvas.touch-none) { background: var(--pt-bg, #1e1e2e) !important; }
    button[title^="Zoom in"], button[title^="Zoom out"] { display: none !important; }
    button[title="Close agent"] { display: none !important; } /* closing sessions is the terminal's job */
  `;
  function addStyle() {
    const s = document.createElement('style');
    s.textContent = css;
    (document.head || document.documentElement).appendChild(s);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', addStyle); else addStyle();
  // Things without a stable selector, found by what they say / are labelled.
  const HIDE_TEXT = /^(View only|v\d[\d.]*|Disconnected|Connecting…?|Loading the office.*)$/;
  const HIDE_LABEL = /^(Play music|Pause music|Next tune|Music settings|Show music player)$/;
  function sweep(root) {
    for (const el of root.querySelectorAll('button[aria-label], div, span')) {
      if (el.dataset.ptHidden !== undefined) continue;
      const label = el.getAttribute('aria-label');
      if (label && HIDE_LABEL.test(label)) {
        const panel = el.closest('.pixel-panel') || el;
        (panel.parentElement && panel.parentElement.classList.contains('pointer-events-auto') ? panel.parentElement : panel).dataset.ptHidden = '';
        continue;
      }
      if (el.children.length === 0 && HIDE_TEXT.test((el.textContent || '').trim())) {
        (el.closest('.absolute') || el).dataset.ptHidden = '';
      }
    }
  }
  let sweepQueued = false;
  new MutationObserver(() => {
    if (sweepQueued) return;
    sweepQueued = true;
    setTimeout(() => { sweepQueued = false; if (document.body) sweep(document.body); }, 0);
  }).observe(document.documentElement, { childList: true, subtree: true });

  // ── Fixed camera: the whole room, centred, as large as the pane allows ("contain") ──
  // The UI draws at an integer zoom of DEVICE pixels per sprite pixel and reads
  // window.devicePixelRatio for its canvas size and overlay positions. We pin its zoom to 1
  // (its default is round(2 × dpr), so a ratio below 0.75 at startup gives 1) and then
  // report a ratio of 1/scale, which makes one sprite pixel exactly `scale` CSS pixels.
  // The canvas is upscaled with image-rendering: pixelated, so pixels stay crisp.
  const realDpr = window.devicePixelRatio || 1;
  const layout0 = window.__ptLayout || { cols: 12, rows: 24 };
  let spoof = 0.5;
  try { Object.defineProperty(window, 'devicePixelRatio', { configurable: true, get: () => spoof }); } catch (e) {}
  // Width fit: the floor runs edge to edge; height-fit only if the room would not fit vertically.
  function fitScale() {
    const w = window.innerWidth, h = window.innerHeight;
    if (!w || !h) return null;
    let s = Math.min(w / (layout0.cols * 16), h / (layout0.rows * 16));
    // A whole number of device pixels per sprite pixel, when that costs (almost) nothing.
    const snapped = Math.floor(s * realDpr) / realDpr;
    if (snapped >= s * 0.985 && snapped > 0) s = snapped;
    return s;
  }
  let booted = false;
  function fit() {
    if (!booted) return;  // keep 0.5 until the UI has picked its zoom (1)
    const s = fitScale();
    if (s) spoof = 1 / s;
  }
  window.addEventListener('resize', fit, true);  // runs before the UI's ResizeObserver re-sizes its canvas

  // No camera controls: wheel/pinch zoom, drag-to-pan, middle-button pan are swallowed before
  // the UI sees them. Clicking a character still selects it and sends focusAgent, but the
  // camera-follow it starts is cancelled at once with a zero-length wheel "pan" (the UI's own
  // breakCameraFollow path), so the view never moves.
  let ownWheel = false;
  const swallow = (e) => { if (!ownWheel) { e.stopImmediatePropagation(); e.preventDefault(); } };
  window.addEventListener('wheel', swallow, { capture: true, passive: false });
  for (const t of ['gesturestart', 'gesturechange', 'gestureend', 'touchstart', 'touchmove']) {
    window.addEventListener(t, swallow, { capture: true, passive: false });
  }
  const notLeft = (e) => { if (e.button !== 0) swallow(e); };
  window.addEventListener('mousedown', notLeft, true);
  window.addEventListener('pointerdown', notLeft, true);
  window.addEventListener('auxclick', swallow, true);
  // A left drag must not pan either: only a press-release without movement counts as a click.
  window.addEventListener('mousemove', (e) => { if (e.buttons) swallow(e); }, true);
  window.addEventListener('pointermove', (e) => { if (e.buttons) swallow(e); }, true);
  // Helper (sub-agent) characters: the UI reports a click on one as its parent's focusAgent, so we
  // find which character was hit ourselves (from the overlay anchors the UI positions over each
  // character) and tell the host about helpers separately.
  function helperAt(x, y) {
    const s = 1 / spoof;
    let best = null, bestD = Infinity;
    for (const el of document.querySelectorAll('[data-testid="agent-overlay"][data-agent-id]')) {
      const id = Number(el.dataset.agentId);
      const ax = parseFloat(el.style.left), top = parseFloat(el.style.top);
      if (!isFinite(ax) || !isFinite(top)) continue;
      // Both kinds of overlay are anchored at about the top of the character's head.
      const bodyTop = top;
      const dx = x - ax, dy = y - (bodyTop + 14 * s);
      if (Math.abs(dx) > 9 * s || dy < -16 * s || dy > 20 * s) continue;
      const d = dx * dx + dy * dy;
      if (d < bestD) { bestD = d; best = id; }
    }
    return best;
  }
  window.__ptHelperAt = helperAt;
  window.addEventListener('click', (e) => {
    if (!(e.target instanceof HTMLCanvasElement)) return;
    const canvas = e.target;
    const hit = helperAt(e.clientX, e.clientY);
    if (hit !== null && hit < 0) post({ type: '__ptHelperClick', id: hit });
    queueMicrotask(() => {
      ownWheel = true;
      canvas.dispatchEvent(new WheelEvent('wheel', { deltaX: 0, deltaY: 0, bubbles: true, cancelable: true }));
      ownWheel = false;
    });
  }, true);
  window.addEventListener('keydown', (e) => { if (e.metaKey || e.ctrlKey) swallow(e); }, true);
  window.__ptFit = fit;
  // The back wall takes a soft tone that suits the terminal theme (never a black band).
  const WALL_LIGHT = { h: 30, s: 18, b: 18, c: -30 }, WALL_DARK = { h: 222, s: 14, b: -52, c: -45 };
  const isDark = (hex) => {
    const n = parseInt(hex.slice(1), 16);
    return (0.299 * (n >> 16) + 0.587 * ((n >> 8) & 255) + 0.114 * (n & 255)) < 128;
  };
  let wallTone = null;
  function themedLayout(layout, dark) {
    if (!layout || !Array.isArray(layout.tiles)) return layout;
    const colors = (layout.tileColors || layout.tiles.map(() => null)).slice();
    layout.tiles.forEach((t, i) => { if (t === 0) colors[i] = dark ? WALL_DARK : WALL_LIGHT; });
    return { ...layout, tileColors: colors };
  }
  window.__ptSetBackground = (hex) => {
    document.documentElement.style.setProperty('--pt-bg', hex);
    const dark = isDark(hex);
    if (booted && window.__ptLayout && wallTone !== dark) dispatch({ type: 'layoutLoaded', layout: themedLayout(window.__ptLayout, dark) });
    wallTone = dark;
  };

  // ── Asset boot (what the VS Code extension host sends on webviewReady) ────
  const hex = (r, g, b, a) => a < 2 ? '' : '#' + [r, g, b].map((v) => v.toString(16).padStart(2, '0')).join('') + (a < 255 ? a.toString(16).padStart(2, '0') : '');
  async function png(url) {
    const bm = await createImageBitmap(await (await fetch(url)).blob());
    const c = document.createElement('canvas');
    c.width = bm.width; c.height = bm.height;
    const x = c.getContext('2d');
    x.drawImage(bm, 0, 0);
    return { w: bm.width, d: x.getImageData(0, 0, c.width, c.height).data };
  }
  function sprite(p, w, h, ox = 0, oy = 0) {
    const s = [];
    for (let y = 0; y < h; y++) {
      const row = [];
      for (let x = 0; x < w; x++) { const i = ((oy + y) * p.w + ox + x) * 4; row.push(hex(p.d[i], p.d[i + 1], p.d[i + 2], p.d[i + 3])); }
      s.push(row);
    }
    return s;
  }
  window.__ptBoot = async function (init) {
    const idx = await (await fetch('./assets/asset-index.json')).json();
    const cat = await (await fetch('./assets/furniture-catalog.json')).json();
    const profiles = await (await fetch('./default-character-profiles.json')).json();
    const P = (k, r) => './assets/' + (r.startsWith(k + '/') ? r : k + '/' + r);
    const floors = [];
    for (const r of idx.floors) floors.push(sprite(await png(P('floors', r)), 16, 16));
    const walls = [];
    for (const r of idx.walls) {
      const p = await png(P('walls', r));
      const set = [];
      for (let m = 0; m < 16; m++) set.push(sprite(p, 16, 32, (m % 4) * 16, Math.floor(m / 4) * 32));
      walls.push(set);
    }
    const furniture = {};
    for (const e of cat) furniture[e.id] = sprite(await png('./assets/' + e.furniturePath), e.width, e.height);
    // Our own portrait office (Resources/office-layout.json, injected by the app), else theirs.
    const layout = window.__ptLayout || (idx.defaultLayout ? await (await fetch('./assets/' + idx.defaultLayout)).json() : null);
    dispatch({ type: 'officeAccess', readOnly: true });  // no launch/layout/settings toolbar
    dispatch({ type: 'providerCapabilities', readingTools: init.readingTools, subagentToolNames: init.subagentToolNames });
    dispatch({ type: 'characterProfilesLoaded', profiles });
    dispatch({ type: 'characterSpritesLoaded', characters: [] });
    dispatch({ type: 'floorTilesLoaded', sprites: floors });
    dispatch({ type: 'wallTilesLoaded', sets: walls });
    dispatch({ type: 'carpetTilesLoaded', sets: [] });
    dispatch({ type: 'furnitureAssetsLoaded', catalog: cat, sprites: furniture });
    wallTone = init.background ? isDark(init.background) : true;
    dispatch({ type: 'layoutLoaded', layout: themedLayout(layout, wallTone) });
    dispatch({
      type: 'settingsLoaded', soundEnabled: false, extensionVersion: init.version, lastSeenVersion: init.version,
      watchAllSessions: false, alwaysShowLabels: true, ghostHeadlessAgents: false, hooksEnabled: true,
      hooksInfoShown: true, externalAssetDirectories: [], showAreas: false, bypassPermissions: false, showHostDirectories: false,
    });
    booted = true;
    if (init.background) window.__ptSetBackground(init.background);
    fit();
    // The UI re-reads the ratio when its container resizes: nudge it once.
    const root = document.documentElement;
    root.style.paddingRight = '1px';
    setTimeout(() => { root.style.paddingRight = ''; }, 50);
    post({ type: '__ptBooted' });
  };
})();

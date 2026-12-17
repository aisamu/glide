import Foundation

/// Embedded, zero-dependency iPhone Safari PWA ("Add to Home Screen") served directly by `RemoteServer`.
/// Kept inline so `GlideApp`, `glide serve`, and tests require no external bundle paths.
public enum RemotePWA {
    public static let iconSVG = ##"""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
      <rect width="512" height="512" rx="116" fill="#0f0f0e"/>
      <rect x="18" y="18" width="476" height="476" rx="100" fill="none" stroke="#f7f5ef" stroke-opacity="0.1" stroke-width="8"/>
      <path d="M120 264L382 142L310 386L238 298L120 264Z" fill="#ff6b4a" stroke="#f7f5ef" stroke-width="14" stroke-linejoin="round"/>
      <path d="M238 298L382 142" stroke="#0f0f0e" stroke-width="12" stroke-linecap="round"/>
    </svg>
    """##

    public static let manifestJSON = ##"""
    {
      "name": "Glide Remote",
      "short_name": "Glide",
      "start_url": "/",
      "display": "standalone",
      "background_color": "#0f0f0e",
      "theme_color": "#0f0f0e",
      "icons": [
        { "src": "/icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any maskable" }
      ]
    }
    """##

    public static let indexHTML = ##"""
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
      <meta name="apple-mobile-web-app-capable" content="yes">
      <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
      <meta name="apple-mobile-web-app-title" content="Glide">
      <meta name="theme-color" content="#0f0f0e">
      <link rel="manifest" href="/manifest.webmanifest">
      <link rel="apple-touch-icon" href="/icon.svg">
      <link rel="icon" href="/icon.svg" type="image/svg+xml">
      <title>Glide Remote</title>
      <style>
        :root {
          --bg: #0f0f0e;
          --surface: #191816;
          --surface2: #24221f;
          --border: rgba(247,245,239,0.10);
          --paper: #f7f5ef;
          --muted: #a8a298;
          --coral: #ff6b4a;
          --mint: #34d399;
          --amber: #fbbf24;
          --danger: #ef4444;
          --safe-top: env(safe-area-inset-top, 0px);
          --safe-bot: env(safe-area-inset-bottom, 0px);
          /* Emil Kowalski custom easing curves */
          --ease-out: cubic-bezier(0.23, 1, 0.32, 1);
          --ease-in-out: cubic-bezier(0.77, 0, 0.175, 1);
          --ease-drawer: cubic-bezier(0.32, 0.72, 0, 1);
        }
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        html, body {
          margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden;
          background: var(--bg); color: var(--paper);
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
          -webkit-font-smoothing: antialiased;
          touch-action: none;
        }
        .hidden { display: none !important; }

        /* Pairing View */
        #pair-view {
          position: fixed; inset: 0; display: flex; align-items: center; justify-content: center;
          padding: 24px;
          background: radial-gradient(circle at 50% 25%, #211e1a 0%, #0f0f0e 70%);
        }
        .pair-card {
          width: 100%; max-width: 360px; background: var(--surface);
          border: 1px solid var(--border); border-radius: 24px; padding: 28px 24px;
          box-shadow: 0 24px 60px rgba(0,0,0,0.55); text-align: center;
        }
        .pair-card img { width: 56px; height: 56px; margin-bottom: 14px; }
        .pair-card h1 { margin: 0 0 6px; font-size: 22px; font-weight: 700; letter-spacing: -0.02em; }
        .pair-card p { margin: 0 0 20px; font-size: 13px; color: var(--muted); line-height: 1.45; }
        .pair-input {
          width: 100%; padding: 14px 16px; border-radius: 14px;
          background: var(--bg); border: 1px solid var(--border); color: var(--paper);
          font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 18px;
          letter-spacing: 0.12em; text-align: center; text-transform: uppercase; outline: none;
        }
        .pair-input:focus { border-color: var(--coral); }
        .btn-primary {
          width: 100%; margin-top: 12px; padding: 14px; border: 0; border-radius: 14px;
          background: var(--coral); color: #0f0f0e; font-size: 15px; font-weight: 700;
          cursor: pointer; transition: transform 150ms var(--ease-out), opacity 150ms ease;
        }
        .btn-primary:active { transform: scale(0.97); }
        .pair-card {
          transition: transform 240ms var(--ease-out), opacity 200ms ease;
          @starting-style { opacity: 0; transform: scale(0.96) translateY(8px); }
        }
        .pair-err { margin-top: 12px; font-size: 12px; color: var(--danger); min-height: 16px; }
        .pair-hint { margin-top: 16px; font-size: 11px; color: var(--muted); font-family: ui-monospace, monospace; }

        /* App Shell */
        #app {
          position: fixed; inset: 0; display: flex; flex-direction: column;
        }
        header {
          display: flex; align-items: center; gap: 8px; flex-wrap: nowrap;
          padding: calc(var(--safe-top) + 8px) 12px 8px;
          background: rgba(25,24,22,0.88); backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
          border-bottom: 1px solid var(--border); z-index: 20;
        }
        .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--amber); flex: 0 0 auto; }
        .dot.ok { background: var(--mint); }
        .dot.err { background: var(--danger); }
        .meta { min-width: 0; flex: 1; }
        .meta-title { font-size: 13px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .meta-sub { font-size: 10px; color: var(--muted); font-family: ui-monospace, monospace; font-variant-numeric: tabular-nums; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .seg {
          display: flex; background: var(--bg); border: 1px solid var(--border); border-radius: 10px; padding: 2px;
        }
        .seg button {
          border: 0; background: transparent; color: var(--muted); font-size: 11px; font-weight: 600;
          padding: 5px 8px; border-radius: 8px; cursor: pointer;
          transition: transform 140ms var(--ease-out), background-color 160ms ease, color 160ms ease;
        }
        .seg button:active { transform: scale(0.96); }
        .seg button.active { background: var(--surface2); color: var(--paper); }
        .icon-btn {
          border: 1px solid var(--border); background: var(--surface2); color: var(--paper);
          width: 30px; height: 30px; border-radius: 9px; font-size: 12px; font-weight: 700;
          display: inline-flex; align-items: center; justify-content: center; cursor: pointer; flex: 0 0 auto;
          transition: transform 140ms var(--ease-out), border-color 160ms ease, color 160ms ease;
        }
        .icon-btn:active { transform: scale(0.95); }
        .icon-btn.on { border-color: var(--amber); color: var(--amber); }
        .icon-btn.awake { border-color: var(--mint); color: var(--mint); }

        /* Power / Caveat Banner */
        #banner {
          padding: 10px 14px; background: rgba(251,191,36,0.12);
          border-bottom: 1px solid rgba(251,191,36,0.28);
          display: flex; flex-direction: column; gap: 6px; z-index: 15;
        }
        #banner.locked { background: rgba(239,68,68,0.14); border-bottom-color: rgba(239,68,68,0.32); }
        .banner-row { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
        .banner-msg { font-size: 12px; font-weight: 600; color: var(--paper); }
        .banner-actions { display: flex; gap: 6px; flex: 0 0 auto; }
        .chip-btn {
          border: 1px solid var(--border); background: var(--surface); color: var(--paper);
          padding: 5px 10px; border-radius: 8px; font-size: 11px; font-weight: 600; text-decoration: none; cursor: pointer;
          transition: transform 140ms var(--ease-out);
        }
        .chip-btn:active { transform: scale(0.96); }
        .chip-btn.accent { background: var(--coral); color: #0f0f0e; border-color: transparent; }
        .banner-hints { font-size: 11px; color: var(--muted); line-height: 1.4; }

        /* Main Stage */
        main { position: relative; flex: 1; overflow: hidden; background: #0a0a09; }
        #canvas-wrap {
          position: absolute; inset: 0; display: flex; align-items: center; justify-content: center;
          overflow: hidden; touch-action: none;
        }
        #stage-inner {
          position: relative; transform-origin: center center; will-change: transform;
        }
        #mirror {
          display: block; max-width: 100vw; max-height: 100%; background: #141312;
          border-radius: 6px; box-shadow: 0 12px 40px rgba(0,0,0,0.6);
        }
        #hints-layer { position: absolute; inset: 0; pointer-events: none; }
        .hint-pill {
          position: absolute; transform: translate(-2px, -2px) scale(1);
          background: var(--amber); color: #0f0f0e; font-family: ui-monospace, monospace; font-variant-numeric: tabular-nums;
          font-size: 10px; font-weight: 800; line-height: 1; padding: 2px 4px; border-radius: 4px;
          border: 1px solid #0f0f0e; pointer-events: auto; cursor: pointer; transform-origin: top left;
          box-shadow: 0 2px 6px rgba(0,0,0,0.45);
          transition: transform 140ms var(--ease-out), opacity 140ms ease;
          @starting-style { opacity: 0; transform: translate(-2px, -2px) scale(0.9); }
        }
        .hint-pill:active { transform: translate(-2px, -2px) scale(0.94); }
        .ripple {
          position: fixed; width: 32px; height: 32px; margin: -16px 0 0 -16px; border-radius: 50%;
          border: 2.5px solid var(--coral); pointer-events: none; z-index: 40;
          animation: ripple-out .34s ease-out forwards;
        }
        @keyframes ripple-out {
          from { transform: scale(0.35); opacity: 0.95; }
          to { transform: scale(1.6); opacity: 0; }
        }
        #empty-canvas {
          position: absolute; inset: 0; display: flex; flex-direction: column;
          align-items: center; justify-content: center; color: var(--muted); font-size: 13px; gap: 6px;
          pointer-events: none;
        }
        #zoom-reset {
          position: absolute; top: 10px; right: 10px; z-index: 12;
          background: rgba(15,15,14,0.82); color: var(--paper); border: 1px solid var(--border);
          border-radius: 999px; padding: 5px 10px; font-size: 11px; font-weight: 600; cursor: pointer;
        }

        /* Semantic Tap List */
        #list-wrap {
          position: absolute; inset: 0; display: flex; flex-direction: column;
          background: var(--bg); touch-action: pan-y;
        }
        .list-toolbar {
          display: flex; gap: 8px; padding: 10px 12px; border-bottom: 1px solid var(--border);
        }
        .list-toolbar input {
          flex: 1; background: var(--surface); border: 1px solid var(--border); color: var(--paper);
          border-radius: 10px; padding: 9px 12px; font-size: 14px; outline: none;
        }
        #list-items {
          flex: 1; overflow-y: auto; -webkit-overflow-scrolling: touch; padding: 8px 12px 16px;
        }
        .el-row {
          width: 100%; display: flex; align-items: center; gap: 10px; text-align: left;
          background: var(--surface); border: 1px solid var(--border); color: var(--paper);
          padding: 11px 12px; border-radius: 12px; margin-bottom: 7px; cursor: pointer;
          transition: transform 140ms var(--ease-out), background-color 140ms ease, border-color 140ms ease;
        }
        .el-row:active { transform: scale(0.98); background: var(--surface2); border-color: var(--coral); }
        .el-row[disabled] { opacity: 0.45; }
        .el-idx {
          min-width: 28px; height: 24px; border-radius: 6px; background: rgba(251,191,36,0.16);
          color: var(--amber); font-family: ui-monospace, monospace; font-variant-numeric: tabular-nums; font-size: 12px; font-weight: 700;
          display: inline-flex; align-items: center; justify-content: center;
        }
        .el-role {
          font-family: ui-monospace, monospace; font-size: 10px; color: var(--muted);
          background: var(--bg); padding: 2px 6px; border-radius: 5px;
        }
        .el-label { flex: 1; font-size: 14px; font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .el-val { font-size: 11px; color: var(--muted); max-width: 110px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }

        /* Toast (Sonner-style interruptible transition + 2px blur swap) */
        #toast {
          position: fixed; left: 12px; right: 12px; bottom: calc(var(--safe-bot) + 74px);
          background: rgba(15,15,14,0.92); border: 1px solid var(--border);
          backdrop-filter: blur(16px); -webkit-backdrop-filter: blur(16px); border-radius: 14px; padding: 9px 12px;
          font-size: 12px; display: flex; justify-content: space-between; align-items: center; gap: 8px;
          z-index: 25; pointer-events: none; opacity: 1; transform: translateY(0) scale(1);
          transition: transform 240ms var(--ease-out), opacity 180ms ease;
        }
        #toast.is-hidden { opacity: 0; transform: translateY(12px) scale(0.97); }
        .toast-main { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; transition: filter 160ms ease, opacity 160ms ease; }
        .toast-main.swapping { filter: blur(2px); opacity: 0.65; }
        .toast-badge { font-family: ui-monospace, monospace; font-variant-numeric: tabular-nums; font-size: 10px; color: var(--amber); flex: 0 0 auto; }

        /* Bottom Dock */
        footer {
          display: flex; align-items: center; gap: 8px;
          padding: 10px 12px calc(var(--safe-bot) + 10px);
          background: rgba(25,24,22,0.94); backdrop-filter: blur(18px);
          border-top: 1px solid var(--border); z-index: 20;
        }
        #cmd-input {
          flex: 1; min-width: 0; background: var(--bg); border: 1px solid var(--border);
          color: var(--paper); border-radius: 14px; padding: 11px 14px; font-size: 15px; outline: none;
        }
        #cmd-input:focus { border-color: var(--coral); }
        .dock-btn {
          height: 44px; min-width: 44px; padding: 0 12px; border-radius: 14px; border: 1px solid var(--border);
          background: var(--surface2); color: var(--paper); font-size: 13px; font-weight: 700;
          display: inline-flex; align-items: center; justify-content: center; cursor: pointer;
          user-select: none; -webkit-user-select: none; flex: 0 0 auto;
          transition: transform 140ms var(--ease-out), background-color 160ms ease;
        }
        .dock-btn:active { transform: scale(0.95); }
        #ptt-btn { background: var(--paper); color: #0f0f0e; border-color: transparent; min-width: 56px; }
        #ptt-btn.rec { background: var(--coral); color: #0f0f0e; animation: pulse 1s infinite; }
        @keyframes pulse { 0%,100% { box-shadow: 0 0 0 0 rgba(255,107,74,0.55); } 50% { box-shadow: 0 0 0 10px rgba(255,107,74,0); } }
        #stop-btn { background: rgba(239,68,68,0.16); color: var(--danger); border-color: rgba(239,68,68,0.35); }

        /* Approval Sheet (Vaul-style drawer curve, faster exit than enter) */
        #sheet-backdrop {
          position: fixed; inset: 0; background: rgba(0,0,0,0.58); z-index: 50;
          display: flex; align-items: flex-end; justify-content: center; padding: 12px;
          opacity: 1; pointer-events: auto;
          transition: opacity 220ms ease;
        }
        #sheet-backdrop.is-hidden { opacity: 0; pointer-events: none; }
        .sheet {
          width: 100%; max-width: 460px; background: var(--surface);
          border: 1px solid var(--border); border-radius: 22px;
          padding: 12px 18px calc(var(--safe-bot) + 18px);
          box-shadow: 0 -16px 48px rgba(0,0,0,0.65);
          transform: translateY(0);
          transition: transform 320ms var(--ease-drawer);
          will-change: transform;
        }
        .sheet-handle { width: 38px; height: 4px; border-radius: 999px; background: rgba(247,245,239,0.22); margin: 0 auto 12px; }
        #sheet-backdrop.is-hidden .sheet {
          transform: translateY(calc(100% + 24px));
          transition-duration: 200ms;
        }
        .sheet.dragging { transition: none; }
        .sheet h3 { margin: 0 0 6px; font-size: 16px; }
        .sheet p { margin: 0 0 12px; font-size: 13px; color: var(--muted); }
        .sheet code {
          display: block; background: var(--bg); border: 1px solid var(--border);
          border-radius: 10px; padding: 10px 12px; font-size: 13px; color: var(--amber);
          word-break: break-word; margin-bottom: 14px;
        }
        .sheet-actions { display: flex; gap: 10px; }
        .sheet-actions button {
          flex: 1; padding: 13px; border-radius: 13px; border: 0; font-size: 15px; font-weight: 700; cursor: pointer;
          transition: transform 140ms var(--ease-out);
        }
        .sheet-actions button:active { transform: scale(0.97); }
        .btn-deny { background: var(--surface2); color: var(--paper); }
        .btn-allow { background: var(--coral); color: #0f0f0e; }

        @media (hover: hover) and (pointer: fine) {
          .el-row:hover { background: var(--surface2); }
          .btn-primary:hover, .btn-allow:hover { opacity: 0.92; }
        }
        @media (prefers-reduced-motion: reduce) {
          *, *::before, *::after {
            animation-duration: 0.01ms !important;
            transition-duration: 120ms !important;
          }
          #toast.is-hidden, #sheet-backdrop.is-hidden .sheet { transform: none !important; }
        }
      </style>
    </head>
    <body>
      <div id="pair-view">
        <div class="pair-card">
          <img src="/icon.svg" alt="Glide">
          <h1>Glide Remote</h1>
          <p>Enter the pairing token shown by your Mac over Tailscale.</p>
          <input id="pair-token" class="pair-input" placeholder="XXXX-XXXX-XXXX" autocomplete="off" autocorrect="off" autocapitalize="characters" spellcheck="false">
          <button id="pair-submit" class="btn-primary">Connect</button>
          <div id="pair-err" class="pair-err"></div>
          <div class="pair-hint">glide remote token</div>
        </div>
      </div>

      <div id="app" class="hidden">
        <header>
          <span id="conn-dot" class="dot"></span>
          <div class="meta">
            <div id="meta-title" class="meta-title">Connecting…</div>
            <div id="meta-sub" class="meta-sub">0 B/s · Tailscale</div>
          </div>
          <div class="seg" role="tablist">
            <button data-tier="tiles" class="active">Tiles</button>
            <button data-tier="video">Video</button>
            <button data-tier="semantic">List</button>
          </div>
          <button id="hints-btn" class="icon-btn" title="Numbered hints">#</button>
          <button id="awake-btn" class="icon-btn" title="Keep Mac awake">☀</button>
        </header>

        <div id="banner" class="hidden">
          <div class="banner-row">
            <div id="banner-msg" class="banner-msg"></div>
            <div class="banner-actions">
              <button id="wake-btn" class="chip-btn accent hidden">Wake</button>
              <a id="vnc-btn" class="chip-btn hidden" href="#">Unlock (VNC)</a>
            </div>
          </div>
          <div id="banner-hints" class="banner-hints"></div>
        </div>

        <main>
          <div id="canvas-wrap">
            <div id="stage-inner">
              <canvas id="mirror" width="1280" height="800"></canvas>
              <div id="hints-layer"></div>
            </div>
            <div id="empty-canvas">
              <span>Waiting for display frame…</span>
              <span style="font-size:11px;opacity:.7">0 B/s when idle · password managers hidden</span>
            </div>
            <button id="zoom-reset" class="hidden">1.0×</button>
          </div>

          <div id="list-wrap" class="hidden">
            <div class="list-toolbar">
              <input id="list-filter" type="search" placeholder="Filter controls…">
              <button id="list-refresh" class="chip-btn">Refresh</button>
            </div>
            <div id="list-items"></div>
          </div>
        </main>

        <div id="toast" class="is-hidden">
          <span id="toast-main" class="toast-main"></span>
          <span id="toast-badge" class="toast-badge"></span>
        </div>

        <footer>
          <input id="cmd-input" type="text" placeholder="Ask or command Glide…" enterkeyhint="send" autocomplete="off">
          <button id="ptt-btn" class="dock-btn" title="Hold to speak">Hold</button>
          <button id="stop-btn" class="dock-btn" title="Stop agent">■</button>
        </footer>
      </div>

      <div id="sheet-backdrop" class="is-hidden">
        <div class="sheet" id="sheet">
          <div class="sheet-handle"></div>
          <h3>Confirm action</h3>
          <p id="sheet-reason"></p>
          <code id="sheet-cmd"></code>
          <div class="sheet-actions">
            <button id="sheet-deny" class="btn-deny">Deny</button>
            <button id="sheet-allow" class="btn-allow">Allow Once</button>
          </div>
        </div>
      </div>

      <script>
      (() => {
        const $ = (id) => document.getElementById(id);
        let ws = null;
        let tier = "tiles";
        let hintsOn = false;
        let keepAwake = false;
        let vncURL = null;
        let login = "";
        let appName = "Glide";
        let elements = [];
        let pendingCommand = null;
        let hasFrame = false;
        let bytesWindow = 0;
        let reconnectDelay = 1000;
        let toastTimer = null;
        let videoDecoder = null;
        let videoReady = false;

        // Zoom/pan state
        let scale = 1, panX = 0, panY = 0;
        const canvas = $("mirror");
        const ctx = canvas.getContext("2d", { alpha: false });
        const stageInner = $("stage-inner");

        function showToast(main, badge = "", ms = 3200) {
          const tm = $("toast-main");
          if (!$("toast").classList.contains("is-hidden") && tm.textContent !== main) {
            tm.classList.add("swapping");
            setTimeout(() => { tm.textContent = main; tm.classList.remove("swapping"); }, 80);
          } else {
            tm.textContent = main;
          }
          $("toast-badge").textContent = badge;
          $("toast").classList.remove("is-hidden");
          clearTimeout(toastTimer);
          if (ms > 0) toastTimer = setTimeout(() => $("toast").classList.add("is-hidden"), ms);
        }

        function fmtBytes(b) {
          if (b < 1024) return b + " B/s";
          if (b < 1024 * 1024) return (b / 1024).toFixed(1) + " KB/s";
          return (b / (1024 * 1024)).toFixed(2) + " MB/s";
        }

        setInterval(() => {
          const who = login ? ` · ${login}` : "";
          $("meta-sub").textContent = `${fmtBytes(bytesWindow)} · ${tier}${who}`;
          bytesWindow = 0;
        }, 1000);

        function applyTransform() {
          stageInner.style.transform = `translate(${panX}px, ${panY}px) scale(${scale})`;
          if (scale > 1.02) {
            $("zoom-reset").textContent = scale.toFixed(1) + "× · Reset";
            $("zoom-reset").classList.remove("hidden");
          } else {
            $("zoom-reset").classList.add("hidden");
          }
        }
        $("zoom-reset").onclick = () => { scale = 1; panX = 0; panY = 0; applyTransform(); };

        function fitCanvas() {
          const wrap = $("canvas-wrap").getBoundingClientRect();
          const aspect = canvas.width / Math.max(1, canvas.height);
          let w = wrap.width, h = w / aspect;
          if (h > wrap.height) { h = wrap.height; w = h * aspect; }
          canvas.style.width = Math.round(w) + "px";
          canvas.style.height = Math.round(h) + "px";
        }
        window.addEventListener("resize", fitCanvas);

        function spawnRipple(cx, cy) {
          const el = document.createElement("div");
          el.className = "ripple";
          el.style.left = cx + "px";
          el.style.top = cy + "px";
          document.body.appendChild(el);
          setTimeout(() => el.remove(), 360);
        }

        function send(obj) {
          if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(obj));
        }

        function setTier(next, notify = true) {
          tier = next;
          document.querySelectorAll(".seg button").forEach((b) => b.classList.toggle("active", b.dataset.tier === tier));
          $("canvas-wrap").classList.toggle("hidden", tier === "semantic");
          $("list-wrap").classList.toggle("hidden", tier !== "semantic");
          if (tier === "video" && typeof VideoDecoder === "undefined") {
            showToast("WebCodecs unavailable — using Tiles", "fallback");
            setTier("tiles", notify);
            return;
          }
          if (tier !== "video" && videoDecoder) {
            try { videoDecoder.close(); } catch {}
            videoDecoder = null; videoReady = false;
          }
          if (notify) {
            const maxWidth = Math.min(1440, Math.max(720, Math.round(window.innerWidth * Math.min(window.devicePixelRatio || 2, 2))));
            send({ type: "mode", tier, maxWidth, codec: "h264", bitrate: 1500000 });
          }
        }
        document.querySelectorAll(".seg button").forEach((b) => { b.onclick = () => setTier(b.dataset.tier, true); });

        $("hints-btn").onclick = () => {
          hintsOn = !hintsOn;
          $("hints-btn").classList.toggle("on", hintsOn);
          $("hints-layer").classList.toggle("hidden", !hintsOn);
          send({ type: "hints", enabled: hintsOn });
          renderHints();
        };

        $("awake-btn").onclick = () => {
          keepAwake = !keepAwake;
          $("awake-btn").classList.toggle("awake", keepAwake);
          send({ type: "keep_awake", enabled: keepAwake });
        };

        $("wake-btn").onclick = () => send({ type: "wake" });
        $("stop-btn").onclick = () => { send({ type: "stop" }); showToast("Stopped.", "", 1500); };
        $("list-refresh").onclick = () => send({ type: "refresh_elements" });
        $("list-filter").oninput = renderList;

        $("cmd-input").addEventListener("keydown", (e) => {
          if (e.key === "Enter") {
            const text = $("cmd-input").value.trim();
            if (!text) return;
            $("cmd-input").value = "";
            $("cmd-input").blur();
            send({ type: "do", text });
            showToast(`“${text}”`, "running…", 0);
          }
        });

        function showApproval(cmd, reason) {
          pendingCommand = cmd;
          $("sheet-cmd").textContent = cmd;
          $("sheet-reason").textContent = reason || "Requires confirmation.";
          $("sheet").style.transform = "";
          $("sheet-backdrop").classList.remove("is-hidden");
        }
        function hideApproval() {
          pendingCommand = null;
          $("sheet").style.transform = "";
          $("sheet-backdrop").classList.add("is-hidden");
        }
        // Momentum-based swipe-to-dismiss with damped upward resistance
        let sDragY = null, sDragT = 0;
        const sheetEl = $("sheet");
        sheetEl.addEventListener("pointerdown", (e) => {
          if (e.target.tagName === "BUTTON" || sDragY !== null) return;
          sDragY = e.clientY; sDragT = performance.now();
          sheetEl.classList.add("dragging");
          sheetEl.setPointerCapture(e.pointerId);
        });
        sheetEl.addEventListener("pointermove", (e) => {
          if (sDragY === null) return;
          let dy = e.clientY - sDragY;
          if (dy < 0) dy = -Math.pow(Math.abs(dy), 0.72); // damped upward resistance
          sheetEl.style.transform = `translateY(${dy}px)`;
        });
        sheetEl.addEventListener("pointerup", (e) => {
          if (sDragY === null) return;
          const dy = e.clientY - sDragY;
          const vel = Math.abs(dy) / Math.max(1, performance.now() - sDragT);
          sDragY = null;
          sheetEl.classList.remove("dragging");
          if (dy > 0 && (dy >= 80 || vel > 0.11)) {
            send({ type: "deny" }); hideApproval();
          } else {
            sheetEl.style.transform = "";
          }
        });
        $("sheet-deny").onclick = () => { send({ type: "deny" }); hideApproval(); };
        $("sheet-allow").onclick = () => { if (pendingCommand) send({ type: "approve", command: pendingCommand }); hideApproval(); };

        function updatePower(p) {
          if (!p) return;
          keepAwake = !!p.keepAwakeActive;
          $("awake-btn").classList.toggle("awake", keepAwake);
          const banner = $("banner");
          if (p.state === "awake") {
            banner.classList.add("hidden");
            return;
          }
          banner.classList.remove("hidden");
          banner.classList.toggle("locked", p.state === "locked");
          $("banner-msg").textContent = p.message || p.state;
          $("wake-btn").classList.toggle("hidden", p.state !== "displayAsleep" && p.state !== "locked");
          if (p.state === "locked" && vncURL) {
            $("vnc-btn").href = vncURL;
            $("vnc-btn").classList.remove("hidden");
          } else {
            $("vnc-btn").classList.add("hidden");
          }
          $("banner-hints").textContent = (p.caveatHints || []).slice(0, 2).join(" ");
        }

        function renderHints() {
          const layer = $("hints-layer");
          layer.innerHTML = "";
          if (!hintsOn) return;
          for (const el of elements.slice(0, 70)) {
            const pill = document.createElement("button");
            pill.className = "hint-pill";
            pill.textContent = el.i;
            pill.style.left = (Math.max(0, Math.min(0.98, el.nx)) * 100) + "%";
            pill.style.top = (Math.max(0, Math.min(0.98, el.ny)) * 100) + "%";
            pill.onclick = (ev) => { ev.stopPropagation(); send({ type: "click_index", index: el.i }); };
            layer.appendChild(pill);
          }
        }

        function renderList() {
          const q = $("list-filter").value.trim().toLowerCase();
          const root = $("list-items");
          root.innerHTML = "";
          const filtered = elements.filter((e) => !q || (e.l || "").toLowerCase().includes(q) || (e.r || "").toLowerCase().includes(q) || String(e.i) === q);
          if (!filtered.length) {
            root.innerHTML = `<div style="padding:28px;text-align:center;color:var(--muted);font-size:13px">No matching controls</div>`;
            return;
          }
          for (const el of filtered) {
            const btn = document.createElement("button");
            btn.className = "el-row";
            if (!el.en) btn.disabled = true;
            btn.innerHTML = `<span class="el-idx">${el.i}</span><span class="el-role">${esc(el.r)}</span><span class="el-label">${esc(el.l || "(unlabeled)")}</span>${el.v ? `<span class="el-val">${esc(el.v)}</span>` : ""}`;
            btn.onclick = () => send({ type: "click_index", index: el.i });
            root.appendChild(btn);
          }
        }
        function esc(s) { return String(s).replace(/[&<>"']/g, (c) => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c])); }

        async function decodeJPEG(u8) {
          const blob = new Blob([u8], { type: "image/jpeg" });
          if (typeof createImageBitmap === "function") return await createImageBitmap(blob);
          return await new Promise((resolve, reject) => {
            const img = new Image();
            const url = URL.createObjectURL(blob);
            img.onload = () => { URL.revokeObjectURL(url); resolve(img); };
            img.onerror = (e) => { URL.revokeObjectURL(url); reject(e); };
            img.src = url;
          });
        }

        async function handleBinary(buf) {
          bytesWindow += buf.byteLength;
          const view = new DataView(buf);
          const u8 = new Uint8Array(buf);
          const type = u8[0];

          if (type === 0x01) {
            const w = view.getUint16(1), h = view.getUint16(3);
            const bmp = await decodeJPEG(u8.subarray(7));
            if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; fitCanvas(); }
            ctx.drawImage(bmp, 0, 0, w, h);
            if (bmp.close) bmp.close();
            if (!hasFrame) { hasFrame = true; $("empty-canvas").classList.add("hidden"); }
          } else if (type === 0x02) {
            const count = u8[3];
            let off = 4;
            const jobs = [];
            for (let i = 0; i < count && off + 12 <= u8.length; i++) {
              const x = view.getUint16(off), y = view.getUint16(off + 2);
              const w = view.getUint16(off + 4), h = view.getUint16(off + 6);
              const len = view.getUint32(off + 8);
              off += 12;
              if (off + len > u8.length) break;
              const slice = u8.subarray(off, off + len);
              off += len;
              jobs.push(decodeJPEG(slice).then((bmp) => ({ bmp, x, y, w, h })));
            }
            const decoded = await Promise.all(jobs);
            for (const d of decoded) {
              ctx.drawImage(d.bmp, d.x, d.y, d.w, d.h);
              if (d.bmp.close) d.bmp.close();
            }
            if (!hasFrame && decoded.length) { hasFrame = true; $("empty-canvas").classList.add("hidden"); }
          } else if (type === 0x03) {
            const w = view.getUint16(2), h = view.getUint16(4);
            const strLen = u8[6];
            const codec = new TextDecoder().decode(u8.subarray(7, 7 + strLen));
            const desc = u8.slice(7 + strLen);
            if (typeof VideoDecoder === "undefined") { setTier("tiles", true); return; }
            try {
              if (videoDecoder) videoDecoder.close();
              videoDecoder = new VideoDecoder({
                output: (frame) => {
                  if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
                    canvas.width = frame.displayWidth; canvas.height = frame.displayHeight; fitCanvas();
                  }
                  ctx.drawImage(frame, 0, 0);
                  frame.close();
                  if (!hasFrame) { hasFrame = true; $("empty-canvas").classList.add("hidden"); }
                },
                error: () => { showToast("Video decode fallback → Tiles", "info"); setTier("tiles", true); }
              });
              videoDecoder.configure({ codec, codedWidth: w, codedHeight: h, description: desc, hardwareAcceleration: "prefer-hardware", optimizeForLatency: true });
              videoReady = true;
            } catch {
              showToast("Codec unsupported → Tiles", "fallback");
              setTier("tiles", true);
            }
          } else if (type === 0x04 && videoReady && videoDecoder) {
            const isKey = (u8[1] & 1) !== 0;
            const tsUs = view.getUint32(2) * 1000;
            try {
              videoDecoder.decode(new EncodedVideoChunk({ type: isKey ? "key" : "delta", timestamp: tsUs, data: u8.subarray(6) }));
            } catch {}
          }
        }

        // Touch & pointer gestures on canvas
        function normCoords(clientX, clientY) {
          const r = canvas.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return null;
          return { nx: Math.max(0, Math.min(1, (clientX - r.left) / r.width)), ny: Math.max(0, Math.min(1, (clientY - r.top) / r.height)) };
        }

        let tStart = null, lastTapTime = 0, longTimer = null, pinchStart = null, scrollAccumY = 0, scrollAccumX = 0, lastScrollSent = 0;
        const wrap = $("canvas-wrap");
        wrap.addEventListener("touchstart", (e) => {
          if (e.target.classList.contains("hint-pill")) return;
          if (e.touches.length === 2) {
            clearTimeout(longTimer); tStart = null;
            const [a, b] = e.touches;
            pinchStart = { dist: Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY), scale, panX, panY, mx: (a.clientX + b.clientX) / 2, my: (a.clientY + b.clientY) / 2 };
            return;
          }
          if (e.touches.length === 1) {
            const t = e.touches[0];
            tStart = { x: t.clientX, y: t.clientY, lx: t.clientX, ly: t.clientY, moved: false, firedLong: false };
            scrollAccumX = 0; scrollAccumY = 0;
            longTimer = setTimeout(() => {
              if (tStart && !tStart.moved) {
                tStart.firedLong = true;
                const p = normCoords(tStart.x, tStart.y);
                if (p) { spawnRipple(tStart.x, tStart.y); send({ type: "tap", ...p, clicks: 1, button: "right" }); }
              }
            }, 460);
          }
        }, { passive: true });

        wrap.addEventListener("touchmove", (e) => {
          if (e.touches.length === 2 && pinchStart) {
            const [a, b] = e.touches;
            const d = Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY);
            scale = Math.max(1, Math.min(4, pinchStart.scale * (d / Math.max(10, pinchStart.dist))));
            const mx = (a.clientX + b.clientX) / 2, my = (a.clientY + b.clientY) / 2;
            panX = pinchStart.panX + (mx - pinchStart.mx);
            panY = pinchStart.panY + (my - pinchStart.my);
            if (scale <= 1.01) { scale = 1; panX = 0; panY = 0; }
            applyTransform();
            return;
          }
          if (e.touches.length === 1 && tStart) {
            const t = e.touches[0];
            const dx = t.clientX - tStart.lx, dy = t.clientY - tStart.ly;
            tStart.lx = t.clientX; tStart.ly = t.clientY;
            if (Math.hypot(t.clientX - tStart.x, t.clientY - tStart.y) > 8) {
              tStart.moved = true; clearTimeout(longTimer);
            }
            if (!tStart.moved) return;
            if (scale > 1.02) {
              panX += dx; panY += dy; applyTransform();
            } else {
              scrollAccumX += dx; scrollAccumY += dy;
              const now = performance.now();
              if (now - lastScrollSent > 70 && (Math.abs(scrollAccumY) > 12 || Math.abs(scrollAccumX) > 12)) {
                const p = normCoords(t.clientX, t.clientY);
                if (p) send({ type: "scroll", ...p, dx: Math.round(-scrollAccumX / 24), dy: Math.round(-scrollAccumY / 24) });
                scrollAccumX = 0; scrollAccumY = 0; lastScrollSent = now;
              }
            }
          }
        }, { passive: true });

        wrap.addEventListener("touchend", (e) => {
          clearTimeout(longTimer);
          if (e.touches.length < 2) pinchStart = null;
          if (tStart && !tStart.moved && !tStart.firedLong && e.changedTouches.length) {
            const t = e.changedTouches[0];
            const p = normCoords(t.clientX, t.clientY);
            if (p) {
              const now = performance.now();
              const clicks = (now - lastTapTime < 280) ? 2 : 1;
              lastTapTime = now;
              spawnRipple(t.clientX, t.clientY);
              send({ type: "tap", ...p, clicks, button: "left" });
            }
          }
          if (e.touches.length === 0) tStart = null;
        });

        // Desktop pointer/wheel fallback for testing
        canvas.addEventListener("click", (e) => {
          if (e.pointerType === "touch") return;
          const p = normCoords(e.clientX, e.clientY);
          if (p) { spawnRipple(e.clientX, e.clientY); send({ type: "tap", ...p, clicks: 1, button: "left" }); }
        });
        wrap.addEventListener("wheel", (e) => {
          e.preventDefault();
          const p = normCoords(e.clientX, e.clientY);
          if (p) send({ type: "scroll", ...p, dx: Math.round(e.deltaX / 30), dy: Math.round(e.deltaY / 30) });
        }, { passive: false });

        // Push-to-Talk 16 kHz mono Int16 PCM streaming
        let audioCtx = null, micStream = null, micNode = null, pttActive = false;
        function downsampleToInt16(float32, inRate, outRate = 16000) {
          if (inRate === outRate) {
            const out = new Int16Array(float32.length);
            for (let i = 0; i < float32.length; i++) out[i] = Math.max(-1, Math.min(1, float32[i])) * 32767;
            return out;
          }
          const ratio = inRate / outRate;
          const outLen = Math.floor(float32.length / ratio);
          const out = new Int16Array(outLen);
          for (let i = 0; i < outLen; i++) {
            const s = Math.max(-1, Math.min(1, float32[Math.floor(i * ratio)]));
            out[i] = s < 0 ? s * 32768 : s * 32767;
          }
          return out;
        }
        async function startPTT() {
          if (pttActive) return;
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            showToast("Mic requires HTTPS (Tailscale Serve)", "error");
            return;
          }
          try {
            pttActive = true;
            $("ptt-btn").classList.add("rec");
            $("ptt-btn").textContent = "Live";
            micStream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true } });
            audioCtx = new (window.AudioContext || window.webkitAudioContext)();
            const src = audioCtx.createMediaStreamSource(micStream);
            send({ type: "audio_start" });
            const sendChunk = (f32) => {
              if (!pttActive || !ws || ws.readyState !== WebSocket.OPEN) return;
              const pcm = downsampleToInt16(f32, audioCtx.sampleRate, 16000);
              const pkt = new Uint8Array(1 + pcm.byteLength);
              pkt[0] = 0x10;
              pkt.set(new Uint8Array(pcm.buffer), 1);
              ws.send(pkt);
            };
            micNode = audioCtx.createScriptProcessor(2048, 1, 1);
            micNode.onaudioprocess = (ev) => sendChunk(ev.inputBuffer.getChannelData(0));
            const mute = audioCtx.createGain();
            mute.gain.value = 0;
            src.connect(micNode);
            micNode.connect(mute);
            mute.connect(audioCtx.destination);
          } catch (err) {
            stopPTT(false);
            showToast("Mic error: " + (err.message || err), "error");
          }
        }
        function stopPTT(commit = true) {
          if (!pttActive) return;
          pttActive = false;
          $("ptt-btn").classList.remove("rec");
          $("ptt-btn").textContent = "Hold";
          try { if (micNode) micNode.disconnect(); } catch {}
          try { if (micStream) micStream.getTracks().forEach((t) => t.stop()); } catch {}
          try { if (audioCtx) audioCtx.close(); } catch {}
          micNode = null; micStream = null; audioCtx = null;
          if (commit) send({ type: "audio_end" });
        }
        const ptt = $("ptt-btn");
        ptt.addEventListener("pointerdown", (e) => { e.preventDefault(); ptt.setPointerCapture(e.pointerId); startPTT(); });
        ptt.addEventListener("pointerup", () => stopPTT(true));
        ptt.addEventListener("pointercancel", () => stopPTT(false));

        // WebSocket connection
        function connectWS() {
          const proto = location.protocol === "https:" ? "wss:" : "ws:";
          ws = new WebSocket(`${proto}//${location.host}/ws`);
          ws.binaryType = "arraybuffer";
          $("conn-dot").className = "dot";
          ws.onopen = () => {
            reconnectDelay = 1000;
            $("conn-dot").className = "dot ok";
          };
          ws.onmessage = (ev) => {
            if (ev.data instanceof ArrayBuffer) {
              handleBinary(ev.data).catch(() => {});
              return;
            }
            let msg;
            try { msg = JSON.parse(ev.data); } catch { return; }
            if (msg.type === "hello") {
              login = msg.login || "";
              vncURL = msg.vncURL || null;
              updatePower(msg.power);
              setTier(msg.tier || "tiles", false);
              $("meta-title").textContent = appName;
              fitCanvas();
            } else if (msg.type === "power") {
              updatePower(msg.power);
            } else if (msg.type === "elements") {
              appName = msg.appName || "Mac";
              $("meta-title").textContent = msg.windowTitle ? `${appName} — ${msg.windowTitle}` : appName;
              elements = msg.elements || [];
              if (hintsOn) renderHints();
              if (tier === "semantic") renderList();
            } else if (msg.type === "transcript") {
              showToast(`“${msg.text}”`, `STT ${Math.round(msg.sttMs || 0)}ms`, 0);
            } else if (msg.type === "result") {
              if (msg.pendingCommand) showApproval(msg.pendingCommand, msg.pendingReason);
              showToast(msg.summary || msg.request, `${msg.tier || ""} · ${Math.round(msg.totalMs || 0)}ms · ${msg.tokens || 0} tok`, 3500);
            } else if (msg.type === "status") {
              if (msg.message) showToast(msg.message, msg.active ? "…" : "", msg.active ? 0 : 2200);
            } else if (msg.type === "error") {
              showToast(msg.message || "Error", "error", 4000);
            }
          };
          ws.onclose = () => {
            $("conn-dot").className = "dot err";
            $("meta-title").textContent = "Reconnecting…";
            setTimeout(connectWS, reconnectDelay);
            reconnectDelay = Math.min(8000, reconnectDelay * 1.6);
          };
        }

        async function enterApp() {
          $("pair-view").classList.add("hidden");
          $("app").classList.remove("hidden");
          connectWS();
        }

        async function doPair(token) {
          $("pair-err").textContent = "";
          const res = await fetch("/api/pair", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ token }),
          });
          const data = await res.json().catch(() => ({}));
          if (res.ok && data.ok) {
            if (location.search.includes("token=")) history.replaceState({}, "", "/");
            await enterApp();
          } else {
            $("pair-err").textContent = data.error || "Invalid token.";
          }
        }
        $("pair-submit").onclick = () => doPair($("pair-token").value.trim());
        $("pair-token").addEventListener("keydown", (e) => { if (e.key === "Enter") doPair($("pair-token").value.trim()); });

        // Boot: check existing session or auto-pair from ?token=
        (async () => {
          const urlToken = new URLSearchParams(location.search).get("token");
          if (urlToken) {
            $("pair-token").value = urlToken;
            await doPair(urlToken);
            return;
          }
          try {
            const me = await (await fetch("/api/me")).json();
            if (me.authenticated) { await enterApp(); return; }
          } catch {}
          $("pair-token").focus();
        })();
      })();
      </script>
    </body>
    </html>
    """##
}

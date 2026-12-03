// SPDX-License-Identifier: GPL-3.0-or-later
// core/spa-route-guard.js - reload into the provider this ROUTE actually needs.
//
// WHY THIS FILE EXISTS
// --------------------
// Chrome decides which content scripts to inject ONCE, from manifest `matches`,
// when a document loads. A single-page app never reloads a document, so
// navigating within it never re-evaluates those patterns. Whatever was injected
// on the first page stays resident for the life of the tab - and nothing else is
// ever injected.
//
// Arena ships two content-script entries for one SPA:
//    arena.ai/*        -> providers/arena.js   (plain chat)
//    arena.ai/agent*   -> providers/agent.js   (the Agent app)
// Clicking into /agent (the normal path) therefore leaves the PLAIN-CHAT
// provider resident, and providers/agent.js never loads. The visible result was
// Arena's own "Switch the mode dropdown to Direct" warning rendered ON
// arena.ai/agent - telling the user to leave the one page where Agent mode is
// the only mode.
//
// LMArena has the mirror-image gap: only `lmarena.ai/agent*` is declared, so
// navigating there from plain lmarena.ai injects NOTHING and no bar appears.
//
// This guard is declared on the BROAD patterns and loaded after the providers.
// It only ever reads `window.RLProvider.id` and compares it to what the current
// path requires. It never touches the UI, never runs mid-session, and reloads
// at most once per route (sessionStorage). It covers the case the per-provider
// check in core/main.js cannot: a host where NO provider was injected at all.
(() => {
  "use strict";

  // path pattern -> the provider id that must be resident there.
  const ROUTES = [
    { host: /(^|\.)arena\.ai$/, path: /^\/agent(\/|$)/, want: "agent" },
    { host: /(^|\.)arena\.ai$/, path: /^\/work(\/|$)/, want: "agent" },
    { host: /(^|\.)lmarena\.ai$/, path: /^\/agent(\/|$)/, want: "lmarena-agent" },
  ];
  const KEY = "rl_route_reload:";

  function expected() {
    const host = location.hostname;
    for (const r of ROUTES) {
      if (r.host.test(host) && r.path.test(location.pathname)) return r.want;
    }
    return null; // this route has no dedicated provider - nothing to enforce
  }

  function present() {
    try {
      return (typeof window.RLProvider !== "undefined" && window.RLProvider && window.RLProvider.id) || null;
    } catch { return null; }
  }

  function check() {
    const want = expected();
    if (!want) return;
    const have = present();
    if (have === want) return;
    // A provider IS running and is not the one this route wants. core/main.js
    // owns that case (it has the session state and the standby guard), and
    // reloading from two places would race. Only act when NOTHING loaded -
    // the host has no entry for this route at all.
    if (have) return;
    const key = KEY + location.pathname;
    try {
      if (sessionStorage.getItem(key)) return; // one attempt per route, ever
      sessionStorage.setItem(key, "1");
    } catch { return; }
    try {
      console.log("[rolink] route", location.pathname, "needs provider", want,
        "- nothing loaded here, reloading once to inject it");
    } catch {}
    try { location.reload(); } catch {}
  }

  // Give the providers a beat to define window.RLProvider before deciding that
  // nothing loaded (content scripts in one entry run in order, but a provider
  // that defines itself lazily would otherwise read as absent).
  try { check(); } catch {}
  setTimeout(() => { try { check(); } catch {} }, 800);
  try {
    window.addEventListener("popstate", () => setTimeout(() => { try { check(); } catch {} }, 800));
  } catch {}
})();

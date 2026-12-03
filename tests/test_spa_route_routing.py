"""SPA route routing: the provider injected must match the route, at any time.

THE BUG THIS FILE EXISTS FOR
----------------------------
"Arena Agent mode still doesn't work."

Arena ships two content-script entries for ONE single-page app:

    arena.ai/*      -> providers/arena.js   (plain chat, Direct/Battle modes)
    arena.ai/agent* -> providers/agent.js   (the Agent app)

Chrome evaluates `matches` ONCE, when the document loads. A single-page app
never reloads a document, so clicking into /agent (the normal path) leaves the
PLAIN-CHAT provider resident and providers/agent.js is never injected - not
later, not on any tick, not for the life of the tab.

The visible symptom was the plain-chat provider's own warning rendering ON
arena.ai/agent:

    "Switch the mode dropdown to Direct - RoLink only works in Direct mode here
     (current: Agent). For supervised Agent Mode, open arena.ai/agent instead."

...on arena.ai/agent. It told the user to leave Agent Mode for the page they
were already on.

LMArena had the mirror-image gap: only `lmarena.ai/agent*` was declared, so
arriving there from plain lmarena.ai injected NOTHING and no bar appeared.

WHY EVERY EARLIER FIX MISSED IT
-------------------------------
Every agent-mode fix so far (2.8.0 announced-command handling, 2.14.0
collapsed-container extraction) went into providers/agent.js - a file that was
not running. Code in an unloaded file cannot fix anything, and a diagnostic
inside it (the 2.14.0 orphanBlocks counter) cannot print. The bug was never in
the provider; it was in the assumption that a manifest `matches` re-evaluates
on navigation.

WHAT IS PINNED HERE
-------------------
  * SPA route handling exists at all (it did not, anywhere, before this)
  * both history hooks are wrapped AND popstate is listened for
  * the reload is one-per-route and never fires mid-session
  * a route with no injected provider at all is covered
  * arena.js no longer offers "switch to Direct" ON the Agent route
  * the routes that need dedicated providers stay excluded from broad patterns
"""
import json
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXT = os.path.join(ROOT, "rolink-extension")
MAIN = os.path.join(EXT, "core", "main.js")
GUARD = os.path.join(EXT, "core", "spa-route-guard.js")
ARENA = os.path.join(EXT, "providers", "arena.js")
MANIFEST = os.path.join(EXT, "manifest.json")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class SpaRouteHandlingExists(unittest.TestCase):
    """The capability itself. It was absent entirely before 2.15.0."""

    @classmethod
    def setUpClass(cls):
        cls.main = read(MAIN)
        cls.guard = read(GUARD)

    def test_main_wraps_history_pushstate_and_replacestate(self):
        for fn in ("pushState", "replaceState"):
            self.assertIn(fn, self.main,
                          "core/main.js must hook history.%s - without it a "
                          "client-side navigation is invisible to RoLink and the "
                          "injected provider stays wrong for the whole tab" % fn)
        self.assertRegex(
            self.main, r'for \(const fn of \["pushState", "replaceState"\]\)',
            "both history methods must be wrapped")

    def test_main_listens_for_popstate(self):
        self.assertIn('addEventListener("popstate"', self.main,
                      "back/forward navigation must be observed too")

    def test_mismatch_reload_is_one_per_route(self):
        """Never loop. A reload that re-arms itself is an infinite refresh."""
        self.assertIn("sessionStorage", self.main,
                      "the auto-reload must be gated through sessionStorage")
        self.assertIn("rl_reloaded_for:", self.main)

    def test_reload_never_fires_mid_session(self):
        """Dropping a live agent loop to fix a route is worse than the bug."""
        block = self.main[self.main.index("spa.provider_mismatch"):]
        self.assertRegex(
            block, r"if \(A\.started \|\| A\.starting \|\| A\.running\) return;",
            "the SPA watcher must bail out when a session is live or starting")

    def test_no_provider_at_all_is_covered(self):
        """lmarena: navigating into /agent injected nothing, so nothing ran."""
        self.assertIn("RLProvider", self.guard)
        self.assertIn("location.reload", self.guard)
        self.assertIn("lmarena-agent", self.guard,
                      "the guard must expect lmarena-agent on lmarena.ai/agent")


class ArenaProviderDoesNotContradictItself(unittest.TestCase):
    """The literal wrong message from the screenshot must be unreachable."""

    @classmethod
    def setUpClass(cls):
        cls.arena = read(ARENA)

    def test_agent_route_is_checked_before_the_mode_warning(self):
        body = self.arena[self.arena.index("function modeWarning()"):]
        sep = body.index("activeSeparateApp()")
        mode = body.index("activeUnsupportedMode()")
        self.assertLess(sep, mode,
                        "modeWarning must consult the separate-app route BEFORE "
                        "the chat-mode guard, or /agent is reported as a bad MODE")

    def test_agent_and_work_routes_are_declared(self):
        self.assertIn(r"{ route: /^\/agent(\/|$)/", self.arena)
        self.assertIn(r"{ route: /^\/work(\/|$)/", self.arena)

    def test_separate_app_makes_the_mode_unsupported(self):
        body = self.arena[self.arena.index("const isSupportedMode = () => {"):]
        self.assertLess(body.index("activeSeparateApp()"),
                        body.index("activeUnsupportedMode()"),
                        "isSupportedMode must reject a separate-app route")

    def test_restore_direct_never_runs_on_the_agent_app(self):
        body = self.arena[self.arena.index("async function restoreDirectOnce()"):]
        head = body[:body.index("await sleep")]
        self.assertIn("activeSeparateApp()", head,
                      "restoreDirectOnce must not drag the user out of Agent Mode "
                      "by clicking a dropdown that belongs to a different app")

    def test_offers_a_reload_affordance(self):
        self.assertIn("rl-reload-app", self.arena)
        main = read(MAIN)
        self.assertIn('querySelector(".rl-reload-app")', main,
                      "the bar must actually bind the reload link it renders")


class ManifestRoutesStayConsistent(unittest.TestCase):
    """A dedicated route must not be swallowed by a broader pattern."""

    @classmethod
    def setUpClass(cls):
        cls.manifest = json.loads(read(MANIFEST))

    def test_agent_routes_are_excluded_from_the_broad_arena_entry(self):
        broad = [cs for cs in self.manifest["content_scripts"]
                 if "https://arena.ai/*" in cs.get("matches", [])
                 and "providers/arena.js" in cs.get("js", [])]
        self.assertTrue(broad, "the broad arena.ai entry disappeared")
        excluded = broad[0].get("exclude_matches", [])
        self.assertIn("https://arena.ai/agent*", excluded)
        self.assertIn("https://arena.ai/work*", excluded)

    def test_each_agent_route_loads_exactly_one_agent_provider(self):
        cases = {
            "https://arena.ai/agent*": "providers/agent.js",
            "https://lmarena.ai/agent*": "providers/lmarena-agent.js",
        }
        for pattern, provider in cases.items():
            entries = [cs for cs in self.manifest["content_scripts"]
                       if pattern in cs.get("matches", [])]
            self.assertEqual(len(entries), 1, "expected one entry for %s" % pattern)
            self.assertIn(provider, entries[0]["js"])

    def test_spa_guard_is_installed_on_every_arena_and_lmarena_entry(self):
        """Covers the case where NOTHING was injected for the route."""
        hosts = ("arena.ai", "lmarena.ai")
        for cs in self.manifest["content_scripts"]:
            if not any(any(h in p for h in hosts) for p in cs.get("matches", [])):
                continue
            self.assertIn("core/spa-route-guard.js", cs["js"],
                          "entry %s has no SPA route guard" % cs["matches"])

    def test_guard_file_is_declared_and_exists(self):
        self.assertTrue(os.path.exists(GUARD), "core/spa-route-guard.js is missing")
        declared = any("core/spa-route-guard.js" in cs.get("js", [])
                       for cs in self.manifest["content_scripts"])
        self.assertTrue(declared, "the guard ships but no entry loads it")


class ProviderDiagnosticInTooltip(unittest.TestCase):
    """So a screenshot alone names the provider that is running."""

    def test_brand_tooltip_carries_provider_id(self):
        main = read(MAIN)
        self.assertRegex(
            main, r"brandEl\.title\s*=\s*`RoLink \$\{EXT_VERSION\}.*provider: \$\{P\.id\}",
            "the brand tooltip must name the running provider - the last three "
            "'agent mode is broken' reports could not answer which provider ran")


if __name__ == "__main__":
    unittest.main()

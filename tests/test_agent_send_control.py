"""The send control must be found on the REAL composer shapes Arena ships.

THE BUG (2.16.0: "Arena Agent send control not found (send: no send candidates)")
-------------------------------------------------------------------------------
The bar read "Agent active", `editor=true`, `turns=1u/0a` - the bootstrap was
typed into the composer successfully - and then Start failed at the last step:

    Arena Agent send control not found (send: no send candidates)

`no send candidates` is emitted only when seenTotal === 0: NONE of the four
selectors matched ANYWHERE in the document, while a visible arrow button sat
next to the composer.

    'button[aria-label*="Send" i]'      English-only
    'button[aria-label*="Submit" i]'    English-only
    'button[data-testid*="send" i]'     absent on /agent
    'button[type="submit"]'             /agent has no <form>; dead by design

providers/arena.js drives the SAME site in Direct mode and finds the same button
with a REGEX over the label: /send message|envoyer/i. Two providers disagreeing
about how to find one button on one site was the defect.

WHAT IS PINNED HERE
-------------------
The discovery logic is extracted from the provider and RUN against DOM fixtures
(node + a tiny fake document), so these are behavioural tests, not string
greps:

  * C1 icon-only <svg> send button, no type=submit, no data-testid  -> found
  * C2 aria-label="Envoyer" (localized)                            -> found
  * C3 send button as a SIBLING of the composer, not a descendant  -> found
  * C4 a failure names what it searched (census), not just "nothing"
  * C5 a Stop control is NEVER returned as send (destructive misclick)
"""
import os
import re
import shutil
import subprocess
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOSTS = ("agent.js", "lmarena-agent.js")
PROVIDERS = os.path.join(ROOT, "rolink-extension", "providers")


def read(name):
    with open(os.path.join(PROVIDERS, name), encoding="utf-8") as handle:
        return handle.read()


def extract_send_block(src):
    start = src.index("  // ── Send control (layered; never by position)")
    end = src.index("  // ── Provider definition (generic factory + Agent augment)")
    return src[start:end]


@unittest.skipIf(shutil.which("node") is None, "node not available")
class SendDiscoveryBehaviour(unittest.TestCase):
    """Run the real findSend() against synthetic composers."""

    def run_findSend(self, dom_js):
        """Build a fake DOM, run the provider's findSend, return its result."""
        src = read("agent.js")
        block = extract_send_block(src)
        script = r"""
// ── minimal fake DOM ──────────────────────────────────────────────────────
let DIAG = [];
function diag(ev, data){ DIAG.push({ev, data}); }
const OWN = new Set();
function inOwnUi(){ return false; }
function inVoteDialog(){ return false; }
function isShown(){ return true; }
function getEditor(){ return globalThis.__editor || null; }
let lastSendMiss = "";

class El {
  constructor(tag, attrs, kids) {
    this.tagName = (tag||"div").toUpperCase();
    this.attrs = attrs || {};
    this.children = kids || [];
    this.parentElement = null;
    this.innerText = "";
    this.textContent = "";
    this.disabled = false;
    for (const k of this.children) k.parentElement = this;
    this._text();
  }
  _text(){
    let t = this.attrs._text || "";
    for (const k of this.children) t += (k.textContent || "");
    this.textContent = t;
  }
  getAttribute(n){ return this.attrs[n] != null ? this.attrs[n] : null; }
  hasAttribute(n){ return this.attrs[n] != null; }
  get isConnected(){ return true; }
  getClientRects(){ return [1]; }
  querySelectorAll(sel){
    const out = [];
    const match = (e) => {
      const t = e.tagName.toLowerCase();
      if (sel === "button") return t === "button";
      if (sel === '[role="button"]') return e.attrs.role === "button";
      if (sel === "svg") return t === "svg";
      if (sel === "rect") return t === "rect";
      if (sel === "path, polygon, line") return ["path","polygon","line"].includes(t);
      return false;
    };
    const walk = (e) => { for (const k of e.children) { if (match(k)) out.push(k); walk(k); } };
    walk(this);
    return out;
  }
  querySelector(sel){ const r = this.querySelectorAll(sel); return r.length ? r[0] : null; }
}
globalThis.El = El;
const docRoot = new El("body", {}, []);
globalThis.document = {
  querySelectorAll(sel){
    if (sel === "button") return docRoot.querySelectorAll("button");
    if (sel === '[role="button"]') return docRoot.querySelectorAll('[role="button"]');
    return [];
  },
};
function mount(tree){ docRoot.children = [tree]; tree.parentElement = null; }

// ── the provider's own code ───────────────────────────────────────────────
__BLOCK__

// ── fixtures ──────────────────────────────────────────────────────────────
__FIXTURE__
const found = findSend();
globalThis.__result = {
  found: !!found,
  name: found ? (found.getAttribute("aria-label") || found.getAttribute("title") || "") : "",
  miss: lastSendMiss,
  diag: DIAG,
};
"""
        script = script.replace("__BLOCK__", block).replace("__FIXTURE__", dom_js)
        out = subprocess.run(
            ["node", "-e", script + "\n;console.log(JSON.stringify(globalThis.__result));"],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0,
                         "node failed:\n%s\n%s" % (out.stdout[-2000:], out.stderr[-3000:]))
        import json
        return json.loads(out.stdout.strip().split("\n")[-1])

    # C1: icon-only svg arrow, no submit, no testid (the screenshot's button)
    def test_icon_only_svg_arrow_is_found(self):
        fixture = r"""
const svg = new El("svg", {}, [new El("path", {}, [])]);
const sendBtn = new El("button", {"aria-label": ""}, [svg]);
const editor = new El("div", {"contenteditable": "true"}, []);
const card = new El("div", {}, [editor, sendBtn]);
mount(card);
globalThis.__editor = editor;
"""
        r = self.run_findSend(fixture)
        self.assertTrue(r["found"], "icon-only svg arrow was not found; miss=%s" % r["miss"])

    # C2: localized label - the regression that motivated this file
    def test_localized_envoyer_label_is_found(self):
        fixture = r"""
const sendBtn = new El("button", {"aria-label": "Envoyer"}, []);
const editor = new El("div", {"contenteditable": "true"}, []);
const card = new El("div", {}, [editor, sendBtn]);
mount(card);
globalThis.__editor = editor;
"""
        r = self.run_findSend(fixture)
        self.assertTrue(r["found"],
                        "aria-label=\"Envoyer\" was not found - the English-only "
                        "selectors are back; miss=%s" % r["miss"])

    # C3: the arrow is a SIBLING of the editor wrapper, not inside it
    def test_send_button_as_sibling_of_composer_is_found(self):
        fixture = r"""
const editor = new El("div", {"contenteditable": "true"}, []);
const editorWrap = new El("div", {}, [editor]);
const sendBtn = new El("button", {"aria-label": "Send message"}, []);
// card holds BOTH, but the button is NOT a descendant of the editor wrapper
const card = new El("div", {}, [editorWrap, sendBtn]);
mount(card);
globalThis.__editor = editor;
"""
        r = self.run_findSend(fixture)
        self.assertTrue(r["found"],
                        "send button as a sibling of the composer wrapper was not "
                        "found - composerScope() is too narrow; miss=%s" % r["miss"])

    # C5: never return Stop as send
    def test_stop_control_is_never_treated_as_send(self):
        fixture = r"""
const stopBtn = new El("button", {"aria-label": "Stop generation"}, [new El("rect", {}, [])]);
const editor = new El("div", {"contenteditable": "true"}, []);
const card = new El("div", {}, [editor, stopBtn]);
mount(card);
globalThis.__editor = editor;
"""
        r = self.run_findSend(fixture)
        self.assertFalse(r["found"],
                         "a Stop control was returned as the SEND button - that is a "
                         "destructive misclick mid-generation")

    # C4: the failure explains what it searched
    def test_failure_reports_a_census(self):
        fixture = r"""
const editor = new El("div", {"contenteditable": "true"}, []);
const card = new El("div", {}, [editor]);
mount(card);
globalThis.__editor = editor;
"""
        r = self.run_findSend(fixture)
        self.assertFalse(r["found"])
        miss = r["miss"]
        self.assertIn("buttons scanned", miss,
                      "a send failure must report how many buttons it saw, not "
                      "just 'no send candidates'; got %r" % miss)
        self.assertIn("composer scope", miss,
                      "a send failure must report the scope it searched; got %r" % miss)


class SendDiscoverySource(unittest.TestCase):
    """Statics that the behavioural tests cannot cover."""

    def test_providers_share_the_arena_regex(self):
        for name in HOSTS:
            src = read(name)
            block = extract_send_block(src)
            self.assertIn("SEND_ARIA_RE", block,
                          "%s lost the shared label regex" % name)
            self.assertRegex(block, r"envoyer",
                             "%s: the regex must cover the localized label that "
                             "arena.js already handles" % name)

    def test_named_layer_covers_tooltip_attributes(self):
        for name in HOSTS:
            block = extract_send_block(read(name))
            for attr in ("aria-label", "title", "data-tooltip"):
                self.assertIn(attr, block,
                              "%s: icon-only buttons name themselves through %s"
                              % (name, attr))

    def test_plain_enter_is_attempted_before_the_modified_chord(self):
        for name in HOSTS:
            src = read(name)
            i_plain = src.find("for (const mods of [{}, { ctrlKey: true")
            self.assertGreater(i_plain, -1,
                               "%s must try a plain Enter: ProseMirror composers "
                               "submit on bare Enter and ignore synthetic Cmd+Enter"
                               % name)

    def test_failure_has_its_own_refusal_code(self):
        for name in HOSTS:
            self.assertIn("R7-no-send-control", read(name),
                          "%s: a send failure must name its gate, not report a "
                          "generic startup failure" % name)

    def test_dump_on_miss_is_emitted(self):
        for name in HOSTS:
            self.assertIn("agent.send.dump", read(name),
                          "%s must dump the composer neighbourhood on failure so "
                          "the next report identifies the real control" % name)

    def test_arena_and_agent_agree_on_the_send_regex(self):
        """The two providers drive one site; they must not disagree on one button."""
        arena = read("arena.js")
        self.assertIn("send message|envoyer", arena,
                      "arena.js's working sendAria regex changed - re-sync agent.js")
        for name in HOSTS:
            self.assertRegex(extract_send_block(read(name)), r"send message|envoyer")


if __name__ == "__main__":
    unittest.main()

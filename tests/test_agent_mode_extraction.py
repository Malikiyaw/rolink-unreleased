"""Agent-mode command extraction must survive COLLAPSED containers.

THE BUG (a month of "agent mode didn't go through to Studio")
-------------------------------------------------------------
On arena.ai/agent and lmarena.ai/agent the command JSON and the code are
routinely rendered inside a folded row - "show steps", "view code", a collapsed
tool-call card, a <details> element, or a virtualized list row. A collapsed
element has NO client rects, so `isShown()` returns false, and strategy C
(`allItems`, the code-anchored fallback) did:

    if (!isShown(b)) continue;

The block was then skipped. The command never became a turn, never reached the
parser, and never reached Studio - while the text sat fully present in the DOM
the whole time. Nothing in the UI said a command had been found and dropped, so
it looked exactly like "the model didn't send anything".

The gate is still needed: a detached or empty block must not fabricate a turn.
The fix admits a block when its TEXT is really present, even if it has no box.

WHAT THIS TEST PINS
-------------------
  * the visibility gate is no longer absolute (both hosts)
  * `blockTextPresent` exists and requires real text (both hosts)
  * blocks that carry a command but yield no turn are counted, so the failure
    is diagnosable instead of silent (both hosts)
"""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROVIDERS = os.path.join(ROOT, "rolink-extension", "providers")
HOSTS = ("agent.js", "lmarena-agent.js")


class AgentCollapsedBlockTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = {}
        for name in HOSTS:
            path = os.path.join(PROVIDERS, name)
            with open(path, encoding="utf-8") as handle:
                cls.src[name] = handle.read()

    def test_collapsed_blocks_are_admitted(self):
        """The bare `if (!isShown(b)) continue;` must be gone from both hosts."""
        for name in HOSTS:
            src = self.src[name]
            self.assertNotIn(
                "if (!isShown(b)) continue;",
                src,
                "%s still drops code blocks that have no layout box - a command "
                "inside a collapsed accordion/<details> row is skipped and never "
                "becomes a turn. This is the agent-mode silent-drop path." % name,
            )
            self.assertIn(
                "if (!isShown(b) && !blockTextPresent(b)) continue;",
                src,
                "%s must gate on isShown OR blockTextPresent" % name,
            )

    def test_block_text_present_requires_real_text(self):
        for name in HOSTS:
            src = self.src[name]
            match = re.search(
                r"function blockTextPresent\(el\) \{(.*?)\n  \}", src, re.S)
            self.assertIsNotNone(match, "%s has no blockTextPresent" % name)
            body = match.group(1)
            self.assertIn("isConnected", body,
                          "%s must not anchor on a detached node" % name)
            self.assertIn("textContent", body,
                          "%s must read textContent (innerText is empty when "
                          "collapsed)" % name)
            self.assertRegex(body, r"length\s*>=\s*\d+",
                             "%s must require a minimum text length" % name)

    def test_orphan_command_blocks_are_counted(self):
        """A command block that yields no turn must be reported, not swallowed."""
        for name in HOSTS:
            src = self.src[name]
            self.assertIn("orphanBlocks", src,
                          "%s must count command blocks with no turn container" % name)
            self.assertRegex(
                src, r"orphanBlocks \+= 1",
                "%s must increment orphanBlocks when turnForCodeBlock yields null" % name)

    def test_both_agent_hosts_patch_in_step(self):
        """arena.ai/agent and lmarena.ai/agent must carry the same extraction."""
        for needle in ("blockTextPresent", "orphanBlocks",
                       "if (!isShown(b) && !blockTextPresent(b)) continue;"):
            self.assertIn(needle, self.src["agent.js"], "arena.ai host misses %r" % needle)
            self.assertIn(needle, self.src["lmarena-agent.js"], "lmarena.ai host misses %r" % needle)


if __name__ == "__main__":
    unittest.main()

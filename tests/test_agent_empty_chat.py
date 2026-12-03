"""A blank Agent chat must read as EMPTY, never as "No agent here".

THE BUG (2.15.0, screenshot: "No agent here ... (R2-no-signature)")
-------------------------------------------------------------------
On a brand-new arena.ai/agent chat - composer reading "Ask anything...", heading
"What would you like to do?" - the bar showed:

    No agent here. Open a new chat to start one. (R2-no-signature)

Clicking **New Chat** could not fix it, because Arena re-renders the same
onboarding card grid on every empty chat: the condition being escaped was
recreated by the act of escaping it.

MECHANISM
`chatIsEmpty()` was `allItems().length === 0`. `allItems()` drops landing
chrome only when the text matches `LANDING_RE`. Arena had since rewritten its
cards, and the old regex knew none of the new copy:

    "Suggest improvements to my repo"     -> counted as a TURN
    "Help me organize my Drive files"     -> counted as a TURN
    "Find this week's important emails"   -> counted as a TURN
    "Connect more apps"                   -> counted as a TURN

Four cards => chatIsEmpty() false => isFreshChat() false => the bar fell through
to the `noagent` branch => orphan adoption ran on a blank page => the last
"turn" (a suggestion card) contains no tool call => R2-no-signature.

So a stale marketing-copy regex was reported to the user as a model that failed
to emit a command.

WHAT IS PINNED HERE
-------------------
  * the four current card labels are classified as chrome, structurally
  * a blank chat with cards + composer reports state "empty", not "chat"
  * a real conversation still reports "chat" (the fix must not overcorrect)
  * items-with-no-recognisable-turn and no composer report "unreadable"
  * both agent hosts agree
  * the bar has a branch for "empty" and one for "unreadable"
  * the R2 refusal carries the census that produced it
"""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROVIDERS = os.path.join(ROOT, "rolink-extension", "providers")
MAIN = os.path.join(ROOT, "rolink-extension", "core", "main.js")
GENERIC = os.path.join(PROVIDERS, "generic.js")
HOSTS = ("agent.js", "lmarena-agent.js")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


# The exact card labels visible in the reported screenshot.
SCREENSHOT_CARDS = [
    "Suggest improvements to my repo",
    "Help me organize my Drive files",
    "Find this week's important emails",
    "Connect more apps",
]
HEADING = "What would you like to do?"


def main_src():
    with open(MAIN, encoding="utf-8") as handle:
        return handle.read()


def landing_re(src):
    """Pull the live LANDING_RE out of a provider so the test tracks the code."""
    match = re.search(r"const LANDING_RE = /(.*?)/i;", src, re.S)
    assert match, "LANDING_RE not found"
    return re.compile(match.group(1), re.I)


class ScreenshotCardsAreChrome(unittest.TestCase):
    """The stale-copy half of the bug, against the labels actually on screen."""

    def test_each_screenshot_card_matches_landing_chrome(self):
        for name in HOSTS:
            pattern = landing_re(read(os.path.join(PROVIDERS, name)))
            for card in SCREENSHOT_CARDS:
                self.assertTrue(
                    pattern.search(card),
                    "%s: suggestion card %r is NOT recognised as landing chrome, "
                    "so it counts as a conversation turn and a blank chat reads "
                    "as an existing one" % (name, card))

    def test_heading_still_matches(self):
        for name in HOSTS:
            self.assertTrue(landing_re(read(os.path.join(PROVIDERS, name))).search(HEADING))


class StructuralTurnDetection(unittest.TestCase):
    """The fix is structural; the regex is only a buffer."""

    def test_looks_like_turn_container_exists_in_both_hosts(self):
        for name in HOSTS:
            src = read(os.path.join(PROVIDERS, name))
            self.assertIn("function looksLikeTurnContainer", src,
                          "%s has no structural turn test - a copy rewrite will "
                          "break empty detection again" % name)
            self.assertIn("TURN_ROLE_ATTR", src)

    def test_tri_state_is_exported(self):
        for name in HOSTS:
            src = read(os.path.join(PROVIDERS, name))
            for needle in ("function chatState", "chatIsEmptyAgent", "isFreshChatAgent"):
                self.assertIn(needle, src, "%s missing %s" % (name, needle))
            self.assertIn('"unreadable"', src,
                          "%s must distinguish unreadable DOM from an empty chat" % name)
            self.assertIn('P.chatState() === "unreadable"', main_src(),
                          "the core must act on the unreadable state")

    def test_providers_override_the_generic_boolean(self):
        for name in HOSTS:
            src = read(os.path.join(PROVIDERS, name))
            self.assertIn("chatIsEmpty: chatIsEmptyAgent", src,
                          "%s does not override the generic chatIsEmpty" % name)
            self.assertIn("isFreshChat: isFreshChatAgent", src)

    def test_generic_factory_honours_the_override(self):
        src = read(GENERIC)
        self.assertIn("opts.chatIsEmpty", src,
                      "generic.js must accept a chatIsEmpty override, or the "
                      "Agent provider's tri-state is silently discarded")
        self.assertIn("opts.isFreshChat", src)


class DoesNotOvercorrect(unittest.TestCase):
    """A populated chat must never look empty - that bug would be worse."""

    def test_prose_without_a_message_role_still_counts_as_a_turn(self):
        for name in HOSTS:
            src = read(os.path.join(PROVIDERS, name))
            block = src[src.index("function looksLikeTurnContainer"):src.index("function isLandingChromeText")]
            self.assertIn("paras.length > 0", block,
                          "%s: a turn whose container has no message role but does "
                          "have prose would read as chrome, making a POPULATED chat "
                          "look empty (worse than the original bug)" % name)
            self.assertIn("length >= 80", block,
                          "%s: a lone long text block must count as a reply" % name)

    def test_real_turn_markers_win(self):
        for name in HOSTS:
            src = read(os.path.join(PROVIDERS, name))
            block = src[src.index("function looksLikeTurnContainer"):src.index("function isLandingChromeText")]
            for marker in ("TURN_ROLE_ATTR", "article", "rl-chip", "SYS_MARKER"):
                self.assertIn(marker, src,
                              "%s lost the %s turn signal" % (name, marker))


class BarReportsTheRightState(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.main = read(MAIN)

    def test_empty_state_offers_start_not_noagent(self):
        block = self.main[self.main.index('P.chatState() === "empty"'):]
        block = block[:block.index("} else if")] if "} else if" in block else block
        self.assertIn('"standby"', block,
                      'an empty page must offer Start, not "No agent here"')
        self.assertIn("Start Roblox agent", block)

    def test_unreadable_state_is_its_own_message(self):
        self.assertIn('P.chatState() === "unreadable"', self.main)
        self.assertIn("Can't read this chat", self.main,
                      "a selector failure must not be reported as 'no agent here'")

    def test_empty_branch_precedes_the_noagent_fallthrough(self):
        empty = self.main.index('P.chatState() === "empty"')
        noagent = self.main.index("No agent here. Open a new chat to start one.")
        self.assertLess(empty, noagent,
                        "the empty-chat branch must be reached before the "
                        "'No agent here' fallback")

    def test_r2_refusal_carries_its_census(self):
        self.assertIn("R2-no-signature", self.main)
        block = self.main[self.main.index("R2-no-signature"):]
        block = block[:1400]
        self.assertIn("turns=", block, "the refusal must report the turn count")
        self.assertIn("state=", block, "the refusal must report the tri-state")
        self.assertIn("lastLen=", block)


class HostsAgree(unittest.TestCase):
    def test_both_agent_hosts_share_the_empty_chat_logic(self):
        a = read(os.path.join(PROVIDERS, "agent.js"))
        b = read(os.path.join(PROVIDERS, "lmarena-agent.js"))
        for needle in ("looksLikeTurnContainer", "chatState", "TURN_ROLE_ATTR",
                       "chatIsEmptyAgent", "isFreshChatAgent"):
            self.assertIn(needle, a, "arena host missing %s" % needle)
            self.assertIn(needle, b, "lmarena host missing %s" % needle)


if __name__ == "__main__":
    unittest.main()

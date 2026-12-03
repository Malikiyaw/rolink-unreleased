"""A `local` used above its own declaration resolves to a missing GLOBAL.

WHY THIS FILE EXISTS
--------------------
This class has shipped three times in `studio-plugin/RoLink.lua`:

2.11.3  `rlEasingList` called 4,173 lines ABOVE its `local function`
        declaration -> every create_animation_track call died with
        "attempt to call a nil value".

2.13.0  Helpers assigned onto a `Motion` table that a later statement replaced.

2.14.0  `config.targetPath` read at line 1983, `local config = {` declared at
        1991 -> "attempt to index nil with 'targetPath'" on every
        create_motion_animation that reached the manifest write.

WHY THIS IS A TARGETED CHECK, NOT A GENERAL ANALYSER
----------------------------------------------------
A general "first textual use vs declaration" analyser was attempted first and
abandoned: it reported 547 hits on this file, because `local name` inside one
function says nothing about a different `name` used in a sibling function
earlier in the file. Getting scopes right needs real upvalue analysis.

What ships instead is a check scoped to **chunk-level function regions**, which
is where all three real bugs lived. A region is the span between two top-level
`local function` / `function` declarations. Inside a region:

  * any `local NAME =` must precede every `NAME.` / `NAME(` use in that region.

This is deliberately conservative. It verifies the shape that actually broke,
and the self-tests below prove it fires on the exact 2.14.0 source and stays
silent on the fixed source.

WHY THE EARLIER GATES MISSED IT
-------------------------------
  * `check_luau_syntax.py` validates syntax shapes, not name resolution.
  * `test_anim_pose_tree.py` asserted `assertIn("Motion.PoseChain(", src)` -
    the text was present, so it passed.
  * `check_luau_blocks.py` tracks block balance and the chunk-local budget.
"""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = os.path.join(ROOT, "studio-plugin", "RoLink.lua")


def blank_comments_and_strings(src):
    """Replace comment/string contents with spaces, preserving offsets.

    Offsets and line numbers stay valid, so a diagnostic points at the real
    line. Names spelled inside error messages must not count as references.
    """
    out = list(src)
    i, n = 0, len(src)

    def blank(a, b):
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        c = src[i]
        if c == "-" and src[i:i + 2] == "--":
            m = re.match(r"--\[(=*)\[", src[i:])
            if m:
                close = "]" + m.group(1) + "]"
                end = src.find(close, i)
                end = n if end < 0 else end + len(close)
                blank(i, end)
                i = end
                continue
            j = src.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
            continue
        if c in "\"'":
            q = c
            start = i
            i += 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                    continue
                if src[i] == q:
                    i += 1
                    break
                i += 1
            blank(start, i)
            continue
        m = re.match(r"\[(=*)\[", src[i:])
        if m:
            close = "]" + m.group(1) + "]"
            end = src.find(close, i)
            end = n if end < 0 else end + len(close)
            blank(i, end)
            i = end
            continue
        i += 1
    return "".join(out)


DECL_RE = re.compile(r"^(\s*)local\s+(?:function\s+)?([A-Za-z_]\w*)\s*=")
REGION_RE = re.compile(r"^(?:local\s+)?function\s+([A-Za-z_]\w*)")


def regions(code):
    """[(start_line, end_line)] for chunk-level function regions (1-based)."""
    lines = code.split("\n")
    starts = []
    for idx, line in enumerate(lines, start=1):
        if REGION_RE.match(line):          # column 0 only = chunk-level
            starts.append(idx)
    spans = []
    for k, start in enumerate(starts):
        end = starts[k + 1] - 1 if k + 1 < len(starts) else len(lines)
        spans.append((start, end))
    return spans


def violations_in(code, start, end):
    """[(name, use_line, decl_line)] inside one region."""
    lines = code.split("\n")
    found = []
    for idx in range(start - 1, min(end, len(lines))):
        match = DECL_RE.match(lines[idx])
        if not match:
            continue
        indent, name = match.group(1), match.group(2)
        decl_line = idx + 1
        decl_any = re.compile(r"\blocal\s+(?:function\s+)?%s\b" % re.escape(name))
        use_any = re.compile(r"(?<![\w.:])%s[.(]" % re.escape(name))
        for back in range(idx - 1, start - 2, -1):
            line = lines[back]
            if not line.strip():
                continue
            if not use_any.search(line) or decl_any.search(line):
                continue
            # This line uses the name and does not declare it. It is only a
            # violation if no `local NAME` exists above it in this region -
            # an earlier declaration (usually inside a nested closure that the
            # outer body re-declares, e.g. the `local out` pair in sandboxRun)
            # binds the name, so the reference is not a missing global.
            earlier_decl = any(
                decl_any.search(lines[k]) for k in range(start - 1, back)
            )
            if not earlier_decl:
                found.append((name, back + 1, decl_line))
                break
    return found


def find_violations(code):
    out = []
    for start, end in regions(code):
        out.extend(violations_in(code, start, end))
    return out


class DeclarationOrderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(PLUGIN, encoding="utf-8") as handle:
            cls.code = blank_comments_and_strings(handle.read())

    def test_no_local_is_used_above_its_declaration_in_its_region(self):
        found = find_violations(self.code)
        self.assertEqual(
            found, [],
            "these locals are referenced ABOVE their own `local` statement in "
            "the same chunk-level function region, so the earlier reference "
            "resolves to a missing global (the 2.11.3 / 2.14.0 class): %s" % found,
        )

    def test_config_is_declared_before_the_manifest_reads_it(self):
        """The exact 2.14.0 crash: pinned by name as well as by the rule."""
        lines = self.code.split("\n")
        decls = [i + 1 for i, l in enumerate(lines) if re.match(r"\s*local\s+config\s*=", l)]
        uses = [i + 1 for i, l in enumerate(lines) if re.search(r"(?<![\w.])config\.targetPath", l)]
        self.assertTrue(decls, "no `local config =` found")
        self.assertTrue(uses, "config.targetPath write disappeared - check the manifest write still exists")
        # The write inside createMotionAnimation must follow that function's decl.
        # Located by scanning the function BODY, not by hardcoded line numbers:
        # an earlier version pinned 1900 < line < 2100 and broke the moment
        # Phase 3 added code above it.
        body_start = self.code.find("local function createMotionAnimation")
        self.assertGreater(body_start, -1, "createMotionAnimation is gone")
        next_fn = self.code.find("\nlocal function ", body_start + 1)
        body_end = next_fn if next_fn > 0 else len(self.code)
        body_first_line = self.code[:body_start].count("\n") + 1
        body_last_line = self.code[:body_end].count("\n") + 1
        decl_in_motion = [d for d in decls if body_first_line <= d <= body_last_line]
        self.assertTrue(decl_in_motion, "no `local config` in createMotionAnimation")
        for use in uses:
            if body_first_line <= use <= body_last_line:
                self.assertTrue(
                    any(use > d for d in decl_in_motion),
                    "config.targetPath read at line %d is above every `local config` "
                    "(declared at %s) - this is the 2.14.0 crash" % (use, decl_in_motion),
                )


class AnalyserSelfTest(unittest.TestCase):
    """The check must fire on the shipped shape and stay quiet elsewhere."""

    def test_fires_on_the_exact_2_14_0_shape(self):
        broken = (
            "local function createMotionAnimation(args)\n"
            "  rlManifestWrite(name, {\n"
            "    targetPath = config.targetPath,\n"
            "  })\n"
            "  local config = { targetPath = 'x' }\n"
            "  return config\n"
            "end\n"
        )
        found = find_violations(blank_comments_and_strings(broken))
        self.assertTrue(found, "missed the exact 2.14.0 shape")
        self.assertEqual(found[0][0], "config")

    def test_correct_order_is_clean(self):
        ok = (
            "local function createMotionAnimation(args)\n"
            "  local config = { targetPath = 'x' }\n"
            "  return config.targetPath\n"
            "end\n"
        )
        self.assertEqual(find_violations(blank_comments_and_strings(ok)), [])

    def test_same_name_in_a_sibling_region_is_not_a_violation(self):
        ok = (
            "local function a()\n"
            "  local dup = 1\n"
            "  return dup\n"
            "end\n"
            "local function b()\n"
            "  local dup = 2\n"
            "  return dup\n"
            "end\n"
        )
        self.assertEqual(find_violations(blank_comments_and_strings(ok)), [])

    def test_names_in_strings_and_comments_do_not_count(self):
        ok = (
            "local function f()\n"
            "  -- cfg.targetPath is declared below\n"
            '  error("cfg.targetPath missing")\n'
            "  local cfg = { targetPath = 'x' }\n"
            "  return cfg\n"
            "end\n"
        )
        self.assertEqual(find_violations(blank_comments_and_strings(ok)), [])

    def test_same_line_declaration_and_use_is_legal(self):
        ok = (
            "local function f()\n"
            '  local inst=Instance.new("Part"); inst.Name="x"\n'
            "  return inst\n"
            "end\n"
        )
        self.assertEqual(find_violations(blank_comments_and_strings(ok)), [])


if __name__ == "__main__":
    unittest.main()

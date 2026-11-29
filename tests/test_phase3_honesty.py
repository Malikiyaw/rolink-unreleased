"""Phase 3 fixes: honest truncation, honest alias, honest risk estimate.

Three separate reports, three separate causes:

#8 take_snapshot truncated mid-line
    `_make_envelope` sliced text at 12000 chars with no marker and cut
    mid-line. The reader could not tell "the tool returned partial data" from
    "transport clipped a complete result" - and in that session the snapshot
    HAD saved fine.

#7 inspect_instance returned a children list
    It was aliased to `get_instances`, but its prompt promises "all readable
    properties, attributes, and a children summary". Callers asked for
    properties and got children. `get_all_properties` is the tool that prompt
    actually describes.

#6 preflight HIGH on a 2-instance styling script
    `in_loop` meant "the file contains a for/while ANYWHERE", so any script
    that both looped and created instances was estimated at news * 100. A
    script creating two parts and separately iterating a list reported
    "~400 estimated instances".
"""
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)


def _bridge():
    import bridge
    return bridge


class EnvelopeTruncationTest(unittest.TestCase):
    """A clipped envelope must say so, and must not cut mid-line."""

    def setUp(self):
        self.b = _bridge()

    def test_short_text_is_untouched_and_unmarked(self):
        env = self.b._make_envelope("get_instances", "rl_x", "success", 0.0, {"a": 1})
        self.assertNotIn("textTruncated", env)
        self.assertIn("a", env["text"])

    def test_long_text_is_marked_truncated(self):
        env = self.b._make_envelope("take_snapshot", "rl_x", "success", 0.0, "z" * 20000)
        self.assertTrue(env.get("textTruncated"))
        self.assertIn("truncationNote", env)
        self.assertIn("completed", env["truncationNote"])
        self.assertLessEqual(len(env["text"]), self.b.ENVELOPE_TEXT_CAP)

    def test_cut_prefers_a_line_boundary(self):
        body = ("line\n" * 4000)
        text, truncated = self.b._cap_text(body, 12000)
        self.assertTrue(truncated)
        self.assertTrue(text.endswith("line"), "cut landed mid-line: %r" % text[-20:])

    def test_cut_still_reports_when_no_good_boundary_exists(self):
        text, truncated = self.b._cap_text("q" * 20000, 12000)
        self.assertTrue(truncated)
        self.assertEqual(len(text), 12000)

    def test_none_is_not_reported_as_truncated(self):
        text, truncated = self.b._cap_text(None, 12000)
        self.assertEqual(text, "")
        self.assertFalse(truncated)


class InspectInstanceAliasTest(unittest.TestCase):
    """inspect_instance must resolve to the property reader."""

    def test_alias_points_at_get_all_properties(self):
        b = _bridge()
        self.assertEqual(b._TOOL_ALIASES["inspect_instance"], "get_all_properties")

    def test_alias_no_longer_points_at_get_instances(self):
        b = _bridge()
        self.assertNotEqual(b._TOOL_ALIASES["inspect_instance"], "get_instances")

    def test_get_instances_alias_still_works_for_the_tree(self):
        b = _bridge()
        self.assertEqual(b._TOOL_ALIASES["get_instance_tree"], "get_instances")


class PreflightLoopTest(unittest.TestCase):
    """Only Instance.new genuinely inside a loop may escalate."""

    def setUp(self):
        self.b = _bridge()

    def test_styling_script_is_not_high(self):
        code = (
            'local A = Instance.new("Part")\n'
            'local B = Instance.new("Part")\n'
            "for _, p in ipairs(game.Workspace.Rig_A:GetDescendants()) do\n"
            "  p.Color = Color3.new(0.5, 0.5, 0.5)\n"
            "end\n"
        )
        risk = self.b._luau_risk(code)
        self.assertNotEqual(risk["level"], "HIGH", risk)
        self.assertNotIn("mass-create", [d["id"] for d in risk["dangers"]])

    def test_real_mass_create_is_still_high(self):
        code = (
            "for i = 1, 400 do\n"
            '  local p = Instance.new("Part")\n'
            "  p.Parent = workspace\n"
            "end\n"
        )
        risk = self.b._luau_risk(code)
        self.assertEqual(risk["level"], "HIGH")
        self.assertIn("mass-create", [d["id"] for d in risk["dangers"]])

    def test_broad_destroy_is_unaffected(self):
        code = "for _, d in ipairs(workspace:GetDescendants()) do\n  d:Destroy()\nend\n"
        risk = self.b._luau_risk(code)
        self.assertEqual(risk["level"], "HIGH")
        self.assertIn("broad-destroy", [d["id"] for d in risk["dangers"]])

    def test_detector_needs_instance_new_inside_the_body(self):
        inside = 'for i = 1, 2 do\n  local p = Instance.new("Part")\nend\n'
        outside = 'local p = Instance.new("Part")\nfor i = 1, 2 do\n  print(i)\nend\n'
        self.assertTrue(self.b._instance_new_in_loop(inside))
        self.assertFalse(self.b._instance_new_in_loop(outside))


if __name__ == "__main__":
    unittest.main()

"""The Motion table must never be rebuilt after its members are assigned.

WHY THIS FILE EXISTS
--------------------
2.12.0 shipped with `create_animation_track` and `create_motion_animation`
100% broken. The plugin assigns helpers onto a `Motion` table at ~line 832:

    local Motion = {}
    Motion.JOINT_CLASSES = { ... }
    function Motion.IsJoint(inst) ... end
    function Motion.JointsOf(rig) ... end
    Motion.JointFor = function(...) ... end
    Motion.PoseChain = function(...) ... end

and then, ~500 lines further down, REBUILT the table from scratch:

    Motion = { rootName = ..., effects = ..., effectRoot = ... }

A bare assignment replaces the value, so all five members were discarded. Every
call site then died with "attempt to call a nil value":

    create_animation_track  -> Motion.PoseChain   (line ~953)
    create_motion_animation -> Motion.IsJoint     (line ~1702)

The guard test that was supposed to protect this only did
`assertIn("Motion.PoseChain(", src)`. The text was present, so it passed -- it
never asked whether the field still existed at call time. That is the same
blind spot as the 2.11.3 bug (helper called above its declaration), one layer
over: a substring match cannot see evaluation order.

This test encodes the ORDERING, which a substring match cannot.

WHY NOT EXECUTE THE FILE
------------------------
The plugin uses Luau type annotations throughout, so a plain Lua runtime
cannot parse it. Stripping every annotation from 7,000 lines to run it is far
more fragile than checking the one shape that caused the bug.
"""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = os.path.join(ROOT, "studio-plugin", "RoLink.lua")

# Members the animation/look tools depend on. Listed explicitly so a rename
# shows up as a failure here instead of as a nil call in Studio.
REQUIRED_MOTION_MEMBERS = (
    "JOINT_CLASSES",
    "IsJoint",
    "JointsOf",
    "JointFor",
    "PoseChain",
)


def _source():
    with open(PLUGIN, encoding="utf-8") as handle:
        return handle.read()


def _strip_comments(src):
    """Source with `--` comments blanked, so prose about a bug is never a hit."""
    out = []
    for line in src.split("\n"):
        idx = line.find("--")
        # Keep the line's code portion; a comment-only line becomes empty.
        out.append(line if idx < 0 else line[:idx])
    return "\n".join(out)


def _member_definitions(code, table):
    """{member_name: [line numbers]} for `T.x = ...` and `function T.x(...)`."""
    found = {}
    for number, line in enumerate(code.split("\n"), start=1):
        for match in re.finditer(r"\b%s\.(\w+)\s*=" % table, line):
            found.setdefault(match.group(1), []).append(number)
        for match in re.finditer(r"\bfunction\s+%s\.(\w+)\s*\(" % table, line):
            found.setdefault(match.group(1), []).append(number)
    return found


def _whole_table_assignments(code, table):
    """Line numbers where the table itself is replaced: `T = {` / `T = {}`."""
    lines = []
    for number, line in enumerate(code.split("\n"), start=1):
        if re.match(r"^\s*%s\s*=\s*\{" % table, line):
            lines.append(number)
    return lines


def _table_declarations(code, table):
    """Line numbers of `local T = {}` / `local T = {`."""
    out = []
    for number, line in enumerate(code.split("\n"), start=1):
        if re.match(r"^\s*local\s+%s\s*=\s*\{" % table, line):
            out.append(number)
    return out


class MotionTableIntegrityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.code = _strip_comments(_source())

    def test_motion_table_is_declared_once(self):
        decls = _table_declarations(self.code, "Motion")
        self.assertEqual(
            len(decls), 1,
            "Motion should be declared exactly once (found at lines %s)" % decls,
        )

    def test_motion_is_never_rebuilt_by_whole_assignment(self):
        """The regression: `Motion = { .. }` after members were assigned."""
        rebuilt = _whole_table_assignments(self.code, "Motion")
        self.assertEqual(
            rebuilt, [],
            "Motion is replaced wholesale at line(s) %s. A bare `Motion = { .. }` "
            "discards every member assigned above it; mutate the fields instead "
            "(Motion.rootName = ...). This is what broke create_animation_track "
            "and create_motion_animation in 2.12.0." % rebuilt,
        )

    def test_no_member_is_assigned_before_a_rebuild(self):
        """Generalised form: any rebuild must not strand earlier members."""
        rebuilt = _whole_table_assignments(self.code, "Motion")
        if not rebuilt:
            self.skipTest("no rebuild present; covered by the previous test")
        members = _member_definitions(self.code, "Motion")
        stranded = {
            name: lines
            for name, lines in members.items()
            if any(line < rebuilt[0] for line in lines)
        }
        self.assertEqual(
            stranded, {},
            "these Motion members are assigned before the rebuild at line %s "
            "and would be lost: %s" % (rebuilt[0], stranded),
        )

    def test_required_members_are_defined(self):
        members = _member_definitions(self.code, "Motion")
        missing = [name for name in REQUIRED_MOTION_MEMBERS if name not in members]
        self.assertEqual(
            missing, [],
            "these Motion members are referenced by the animation tools but are "
            "never defined: %s" % missing,
        )

    def test_every_referenced_member_is_defined(self):
        """Anything the file calls as Motion.x must exist as Motion.x = ..."""
        members = set(_member_definitions(self.code, "Motion"))
        referenced = set(re.findall(r"\bMotion\.(\w+)", self.code))
        undefined = sorted(referenced - members)
        self.assertEqual(
            undefined, [],
            "Motion.%s is used but never assigned on the table, so it reads as "
            "nil at call time (\"attempt to call a nil value\")" % undefined,
        )

    def test_the_two_reported_crash_sites_use_existing_members(self):
        """Pin the exact members behind the two live Studio errors."""
        members = set(_member_definitions(self.code, "Motion"))
        self.assertIn("PoseChain", members)   # create_animation_track, line ~953
        self.assertIn("IsJoint", members)     # create_motion_animation, line ~1702


class GateSelfTest(unittest.TestCase):
    """The checker above must actually fail on the broken shape."""

    def test_detects_a_rebuild(self):
        broken = (
            "local Motion = {}\n"
            "Motion.PoseChain = function() end\n"
            "Motion = { rootName = 'x' }\n"
        )
        code = _strip_comments(broken)
        self.assertEqual(_whole_table_assignments(code, "Motion"), [3])
        members = _member_definitions(code, "Motion")
        self.assertIn("PoseChain", members)

    def test_ignores_the_shape_in_a_comment(self):
        commented = (
            "local Motion = {}\n"
            "-- Motion = { rootName = 'x' }\n"
            "Motion.rootName = 'y'\n"
        )
        code = _strip_comments(commented)
        self.assertEqual(_whole_table_assignments(code, "Motion"), [])


if __name__ == "__main__":
    unittest.main()

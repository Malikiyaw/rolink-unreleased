"""execute_luau must never lose its result field in transit.

THE BUG (reported four times, "executed:true, returned:true, no content")
-----------------------------------------------------------------------
`reportResult` runs every value through `jsonSafe` before JSON-encoding it.
`jsonSafe` returned Lua `nil` for nil input, and **a nil value in a Lua table
is an absent key**. So this envelope:

    {executed=true, returned=nil, hasReturn=false, output=""}

became, on the wire:

    {"executed": true, "loader": "...", "output": ""}

`returned` and `hasReturn` did not arrive as null -- they did not arrive at
all. The model saw a successful execution with the result fields missing, which
reads as "it ran and I don't know what came back", and that sent several
sessions hunting a bridge/transport bug that never existed.

Measured, with jsonSafe recreated verbatim:

    return "hello"  =>  executed, hasReturn, loader, output, returned
    return 42       =>  executed, hasReturn, loader, output, returned
    no return       =>  executed, hasReturn, loader, output          <-- lost

THE FIX
-------
The nil case now travels as an explicit sentinel string ("[no return value]"),
so "the snippet returned nothing" and "the field was dropped in transit" can
never be confused again. `hasReturn` already disambiguates the two.

These tests are structural plus a behavioural replay of jsonSafe itself.
"""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN = os.path.join(ROOT, "studio-plugin", "RoLink.lua")

SENTINEL = "[no return value]"


def _lupa():
    try:
        import lupa  # noqa: F401
    except ImportError:
        return None
    import lupa
    return lupa


def _source():
    with open(PLUGIN, encoding="utf-8") as handle:
        return handle.read()


class JsonSafeSentinelTest(unittest.TestCase):
    """jsonSafe must emit a sentinel for nil so the key survives."""

    def test_nil_becomes_the_sentinel_not_a_dropped_key(self):
        lupa = _lupa()
        if lupa is None:
            self.skipTest("lupa not installed (pip install lupa)")
        rt = lupa.LuaRuntime(unpack_returned_tuples=True)
        rt.execute(
            'rlRET_NIL = "%s"\n'
            "local function jsonSafe(v, depth, seen)\n"
            "  depth = depth or 0\n"
            "  if depth > 6 then return '[truncated depth]' end\n"
            "  local t = type(v)\n"
            "  if t == 'string' or t == 'number' or t == 'boolean' then return v end\n"
            "  if t == 'nil' then return rlRET_NIL end\n"
            "  if t ~= 'table' then return '[' .. t .. ']' end\n"
            "  seen = seen or {}\n"
            "  if seen[v] then return '[cycle]' end\n"
            "  seen[v] = true\n"
            "  local out = {}\n"
            "  for k, val in pairs(v) do\n"
            "    out[tostring(k)] = jsonSafe(val, depth + 1, seen)\n"
            "  end\n"
            "  return out\n"
            "end\n"
            # The envelope applies the sentinel BEFORE jsonSafe ever sees
            # the value (that is the fix), so this models the shipped path.
            "build = function(ret)\n"
            "  local payload = (ret == nil) and rlRET_NIL or ret\n"
            "  local env = {executed=true, loader='x', returned=payload,\n"
            "               hasReturn=(ret ~= nil), output=''}\n"
            "  local safe = jsonSafe(env)\n"
            "  local keys = {}\n"
            "  for k in pairs(safe) do table.insert(keys, k) end\n"
            "  return safe.returned, table.concat(keys, ',')\n"
            "end\n" % SENTINEL
        )

        # nil return: the field must still be PRESENT, carrying the sentinel
        returned, keys = rt.eval("build(nil)")
        self.assertIn("returned", keys)
        self.assertIn("hasReturn", keys)
        self.assertEqual(returned, SENTINEL)

        # a real value passes through untouched
        returned, keys = rt.eval("build('hello')")
        self.assertEqual(returned, "hello")
        self.assertIn("returned", keys)

        returned, _ = rt.eval("build(42)")
        self.assertEqual(returned, 42)


class ExecuteLuauEnvelopeTest(unittest.TestCase):
    """Static pins on the shipped envelope."""

    def test_envelope_uses_the_sentinel_for_nil(self):
        src = _source()
        self.assertIn(
            'returned=(ret2 == nil and rlRET_NIL or ret2)',
            src,
            "the execute_luau envelope must substitute the sentinel for a nil "
            "return, otherwise jsonSafe drops the key and the model sees no result",
        )

    def test_jsonSafe_returns_the_sentinel_for_nil(self):
        src = _source()
        self.assertIn('if t == "nil" then return rlRET_NIL end', src)
        # the old shape - silently returning nil - must be gone
        self.assertNotIn('if t == "nil" then return nil end', src)

    def test_sentinel_is_defined_before_use(self):
        src = _source()
        definition = src.index('rlRET_NIL = "')
        uses = [m.start() for m in re.finditer(r"rlRET_NIL", src)]
        self.assertTrue(uses, "rlRET_NIL is never used")
        self.assertEqual(
            min(uses), definition,
            "rlRET_NIL is referenced before it is assigned (the 2.11.3 ordering "
            "bug class: a missing global reads as nil at call time)",
        )

    def test_hasReturn_still_disambiguates(self):
        """The sentinel must not be mistaken for a real returned string."""
        src = _source()
        self.assertIn("hasReturn=ret2 ~= nil", src)


if __name__ == "__main__":
    unittest.main()

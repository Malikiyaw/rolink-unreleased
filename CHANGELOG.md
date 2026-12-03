# Changelog

## [2.17.0] - 2026-11-24

### Fix: the Agent provider could type the prompt but not press Send

2.16.0 fixed empty-chat detection, so the Agent provider finally reached Start -
and stopped one step later:

    Startup failed
    Arena Agent send control not found (send: no send candidates)
    [diag: editor=true turns=1u/0a loop=r0s1t0i1]

Read that line: `editor=true` (composer found), `turns=1u/0a` (the bootstrap
landed), `i1` (injection finished). RoLink typed the prompt successfully and
could not identify the send button.

`no send candidates` is emitted only when `seenTotal === 0` - NONE of the four
selectors matched **anywhere in the document**, while a visible arrow button sat
next to the composer:

```
'button[aria-label*="Send" i]'      English-only
'button[aria-label*="Submit" i]'    English-only
'button[data-testid*="send" i]'     absent on /agent
'button[type="submit"]'             /agent has no <form>; dead by design
```

### Root cause: two providers disagreeing about one button

`providers/arena.js` drives the **same site** in Direct mode, where send works,
and finds the same control with a regex over the label:

```js
sendAria: /send message|envoyer/i
```

`agent.js` used English-only CSS substring selectors and never inherited that,
so a localized `aria-label="Envoyer"` was invisible to it. The same button, on
the same site, found by one provider and not the other.

`button[type="submit"]` matching nothing is corroboration: `/agent` has no
`<form>` (unlike `/text`), so the one structural selector in the list was dead.

### What changed

* `SEND_ARIA_RE` (`send message|send|submit|envoyer|↑|→`) shared with
  `arena.js`'s semantics, matched against **aria-label, title, data-tooltip,
  data-testid** - icon-only buttons routinely name themselves only through a
  tooltip.
* `composerScope()` replaces the hard-coded `ed.parentElement.parentElement`
  guess: it walks up to six ancestors and takes the first holding ≥2 buttons.
  The old two-hop guess missed a send control that is a **sibling** of the
  editor wrapper rather than a descendant.
* A **plain `Enter`** is attempted before `Cmd/Ctrl+Enter`. ProseMirror/TipTap
  composers submit on bare Enter and ignore the synthetic chord, so the previous
  order threw away the gesture that works. Each attempt is verified by the
  composer clearing before success is claimed.
* The failure message is now a **census**: `N buttons scanned, M send-named,
  composer scope 6 up/2 btn, near: hidden:Envoyer`. "no send candidates" cost a
  whole screenshot round trip; this answers the question in the message.
* `agent.send.dump` logs the composer neighbourhood (aria/title/type/testid/svg/
  rect/shown/disabled) once per failure - the diagnostic that would have ended
  the investigation.
* New refusal code **`R7-no-send-control`** so the bar names the real gate
  instead of a generic "Startup failed".
* Both agent hosts carry the identical block (asserted byte-identical).

### Deliberately NOT loosened

The icon-only fallback still refuses any control that looks like a stop button
(`<rect>` glyph, or a stop-ish label). Loosening "any svg button near the
composer" would happily click **Stop** mid-generation, which is a destructive
misclick rather than a failed Start. Near-misses are recorded in the census
instead, so the next report names them without guessing.

### Tests

`tests/test_agent_send_control.py` (11 tests) is **behavioural**: it extracts the
provider's real `findSend()` and runs it against synthetic composer DOMs under
node. Pinned: icon-only `<svg>` arrow found, `aria-label="Envoyer"` found,
send-as-sibling found, Stop never returned as send, and failure always reports a
census.

## [2.16.0] - 2026-11-24

### Fix: a blank Agent chat read as "No agent here"

2.15.0 fixed the provider/route mismatch, so the Agent provider finally loads -
and immediately exposed the next bug behind it. On a brand-new `arena.ai/agent`
chat the bar said:

    No agent here. Open a new chat to start one. (R2-no-signature)

...on a page whose composer read "Ask anything..." and whose heading read "What
would you like to do?".

**Clicking New Chat could not fix it.** Arena re-renders the same onboarding
card grid on every empty chat, so the condition being escaped was recreated by
the act of escaping it.

### Mechanism

`chatIsEmpty()` was `allItems().length === 0`, and `allItems()` dropped landing
chrome only when the text matched `LANDING_RE`. Arena had since rewritten its
suggestion cards, and the regex knew none of the new copy:

```
"Suggest improvements to my repo"     -> counted as a TURN
"Help me organize my Drive files"     -> counted as a TURN
"Find this week's important emails"   -> counted as a TURN
"Connect more apps"                   -> counted as a TURN
"What would you like to do?"          -> correctly excluded (heading)
```

Four cards ⇒ `chatIsEmpty()` false ⇒ `isFreshChat()` false ⇒ the bar fell
through to the `noagent` branch ⇒ orphan adoption ran on a blank page ⇒ the last
"turn" (a suggestion card) contains no tool call ⇒ **R2-no-signature**.

A stale marketing-copy regex was reported to the user as a model that refused to
emit a command.

### The fix is structural, not another string

- `looksLikeTurnContainer()` decides what a turn IS: a message role, an
  `<article>`, our injected chip, the bootstrap marker, or real prose. A card
  grid with no message role is chrome **whatever its words say**.
- `chatState()` replaces the single boolean with a tri-state:
  `"empty"` (blank chat, cards showing, composer mounted) / `"chat"`
  (a conversation exists) / `"unreadable"` (items exist, none is recognisable,
  no composer - a selector failure, not an empty chat).
- `generic.js` now honours `opts.chatIsEmpty` / `opts.isFreshChat`. It previously
  ignored them outright, so a provider **could not** correct the boolean even if
  it knew better - the seam simply did not exist.
- `LANDING_RE` keeps the new copy as a belt-and-braces second line of defence,
  explicitly documented as copy-dependent and prone to rot.
- Both `agent.js` and `lmarena-agent.js` carry the identical block (asserted
  byte-identical by the tests).

### Also

- The bar has a dedicated branch for `"empty"` that offers **Start**, and one for
  `"unreadable"` that says "Can't read this chat" instead of asserting there is
  no agent. An empty chat and a selector failure are different problems with
  different fixes; conflating them is what sent this bug to the wrong place.
- The `R2-no-signature` refusal now carries the census that produced it -
  `turns=N (Nu/Ma) state=S lastLen=L`. On the reported page it reads
  `turns=4 (0u/4a) state=empty lastLen=33`, which makes four phantom turns
  obvious from a screenshot alone.
- **Anti-overcorrection:** a turn container with prose but no message role still
  counts as a turn. Making a *populated* chat read as empty would be worse than
  the original bug - it would offer Start on a conversation in progress.

## [2.15.0] - 2026-11-24

### Fix: agent mode was running the WRONG PROVIDER (the actual root cause)

Every previous agent-mode fix went into `providers/agent.js`. It was never
loading. That is why "still not working" kept surviving.

The proof was on screen the whole time: on `arena.ai/agent`, the RoLink bar
said **"Switch the mode dropdown to Direct - RoLink only works in Direct mode
here (current: Agent). For supervised Agent Mode, open arena.ai/agent instead."**
On `arena.ai/agent`. It told the user to leave Agent Mode for the page they were
already on.

That string is emitted by exactly one function in the codebase, `modeWarning()`
in `providers/arena.js` - the **plain-chat** provider.

### Root cause: manifest `matches` are evaluated once

Chrome decides which content scripts to inject ONCE, from `manifest.json`
`matches`, when a document loads. A single-page app never reloads a document, so
navigating within it never re-evaluates those patterns. Arena declares two
entries for one SPA:

```
arena.ai/*      -> providers/arena.js   (plain chat)
arena.ai/agent* -> providers/agent.js   (the Agent app)
```

Landing on `arena.ai/text/...` injects `arena.js` (correct). Clicking through to
`/agent` does **not** reload, so `arena.js` stays resident and `agent.js` is
never injected - not on the next tick, not for the life of the tab. There was no
`pushState`, no `popstate`, and no route watcher anywhere in `core/main.js`: the
mismatch was invisible to the extension by construction.

This also explains why it felt random. **Loading** `/agent` in a fresh tab
worked. **Navigating** into it did not.

### Why the 2.14.0 fix could not have helped

The collapsed-container extraction fix was correct code in a file that was not
running. Code in an unloaded script cannot fix anything, and a diagnostic inside
it (the `orphanBlocks` counter meant to surface exactly this) cannot print. A
diagnostic that never appears looks identical to a diagnostic that found
nothing.

### What changed

* `providers/arena.js` gains `SEPARATE_APP_ROUTES` (`/agent`, `/work`), checked
  **before** the chat-mode guard in both `modeWarning()` and `isSupportedMode()`.
  On the Agent route it now reports the truth - this tab needs a reload - with a
  one-click `rl-reload-app` link instead of a bogus mode complaint.
* `restoreDirectOnce()` no longer runs on the Agent route. It was clicking a
  dropdown belonging to a different app, i.e. actively dragging the user out of
  Agent Mode on the one page where they chose it.
* `core/main.js` gains an **SPA route watcher**: `pushState`/`replaceState` are
  wrapped, `popstate` is observed, and a slow timer backstops both. On a
  provider/route mismatch it emits a `spa.provider_mismatch` diag breadcrumb and
  reloads **once per route** (sessionStorage), and **never** while
  `A.started || A.starting || A.running` - tearing down a live agent loop to fix
  a route is worse than the bug.
* `core/spa-route-guard.js` (new) covers the case the provider check cannot:
  LMArena declares only `lmarena.ai/agent*`, so arriving there from plain
  lmarena.ai injected **nothing** and no bar appeared at all. The guard reads
  `window.RLProvider.id`, and when nothing loaded on a route that needs a
  provider it reloads once.
* The brand tooltip now reads
  `RoLink <ver> (build N) · provider: <id> · <pathname>`, so a screenshot alone
  identifies which provider is running. Three rounds of "agent mode is broken"
  could not answer that question.

### New gate

`tests/test_spa_route_routing.py` (15 tests) pins the capability rather than the
symptom: history hooks exist, `popstate` is observed, the reload is one-per-route
and never mid-session, the no-provider-loaded case is covered, `/agent` is
excluded from the broad arena entry, and the literal wrong message is
unreachable because the separate-app check precedes the mode check.

## [2.14.0] - 2026-11-24

### Fix: agent mode read every command, then threw it away

The month-long complaint: a command was visible in the agent trace, Studio never
received it, and nothing said why.

Strategy C of `allItems` in `providers/agent.js` and `providers/lmarena-agent.js`
exists specifically for agent traces, where the command JSON lives in a viewer
the role selectors do not know. It anchors one turn per code block:

```js
if (!isShown(b)) continue;
```

`isShown` is `getClientRects().length > 0`. Agent traces render the command and
the code inside a **collapsed** container — "show steps", "view code", a folded
tool-call card, a `<details>` element, a virtualized list row. A collapsed
element has **no layout box**, so the block was skipped. The text was fully
present in the DOM the whole time. The command was dropped between the DOM and
the parser, and the UI had no way to distinguish "found a command and discarded
it" from "the model sent nothing" — which is why it survived a month of reports
and looked intermittently random (it only failed when the trace was folded).

The gate is still correct for detached or empty nodes, so it is now:

```js
if (!isShown(b) && !blockTextPresent(b)) continue;
```

`blockTextPresent` requires `isConnected` and real `textContent` (≥8 chars) —
`innerText` is empty inside a collapsed container, `textContent` is not. Blocks
that still produce no turn container are counted and reported through
`noteStrategy`, so the next miss is visible in diagnostics instead of needing a
DOM dump. Both hosts carried the bug line-for-line and were patched together;
`tests/test_agent_mode_extraction.py` pins all of it and asserts the two stay in
step.

### Fix: `execute_luau` never returned a value

`runBudgeted` returns `(ok, value)`; `runWithDeadline` returns `(ok, ok2, value?)`.
`pcall` prepends its own status, so:

```
pcall(runWithDeadline, chunk) -> [true, true, true, "hello"]
                                  ^pcall ^ok2  ^?     ^the value
```

The caller read `ok2 = a` (=`true`), `ret = b` (=`true`) and **discarded slot 4**.
Every snippet came back `executed:true, returned:true` with the result missing —
for `return "hello"`, `return 42`, tables and `nil` alike. Both call sites now
use `table.pack(pcall(...))` and index `packed[1]/[2]/[3]`, which cannot shift.

`warn()` is now captured into `output` alongside `print()` via a shared
`capture(prefix, sink)` helper: models reach for `warn` on the error path as
often as `print` on the happy path, and the channel was empty whenever a snippet
only warned.

### Fix: `create_motion_animation` — `attempt to index nil with 'targetPath'`

The manifest write read `config.targetPath` eight lines **above**
`local config = {`, so it resolved to a missing global. The `confirm:true` path
validated earlier and succeeded, which is why it only failed without `confirm`.

### Fix: `NO_TRACKS: preset 'surrender' joints are not on the target rig`

Every curated preset is authored in **R6** vocabulary (`Head`, `Torso`,
`Right Arm`, …). An R15 rig exposes none of those names — it has `UpperTorso`,
`RightUpperArm`, and 15 `AnimationConstraint`s, zero `Motor6D`s. `FindFirstChild`
found none of the preset's parts, so `create_animation_from_description` failed
with `NO_TRACKS` on **every** description on **every** R15 model. Neither the
description nor the preset choice was ever involved.

Added `Motion.R6_TO_R15`, `Motion.resolvePartName` and `Motion.rigPartIndex`;
poses are keyed by the rig's **real** part name (the channel the Animator
matches). Scoring is now rig-aware, so a preset the rig cannot drive is not a
candidate and `surrender` can no longer win a fight description. When nothing
matches, the error names the closest presets and the parts each one needs.

### Fix: `MOTION_TRACK_NOT_FOUND` demanded part names, the analyzer printed joint names

Both lookup sites now accept a **joint** name as an alias for its `Part1`, and
the error prints the `joint->Part1` map for the actual rig. `analyze_animatable_model`
now returns `joints[] = {joint, part0, part1}`, `parts[]`, `jointCount` and
`jointClasses`, so the mapping is read off the analyzer instead of discovered in
an error.

### Fix: the analyzer's `warnings[]` could be truncated away

A 200-node R15 tree pushed the JSON past `ENVELOPE_TEXT_CAP` (12,000 chars) and
was cut mid-string, taking `warnings[]` with it. The analyzer gained a
`summary:true` mode (counts + joint map + all warnings, no per-node tree), and
`_make_envelope` hoists `warnings`/`note`/`controller`/`jointClasses` into their
own envelope fields **outside** the cap. Truncation can no longer eat them.

### Fix: `Model:PivotTo` offset the rig by half its height

A humanoid rig's pivot is its `HumanoidRootPart`, which sits half a body above
the feet, so a requested `y=3` put the HRP at `6.0`. The generated snippet now
measures the model's lowest part, subtracts the offset, and reports `footOffset`
and `feetY`. Also fixed a latent bug in the same snippet: `select(2, pcall(...))`
returns the **error string** on failure, which is truthy.

### Fix: `create_cutscene` rejected valid `{x,y,z}`

`cutsceneNum3` demanded a table and nothing else, so an **array** passed the type
check and silently became `(0,0,0)` — a wrong camera with no error. It now
accepts `{x,y,z}`, `{x,y,z}` arrays, `"x,y,z"` strings, `Vector3` and `CFrame`,
and reports how many components it actually found. `shake` accepts a bare
number, an array, or the object form.

### New gate: definition-before-use

This bug class has now shipped three times (2.11.3 `rlEasingList`, 2.13.0
`Motion` table rebuild, 2.14.0 `config.targetPath`). A scope-aware analyser was
attempted and abandoned at 547 false positives on this file; what ships
(`tests/test_use_before_declaration.py`) is scoped to **chunk-level function
regions**, where all three lived. Verified against 2.13.0 source: it reports
exactly `('config', 1983, 1991)` and nothing on the fixed file.

## [2.13.0] - 2026-11-29

### Fix: every animation tool was broken by one line

`create_animation_track` and `create_motion_animation` both failed with
`[STUDIO_EXECUTION_FAILED] ... attempt to call a nil value`, at different
lines, in the same session. Two tools, one cause.

The plugin builds the `Motion` table in two places:

```
828   local Motion = {}
832   Motion.JOINT_CLASSES = { Motor6D = true, AnimationConstraint = true, Bone = true }
833   function Motion.IsJoint(inst) ... end
836   function Motion.JointsOf(rig) ... end
851   Motion.JointFor = function(...) ... end
863   Motion.PoseChain = function(...) ... end
...
1339  Motion = { rootName = ..., effects = ..., effectRoot = ... }   <-- replaces
```

A bare assignment **replaces the value**. Everything assigned at 832-863 was
discarded, so at call time:

```
call Motion.PoseChain -> attempt to call a nil value (field 'PoseChain')
call Motion.IsJoint   -> attempt to call a nil value (field 'IsJoint')
```

Reproduced in a real Lua runtime against the exact source shape. The two live
error lines are these two members: line 953 is `Motion.PoseChain(target, nm)`,
line 1702 is `Motion.IsJoint(d)`.

This shipped in **2.12.0** and every animation tool was 100% broken from that
release onward. It was not visible in the 2.12.0 Studio verification because
that probe built its pose tree by hand in a LocalScript and never called the
tool — it proved the *contract* was right, not the *tool*.

The line now mutates the table (`Motion.rootName = ...`) instead of replacing
it. `Motion` is the only table in the file that had members assigned above a
whole reassignment.

### Why the guard missed it

`tests/test_anim_pose_tree.py` asserted `assertIn("Motion.PoseChain(", src)`.
The text was present, so it passed. A substring match cannot see evaluation
order — the same blind spot as the 2.11.3 bug (helper called above its
declaration), one layer over.

`tests/test_motion_table_integrity.py` now pins the ordering: the table is
declared once, never rebuilt by whole assignment, no member is assigned above a
rebuild, and every `Motion.x` referenced anywhere in the file is actually
defined. Proven against the bug: reintroducing the shipped `Motion = { ... }`
fails the suite naming all five stranded members.

### Fix: `execute_luau` silently dropped its result field

Four calls returned `executed:true` with no content, including for a plain
string. The result was not lost in the bridge or the transport:

`reportResult` runs every value through `jsonSafe` before encoding, and
`jsonSafe` returned Lua `nil` for nil — **and a nil value in a Lua table is an
absent key**. So:

```
{executed=true, returned=nil, hasReturn=false, output=""}
-> {"executed": true, "loader": "...", "output": ""}
```

`returned` and `hasReturn` did not arrive as `null`; they did not arrive. The
model saw a successful run with the result fields *missing*, which reads as "it
ran and I don't know what came back".

Measured with `jsonSafe` recreated verbatim:

```
return "hello"  =>  executed, hasReturn, loader, output, returned
return 42       =>  executed, hasReturn, loader, output, returned
no return       =>  executed, hasReturn, loader, output      <-- dropped
```

The nil case now travels as an explicit `[no return value]` sentinel, so "the
snippet returned nothing" and "the field was lost" can never be confused.
`hasReturn` still disambiguates. The sentinel is assigned near the top of the
chunk — a first attempt placed it below its caller, which the new ordering test
caught immediately.

### Fix: `inspect_instance` returned a children list while promising properties

`inspect_instance` was aliased to `get_instances`, but its prompt says it
"Returns all readable properties, attributes, and a children summary". Callers
asking for properties received children — reported as "it came back labeled as
get_instances output, without the property details I expected".

It now resolves to `get_all_properties`, which is what that prompt describes.
The prompt text in `core/main.js`, `core/config.js` and `core/tool-prompts.js`
was corrected to say which alias goes where, and the queue test that pinned the
old target was updated with the reasoning.

### Fix: oversized results were cut mid-line with no marker

`_make_envelope` sliced text at 12,000 chars with no indicator, cutting
mid-line. A reader could not distinguish "the tool returned partial data" from
"transport clipped a complete result" — reported as "the snapshot text was
truncated mid-line. I don't know whether the full snapshot saved." (It had.)

Truncation is now explicit: the cut prefers a line boundary, and a clipped
envelope carries `textTruncated: true`, `textCapBytes`, and a
`truncationNote` stating that the tool itself completed and the full result is
stored. The stored result is never modified — this is transport only.

### Fix: preflight flagged a two-instance styling script as ~400 instances

`in_loop` meant "the file contains a `for` or `while` **anywhere**", so any
script that both looped and created instances was estimated at
`news * 100` and escalated to HIGH. A script creating two parts and separately
iterating a list was reported as "~4 Instance.new inside loops (~400 estimated
instances)".

`Instance.new` must now actually appear inside a loop body. The detector is
positional, not line-oriented, because a one-line loop
(`for i = 1, 200 do ... Instance.new("Part") ... end`) is exactly as real as a
multi-line one — the first attempt at this fix was line-based and quietly
downgraded a genuine 200-part loop to "~1 new instance, LOW", trading a false
positive for a worse false negative. Both directions are pinned: the styling
script stays LOW, the real 200-part loop stays HIGH, and broad-destroy is
unaffected.

### Tooling

- `scripts/check_luau_blocks.py` had a false positive of its own: the
  `function`-opens-a-block check looked at the whole preceding file rather than
  the current line, so `before.endswith('"')` matched a **previous** line ending
  in a string literal. Any `x.y = "str"` followed by a function declaration had
  its frame silently dropped and the declaration's own `end` reported as stray.
  Reproduced in a 5-line file. The plugin hit it the first time an assignment
  ending in a quote sat directly above a declaration.
- New tests: `test_motion_table_integrity.py`, `test_execute_luau_result.py`,
  `test_phase3_honesty.py` (25 tests across the three, all proven to fail on
  the pre-fix source).

**Plugin reinstall required:** quit Studio fully, reinstall
`studio-plugin/RoLink.lua`, reopen. Expect `RoLink 2.13.0 loaded`.

## [Unreleased]

### Security: the bridge now refuses browser origins (breaking change for the guard, not the product)

The bridge listens on `127.0.0.1`, which every page in the user's browser can
reach. There was no `Origin` check and no token anywhere, so any site a user
visited while RoLink was running could drive their open Studio session. Verified
live before the fix:

- a WebSocket handshake from `Origin: https://evil.example` was **accepted**, and
  `list_tools` returned all 167 tools;
- `GET /queue/next` with that `Origin` returned the verbatim
  `{"tool":"execute_luau","args":{"code":"print(1)"}}` addressed to the plugin;
- `POST /queue/enqueue` enqueued arbitrary work;
- `config_add_server('/bin/sh -c "…"')` wrote the spec into `config.json`, which
  the bridge then launches with `subprocess.Popen`.

Now:

- `origin_allowed()` gates the WebSocket handler and every queue HTTP method.
  Provider origins and browser-extension origins (matched by scheme, because they
  are minted per install) are accepted; everything else is refused. A request
  with **no** `Origin` is a non-browser client — the Studio plugin's
  `HttpService`, curl, the test suite — and is allowed, because the plugin has no
  way to send one. `null` and `file://` are always refused.
- The queue server sends **no** CORS headers, so a page cannot read responses
  even for a request it is allowed to send, and `OPTIONS` is refused outright.
- `config_add_server` now requires `confirm=True` (sent only by the options page
  after a real click) and rejects shell metacharacters and path traversal.
- Optional token (`ROLINK_REQUIRE_TOKEN=1`) as defence in depth; the extension
  reads it from the new **Bridge token** field.
- `tests/test_bridge_auth.py` (28 tests) pins all of it.

### Fixed: the runtime tool catalogue lived in the test directory

`bridge.py` read `tests/__registry__.json` at import, so a release without the
test folder booted a degraded bridge, and a test fixture was the source of truth
for every tool. The catalogue is now `catalog/tools.json` (legacy path kept as a
fallback). `scripts/audit_tools.py` and the tests read the product file.

### Fixed: `retarget_animation` was implemented and unreachable

It existed in `registry.ts` and `RoLink.lua` but was missing from the catalogue,
all three prompt mirrors, `code-fields` and the HUD, so the model could never
call it and nothing failed. Running the project's own generator reported **160**
tools against a committed **159**. It is now in the catalogue with a real
prompt, a sample, and the mirrors regenerated.

### Fixed: the HUD tool list had drifted 9 tools behind

`rolink-extension/ui/toolHud/toolRegistry.js` claimed to be "kept in sync" and
was missing `run_task`, `import_distinctus_build`, `revise_import`,
`get_model_graph` and five animation tools. It is now generated by
`scripts/emit-tool-registry.js` (with `--check` for CI).

### Fixed: the TypeScript mirror kept fabricated receipts the 2.10.0 pass removed

- **`rollback`** returned `{rolledBack:[…]}` as success while
  `snapshotBefore`/`snapshotAfter` were declared and assigned by nothing; it also
  fired a fire-and-forget `queueAndWait("undo", …)`. `snapshotBefore` is now
  required, `push()` rejects entries without one, `take_snapshot` records real
  state, and `rollback` returns `VERIFY_FAILED` when nothing rollback-able was
  recorded. `/rollback` answers 409 instead of `ok:true` with an empty array.
- **`export_project`** did `.slice(0, 200)` on the base64 archive and still
  returned `exported:true`; `import_project` could never decode it. A realistic
  context is 6724 base64 chars. The archive is now complete or the tool fails
  with a size error, and `import_project` validates the whole blob.
- **`simulate_economy`** returned
  `inflation=(Math.random()*0.04-0.02).toFixed(4)` with `iterations` echoed back
  and never used, and `balance` hard-coded to `"stable"`. Replaced with a real
  deterministic simulation; `suggest_balance` refuses to invent advice with no
  report to reason from.
- **`scripts/audit_tools.py`** now flags the whole class (random numbers standing
  in for results, hard-coded success flags, truncated payloads), not just a
  literal `queued:true`. Verified by reintroducing the old `simulate_economy`:
  the audit fails.

### Fixed: queue waiter race and unbounded growth

`waitForResult` deleted its pending waiter on timeout, so a late `complete()`
silently dropped the result; concurrent waits leaked timers; `clearDone` never
purged `failed` entries so `byId` grew without bound. All three fixed, with
tests.

### Fixed: `isToolAllowed` allowed everything

The header said "default-deny, allowlist handlers only" while the body returned
true for `/^[a-z_]+$/` — every possible tool name. It is now a real default-deny
backed by the registry.

### Fixed: the Studio sandbox failed open

`applyEnv` swallowed `pcall(setfenv)` failure, so on a runtime without `setfenv`
the model's code ran with full globals. It now reports failure and callers refuse
to execute. `require` was removed from the allowlist in `sandbox.luau` (it let
sandboxed code load arbitrary ModuleScripts).

### Added: CI, and the checks that would have caught all of the above

`.github/workflows/ci.yml` — nothing ran these before. Python on 3.9/3.11/3.13,
`tsc`, vitest, the extension self-tests, `check_syntax.sh`,
`check_luau_blocks.py`, `audit_tools.py`, a **generated-artifacts-are-in-sync**
job (regenerate, then `git diff --exit-code`), and
`scripts/check_versions.py`. Plus `tests/test_catalog_drift.py` (11 tests),
`mcp-server/tests/truthFixes.test.ts` (21), and
`mcp-server/tests/preflightParity.test.ts` which pins `bridge.py::_luau_risk` to
`preflight.ts::analyzeRisk` — the two implementations the code says must "stay
in sync" and nothing enforced.

### Fixed: versions and documentation

`mcp-server/package.json` said 2.1.1 while the product shipped 2.11.0;
`VERSIONING.md` documented a 5.6.x line and a 111-tool catalogue; tool counts
said 154. All realigned, with `scripts/check_versions.py` enforcing it.
`docs/` is no longer gitignored, so `docs/workflow-contract.md` (cited by
`bridge.py`) can exist. Added `CONTRIBUTING.md`, `requirements.txt`,
`requirements-dev.txt`. Launchers install the pinned `websockets>=12,<18` range
instead of a floating package. Also: duplicate `run_sandbox_tests` dict key,
three placeholder-less f-strings and one unused local in `bridge.py` (pyflakes is
now clean).

## [2.12.0] - 2026-11-24

### Fix: every animation RoLink built was silently inert

A `KeyframeSequence` `Pose` is matched to a joint by **part** names. Roblox's
Animator documentation is explicit:

> Animator matches animatable joints to poses stored in an Animation asset based
> on the names of the parts the joint is connected to. For a Motor6D,
> `Part0.Name` is the "parent" name, and `Part1.Name` is the "child" name. The
> poses are matched to joints where `Pose.Parent.Name` is the "parent" name, and
> `Pose.Name` is the "child" name. **The Animator ignores the names of the
> joints themselves.**

`create_animation_track` did:

```lua
pose.Name = tostring((pD::any).part or "Torso")   -- "RightShoulder" = a JOINT name
pose.Parent = kf                                   -- flat, no hierarchy
```

Two defects in one line: the wrong name, and no tree. A Pose named
`"RightShoulder"` matches no channel at all, so the clip **loaded, played at
full weight for its full duration, and delivered zero rotation.**

This is why four releases of crash fixes never made an animation visible: the
crashes were masking a silent no-op underneath.

Diagnosed by measurement, not inspection. A probe on the live rig established:

| Observation | Meaning |
|---|---|
| `Length=1.000`, `weight=1.00`, weight decays to 0 at the end | clip loaded and played to completion |
| `jointY` and `armY` stay `+0.0` throughout | nothing was driven |
| control test: setting `joint.Transform` directly moved the arm 0.383 studs | the rig was always fine |

The control test is what stopped a wrong fix: with no control, "arm did not
move" reads as a rig problem, and the obvious conclusion was to convert the rig
to Motor6D. The rig was never the problem.

### What changed

`createAnimationTrack` now:

1. resolves each requested pose name to the joint it drives, accepting either
   the **child part name** (canonical) or the **joint's own name** (legacy
   prompts) - part names win, because that is what the engine matches
2. walks `Part0` up to the rig root, so the Pose tree mirrors the joint tree
3. emits one nested chain per animated part, sharing ancestor Poses on the same
   branch, with the CFrame on the leaf and identity on pass-through ancestors

Chains are computed once per call, not per keyframe.

**Contract change:** a pose is a part channel, so the rig is now required.
`create_animation_track` takes `characterPath` (or infers it when exactly one
Humanoid rig exists) and errors with `TARGET_REQUIRED` otherwise.

### Also fixed: `AnimationConstraint` rigs were invisible

`AnimationConstraint` replaced `Motor6D` on R15 rigs and the Animator drives
both the same way, but three paths only knew Motor6D:

- `motionRigInfo` built its parent map from `Motor6D` only, so on an
  `AnimationConstraint` rig the map came back empty and the pose tree collapsed
  to a single pose - `create_motion_animation` could not work at all
- `rlJointKind` returned `"static"` for `AnimationConstraint`, so the timeline
  editor showed nothing to animate and the snapshot/restore path skipped every
  joint
- `MOTION_TRACK_NOT_FOUND` said "run `analyze_animatable_model` and use an exact
  part name" - that tool maps `AnimationConstraint` to `static`, a guaranteed
  false negative on exactly the rigs that hit the error. It now lists the rig's
  real part names and states the rule.

### New: `tests/test_anim_pose_tree.py` + `tests/fixtures/anim_pose_tree.lua`

A mocked 15-joint `AnimationConstraint` rig exercises the resolver in a real
Lua runtime and asserts the contract: chain length and ordering, leaf equals
`Part1`, joint-name alias resolution, part-name precedence, and that an unknown
name fails instead of building a bad pose.

Drift-proven both directions: reverting the leaf logic fails the source guard;
removing the part-name match from the fixture fails the contract test.

These tests caught two real defects in this very change before it shipped - a
stale call to a renamed helper (`rlAnimPoseChain`, which would have thrown
`attempt to call a nil value` at run time - the 2.11.3 class again) and a
`motionRigInfo` edit that silently did not apply.

### Probe: `docs/probes/ProbePlay.server.lua` (v5)

Rewritten as a **LocalScript for `StarterPlayerScripts`**. Animation assets load
and evaluate on the CLIENT; a server-side `AnimationTrack` reports `Length = 0`
and never applies poses, so the earlier server probes could not have measured
anything. v5 waits for the joint to replicate, prints the resolved pose chain,
includes the control test, builds the correct tree, and samples the arm.

## [2.11.5] - 2026-11-24

### Fix: the 2.11.4 probe was wrong, and it hid the answer

The probe reported:

```
[probe] FAIL: rig has no child named 'RightShoulder'; children are:
Humanoid(Humanoid), Animate(LocalScript), Body Colors(BodyColors)
```

That reads as "the rig is broken". It was the probe's fault. It called
`rig:FindFirstChild("RightShoulder")` - a **non-recursive** lookup - while rig
joints live *under the parts* (`UpperTorso.RightShoulder`). Its own error
message proved the scope: it listed only direct children, and not a single part.

Probe v2 no longer assumes where a joint lives:

- walks `GetDescendants()` and collects every `Motor6D`, `AnimationConstraint`
  and `Bone`, wherever it sits (under a part, in a folder, under the Model)
- prints `rig=... parts=N joints=N` and one line per joint with its class
- compares every `Pose` name in the sequence against the real joint names, so
  `Pose names with NO matching joint: X <- these poses do nothing` is a direct
  finding instead of an inference
- aborts early with an actionable list when nothing matches, because a still
  rig in that case is a naming fact, not an animation fact
- when a rig genuinely has no joints, prints its parts and warns that a rig of
  rigidly welded parts cannot be posed at all

Validated in a real Lua runtime (lupa) with a mocked Roblox API across six
paths: AnimationConstraint under a part, Motor6D under a part, joint in a
subfolder, Pose name matching nothing, rig with no joints, rig missing. The
three failure paths warn and return; none raise.

### Fix: `loop:false` was silently ignored

`KeyframeSequence.Loop` **defaults to `true`**, and the code only ever assigned
`true`:

```lua
if args.loop == true then seq.Loop = true end
```

So a track built with `loop:false` still came back `loop=true` - visible in the
probe's own output. Three-state handling now: `nil` keeps the class default,
`true` and `false` are both applied. Fixed at all three sites
(`create_animation_track`, `create_motion_animation`, the track in
`play_animation`).

### Fix: the block guard false-failed on legitimate Luau if-expressions

`scripts/check_luau_blocks.py` only recognised an if-**expression** when `if`
followed `=`, `return`, or `identifier(`. Every other position - `(if ...)`,
`, if`, `and if`, `{ if }`, `((if ...))` - pushed an `if` *statement* frame that
the expression's own `end` then closed, so the following real `end` was reported
as an unclosed block.

Verified against `stylua` as ground truth: **six of seven** legitimate forms
false-failed. The guard as shipped in 2.11.4 could not have parsed the very
probe file it was written to protect - which is exactly what happened.

Now any of `= return ( , { and or not` before `if` marks an expression, plus the
existing `identifier(` case. Detection of real bugs is unchanged: unclosed
`if`/`for`, orphan `else`, and an if-expression followed by a genuinely
unclosed `if` all still fail.

### Guards

- `test_luau_blocks_if_expression_not_a_block` - the six legitimate forms
- `test_luau_blocks_still_catches_real_unclosed` - the four real bugs
- `test_animation_loop_false_is_honoured` - no one-sided loop site may return

## [2.11.4] - 2026-11-24

### Fix: the plugin's own advice sent a working fix hunting for a second bug

After 2.11.3 fixed the real defect, `create_animation_track` built
`Probe_RightArm` and `play_animation` returned success. It also returned
`note = "Edit mode never renders animation playback - press Play to see it
move."` That second sentence is false, and it cost a debugging cycle.

**Entering Play builds a fresh Play DataModel.** Studio clones the place into
it; `Animator` instances are new and none of them has the Edit-session track
loaded. `Animation` objects loaded in Edit do not survive that boundary, so
pressing Play shows a still rig regardless of whether the animation is correct.
"Press Play to see it move" therefore describes a verification step that cannot
work — and a silent rig reads as "the animation is broken".

The note now reports `playbackVerifiable = false` and names a method that does
work: replay the saved `KeyframeSequence` from a runtime Script.

### New: `docs/probes/ProbePlay.server.lua`

A ready-to-paste runtime probe. It runs **inside** the Play DataModel, so it
does not depend on the Edit-session hash:

- `WaitForChild` on the rig, Humanoid, Animator and
  `Workspace/RoLinkAnimations/Probe_RightArm`, with a named `warn` for each miss
- prints keyframe count and duration
- reports the joint's **actual class** (`AnimationConstraint` vs `Motor6D`)
- `RegisterKeyframeSequence` in the Play DataModel, then
  `Animator:LoadAnimation` + `Play()` (never passes a KeyframeSequence to
  `LoadAnimation`)
- samples the joint's `Transform` (falling back to `C0`) at t=0, 0.25, 0.5, 1.0
  and prints Y in degrees

The verdict is a number, not an impression: if `RightShoulder` Y sweeps from
`+0.0` toward `-45.0` and back, the `AnimationConstraint` rig animates. If it
stays `+0.0`, `Pose.Name` does not drive that joint class and the rig needs
Motor6Ds or a different playback path.

Validated before shipping, in a real Lua runtime with a mocked Roblox API:
all five paths exercised (AnimationConstraint rig, Motor6D rig, missing
sequence, missing rig, `LoadAnimation` throwing). The four failure paths warn
and return instead of erroring. `stylua --check` parses it; the repo syntax
gate passes.

### Guard

`tests/test_tool_completeness.py` now pins the honest wording and asserts the
false promise is gone, so the message cannot regress to advice that wastes the
user's time.

## [2.11.3] - 2026-11-24

### Fix: create_animation_track died with "attempt to call a nil value"

Reported from Studio while building a duel animation:

```
create_animation_track ERROR calling 'create_animation_track':
[STUDIO_EXECUTION_FAILED] user_RoLink.lua:Script:877: attempt to call a nil value
```

Line 877 is `resolvedEasings = rlEasingList(resolvedEasings)`, and `rlEasingList`
was declared at **line 5050** — 4,173 lines *below* `createAnimationTrack`, which
calls it. `local function f` only creates the local at its own statement, so
earlier in the chunk the name resolves to a **global that does not exist**. Every
`create_animation_track` call therefore failed at the very END of a successful
build: the KeyframeSequence, the Poses and the manifest were already written, then
the return statement threw.

Reproduced in a real Lua runtime:

```
helper declared after the calling closure: ERROR attempt to call a nil value (global 'rlEasingList')
helper hoisted above its use:              returns the table
```

This is unrelated to R15, `AnimationConstraint`, or the rig in any way.

A detector that blanks strings and comments (so the plugin's generated
`runtimeSnippet` text cannot produce false positives) found **four** forward
references, not one:

| Line | Calls | Declared at | Impact |
|---|---|---|---|
| 877 | `rlEasingList` | 5050 | `create_animation_track` broken on every call |
| 1812 | `rlEasingList` | 5050 | `create_motion_animation` broken on every call |
| 1406 | `rlRound2` | 3553 | `validate_motion_animation` / `inspect_motion_animation` broke whenever the sequence had a resolvable root |
| 4041 | `rlAnimRenderTimeline` | 4106 | picking a track in the timeline panel errored |

Fixed by hoisting `rlEasingList` above `createAnimationTrack`, hoisting
`rlRound2` above the `Motion` table, and forward-declaring
`rlAnimRenderTimeline` (its body is large, so a `local` forward declaration plus a
later assignment is the least invasive change). Both hoists are free: the chunk
sits at exactly 185 locals (hard cap 185), and moving a declaration does not add
one — the file still passes `check_luau_blocks.py`.

`warn` at line 1225 looked like a fifth case but is not: it sits inside a
generated script string, where the plugin's own global `warn` is correct.

### Why three guards missed it

`rlEasingList` *is* defined, so block-balance passed, the grammar check passed,
and `stylua --check` parses the file happily. Scope **order** is not a syntax or
structure property — it only fails at run time, in the one code path that reaches
the call. This is the third consecutive blocker of a different class:

| Release | Class | Catchable by |
|---|---|---|
| 2.11.0 | syntax (`(number -> number)`, unclosed `{`) | a parser |
| 2.11.1 | runtime semantics (indexing a function value) | neither — needed execution |
| 2.11.2 | lexical scope (helper used before declaration) | neither without a scope-order check |

`scripts/check_luau_syntax.py` gained a fifth check for this class: any
`helper(...)` call that precedes that helper's `local function` declaration is
reported at `file:line:column`, with a fix hint. It stays silent on a legitimate
`local helper` forward declaration, on table methods (`M.helper()`), on stdlib
calls, and on calls embedded in generated strings. Mutual recursion without a
forward declaration is correctly flagged — that is a real Lua bug, verified by
running it.

Confirmed in both directions: relocating `rlEasingList` back to its old position
makes the new check fail at `RoLink.lua:877:23` — the exact line Studio reported —
while `check_luau_blocks.py` still reports OK.

Three regression tests added (shipped file clean, the 877 shape + broken mutual
recursion flagged, and five look-alike forms that must stay silent).

Version 2.11.2 → 2.11.3. **Plugin reinstall required.**


## [2.11.2] - 2026-11-24

### Fix: 2.11.1 shipped a plugin Studio could not load either (different cause)

Reported from Studio's Output:

```
user_RoLink.lua:Script:3572: attempt to index function with 'bridgeThreshold'
```

`rlSeamScore` was declared as a **`local function`**, and two lines later the
plugin attached fields to it:

```lua
local function rlSeamScore(dr: number, dp: number): number ... end
rlSeamScore.bridgeThreshold = 50     -- line 3572
rlSeamScore.tip = function(dr, dp) ... end
```

A bare `local function` is a function **value**; you cannot index it. This ran at
**chunk scope**, so the chunk aborted where it stood — nothing after line 3572
registered, no toolbar, no tools. Reproduced in a real Lua runtime:

```
attempt to index a function value (local 'rlSeamScore')
```

Fixed by making `rlSeamScore` a **table literal** holding `score`, `threshold`
and `tip`, with the 7 call sites updated (`rlSeamScore.score(dr, dp)`,
`rlSeamScore.threshold`, `rlSeamScore.tip(dr, dp)`).

The table shape was not the first thing tried. Two simpler fixes were written
first and both failed `scripts/check_luau_blocks.py`'s local budget:

| Shape | chunk locals | verdict |
|---|---|---|
| two standalone locals (`RL_SEAM_THRESHOLD`, `rlSeamTip`) | 187 | over the 185 cap — rejected |
| one `local Seam = {…}` table | 186 | still over — rejected |
| fold the fields into the function's own table literal | **185** | fits, shipped |

That cap exists because Studio refuses a chunk past ~200 registers with an
unrelated "Out of local registers" error, so this is a real constraint, not
cosmetic.

### Why no existing gate caught it

It is a **semantic** error, invisible to any parser: `stylua --check` accepts
`f.x = 1` on a local function (verified, exit 1 = parsed fine). 2.11.1's own
guard therefore passed it, exactly as the block guard passed the 2.11.0 break.
The repo has no gate that executes plugin code.

`scripts/check_luau_syntax.py` gained a fourth check: any `name.field` /
`name[expr]` where `name` is a `local function` is reported at
`file:line:column`. It is deliberately conservative — a name is only reported
when the `local function` is at the same indent as the use, is never rebound by
`local NAME =`, and is not a parameter name anywhere — because this plugin reuses
`c`, `w` and `props` as loop variables hundreds of times. Verified to stay silent
on inner-scope shadows, rebound names, category tables (`M.helper`) and stdlib
calls.

Confirmed working in both directions: reintroducing the 2.11.1 lines makes the
new check fail at `RoLink.lua:3568` while `stylua --check` still reports a clean
parse; the shipped file passes.

Also fixed a test that **pinned the bug**: `test_rlModelValidate_returns_seamThreshold`
asserted the literal string `seamThreshold = rlSeamScore.bridgeThreshold`, so it
guaranteed the crashing text stayed in the plugin. It now asserts the fixed
expression and separately forbids the broken one in executable code.

Version 2.11.1 → 2.11.2. **Plugin reinstall required.**


## [2.11.1] - 2026-11-24

### Fix: 2.11.0 shipped a plugin Studio could not load

Reported from Studio's Output as:

```
user_RoLink.lua:Script:660: Expected ')' (to close '(' at column 78), got '-'
```

A file-level syntax error means nothing in the plugin loads — no tag, no toolbar,
and every registry tool fails with `plugin_offline`. There were **three** fatal
errors in `studio-plugin/RoLink.lua`, not one; the first masked the rest.

1. **Line 660 — parentheses around a whole function type.** `makeBezier` was
   annotated `: (number -> number)`. In Luau `->` must sit at the top level of a
   type; inside `(...)` the parser expects a type *list* and errors on `->` at
   the opening paren (column 78, exactly as Studio reported). Now
   `: (number) -> number`, matching how the file already annotates
   `EASE_FNS: { [string]: (number) -> number }`.
2. **Line 1541 — a type annotation on a field assignment.**
   `Motion.MOTION_EASING_ENUMS: { [string]: boolean } = {`. Luau allows `: T` on
   local declarations and function signatures only, never on `a.b = ...`. The
   annotation was dropped; the table's shape is already implied by its literal.
3. **Line 6581 — a table literal with no closing `}`.** The `play_sound`
   `result = { ... }` value ended at `")` and fell straight into the next
   `elseif`, so the whole diagnostic branch below it was parsed as table fields
   and the reported error landed thousands of lines away from the cause. The
   `}` is now closed on the line it belongs to.

### The guard that was supposed to catch this

`scripts/check_luau_blocks.py` printed `OK … blocks balanced, lines <= 900` for
this file, and it was telling the truth — it balances `function/if/for/…end` and
counts chunk locals. It does not read types or braces, so none of the three
errors were in its remit. A syntax error in the one file that ships to users had
no automated defence.

New `scripts/check_luau_syntax.py` checks the three shapes above and reports
`file:line:column` in Studio's format. It also runs a real Luau parser when one
is installed (`luau` or `stylua` on `PATH`, or `STYLUA=/path`), and
`stylua --check` reproduces the original message word for word —
`unexpected token '->', expected ')' to close '('` — which is how the diagnosis
was confirmed rather than guessed. Wired into `scripts/check_all.sh`,
`docs/ci-workflow.yml`, and `tests/test_plugin_execution.py` (4 new tests: the
shipped file must pass, and each of the three broken shapes plus the
comment/string/method-call look-alikes is pinned).

Verified against the real parser (stylua 2.6.0, full-moon): the fixed file
parses; the 2.11.0 text does not. Reintroducing line 660 makes the new guard
fail at `RoLink.lua:660:78` while `check_luau_blocks.py` still reports `OK`,
which is the regression the gate exists to prevent.

Version 2.11.0 → 2.11.1. **Plugin reinstall required.**


## [2.11.0] - 2026-10-05

### Sprint 3 (build engine): import-first kits + a model graph, catalog 151 → 154

- `import_distinctus_build{source*, parent?, at?, name?, scale?, rotate?, anchor?, mode?, projectId?}` imports an existing community building kit instead of reimplementing its generator. `source` is either a Creator Store asset id (`"rbxassetid://123"` / `"123"`) or a path to a kit already in the place. Pipeline runs **preflight → apply → verify → record**, in that order, because preflight must never mutate: format/range checks, resolve the parent with `get_instances`, refuse to clobber an existing name, then apply through the existing atomic `_local_batch_queue` (snapshot first, roll back on failure), then **read the root back out of Studio** before reporting anything.
  The load itself reuses the already-hardened `import_asset` plugin branch (numeric-id validation, `GetObjects` then `LoadAsset`, every `LuaSourceContainer`/`PackageLink` descendant stripped, only the known one-child "Model" wrapper unwrapped, cancellation handling). It never invents an asset id.
- **`positioned` / `anchored` / `instanceCount` are tri-state on purpose: `true`, `false`, or `null`, where `null` means "could not be measured here"** — never "probably fine". A requested-but-unmeasurable value is treated as an unmet request, and a root path is never predicted: it is diffed out of the parent's child listing, so several new children confirm nothing.
- `revise_import{importId*, move?, rotate?, scale?, rename?, anchor?, mode?, projectId?}` adjusts a placed kit **by delta instead of re-importing**, reads the root back, and appends a `{rev, at, changes}` revision. If the recorded root is gone from the place it says so and stops — it never silently recreates it.
- `get_model_graph{importId?, limit?}` is read-only and reports recorded imports and their revision history.
- Model graph persists to `memory/model-graph.json`, mirroring the `get_memory`/`update_memory` store exactly (same directory, format, and tmp+`os.replace` atomic write; a failed write reports `recorded:false` + `recordError` rather than being swallowed). Capped at 50 imports and 20 revisions each, enforced at write time. Ids are `imp-<seq>-<sha1(source|path)[:6]>` — counter for ordering and uniqueness, digest so two imports of the same kit stay distinguishable. No timestamps.
- **MCP path is honest about its limits.** `import_distinctus_build` is implemented for real in `registry.ts` by composing `import_asset` / `clone_instance` / `execute_luau` / `get_instances`, but the model graph lives in the bridge, so `revise_import` and `get_model_graph` return an explicit `BRIDGE_SIDE_ONLY` error naming the bridge path instead of faking a graph. Neither returns a `0` or `[]` that would read as "the graph is empty" — only the bridge can say that.
- Plugin queue branches for all three return `unsupported:` pointing at the bridge-side handler, matching `run_task`/`migrate_system`. Prompts synced across all three mirrors; `code-fields` and `persona-lines` regenerated to 154.
- New `tests/test_phase3_import.py` (44 tests) plus 3 plugin-branch pins; suite is now **311 tests, 0 failures**.

Version 2.10.0 → 2.11.0. **Plugin reinstall required.**


## [2.10.0] - 2026-10-05

### Fixed: the broad-destroy confirm gate was dead and failing OPEN

- `_destroy_in_loop` (bridge.py) matched `:destroy\s*\(` case-SENSITIVELY while its caller counted destroys on lowercased source. Real wipes use Luau's `:Destroy(`, so the function always returned `False` and the gate never fired — the opposite of its own documented "fail-safe direction: confusion gates (confirm), it never silently passes". A `for _, d in ipairs(workspace:GetDescendants()) do d:Destroy() end` wipe ran with **no confirmation prompt**. Now case-insensitive; verified that string/comment forgeries are still rejected and that scan-then-target-delete and destroy-after-a-closed-loop still correctly pass without confirmation.

### Fixed: `run_task` atomic mode could certify a rollback that never happened

- The "nothing to revert" branch was gated on *undoable* steps rather than *applied* steps, and skipped the post-rollback tree hash entirely. A fan-out local handler such as `migrate_system` commits Studio edits without being a Studio-queue tool, so an `atomic` task could return `status:"rolled_back"` + `verification.passed:true` while the place stayed dirty. Now gated on "nothing applied"; when something applied but nothing counted as undoable, the tree is hashed and the difference reported (`rollback_failed`, `unundoableTools`).
- Steps whose tool call committed but whose `verify` then failed were excluded from the rollback count (`ok` had been flipped to `false`), so exactly the unverified edits `atomic` exists to prevent survived. Applied-ness is now tracked separately from final `ok`.
- The verify sub-call had no budget guard and the timeout row never said how many steps were left. Both fixed; the timeout row now carries `unrunSteps`.
- Atomic bodies now report `appliedSteps`, `undoneSteps` and `unundoableTools`.

### Fixed: TypeScript mirror diverged from the Python orchestrator (14 divergences)

- The MCP path had **no aggregate time budget at all** (only a 15s per-call default), while the prompt and docs promised one shared ~115s budget. Ported.
- Rollback counted only tools tagged `execution:"studio"`; ~60 of 151 carry no such tag, so they were silently excluded from the revert count. Replaced with a real module-level membership set that also excludes `migrate_system`/`playtest_scenario` (tagged `studio` in TS but Python local handlers).
- Also fixed: `row.error` typed as an object where Python uses a string; outer `status:"success"` reported while the inner result was `stopped-at-first-failure`; result nested one level deeper than Python; a 4000-char pre-truncation that made long `expect` strings unmatchable in TS but matchable in Python; the missing `(unrun)` Studio-offline hint; unknown tools taking an MCP round trip instead of failing locally; `projectId` defaulting to `undefined` instead of `"default"`; `"a"` vs `" a "` splitting one graph node into two; and the cycle error dropping the offending step ids.

### Removed 15 more fabricated receipts (the truth pass was incomplete)

`export_session_log`, `replay_session`, `list_sessions`, `compare_sessions`, `batch_queue`, `run_task`, `train_model`, `generate_test`, `run_tests`, `run_playtest`, `session_users`/`collab_join`/`collab_list`/`collab_broadcast`, `learning_mode`, `adjust_difficulty`/`set_difficulty_profile`, and `migrate_system` all returned receipts for work they never did — including `run_tests` → `{testsPassed:true}`, `compare_sessions` → `{diff=0}`, and a hardcoded collaborator list `{"ai","plugin"}`. They now return `unsupported:` naming a real alternative; where a genuine bridge-side implementation exists (`batch_queue`, `run_task`, `migrate_system`, `list_sessions`, `session_users`) the error points at it rather than declaring the tool impossible.

**BREAKING:** these tools previously returned success-shaped output. A model that trusted those receipts now receives an honest error instead. That is the point, but callers that checked for `ok` rather than for real evidence will change behaviour.

### Other honesty fixes

- `play_sound` accepted any id containing digits (`"garbage123"` silently resolved to asset `123`) and reported `played:true` unconditionally, because `:Play()` never raises for a missing or unrated asset. Ids are now validated as well-formed digits, and `played` derives from `Sound.IsPlaying` with `playRequested`/`isLoaded`/a caveat exposed. Same fix applied to the Rojo mirror at `studio-plugin/src/plugin/init.plugin.luau`.
- The Rojo mirror's `adjust_difficulty` returned `ddaApplied:true` even when its `pcall`-wrapped write failed, and `run_sandbox_tests` returned `testsPassed:true` from a bare run. Both now report what actually happened.
- `generate_level` silently dropped `origin`/`y`/`snap`, so the anchored brick-by-brick courses the tool family advertises were unreachable. Now forwarded to `placePatternParts`.

### Prompts resynced (17 tools, three mirrors)

Corrected 17 prompts that still promised the removed behaviour, and removed a **false constraint** from the `run_task` prompt: "depends_on may only name earlier steps" was never true — the graph is topologically sorted and forward references are accepted. Also repointed 12 dangling references to `run_playtest` (now an honest error) at `playtest_scenario`.

### Note on the audit metric

`scripts/audit_tools.py` now reports **107 verified / 44 partial** (was 122/29). The audit previously counted a fabricated receipt as "fully verified", so fixing 15 lies necessarily moved them down to "partial". The score dropped because the truth improved.

### Test isolation

`bridge.py` reads `ROLINK_QUEUE_PORT` at import, and CPython caches the module, so under `unittest discover` only the first-importing test module's port survived — three `setUpClass` assertions failed for reasons unrelated to the code. New `tests/_isolated_bridge.py` gives each queue test its own bridge instance. Suite is now **267 tests, 0 failures** (from 236 run with 3 failures + 3 errors).

### Verification

Full Python suite 267 OK · catalog audit exit 0 · Luau block/line guard clean on both plugin files · Node provider suites green (`test-dola`/`test-hfchat` popup-list failures pre-date this work) · three prompt mirrors identical across all 151 tools x 6 fields. Version 2.9.0 → 2.10.0. **Plugin reinstall required.**


## [2.9.0] - 2026-10-05

### Sprint 2 (orchestrator): new `run_task` tool, catalog 150 → 151

- `run_task{goal*, steps:[{id, tool, args?, depends_on?[], verify?}], mode?, projectId?}` runs a dependency-ordered task graph (topological sort, cycles rejected) through `safe_call`, with optional per-step `verify{tool, args?, expect?}` and per-step evidence in the terminal envelope. `best_effort` stops at the first failure; `atomic` snapshots first and rolls back with tree-hash verification. Steps must be single tool calls (no `run_task`/`batch_queue` nesting); all steps share the ~115s task budget.
- Implemented in `bridge.py` (`_local_run_task`, offline-capable) and mirrored in `mcp-server/src/tools/registry.ts` (doc 144); plugin carries a composed marker branch (orchestration runs bridge-side); prompts + code-fields + samples synced across all layers.
- Version bump 2.8.0 → 2.9.0 across bridge/plugin/extension/docs/tests. Plugin reinstall required.

### Sprint 1 (truth): honest stubs + real sound/level execution

- Removed the last pretend-success branches in the Studio queue path (`studio-plugin/RoLink.lua`): `execute_plan`, `review_code`, `generate_asset`, `optimize_performance`, `predict_bug`, `plan_game`/`generate_gdd`/`plan`, `report_metrics` family, `git_*`, `import_project`, `generate_quest`, `simulate_economy`/`suggest_balance`, `generate_sound`, debug breakpoint family, and `load_plugin` now fail explicitly as `unsupported` with a working alternative (same precedent as `explain_code`), instead of returning canned receipts.
- `play_sound` is now real: validates a numeric asset id, spawns a `Sound` in Workspace, issues `:Play()`, and reports `{played, assetId, path}` with an Edit-vs-Play audibility note.
- `generate_level` is now parametric and real: `pattern/count/spacing/size/material/prefix` route through the `place_parts` builder and return verified `{placed, count, failed}` instead of a fixed 10-part row.
- Prompt `output:` lines for all 27 affected tools updated in `mcp-server/src/tools/toolPrompts.ts` and hand-synced into `generated/tool-prompts.json` + `rolink-extension/core/tool-prompts.js`.
- Audit now reports 121 verified / 29 partial (honest-unsupported) / 0 failing across the 150-tool catalog.
- Plugin reinstall required (dispatcher changed): quit Studio fully, reinstall `studio-plugin/RoLink.lua`, reopen.

### Fix: "I'll write the command now" no longer ends the session silently

- Fixed a bootstrap/loop dead end seen live on Arena Agent: the model narrated the command it was about to send (*"Let me emit the `list_commands` command in a fenced code block"*) and never wrote the block. The narration landed in the **reasoning** area with an empty reply body.
- The system prompt already forbade this ("NEVER end a turn by only announcing a command"), but a prompt rule cannot recover a turn that already failed — and there was no runtime counterpart. Either way it was a dead end: narration in the reply classified as `kind:"text"` and **broke the loop silently** with the bar still green (`Agent active · N tools`), so the user watched a live-looking agent that ran nothing and was told nothing; narration in the thinking held the watcher for `REASON_NOREPLY_MS` (120s on agent pages) waiting for an answer that never came, then ended on a generic "empty reply" banner.
- `RL.isAnnouncedCommand` (new, in `core/config.js`) detects this as its own kind. It requires **both** an announcement of imminent emission *and* a command-channel noun, plus a 500-char cap — so "let me check the scene first", "I'll write a script", and "let me run the tests" (ordinary deep-think reasoning) never fire, and any text containing a real command or `###LUA###` block is excluded outright.
- The loop now answers **once** with `FEEDBACK.announced` (budgeted exactly like the refusal de-escalation, and reset whenever a tool actually runs); a second occurrence stops the loop with an explicit banner instead of a silent end. The bootstrap proof round sends the matching note when the failure was an announced command rather than a chatty "I'm ready".
- Ordering is pinned: the check runs after `isRestricted`/`isRefusal` (both terminal with their own handling) and before the `kind:"text"` fallthrough it replaces. The note never reproduces an example envelope, per the existing echo-loop rule shared with `proveIt`/`placeholder`/`dsml`.
- Pins: 13 behavioural cases in `test-parser.js` (the exact live wording plus every false-positive boundary) and 10 core-wiring pins in `test-claude.js`.

### Motion effects: looped tweens ping-pong, shake honors frequency

- Fixed looped `create_motion_effect` tweens looking frozen while still running: the runtime re-tweened to the SAME goal every cycle, so after the first leg the target was already at the goal and nothing visibly moved ("looks like it's not moving but it is"). Looped tweens now ping-pong goal<->start values, each leg `duration/2`, so one full out-and-back cycle takes `duration` (same convention as `pulse`) and up/down bobs read visibly faster. Single-shot tweens are byte-identical to before.
- `shake` now honors `frequency` (a new offset is picked once per 1/frequency seconds; previously a fresh offset every Heartbeat made the property a no-op, so speed could not be tuned — higher reads faster) and looped shakes restart from the true origin instead of re-basing onto the displaced frame, which had them drifting while looking almost still.
- Model targets: `tween` Position/CFrame goals now map onto `WorldPivot` (TweenService rejects the raw keys on a Model, so Model bobs previously errored at Play).
- Prompts teach the visibility recipe: Position is ABSOLUTE world coords, looped duration is one full cycle, and a frozen-looking bob means shorter duration (0.3-0.6 reads fast) plus a wider endpoint gap.
- Plugin reinstall required: quit Studio fully, reinstall `studio-plugin/RoLink.lua`, reopen.

## [2.8.0] - 2026-10-05

### Claude.ai support (now stable)

- `providers/claude.js` hardened on the generic factory: artifact-panel exclusion from turn discovery and reads (`ARTIFACT_SEL`), stop-glyph detection (`isStopBtn`) wired into `findSend` and `isGeneratingExtra` so the footer button's stop state is never misread as send, `conversationKey` maps `/new` and `/` to `""`, `capResult` truncates oversized tool results with a marked head+tail marker, and `P.barAnchor()` hugs the composer card if the in-flow mount tears down.
- Compact two-step bootstrap (`compactPrompt` + `bootOpener`) and refusal de-escalation stay wired through `core/main.js` + `core/config.js`; Claude is no longer labeled WIP/not-usable in README.

### LMArena Agent mode (supervised)

- New provider `providers/lmarena-agent.js` cloned from `providers/agent.js` with `id: "lmarena-agent"`, `displayName: "LMArena Agent"`, and LMArena-specific `unstableWarning`/`promptExtra`. Supervised only: reads settled artifact text, executes Studio commands, parks at human prompts, never votes.
- Wired into `manifest.json` (`https://lmarena.ai/agent*` content script + host permission), `background.js` `PROVIDER_URLS`, and `core/main.js` `AI_SITES`.

### Legacy branding → RoLink rename

- All legacy free-edition identifiers remain replaced; the rename is verified by `tests/test_plugin_execution.py::test_no_legacy_branding`.

## [2.7.0] - 2026-09-26

### Plugin load fix: chunk-local register cap

- Fixed the plugin failing to load at all (`Out of local registers ... exceeded limit 200` on the last chunk line, so no toolbar, no `loaded` banner, `plugin_status` never-polled): the file held ~200 chunk-scope locals (every top-level `local function` keeps a register to end-of-file). Motion/cutscene helpers now live on `Motion.*`/`Cutscene.*` tables, one-shot chunk temps use `do/end` blocks, subdivision counts are inline — ~35 registers freed with zero behavior change (all dispatcher spells and pinned declarations untouched).
- `scripts/check_luau_blocks.py` now also counts chunk-scope locals (`--max-locals`, default 185) so the next approach trips CI instead of Studio.
- Plugin reinstall required: quit Studio fully, reinstall `studio-plugin/RoLink.lua`, reopen (expect `RoLink 2.7.0 loaded [repo copy]` + toolbar button).

### Preflight: scan-then-delete no longer needs confirmation

- `broad-destroy` now requires the `:Destroy()` to sit inside a `for`/`while`/`repeat` body (plus a `GetDescendants`/`GetChildren` scan, `ClearAllChildren`, or root destroy). Scanning the tree and deleting one resolved target outside any loop is a single undoable delete — it reports `targeted-destroy` (MEDIUM) and runs without `confirm:true`. Real wipes (`for ... GetDescendants() do :Destroy() end`, guarded or not) still gate. Bridge and Node analyzers kept in sync.
- Confirm rejections and failed tool results now log their full (untruncated, capped) text to `bridge_debug.log` file-only, so a terminal screenshot is never the only record of what fired.

### Realistic animation: easing, metrics, scaffolds

- New easings `bezierOut` (overshoot) and `springOut` (settle), per-pose easing overrides, deeper subdivision on long eased segments, and arc lift so swings bow outward instead of chord-cutting through the body. Budgets unchanged (200 keyframes, 64 poses each, 1024 total).
- `preview_motion_animation` now reports per-part peak velocity (`peakVelocity`) and loop-seam drift (`loopSeam`, `loopSeamWorst`); `validate_motion_animation` warns `LOOP_SEAM` on looped controllers that would pop. Attack scaffolds bake overshoot/settle keys; idle/walk use sine cycling.
- Prompts teach the realism recipe (block extremes, slow-in/out, overshoot strikes, planted holds, close loops) across `create_animation_track`, motion, and preview/validate outputs.
- Plugin reinstall required: quit Studio fully, reinstall `studio-plugin/RoLink.lua`, reopen (expect `RoLink 2.7.0 loaded [repo copy]`).

### Cinematic cutscenes: real camera, lifecycle tools

- `create_cutscene` now builds eased per-frame camera tweens (12 easings incl. `bezierOut`/`springOut`), `cut|fade` transitions, per-shot FOV, bounded shake, static `hold` snaps, letterbox bars, time-synced subtitles, audio cues, and a skippable auto-play Play-time LocalScript. New lifecycle tools `preview_cutscene` (numeric timeline), `validate_cutscene` (error codes + `LOOP_SEAM`), `remove_cutscene` (confirm-gated). Catalog 147 → 150 tools.
- Plugin reinstall required (same step as above).

### Brick-by-brick modeling: anchored courses
- `place_parts` learned `origin` (anchor on a verified part, offsets build off it), `y` (course height), `snap` (grid-size X/Z rounding, Y stays level), and `prefix` (names parts `prefix_1..N` for exact follow-ups). Results add `origin/base/paths/floaters/originTop`: `floaters[]` flags detached parts, `originTop` is the stacking height for the next course.
- Prompts teach the course protocol: foundation with prefix → verify paths → anchor next course on origin at `originTop` → fix floaters before stacking → snapshot per layer. Never absolute coordinates from memory.
- Plugin reinstall required (same step as above).

## [2.6.0] - 2026-09-25

### Roblox motion + separate Blender MCP

- Added seven real Roblox motion tools: `create_motion_animation`, animation inspect/validate/preview/remove, and effect inspect/remove alongside the upgraded `create_motion_effect`. Motion animation now builds a native Motor6D pose hierarchy and a real Edit/Play controller; effects persist validated configs and execute bounded runtime Scripts. Every result reports verified paths/data and never claims Edit rendered pixels.
- Added the opt-in `mcp-for-blender` preset and `blender/*` namespace. The bridge preserves exact upstream tool names for dispatch, keeps image results intact, exposes secret-free health metadata, and never lets Blender replace a Roblox-owned command.
- Added reachable extension settings, preset UI, namespace-aware command validation, and fake-server routing/health/image tests. The shipped config remains Roblox-only; Blender is never added until the user clicks Add.

Tool-truth fixes from live reports (plugin reinstall required — same 2.6.0
versions, reinstall `studio-plugin/RoLink.lua` with Studio fully quit).

- **`execute_luau` returns values again**: result is now
  `{executed, returned, hasReturn, output, preview}` with the preview labeled
  input-only; `print()` is captured into `output`. New `loadstring` → `load`
  → ModuleScript-harness fallback so a disabled loader no longer silently
  fails. Extension renders `executed/returned` instead of raw preview JSON.
- **Exact-first path resolution**: `get_instances` no longer falls back to the
  whole Workspace on a miss (reports `not_found` + siblings); every resolver
  matches exact segments first, supports `Name[2]` duplicates, and reports
  `matchedPath`. New `inspect_keyframe_track` + `get_animation_info{numeric}`
  dump per-keyframe pose positions (studs) and rotations (degrees).
- **`search_asset` is live and honest**: the retired catalog endpoint was
  replaced with Roblox's current public v2 Creator Store search API in the
  bridge and Node path. It returns real `{id,name,description,creator,assetType,url}`
  rows, handles an empty result as `{assets: [], note: "no matches"}`, and
  reports `asset_search_unavailable` on network/API failure without ever
  fabricating IDs. The Studio branch is only an honest pointer to the bridge.
- **`playtest_scenario` sees prints**: the observation window captured only
  errors/warnings, so `expect` on printed lines always failed — it now
  captures full Output (`lines[]`) and returns a real `playState`.
- **RAW markers + error hygiene**: the extension parser now attaches
  `###RAW:<field>###` blocks (and infers a generic `###RAW###` field) to the
  parsed call, rejects an unterminated block/JSON Luau block, and normalizes
  case/spacing/dash marker variants through bridge/plugin/sandbox paths;
  internal `sabuiltin_*` prefixes are scrubbed from user-facing not-found
  errors.
- **Crash fixes**: `rlAnimGetLocked` was defined after its callers (nil call on
  every set-keyframe/set-easing); clip-twin helpers likewise — definitions
  moved above first use. `validate_model_animation` scoping clarified
  (model store only; KeyframeSequence tracks use the numeric inspector).
- **Path walks keep legacy fall-through**: exact-first slash/dot walks with
  `Name[2]` disambiguation, but a failed walk still falls through to the
  full-string scan so dotted names (`My.Part`) resolve; prompts, generated
  mirrors, and the extension copy updated for the new result shapes, RAW
  rules, numeric inspection, validator scope, and the live search_asset contract.
- **Dead builders revived**: `execute_luau` reports which loader ran
  (`loadstring`/`load`/`harness`, unique harness names per call) and fails
  distinctly when all three are dead; `create_instance` / `set_properties` /
  `set_ui_property` / model-table / lighting / emitter paths now coerce JSON
  arrays to `Vector3`/`Color3` (`[11,3,4]`, `[150,95,45]` RGB), `"x,y,z"`
  strings, and enum names — returning per-key `applied`/`failed` and erroring
  on total failure instead of fake success. Listings carry `count` and
  `truncated` flags. **Reinstall the plugin: none of this is live in Studio
  until `RoLink.lua` is reinstalled with Studio fully quit.**
- **Honest stubs**: `apply_material` is now real (path/region required, paints
  up to 200 BaseParts through the same coercion, returns
  `painted/of/truncated` plus per-part `failed`); `diff_snapshots`,
  `get_performance_stats`, and `explain_code` fail explicitly as `unsupported`
  with a working alternative instead of mock success. The audit tracks
  `unsupported` branches as partial so the quarantine stays truthful, and the
  extension appends a fix-the-failed-keys nudge whenever a result carries a
  non-empty `failed` map.
- **Stale-install defense**: `install-plugin.bat` now refuses while Studio
  runs, purges duplicate strays, byte-verifies the copy (`INSTALL OK`),
  and warns on multiple copies; the bridge read-only compares the installed
  `RoLink.lua` against this folder (missing/duplicate/byte-differing) at
  boot and inside `plugin_status` (`installed_plugin` + `install_note`),
  and the plugin banner carries a `[repo copy]` tag. README has a plugin
  troubleshooting box.
- **`import_asset` is now a real, verified insert**: the plugin validates the
  numeric ID, loads the actual Creator Store object, strips executable
  LuaSourceContainer/PackageLink descendants before parenting, returns the
  inserted path, and cancels late mutation after a tool timeout. Node waits
  for a terminal `import_asset` result, propagates `projectId`, rejects stale
  fake-success results, and can use StudioMCP's native type-aware insert when
  the queue is unavailable. Search rows now expose script/price metadata.
- **Node build/runtime repaired**: the TypeScript build now emits a consistent
  ESM tree for the shared protocol, `npm start` points at the actual compiled
  entrypoint, generator scripts use repository-root paths, and the HTTP
  asset-search endpoint was verified end-to-end.
- **Terrain and DataStore go real**: `generate_terrain` builds a base slab
  plus seeded hills (`size` 64–2048, new optional `material`); 
  `set_terrain_region` fills a validated min/max box (capped, `Air` clears);
  `get_datastore_value` / `set_datastore_value` attempt real reads/writes
  with `found` flags and fast `datastore_unavailable` errors instead of mock
  receipts. Quarantine updated (`get_datastore_value` verified).
- **`place_parts` honors pattern/count**: grid/circle/line layouts with
  `spacing`, optional `size`/`material` (new schema fields), stray-free
  partial placement with per-part `failed`, total failure errors.
- **Hotfix: plugin failed to load** (`Cannot use '...' outside of a vararg
  function`): the `print()` capture called the original through a nested
  non-vararg closure referencing `...` — a compile error that killed the
  whole plugin at load. Capture now packs varargs once (`table.pack`) and
  unpacks from the upvalue; the file was swept for the same mistake (other
  `...` uses are directly inside vararg bodies and legal) with a regression
  pin. **Reinstall again — Studio caches the broken copy until a full
  restart + reinstall.**
- **Hotfix: `Expected 'end' (to close 'else' at line 3031), got 'elseif'`**
  (root cause found via Studio's own logs — the compile error was real, not
  a stale install): Studio's Luau parser loses block tracking on physical
  lines past ~1KB. Three dispatcher branches (`generate_terrain`,
  `set_terrain_region`, `place_parts`, `apply_material`) were single lines
  of 1,103–1,654 chars; the parser recovered on the NEXT branch and blamed
  it. All four are now short, multi-line functions (`buildTerrain`,
  `fillTerrainRegion`, `placePatternParts`, `paintMaterial`) and the longest
  line in the file is 761 chars. `scripts/check_luau_blocks.py` (grammar
  aware: skips strings/comments, handles if-expressions, for/while `do`,
  repeat/until) plus a 900-char line cap now guard the file in CI, and
  `test_luau_blocks_and_line_cap` runs it on every test pass.
- **`batch_queue` is deadline-bounded**: sub-calls previously each received
  the full batch timeout, so a 10-step batch could outrun the extension's
  listen window while Studio kept executing orphaned "failed" steps. Each
  step now shares a ≤115s budget; unrun steps stop honestly as timeout, and
  prompts document the budget plus atomic hash verification.

### Tooling coverage and Blender test repair

- **147 tools, 147 prompts**: the generated tool-prompt and code-field mirrors
  were regenerated from 140 to 147 tools. Seven motion tools
  (`create_motion_animation`, `inspect_motion_animation`,
  `validate_motion_animation`, `preview_motion_animation`,
  `remove_motion_animation`, `inspect_motion_effect`, `remove_motion_effect`)
  had no prompt in any generated artifact, so `bridge.py` advertised them with
  no parameter guidance at all — including the hard-required `confirm: true`
  for the two `remove_*` tools. The stale `create_motion_effect` prompt was
  also replaced, and its missing `name` code-field (which broke
  `###RAW:<field>###` for that argument) was restored.
- **Full audit coverage**: all 147 tools now report `verified` (144 verified,
  3 partial, 0 failing) in `generated/tool-quarantine.json`, and
  `scripts/audit_tools.py` exits 0.
- **Blender MCP test suite repaired**: 8 assertions had drifted from the
  preset's current `--python 3.11` args, 4-key env, and 7-key written spec.
  Expectations are now derived from the preset registry with one deliberate
  literal pin, and the suite no longer spawns a real `uvx` process.
- **Sample coverage**: seven sample calls were added to
  `tests/tool-samples.json` so every catalog tool has one.
- **Known pre-existing issue, not fixed here**:
  `tests/test_bridge_catalog.py::test_single_ownership_on_collision` fails
  because `bridge.py`'s catalog-wins override only applies to the
  `None`/`local`/`roblox` server ids. Left as-is deliberately — it is a
  collision-policy decision, not a test to weaken.

## [2.5.0] - 2026-09-24

Model animation + provider honesty. 140 tools.

- **Model animation (beta)**: tools 125–140 — `analyze_animatable_model` (any-rig hierarchy graph: humanoids, cannons, doors, vehicles), `create_model_animation` (ReplicatedStorage store, confirm-gated overwrite), `set_model_keyframe` / `set_model_easing`, `add_animation_marker` (gameplay event bindings), `preview_model_animation` (numeric samples, never pixels — Studio exposes no pixel capture to plugins), `validate_model_animation` (spikes, jumps, loop mismatch, orphan events with fixes), composites `retime` / `reverse` / `mirror` / `blend` / `fix`, generators `create_attack_animation` / `create_idle_animation` / `create_walk_cycle`, `set_track_lock`. In-Studio timeline editor (beta): RoLink toolbar button `Anim` opens a Moon-style dock widget (title strip, menu row, rig tree, track dots + locks, frame ruler, keyframe + marker lanes, playhead, inspector, transport with Edit-only playback that restores originals) reading the same store as the chat tools.
- **Provider statuses**: Claude and Dola are marked work-in-progress (not usable yet — use DeepSeek, ChatGPT, or another supported chat); Arena Agent Mode is marked work-in-progress (use Direct mode for now, supervised, never votes).
- **Bridge**: prefix-boosted unknown-tool suggestions, honest long-start feedback on agent pages, send-stage diagnostics on Arena Agent.
- Audit/completeness suites pin 140 tools, 0 failing.

## [2.4.0] - 2026-09-23

Execution truth, two new providers (10 → 12), Dola/HF hardening.

- **Pi rejected**: `pi.ai` was evaluated and dropped before release —
  Inflection's abuse filters escalated from a one-minute throttle to a full
  account ban during normal bootstrap traffic. Do not use RoLink on `pi.ai`.
- **Account-restriction classifier stays in core** (`RL.isRestricted`): any
  provider can throttle an account. A ToS/throttle notice is terminal —
  no de-escalation, no retry, no nudge (every further send extends the
  wait), with a wait-it-out banner on all four response paths.
- **Proof-gated session start**: `A.started` only flips green after a
  `list_commands` round actually executed; a chatty "I'm ready" gets one
  `proveIt` nudge, then an honest banner — never a phantom "Agent active".
- **Stuck-input guard**: an idle bar force-clears any composer lock our code
  set (typed-but-mute input seen live on Dola); never fires while a loop or
  bootstrap owns the lock.
- **No-turn banner**: a send that lands but gets no answer reports honestly
  instead of muting.
- **HF Chat placeholder teach-back**: literal `command_name` placeholders are
  caught and answered with the correct call instead of being run.
- **`proveIt` restored**: the key had been nested inside `parseError`'s notes,
  so `RL.FEEDBACK.proveIt` was undefined and the proof round threw. Hoisted to
  top-level `FEEDBACK` (call site unchanged).
- **Agent Mode phantom-turn guard**: the flat prose strategy now skips
  containers holding a code block — inline code words (`` `list_commands` ``)
  no longer inflate discovery counts; code-bearing turns come from the
  shaped/gated code strategy only.
- **Contract suites revived**: `test-agent.js` (TDZ crash) and `test-arena.js`
  selector engine were repaired so both run green; stub-DOM fidelity fixes
  (parentElement, classList, case-insensitive attribute selectors, per-fixture
  clock) back every pin above.

- **Dola support** (`dola.com`): generic-factory provider with layered
  composer discovery, mode-chip/disabled-send guards (never click a greyed
  send or a mode chip), native skill/task drift rules (RoLink JSON only),
  and the anchored-card bar pattern from the HF fix. Text-only until a live
  image pass. Marked unstable pending live validation.

- **RoLink bar sits above the chat on HF Chat**: chat-ui lays the composer
  out as a horizontal flex row, so the generic in-flow mount landed the bar
  beside the input. HF Chat now uses the anchored pattern (Kimi/Qwen
  precedent): no in-flow mount into Svelte-reconciled DOM, the bar hugs the
  rounded composer card at full width via `barAnchor()` with a cached,
  geometry-read (never class-name) card lookup. Stub-DOM anchor tests pin
  card-not-row selection and teardown degradation.

- **HF Chat support** (`huggingface.co/chat`): generic-factory provider with
  layered composer discovery, streaming-chrome exclusion, login + model-variance
  rules (small models mangle the protocol — ask to switch models, never shrink
  commands), text-only until a live image pass. Marked unstable pending live
  validation.
- **Every tool returns the truth**: terminal ExecutionEnvelopes
  (`status success|error|timeout`, `executionId`, `durationMs`) on both the
  bridge and Node paths — `queued:true` is never a result. Failed queue
  commands are terminal (fixed an infinite error re-claim that starved the queue).
- **`execute_luau` preflight**: risk levels (LOW/MEDIUM/HIGH), scope
  estimates, and a `confirm:true` gate for non-undoable operations
  (DataStore writes, HTTP, broad destroy).
- **Atomic batches**: `batch_queue{mode:atomic}` snapshots first, rolls back
  succeeded Studio steps on failure, and verifies the tree hash
  (`partialCommitAllowed:false`).
- **New tools 120-124**: `scan_errors` (Output triage), `inspect_ui`
  (rects for overlap reasoning), `screenshot_studio` (schematic SVG scene
  map — Studio exposes no pixel capture to plugins), `playtest_scenario`
  (snapshot → ticks → Output check), `migrate_system` (plan by default,
  atomic apply only with `confirm:true`).
- **Studio truth + memory**: `get_studio_state` (connectivity, playState,
  selection, versions, pending) and structured project memory
  (`get_memory`/`update_memory`, 10 sections, pull-one-per-task).
- **Narrative build HUD**: in-page panel narrating goal, phases, batch
  progress, and the current tool (subscribes to the ToolEvent bus).
- **Tool audit**: `scripts/audit_tools.py` proves schema → envelope →
  plugin → prompt → sample per tool and writes
  `generated/tool-quarantine.json` (current: 119 verified, 5 partial
  mocks, 0 failing).

## [2.3.0] - 2026-09-22

New provider, hardening, and cleanup.

- **Claude support** (`claude.ai`): generic-factory provider with layered
  composer discovery, extended-thinking exclusion, chat-only command rules,
  and usage-cap economy notes. Marked unstable pending live validation.
- **Injection-skepticism refusals**: replies that refuse the mechanism now
  classify as their own kind (never terminal text). One user-voiced
  de-escalation with a falsifiable test and a genuine opt-out; a second
  refusal ends with clear guidance instead of a silent death.
- **Condensed user-voiced prompt** for sensitive models (no catalog dump -
  the live `list_commands` output carries it) plus an opt-in two-step
  bootstrap (small opener first, full prompt only on compliance).
- **Background robustness**: bounded waits exclude hidden-tab time, and the
  Paused bar reads "Studio keeps working" while a tool is in flight. Tool
  execution itself was already background-safe (desktop bridge process).
- **Arena Agent Mode (supervised)**: `/agent` provider reading settled
  output, orchestration awareness, human vote-gate parking (never votes),
  orphan-command adoption, A/B and thought-block handling, and a bar that
  survives composer teardowns. Direct mode got layered editor discovery.
- **Removed**: the Ko-fi tip button (toolbar popup) and the Setup + bridge
  notification cards; Discord invite rotated.
- **Studio plugin**: sandbox exposes standard builtins (`pcall`, `require`,
  …), wall-clock deadline stops hung snippets wedging the queue, and runtime
  errors name the offending source line.

## [2.2.3] - 2026-09-21

Missing bar fix: inject on bare `deepseek.com`.

- Content scripts only matched `chat.deepseek.com`, while host permissions
  already covered bare `deepseek.com` — pages served there got zero
  injection (no bar, no chip). Both the manifest entry and background
  status coverage now include it. A regression test pins the match set.

## [2.2.2] - 2026-09-21

Critical DeepSeek fix: the Start chip is back.

- **Root cause**: 2.2.1's send-button fallback called itself (`findSendBtn`
  → `findSendBtn`) — infinite recursion crashed the content script on sight,
  so no bar ever mounted and the extension card showed Errors.
- The fallback now queries the DOM as intended; a regression test pins it.

## [2.2.1] - 2026-09-21

DeepSeek v4.1 composer support + count sync.

- **Start works on the redesigned composer**: send-button lookup falls back
  past `.ds-button--primary` to a labelled send button (never the model
  picker or Direct dropdown), and unrecognized model pickers are treated
  like the unified model instead of blocking Start.
- **Clear blocker message**: a stuck-on Smart Search now says so instead of
  a dead-end "mode not ready".
- Count labels synced to the 119-tool catalog across bridge, plugin,
  extension, and installer.

## [2.2.0] - 2026-09-21

Public GitHub release: 119-tool catalog.

- Cinematics: `create_cutscene`, `create_dialogue`, `create_motion_effect`,
  `create_vfx` (real viewport effects) with runtime snippets for Play.
- Editor round-trip: `export_animation_clip` (curve-data twin) and
  `publish_animation` (prepare → human publish → register asset ID).
- Realistic motion: per-keyframe easing bakes interpolated frames.
- Hardening: Edit-only honesty, single-flight queue, marker stripping,
  `get_all_properties` safe reads, batch cap 10, version-mismatch warnings.

## [2.1.18] - 2026-09-21

119 tools: clip export + publish workflow for the editor round-trip.

- **New tools 118-119**: `export_animation_clip` (AnimationClip twin with
  per-part curve data for editor round-trips + read-back) and
  `publish_animation` (prepare validates + refreshes the twin with human
  publish steps; register caches a published asset ID for play/info).
  Publishing stays human-only (auth); invented IDs are rejected.
- **`get_animation_info` round-trip**: responses include `clip` +
  `clipCurves` when a twin exists, so post-editor tweaks are visible.
- Registry, prompts, code-fields, HUD registry, bridge routing, and plugin
  branches updated across all layers.

## [2.1.17] - 2026-09-21

117 tools: tip panels removed, cinematics added, properties/batch fixed.

- **Tip panels removed**: the in-page menu no longer shows Free Support /
  Robux / Ko-fi sections (constants, handlers, and styles removed).
- **New tools 114-117**: `create_cutscene` (camera shots + runtimeSnippet),
  `create_dialogue` (NPC lines + ProximityPrompt), `create_motion_effect`
  (tween/shake/fov/pulse setup + snippet), `create_vfx` (real viewport
  particles/fire/smoke/sparkles/beam/light). Registry, prompts,
  code-fields, HUD registry, bridge routing, and plugin branches updated.
- **Realistic animation**: per-keyframe `easing` bakes interpolated frames;
  non-decreasing times enforced.
- **`get_all_properties` fixed**: curated safe reads + attributes instead of
  `pairs(instance)` (invalid argument #1); misses carry sibling hints.
- **Batch discipline**: cap 10, stops at first stuck failure, single-command
  guidance in prompts.

## [2.1.16] - 2026-09-21

Extension startup fix: `RL is not defined` is gone.

- Root cause: unescaped backticks in a prompt rule inside the
  `config.js` template literal broke parsing, so `RL` never defined and
  Start failed. All literal backticks in prompt text are now escaped.
- Versions re-synced across bridge/plugin/extension.

## [2.1.15] - 2026-09-21

Marker leak + stale read + harness. Every write/exec tool strips leaked
transport markers so a file never holds a leading `#`; `get_script_content`
returns bytes/rev to detect staleness; the compiler harness no longer
appends `return true` (which turned `return {...}` into `Expected eof`)
and is only used for real `require()` snippets; Client-targeted
execute_luau in the queue path warns `LocalPlayer is nil`; bridge
queue/next carries bridge_version for mismatch warnings; file writes
guard 100k and multi-edit in Play is `play_gated`.

## [2.1.14] - 2026-09-21

Error honesty + track-to-Animation + single-flight queue.

- **No more require_failed spam**: only the module loader may use that
  prefix; plain Luau errors (e.g. LocalPlayer nil, LoadAnimation misuse)
  surface verbatim. Harness failures split into `compiler_error` vs
  `require_failed`, both with code heads.
- **Animation chain fixed**: `create_animation_track` returns
  `runtimeSnippet`; `play_animation` accepts hash, rbxassetid, or
  KeyframeSequence path (auto-registers via KeyframeSequenceProvider) and
  never passes a KeyframeSequence to LoadAnimation. Play returns
  `playable:false` + snippet for a real Script.
- **No 2-claim stall**: plugin single-flight (`__RL_BUSY`) + bridge
  `queue_take` backstop; every execution reports exactly once;
  `set_script_content` over 100k fails fast with a chunk hint; timeouts
  name in_flight tools.

## [2.1.13] - 2026-09-21

Yield + Play honesty + require context.

- **Yield-transparent execution**: `runBudgeted` no longer busy-resumes a
  coroutine, so `task.wait()` snippets work (`0.2s` false
  `Cannot call task.wait on a thread that is already 'waiting'` is gone).
  `poll()` already runs in `task.spawn`, so yields propagate normally; the
  instruction hook budgets the current thread only where supported.
- **Play render honesty**: the plugin runs in the Edit DataModel only.
  `play_animation` in Edit returns `rendered:false`; in Play it returns
  `playable:false` with the stop-Play-then-verify steps instead of a bare
  success the user cannot see. `execute_luau` with a non-Edit datamodel
  notes the Edit-only queue path. Prompts updated to match.
- **Require context**: the ModuleScript harness is parented before
  `require()`, always destroyed, and `Requested module ...` wrappers are
  unwrapped to `require_failed: <inner> [code: ...]`; `run_function`
  misses keep sibling hints.

## [2.1.12] - 2026-09-21

Execution hardening: every code tool works on real Studio Luau again.

- **Nil-call fix**: `debug.sethook` does not exist in Roblox Luau, so 2.1.11
  threw `attempt to call a nil value` on all `sandboxRun` tools
  (`execute_luau`, `run_in_sandbox`, `refactor_code`, `compile_visual_graph`,
  `generate_asset`, `generate_level`, `import_asset`, generic fallback).
  The plugin now feature-detects (`HAS_SETHOOK`/`HAS_SETFENV`) and falls back
  to a plain resume loop; the hook budget still applies where supported.
- **No more hangs**: yield-less `while true` loops are rejected fast as
  validation errors in the plugin (`riskyLoop`), bridge preflight, and
  `mcp-server validateLuau`, instead of wedging the poll task.
- **Honest errors**: hung claims while the plugin still polls now return
  `stuck-execution` (call `plugin_status`, do not resend) instead of false
  `plugin_offline` reinstall steps; dead pollers still say `plugin_offline`.
- **Keyframe reads by path**: `get_animation_info` accepts `path`
  (e.g. `Workspace/RoLinkAnimations/HelloWave`) and returns indexed
  keyframes, so duplicate `Keyframe` names no longer force raw Lua dumps.
- **`simulate_ticks` capped** at 10s to stay under queue timeouts.

## [2.1.11] - 2026-09-20

Bounded execution: synchronous Luau runs on a coroutine under an instruction
step-hook (~10M instructions). Infinite loops die in seconds with
"budget exceeded" instead of wedging the poll task forever; yields resume
normally. Prompt rule: snippets must terminate, frame animation belongs to
create_animation_track + play_animation.

## [2.1.10] - 2026-09-20

Dot-path resolution: `findByPath` walks dot-separated paths
(`game.Workspace.Rig`) after slash paths and before legacy exact-name scan,
so both spellings resolve and dotted names (`My.Part`) still work. Every
path-taking tool is fixed at once; misses still list real siblings.

## [2.1.9] - 2026-09-20

One name, one owner; no starvation; no ghost replay.

- **Single ownership**: colliding names (Studio-native vs ours) list exactly
  one entry whose params match the backend that will execute it (ours while
  the plugin polls, Studio's otherwise). List and execute agree by
  construction; a test pins the rule.
- **Timeout-cancel**: timed-out waits retire the command, so ghosts never
  replay and fresh calls stop starving behind dead ones.
- **Unfiltered plugin polls**: project-scoped starvation (pending, never
  claimed, zero errors) is impossible now.
- **`plugin_status` verdict**: healthy / executing / routing-stall /
  stuck-execution / no-plugin / plugin-stale / no-queue, plus per-project
  pending. The prompt follows the verdict instead of theorizing.

## [2.1.8] - 2026-09-20

No dead ends: every search spelling now executes natively.

- **Native search tools**: `script_search`/`script_grep` do real full-text
  search across Script sources (`path:line` hits); `search_game_tree` does
  real name/class/attribute search. Previously they aliased to path-taking
  tools whose args they don't carry, so every call died with bare "not found".
  `search_scripts` maps to the native search. Registry stays 113; the three
  ride the queue + advertisement as extras.
- **Unknown-name guard covers the extras** (no repeat of the exclusion bug).
- **Timeout text carries its own diagnosis**: pending count + oldest claim
  age, so model and user see the jam without a follow-up call.

## [2.1.7] - 2026-09-20

Stuck-execution visibility: polls flowing with zero answers now names the
cause instead of burning timeouts. `plugin_status` reports `in_flight` +
`oldest_claim_age_s`; the plugin warns in Studio Output when one execution
passes 30s (probable infinite loop); the prompt forbids resending hung code
and says plainly a hung loop needs a Studio restart.

## [2.1.6] - 2026-09-20

No silent staleness: a polling plugin with no `?pv=` version is now called
out immediately (ACTION banner: reinstall + full Studio restart), the popup
flags version mismatch with the update step, and `plugin_status` reports a
`stale` bit. Pre-2.1.5 plugins can no longer fail cryptically.

## [2.1.5] - 2026-09-20

Plugin-not-answering, end to end.

- **Sandbox parity**: datatype globals the model uses (`Vector3`, `CFrame`,
  `Color3`, `UDim2`, `BrickColor`, `TweenInfo`, `utf8`, `bit32`, ...) added;
  sandbox errors quote the offending code head.
- **Version handshake**: polls carry `?pv=`; bridge logs VERSION MISMATCH
  when plugin and bridge came from different zips.
- **`plugin_status` instant tool** (bridge built-in, registry stays 113):
  queue/plugin/version/pending state in milliseconds; prompt preflight rule
  sends the model there first instead of hammering timeouts.
- **Two not-answering messages**: never-polled (install steps) vs stale poll
  (Studio closed?). Popup shows plugin state.
- **Installer**: warns loudly if Studio is running (old plugin stays in
  memory until full quit), cleans stray copies.

## [2.1.4] - 2026-09-20

Speed + character fixes; no failure class may spin past seconds anymore.

- **Queue hygiene**: claim expiry 60s -> 25s, settled commands swept after
  5 min, queue waits capped at 60s.
- **Circuit breaker**: 2 consecutive queue timeouts fail fast with
  `plugin_offline` until a fresh plugin poll arrives.
- **Fast unknown names**: garbage spellings get an instant
  `validation_error` with did-you-mean suggestions (stdlib difflib) instead
  of any network wait; extension refetches once on an empty catalog rather
  than firing blind.
- **Character discovery**: `play_animation` misses name real rigs with
  Humanoids; hint trigger is case-insensitive; Edit-mode playback reports
  `rendered: false` honestly instead of bare success.

## [2.1.3] - 2026-09-20

Execution correctness for the queue path.

- **Code payload**: code-carrying tools (`execute_luau`, `run_in_sandbox`,
  `refactor_code`) now send the code itself as the queue command (Node's
  convention, which the plugin executes) instead of the tool name.
- **Path resolution**: the plugin walks slash paths segment by segment
  (`Workspace/ProofCube` works); "not found" errors now list up to 8 sibling
  instances so the model self-corrects.
- **Single-copy guard**: the installer removes stray duplicate plugin files
  that would fight over queue claims.
- Alias added: `run_sandbox_tests` -> `run_in_sandbox`.

## [2.1.2] - 2026-09-20

HUD removal: the in-Studio hologram overlay is gone. Its per-execution chips
stacked without cleanup, and its unguarded claim hook could abort a poll so
claimed commands were never reported (bridge timeouts). The bridge terminal is
now the display: per-call lines plus plugin-reported execution time.
`studio-plugin/RoLink.lua` keeps the toolbar toggle button, dispatcher,
polling, and result reporting; Studio Output still logs each execution.

## [2.1.1] - 2026-09-20

Listing fix: `list_commands` (and the boot chip + periodic reminder) scoped the
default `roblox` view to `server === "roblox"` only, hiding the 111 padded
`server: "local"` catalog tools — the model saw 27 of 139. The default scope
now includes both; explicit `{"server": "<id>"}` filtering is unchanged.
No bridge changes; extension only.

## [2.1.0] - 2026-09-20

Third-party MCP path: all 113 registry tools now execute, not just list.

- **Embedded Studio queue** (`bridge.py`, stdlib only, `:3001`, API-compatible
  with `mcp-server`): the Studio plugin polls `/queue/next` and posts
  `/queue/result`; the bridge enqueues registry calls and waits. No Node needed.
- **Plugin packaging**: `studio-plugin/RoLink.lua` + `install-plugin.bat`,
  README step 2b (incl. the one-line `HttpEnabled` command-bar step).
- **Smart routing**: Studio-native spellings alias to registry names for the
  queue route only; the StudioMCP path always keeps the original spelling, so
  `list_commands` and friends can never break. Plugin absent = instant
  `plugin_offline` guidance (no burnt timeouts); port busy = loud warning.
- **Proof**: `tests/test_queue.py` (9: HTTP shapes, simulated-plugin
  round-trip, alias + offline paths) and `tests/test_tool_completeness.py`
  (5: every tool in registry.ts, RoLink.lua, prompts, samples/fixtures).

## [2.0.0] - 2026-09-20

Reboot on the free-edition codebase: the 1.5.5 foundation plus the full 113-tool
catalog (`mcp-server/`, `shared/`, `studio-plugin/`, `generated/`). The bridge
routes local tools offline (`get_time`, `validate_command`, `batch_queue`, ...),
pads `list_tools` to all 113 with param guidance, and pre-flights Luau before
sending it to Studio. The system prompt carries the grouped 113-tool catalog.
Every legacy free-edition identifier is now `RoLink` / `RL_*`
(`RL_BRIDGE_PORT`, markers `⟦RL-SYS⟧`); old env vars still work as fallbacks.

## [1.5.5] - 2026-09-10

### Fixed
- **DeepSeek: the agent starts again on DeepSeek's new unified model.**
  DeepSeek merged Instant, Expert and Vision into a single model and removed
  the model picker from the chat box. RoLink waited for one of those tabs
  to be selected before starting, so "Start Roblox agent" stopped with
  "DeepSeek mode not ready". A chat box with no model picker is now recognised
  as the unified model: RoLink switches Search off as before, leaves
  DeepThink on, and starts.
- **DeepSeek: screenshots work on every chat.** Images used to need the Vision
  tab, which no longer exists, so `screen_capture` was refused. The unified
  model reads images, and RoLink now sends them - one capture or several
  in a row. Older conversations still marked Instant or Expert stay text-only.

## [1.5.4] - 2026-09-06

### Fixed
- **ChatGPT: the RoLink bar is back where it belongs, above the composer.**
  ChatGPT redesigned its input box and renamed the layout slots it is built
  from: the full-width row across the top used to be called `header` and is now
  called `eyebrow`. RoLink still asked for `header`, a name that no longer
  exists, so the browser invented a place for the bar instead - it landed in a
  stray strip at the bottom right of the composer, and the text field itself was
  squeezed to zero width in the process. The bar now claims the correct row, and
  it also reads the layout live rather than trusting a fixed name, so the next
  time ChatGPT renames its slots the bar will follow instead of breaking.

### Changed
- **ChatGPT: replies are read straight from the page again.** The same redesign
  replaced the code-block editor that used to render each line separately and
  cut long lines off around 2000 characters - the cause of the truncated
  commands fixed in 1.5.1. Code blocks are now plain text with real line breaks,
  and a 400-line block reads back whole. The workaround stays in place for
  anyone still on the old interface.

## [1.5.3] - 2026-08-22

### Changed
- **Kimi moved to kimi.ai.** Kimi's old address, `kimi.com`, now asks for a
  Chinese phone number to sign in, which locked most people out. Kimi runs on
  `kimi.ai` from now on - the extension only activates there. The page itself is
  unchanged, so nothing about using Kimi with RoLink is different: open
  https://www.kimi.ai, the bar appears above the input box as before. If you had
  Kimi tabs open on the old address, reopen them on the new one.
- **DeepSeek: the Instant model is now allowed to run the agent.** Starting a
  session forced the Expert tab and, worse, the readiness gate only ever accepted
  Expert or Vision - so picking Instant left "Start Roblox agent" spinning
  forever with no explanation. Instant is now respected like Vision: pick it
  before starting and the session runs on it. It is much faster than Expert, at
  the cost of the reasoning pass. Images stay disabled on Instant exactly as they
  are on Expert - the Vision tab is still the only one that can see screenshots,
  so `screen_capture` is not offered to the model on the other two.

### Fixed
- **DeepSeek: a reply written in DeepSeek's own tool-call markup no longer kills
  the turn.** DeepSeek sometimes answers with its internal DSML invoke tags
  instead of a RoLink command. That format carries none of the markers
  RoLink looks for, so nothing recognised it as a command attempt: the tool
  never ran, the raw tags were left on screen, and the agent silently stopped
  with the user waiting on a dead turn. It is now detected, the markup is hidden
  behind a tool chip like any other command, and DeepSeek is told the format is
  unreadable so it rewrites the call properly. The chip shows the usual spinner
  while the model is still writing, then settles red as "wrong format".
- **ChatGPT: the RoLink bar no longer collides with the composer's rounded
  corners.** The composer card is rounded by 28px and the bar sits flush against
  its top edge, so the Discord button's corner fell outside the rounded shape and
  was sliced off by the card. Both ends of the bar are inset to clear the curve.

## [1.5.2] - 2026-08-14

### Added
- **ChatGPT: the operating instructions are now re-stated periodically.** ChatGPT
  summarises its own context mid-session, and the part it drops first is the
  *mechanism* - that an extension reads its replies and really runs them. It
  would then answer "I can't invoke those commands in this session" while the
  extension sat there, ready. The full instructions are now re-sent
  automatically, riding along on a tool result so they cost no extra message and
  stay hidden from you (they appear as a "Reminder" chip). A tool result is
  never shortened to make room: if the pair would not fit, the reminder simply
  waits for the next one. ChatGPT only - no other provider needs it.
- **ChatGPT: an image you send is now treated as reference material.** Unless you
  explicitly ask for a picture, ChatGPT used to answer a screenshot or a mockup
  by *generating a new image* instead of doing the work it was meant to
  illustrate - and its image tool cannot reach your place anyway.

### Fixed
- **ChatGPT: you can chat normally again without starting an agent.** On a blank
  ChatGPT tab the extension refused to let a message send until you clicked
  "Start Roblox agent". Every other provider only suggests it; ChatGPT was the
  odd one out.
- **A finished command is no longer stranded as "not run".** After a long reply
  (seen on Qwen writing for 400s and more) the loop could give up while the model
  was still going; eight seconds later the completed command was written off for
  good. That window is now three minutes, so the command actually runs.
- **A clear message when RoLink is updated while a tab is open.** Chrome
  updates extensions underneath open tabs, which leaves the page running a
  version that no longer exists. RoLink reported this as "the bridge stopped
  on your PC - run start.bat", sending you to fix something that was never
  broken. It now says plainly that the page needs reloading, and offers a Reload
  button - your bridge and Studio are untouched.
- **The AI no longer claims your bridge is offline without checking.** After one
  momentary outage it would keep repeating "Roblox is offline" from memory, even
  once everything was back. It must now actually run a command before saying so.

## [1.5.1] - 2026-08-13

### Added
- **ChatGPT support (chatgpt.com).** RoLink now runs on ChatGPT as an
  eighth provider. Image input is deliberately disabled there: ChatGPT's free
  tier caps files/images on a separate quota from messages, so vision would
  work only part of the day. Reasoning mode ("Analyser") and the model picker
  are left entirely to you.

### Fixed
- **Meta AI: fixed large commands failing with "bad JSON".** Meta renders a
  ```json block as an interactive viewer whose default *Tree* view does not
  merely decorate the JSON - it **abridges** it: a large array or object is
  replaced by a summary placeholder. A 19103-character `multi_edit` was present
  in the page as 223 characters ending in `"edits":[1 item]`, so RoLink sent
  the parser a truncated object and the command came back as a parse error every
  time. This is also why the tool chip's token counter climbed while the reply
  streamed and then **collapsed to about 44 tokens** the moment the block
  finished rendering - the counter was faithfully reporting what could be read.
  Command blocks are now switched to the viewer's *Raw* tab, which holds the
  verbatim source; the 19103-character payload is read whole.
- **Clearer diagnosis when Roblox refuses to parse Luau.** "Failed to parse
  command code" is Studio's generic parse rejection, but RoLink always
  answered it with "your code block was empty or the marker was wrong". When a
  full code string *had* been sent, that advice pointed the model at a problem
  that did not exist, so it re-sent the same payload and failed again. The hint
  now only mentions the `###LUA###` markers when the code really was empty, and
  otherwise reports how many characters were sent and names the real causes -
  invalid syntax, or code too large/complex for the parser. (Measured live: a
  `return 1+1+1+…` chain ran at 1006 characters and was rejected at 2006.)
- **ChatGPT: fixed most tool calls failing outright.** ChatGPT renders code
  blocks with CodeMirror, which puts one element per line and **no newline
  characters at all** in the page. Reading a reply the usual way therefore
  returned the whole script glued onto a single line, so a perfectly valid
  command came back as "Failed to parse command code / your code block was
  empty", and the calls that did run reported every Luau error on line 1.
  Replies are now read with the line structure preserved.
- **ChatGPT: fixed long commands being executed truncated.** Beyond roughly
  2000-4000 characters, CodeMirror only renders *part* of a long line and the
  rendered text then stays frozen while the model keeps writing - the tool
  chip's token counter would climb, drop back to about 500 tokens, freeze
  there, and the command would run cut off. Measured live: a 21273-character
  command of which the page exposed 4049. RoLink now reads the editor's
  real document instead of the rendered page, through a new MAIN-world tap
  (`providers/chatgpt-cm.js`), the same approach already used for Qwen's
  Monaco editor. A 5.3k-token `multi_edit` now applies whole.
- **ChatGPT: fixed the raw command staying visible.** When the model writes a
  command without wrapping it in a code fence, ChatGPT splits it into dozens of
  sibling paragraphs (68 of them for a 208-line script) and only the first one
  carried the marker, so the rest of the script stayed on screen. The whole
  marker-to-marker range is now hidden, including while it streams.
- **Fixed the agent dying silently when the model called a tool the
  function-calling way.** A reply like
  `{"toolName": "get_studio_state", "studio_id": "…"}` names a real tool but
  uses the wrong key, so nothing recognised it as a command: the turn was
  finalised as a plain-text answer and the loop simply ended, leaving the agent
  looking frozen (seen on ChatGPT in a long session). RoLink now spots a
  known tool named under `toolName` / `tool` / `name` / `function` / `action`
  and asks the model to rewrite it with the proper envelope, exactly as it
  already did for a missing `###LUA###` opener or bare parameters. Prose that
  merely mentions a tool name is not affected - the check requires a tool that
  is really in the catalogue.
- **Fixed the "Agent is working…" cover hanging past the composer on the first
  send.** Injecting the system prompt grows the composer, the page gains a
  scrollbar and the content column narrows, so the composer slides sideways -
  and a site that animates that move updates its layout after the cover has
  already been placed, leaving it a frame behind (28px past the card's right
  edge on ChatGPT). The cover is now clamped to the composer card, so a stale
  measurement can never be seen. Only the first send was affected, because the
  composer stops moving once it is docked at the bottom.

## [1.5.0] - 2026-07-30

### Fixed
- **Backgrounding the AI tab no longer strands a pending command as a grey
  "not run".** `waitForResponse` now parks entirely while the tab is hidden and
  shifts every internal deadline (inactivity timeout, warm-up, text-stability,
  etc.) forward by the parked duration, instead of letting them keep ticking
  off-screen. `waitVisible` switched from polling to listening for
  `visibilitychange` - Chrome clamps chained background timers to one tick per
  minute after 5 minutes hidden, which used to delay the resume by up to a
  minute. The bar now shows a **Paused** state while parked, and a genuinely
  empty reply from the site now shows a banner instead of ending the loop
  silently.
- **Gemini: fixed the page freezing (nothing clickable) on a large tool
  result.** Gemini's composer inserts text line by line, synchronously, on the
  main thread - a 2599-line `http_get` result froze the page for about a
  minute. Outgoing text is now capped (120k chars / 1200 lines, head and tail
  kept) and the insert yields to the browser every 120 lines.
- **Gemini: fixed the system prompt occasionally never leaving the composer on
  Start.** The wedged-stop-button detector latches for 2 seconds from the
  first time it sees a stop button, so the single recovery attempt at boot -
  the very first sighting - was refused by its own guard. It now retries
  across that window and retypes as a last resort.
- **Kimi: fixed the model picker opening and closing in a loop.** Kimi's K3
  update removed the model (K2.6) the default-model routine used to select,
  so it kept hunting for a row that no longer exists. It now only acts when
  the current model is **K3 Swarm** (matched by name, any UI language) and
  gives up after a few tries instead of looping. The native-agent warning
  guard was equally broken by the same update and now reads the model label
  at its new location.
- **Degraded mode (Roblox Studio closed, running on an addon server only)
  starts much faster.** The tool catalogue request blocks until timeout when
  Roblox is down, and the boot sequence called it three times in a row. Added
  a 30s cache on the catalogue and cut the request timeout from 25s to 10s.

## [1.4.9] - 2026-07-24

### Added
- **Popup: new Settings button.** Opens the same Switch AI / support panel
  as the in-page bar, without needing an already-started conversation. The
  footer text no longer singles out chat.deepseek.com - it now points to
  "a supported AI" since seven providers are supported.
- **Bridge: auto-recovers its own port on relaunch.** Relaunching `start.bat`
  while a previous Bridge was still holding port 17613 (window closed with
  the X, a crash, a double launch) used to crash with a cryptic, sometimes
  localized `OSError [WinError 10048]`. The Bridge now detects and kills a
  leftover Bridge process it can positively identify (by command line, never
  by process name alone) before binding, and falls through to a clear,
  actionable message - with the exact `netstat`/`taskkill` commands and the
  `RL_BRIDGE_PORT` override - if the port is held by something else.

### Fixed
- **The agent could parse/execute commands while its AI tab was backgrounded
  or the window minimized.** Background tabs throttle rendering and timers,
  which made DOM reads unreliable and could send duplicate feedback or run a
  tool blind (observed live: GLM kept running `execute_luau` while minimized).
  The agent loop, the tool-dispatch step, and the auto-resume watchdog now
  all gate on `document.visibilityState` and park - with no time limit -
  until the AI tab is the foreground tab again, then resume exactly where
  they left off. Working with Roblox Studio focused while the AI tab stays
  the active tab in its own window is unaffected; this only pauses execution
  while that tab is truly backgrounded or its window minimized.

## [1.4.8] - 2026-07-22

### Added
- **macOS and Linux support for the Bridge.** A new self-contained
  `MacOS_Start.command` launcher (double-click in Finder - no Terminal
  knowledge needed) finds Python 3.9+, installs `websockets` if missing,
  frees a previous Bridge still holding the port, and runs `bridge.py`,
  mirroring what `start.bat` already does on Windows. `launch_studio_mcp.py`
  now also locates Roblox Studio's MCP binary inside the macOS app bundle
  (`RobloxStudio.app/Contents/MacOS/StudioMCP`), with a `RL_STUDIO_MCP_PATH`
  override for non-standard installs.
- **DeepSeek: outgoing messages are now truncated to fit its input limit.**
  DeepSeek's composer silently refuses to send past 163840 characters
  (validated live), which could wedge the agent in the input box after a
  large tool result (a big `http_get` / `get_page_text` / Luau dump). Long
  results are now truncated to a safe margin below that limit, keeping both
  the start and the end of the content, the same approach already used for
  Qwen and Arena.

## [1.4.7] - 2026-07-21

### Fixed
- **Qwen: a tool could show a green "done" check while it never ran and returned
  no result** (seen rarely with repeated `multi_edit` / `execute_luau` calls, with
  no Stop or regenerate involved). Qwen virtualizes its message list, so the
  off-DOM "already executed" record was keyed on the positional turn index, and
  two turns that shared the same 60-character command prefix could collide on the
  same index. That false positive made the auto-resume watchdog skip the fresh
  command (so it never ran, no result was injected) while the chip was still
  painted a green check. The dedupe now keys on Qwen's stable per-turn id
  (`chat-response-message-<uuid>`, exposed as `itemKey`) instead of the index, so
  the collision cannot happen.
- **Qwen: the RoLink bar covered the "Expand more models" submenu.** That
  fly-out is a separate body-portalled `.ant-dropdown` at a low z-index, not the
  main model dropdown, so the bar drew on top of it. Raised just that dropdown
  above the bar (scoped so other Ant menus and tooltips are untouched).

### Added
- **Per-model image support on Qwen.** Qwen offers both multimodal and text-only
  models, switchable mid-conversation, and image input only works on the
  multimodal ones. `screen_capture` and image input are now enabled only on a
  vision-capable model (Qwen3.7-Plus, Qwen3.6-Plus, Qwen3.6-27B, Qwen3.8-Max-Preview)
  and correctly withheld on a text-only one (Qwen3.7-Max, Qwen3.6-Max-Preview),
  read from the selected model and updated when you switch models.
- **Image support on DeepSeek's Vision model.** DeepSeek forces its Expert model
  for the agent, but if you choose the Vision tab that choice is now respected and
  `screen_capture` plus image input are enabled for it. Selecting Vision is
  detected reliably, including after switching conversations. Image attachment was
  also fixed: it used to stage the same image multiple times and never send,
  because the upload went through a paste that only made a local preview and never
  uploaded the file. It now uses DeepSeek's real file upload and sends once the
  upload completes.

## [1.4.6] - 2026-07-19

### Fixed
- **Kimi's login and "priority queue" popups were covered by the RoLink
  bar**: both render as full-screen fixed masks (`.login-modal-mask` and
  `.modal-mask`) rather than a standard `[role="dialog"]`, so the generic
  overlay probe used by other providers never caught them. The anchored bar
  (a full-width fixed element hugging the composer) and the "unstable"
  warning pill sat on top of the mask and could intercept clicks meant for
  its buttons (e.g. "Continue with Google"). Added a Kimi-specific
  `overlayBlocking()` that detects both mask classes by real visibility; the
  core already hides the whole bar while it reports true, and restores it the
  instant the mask clears.

### Added
- **Kimi now defaults fresh chats to K2.6**: Kimi lands new chats on K3,
  which is flagged unstable here and easy to miss switching away from. A
  brand new or emptied chat now picks K2.6 automatically, once; a deliberate
  manual switch to K3 on that same chat is left alone.

## [1.4.5] - 2026-07-18

### Fixed
- **DeepSeek re-executed old tool commands when scrolling up in a long
  conversation**: DeepSeek virtualizes its message list, so scrolling up makes
  an OLD command turn the last *rendered* assistant turn - its injected result
  sits below the fold (unrendered), the in-memory "already executed" record is
  empty after a page reload, and the node change makes generation detection
  flicker true, refreshing the auto-resume watchdog's freshness clock. The
  watchdog then re-fired the historical tool. Three-layer fix (validated live):
  - The off-DOM executed/halted dedupe maps now key on a virtualization-stable
    per-turn id (`itemKey`, DeepSeek's `data-virtual-list-item-key`) instead of
    the positional assistant index, which collides across scroll windows.
  - The watchdog skips any command turn whose stable id is below the session's
    high-water mark (`A.maxTurnId`) - a scrolled-back old turn can never resume,
    even right after a reload (`resume.skipOld` in the diag ring).
  - The watchdog also skips a command turn whose injected result is rendered
    right below it (settled history), a provider-generic guard.
- **Gemini stranded a tool result in the composer ("Message could not be
  sent")**: after a generation ends, Gemini's action button can stay WEDGED on
  the stop icon instead of reverting to the send arrow. The loop's generation
  *detection* already tolerates this (WEDGE_MS), so the tool ran, but the *send*
  waited for an `arrow_upward` button that never appeared - four retries failed
  and the injected result sat unsent in the composer. `typeAndSend` now resets a
  frozen stop button (clicking it, guarded by the same not-actually-generating
  check) so the send button reappears, then sends (validated live). The native
  stop-click hook now ignores non-trusted (programmatic) clicks, so this
  un-wedge click is never mistaken for the user halting the agent - otherwise
  the next legitimate command was wrongly marked "stopped".

## [1.4.4] - 2026-07-16

### Fixed
- **Qwen fired tool commands mid-stream ("Bad JSON" while Qwen was still
  writing)**: Qwen's frontend update (fe 0.2.73) now emits `status:"finished"`
  in its SSE stream ~12s before the stream actually closes. The network tap
  treated that as the turn's end, so a still-incomplete command (e.g. an
  unclosed `###LUA###` block) was extracted and sent, and the loop's premature
  "unclosed" feedback was injected while the model kept writing. Fixed by no
  longer treating `status:"finished"` as done, and by having generation
  detection check the DOM stop button first (validated live: it now tracks the
  real stream end closely, unlike its old ~6s lag).

### Changed
- **Removed the "⚠ unstable" badge on Qwen's Auto/Think modes**: those modes
  used to make Qwen claim a tool "does not exist" without even trying it. The
  extension never force-switches Qwen's mode, so Auto (Qwen's own default) is
  left untouched.

## [1.4.3] - 2026-07-15

Adds a seventh AI provider (Meta AI) and fixes a Qwen tool-turn regression, plus
further Studio-port recovery hardening and a friendlier system prompt.

### Added
- **Meta AI (www.meta.ai) as a provider**: full RoLink support on Meta AI -
  new `providers/meta.js`, manifest content script + host permissions, and the
  provider switcher entry. Handles Meta's React DOM: reasoning ("Réflexion")
  chain-of-thought is excluded from the read text, the interactive JSON viewer
  and collapsible code blocks are masked so a streamed command never flashes, and
  the composer card is fully covered while typing. Meta AI accepts very large
  prompts, so no Qwen-style send cap is needed.

### Fixed
- **Qwen tool result took ~30s to inject on every tool turn**: Qwen dropped the
  assistant turn's own `id`, so `lastAssistantId()` returned null and the core
  fell back to the virtualized flat count, waiting the full ~30s NO_TURN_GRACE
  each turn. It now reads the stable `chat-response-message-<uuid>` descendant
  (with the old id kept as a fallback).
- **Qwen refused oversized messages**: a large tool result past Qwen's 131072
  character composer cap silently wedged the loop in the input box. Outgoing text
  is now truncated to a safe margin, keeping the head and tail and marking the gap
  so the model does not re-run the command.

### Changed
- **Friendlier, less restrictive system prompt**: the "do not use native tools"
  wording is reframed as a technical note (the site's own sandbox cannot reach the
  user's Studio) rather than a hard prohibition, with an explicit "you can act
  directly in the user's project" section. Reduces provider refusals.
- **Studio-port recovery hardening**: PID-based reclaim of leftover `StudioMCP`
  zombies and clearer, de-duplicated action banners on top of the 1.4.2 port
  hijack recovery.

## [1.4.2] - 2026-07-13

Follow-up robustness fixes for the Studio-connection failures the 1.4.1 work
did not cover: a rare "0 tools that survives every restart" deadlock, and a
third-party app silently hijacking Studio's MCP port.

### Fixed
- **A third-party app (e.g. ropilot) hijacking Studio's MCP port**: whichever
  program binds Studio's MCP port (13469) FIRST wins it, and if that is not
  Studio, `StudioMCP.exe` connects to the wrong host - the handshake succeeds
  but no tools ever appear. A PC reboot never helps because the offending app
  restarts with Windows and can grab the port before Studio again. The existing
  one-shot port check at boot could miss it. The bridge now detects the hijack
  from an unmistakable, timing-independent signal - `StudioMCP.exe` reporting it
  cannot parse the host's messages on that port - then kills the offending
  process (by port owner, with a fallback that kills the known squatter by
  name), restarts the proxy, and tells the user which app to uninstall or remove
  from Windows startup so it stops coming back. It never stays silent: if it
  cannot identify or kill the squatter it prints how to find it by hand.
- **`_port_owner` was IPv4-only**: the internal port-owner probe ran
  `netstat -p TCP`, so a squatter listening on IPv6 loopback was invisible to
  it; it now scans TCP and TCPv6.
- **A missing custom-MCP command (e.g. `uvx` not installed) looked like an
  endless silent restart loop**: when a configured server's command could not
  be found on PATH, the process never started, so there was no exit code and no
  stderr, and the crash-loop banner printed "the server printed no error output
  before dying". The bridge now catches the launch failure and names the real
  cause ("command not found: 'uvx' ...") both on the first attempt and in the
  crash-loop banner, while auto-restart keeps retrying in case the dependency
  is installed later.

### Changed
- After killing a port squatter, the "toggle Studio's MCP server OFF/ON"
  instruction now prints IMMEDIATELY (right after the kill) instead of only
  after the ~48s server-launch grace loop - so the user acts within seconds
  instead of staring at a seemingly-idle terminal for a minute. Toggling early
  also lets the grace loop pick up the tools and go green right away.
- **0 tools that no restart could fix**: if a `StudioMCP.exe` from a crashed
  session kept listening on Studio's MCP port (13469), reopening Studio made
  its MCP plugin do its one-shot registration against that *zombie* process.
  Because a Studio window was now running, both existing cleanups skipped it
  (the orphan-killer only acts when no Studio runs; the port check treats any
  Roblox-path owner as legitimate), so our fresh proxy could never own the
  port - 0 tools forever, unfixable by restarting Studio or the bridge in any
  order. The bridge now identifies the port owner by process ID: a
  `StudioMCP.exe` holding the port that this bridge did not launch (outside our
  own process tree) is a leftover by definition, so it is killed and the proxy
  restarted - at boot and again in the live watcher if the catalogue stays
  empty with Studio open. It then tells the user the one action that finishes
  recovery: open Assistant Settings > MCP Servers so Studio re-registers. If
  the process tree can't be read, nothing is killed (a healthy connection is
  never put at risk).
- The extension now tells non-technical users to "Run start.bat" instead of
  "Run python bridge.py" / "Run the RoLink bridge" in the offline panel,
  popup, and startup banner, matching the one-click launcher the README ships.

## [1.4.1] - 2026-07-11

Robustness release focused on the Roblox Studio connection lifecycle. Every
fix below was reproduced and validated live against a real Studio + Blender
setup, including the Roblox-side bugs reported on the devforum (StudioMCP
stale-pipe disconnects, MCP toggle turning off after a Studio update).

### Fixed
- **Phantom "Studio connected" state**: leftover `StudioMCP.exe` processes
  from a previous session or a Studio crash kept answering the bridge as if a
  Studio were attached, so the terminal and the extension showed green with
  Studio fully closed. The bridge now kills orphaned `StudioMCP.exe` at boot
  (only when no real Studio window exists, so a live connection can never be
  hit), and the boot banner re-confirms a positive probe before announcing a
  connection.
- **Status dot stuck green with Studio closed**: when StudioMCP advertised an
  empty tool catalogue (Studio closed at launch), the connectivity probe
  returned "unknown" instead of "disconnected", and the extension's
  don't-degrade-on-unknown rule kept the dot green forever. An alive Roblox
  proxy with an empty catalogue is now an authoritative "not connected".
- **Studio opened after the bridge was never detected** (yellow until a full
  bridge restart): two combined causes. (1) Nothing ever re-asked for the
  tool catalogue once the launch-time retry window expired - the watcher now
  re-polls `tools/list` while the catalogue is empty, so a late-attaching
  Studio is picked up within seconds. (2) Studio's MCP plugin registers with
  the MCP channel exactly ONCE (late in Studio's boot, or when the Assistant
  Settings > MCP Servers panel is opened/toggled) and never retries; the
  bridge's own recovery restarts could kill the MCP listener at that exact
  moment, permanently orphaning the plugin. The bridge no longer restarts the
  Roblox proxy while a Studio window is running, and both the terminal and
  the extension now say the one thing that actually fixes an orphaned
  plugin: open Assistant Settings > MCP Servers in Studio (validated three
  times live; a proxy-side restart provably cannot repair it).
- **Watcher crash silently disabling all Studio monitoring**: an unbound
  variable in the place-churn detector could kill the background watcher
  right after a reconnect, silently stopping every status update until the
  next bridge restart. Fixed, and both watchers are now supervised: a crash
  is logged in red and the watcher restarts itself in 5 seconds.
- Boot/connection messages no longer blame the merged multi-server tool count
  on Roblox ("49 tools loaded but NO Roblox Studio connected" when 22 of
  those were Blender's): every Roblox-specific message now uses the
  Roblox-only count.

### Added
- **Fast startup with addon servers**: MCP servers now launch in parallel and
  the extension-facing socket opens immediately, so a slow or absent Roblox
  Studio no longer delays Blender (or any addon) by up to a minute. The
  Roblox diagnostic continues in the background and the bridge pushes status
  updates to already-connected extensions as servers come up - previously an
  extension that connected early could keep a stale "addon offline" snapshot
  forever (greyed Start button instead of the orange degraded start).
- **Self-healing for Roblox's own disconnect bugs**: sustained loss of the
  Studio connection (stale named-pipe state, periodic silent disconnects)
  now auto-restarts the Roblox proxy - but only when no Studio window is
  running, where it is safe and effective.
- **Studio-update detection**: when a disconnect coincides with a new Studio
  version folder appearing, the terminal says Studio likely turned its MCP
  toggle off after updating (a known Roblox bug) and points at the exact
  setting, instead of retrying a recovery that cannot work.
- Extension messages distinguish "Roblox Studio is not running" from "Studio
  is running but not connected" (new `studio_proc` status field), each with
  its own corrective step.
- Terminal spinner during slow startup phases (server launch, Studio
  attach), so the console never looks frozen; only one spinner animates at a
  time.
- start.bat hardening: refuses to run from an unextracted ZIP, handles
  missing winget, rescans install folders after a winget install (PATH not
  refreshed), prints the Python version and the bridge's exit code on
  screen, and logs the Windows build - so a single screenshot of the
  terminal carries enough context for support.

## [1.4.0] - 2026-07-08

### Added
- Multi-MCP addon servers (experimental): a new "MCP servers" section in the
  panel menu lets you add or remove additional MCP servers (Blender,
  Sketchfab, or any local MCP command) alongside the always-primary Roblox
  Studio connection. The bridge rewrites `config.json` and restarts itself to
  load a change; Roblox stays protected from edits/removal and its status dot
  is scoped to Roblox alone so an addon going down never misrepresents the
  primary connection. New `list_mcp_servers` command and a `server` param on
  `list_commands` let the model discover and use addon tool sets on demand.
  When Roblox is down but an addon server is alive, the panel now offers a
  degraded start instead of refusing to start at all.
- Vision support (screen_capture / other tool-returned images) enabled for
  Arena, Gemini, GLM, Kimi and Qwen, each with a real "upload finished" signal
  before sending instead of trusting the first local preview, fixing several
  silent-attachment-drop and duplicate-attachment-on-retry bugs. A tool from
  any connected server that returns an image now gets the camera chip and is
  remembered for future calls, even for a custom MCP server whose name gives
  no hint it returns images.
- Parser: a JSON command cut off by the model's own output limit, missing
  only its trailing closing brackets, is now auto-completed and executed
  instead of failing with a parse error and forcing a full retry turn.
  Strictly refuses to salvage anything where real content (not just closers)
  was cut off.
- Per-reason parse-error feedback (cut off, bad JSON, missing ###LUA###
  opener, wrong envelope) instead of one generic "bad JSON" message, so the
  model fixes the actual problem instead of guessing.

### Fixed
- DeepSeek: a command's chip could show green "done" while DeepSeek was still
  streaming the reply, on back-to-back calls to the same tool. Caused by
  DeepSeek's list virtualization defeating the turn-count identity guard;
  fixed with a stable per-turn id.
- GLM: new "scroll to bottom" buttons were mistaken for the Stop button and
  permanently latched generation state to "busy." Raw command JSON could leak
  into the visible reply when nested inside a paragraph. An image filename
  could corrupt result-chip detection.
- Kimi: added detection of Kimi's own native "Agent" mode, which conflicts
  with RoLink's command protocol; Start is disabled with a warning until
  it's turned off. Fixed the hidden file-upload input not existing until the
  "+" menu is opened, raw command text leaking when nested/oversized, and
  normal model prose containing "try again" being misread as a site error.
- Qwen: same "try again" false-busy fix as Kimi. A/B "carousel" comparison
  turns (where the composer disappears mid-carousel) now auto-resolve to
  Response 1 once both candidates finish, instead of stalling or misreading a
  candidate as a truncated command.
- Arena: send is now confirmed until the composer actually clears instead of
  trusting a single click, preventing stranded messages/attachments; the chip
  now anchors below the reply text instead of floating above it.
- A command turn abandoned mid-stream (reload, or superseded by a
  regenerate) no longer shows a false green checkmark; it now shows a
  neutral "not run" state instead.
- A tool's own in-body error (e.g. "Output of '...': Error executing code...")
  now settles the chip red instead of green, even when the tool didn't use
  RoLink's own ERROR wrapper.
- Regenerating a stopped command no longer briefly re-shows the old call's
  chip before the new one streams in.

### Changed
- The version number next to the RoLink name in the panel is now small,
  plain text instead of a bordered green badge.
- System prompt updated to cover multiple MCP servers: the model must call
  `list_mcp_servers` before assuming something outside Roblox is unsupported,
  and the tool list is no longer inlined in the prompt (fetched on demand via
  `list_commands`).

## [1.3.9] - 2026-07-04

### Fixed
- Bridge: kill the full process tree on restart instead of just the wrapper
  process, which used to leave orphaned StudioMCP.exe instances behind that
  fought the next launch and caused seemingly random "Studio looks connected
  but nothing responds" failures.
- Bridge: a dead MCP server is now auto-restarted by a background watchdog
  instead of waiting for the next tool call to notice.
- Bridge: a tool call that hits one of Studio's own brief connection blips now
  retries once instead of surfacing a spurious "Studio not connected" error.
- Extension: the status bar no longer shows a falsely healthy "N tools" label
  when the agent is active but Studio, the place, or the bridge itself isn't
  actually usable, it now names the real blocker (open a place / enable the
  MCP server / bridge offline).
- Cross-provider: DeepSeek, Gemini, Kimi, GLM and Qwen composer menus, model
  pickers and tooltips (including GLM's search hover card and Kimi's model
  popover) no longer render clipped or hidden behind RoLink's own
  bar/pill/cover.
- Cross-provider: a thinking model quoting command JSON in its own reasoning
  area no longer makes the tool chip flap between done/run/done (Gemini, Kimi,
  GLM and Qwen).
- The "Agent is working" composer cover now blocks clicks into the composer
  underneath it instead of letting them through, and can no longer balloon
  past the composer's visible band or drag itself off position when a site
  recreates its editor node mid-session (seen on Kimi).
- A command chip could briefly flash or restart its spinner when revisiting a
  past turn; it now settles to done correctly instead.
- DeepSeek: the raw system-prompt turn no longer flashes for a frame before
  being hidden.
- Gemini: "New chat" no longer gets stuck on "Agent active" from a reused
  previous conversation URL.
- Kimi: reasoning is read separately from the actual reply, so a command
  drafted while the model is still "thinking" is no longer detected or
  executed; input can no longer be typed mid-run after the editor node is
  recreated.
- Arena: unsupported-mode gate now also covers Web Search and Generate Image,
  and chip alignment is fixed when a command turn renders as an A/B
  model-comparison carousel.
- Bridge: a long-running tool call no longer starves the connection's ping
  handling and trips the half-open-socket watchdog.

### Changed
- Bridge and installer logs moved to `logs/bridge_debug.log` and
  `logs/start.log`; the console now only shows what a user actually needs to
  read, full detail still lands in the log files.
- `start.bat` now detects and explains a double launch instead of silently
  replacing the previous instance, and warns clearly if port 17613 stays held
  after trying to free it.
- Removed remaining em dashes from user-visible strings.
- Removed remaining em dashes from user-visible strings.

## [1.3.3] - 2026-06-24

### Fixed
- Bridge no longer depends on Roblox's `mcp.bat`, which hard-coded a single
  Studio version path and broke (0 tools / "Bridge or Studio offline") once
  Studio auto-updated and that version folder was removed. A new
  `launch_studio_mcp.py` finds the newest installed `StudioMCP.exe` and launches
  it directly.
- `bridge.py` now runs a `.py` MCP command with the same Python interpreter as
  the bridge, so it works on installs where only the `py` launcher exists.

## [1.0.0] - 2026-06-09

### Added
- Initial public release of RoLink Free
- Browser extension for Chrome and Edge (DeepSeek chat integration)
- Local Python bridge (`bridge.py` + `start.bat`) for Roblox Studio communication
- Built-in MCP server support (no plugin required - activate directly in Roblox Studio)
- Read and edit Luau scripts directly from DeepSeek chat
- Run Luau code in real time inside Roblox Studio
- Inspect game tree and instances
- Generate meshes, materials, and models
- Browse and insert assets from the Creator Store
- Control play-testing from chat
- Panel status indicator (green / yellow / grey)
- Auto kill port 17613 on start to avoid conflicts
- Ko-fi support link with Robux tip passes in the extension panel
- Setup tutorial video on YouTube

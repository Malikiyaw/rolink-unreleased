# RoLink 2.17.0 — AI → Roblox Studio

**Turn ChatGPT, DeepSeek, Gemini, Kimi, GLM, Qwen, Arena, Arena Agent, Meta AI, Claude, HF Chat, or Dola into a Roblox Studio agent.** Browser extension + local bridge + MCP. Download through GitHub, no build needed.

> 🌐 Free alternative for building Roblox games with AI.

Thirteen providers: **DeepSeek** (recommended), **ChatGPT**, **Gemini**, **Kimi** (`kimi.ai`), **GLM** (`chat.z.ai`), **Qwen** (`chat.qwen.ai`), **Arena** (`arena.ai`, Direct mode), **Arena Agent** (`arena.ai/agent`, supervised, work in progress — not fully working yet), **LMArena Agent** (`lmarena.ai/agent`, supervised, work in progress), **Meta AI**, **Claude** (`claude.ai`, supported), **HF Chat** (`huggingface.co/chat`, fresh support, login required), **Dola** (`dola.com`, work in progress — not usable yet, text-only). Pi (`pi.ai`) is unsupported — its abuse filters escalate to account bans; do not use RoLink there. Images off on ChatGPT free tier (separate quota); Gemini/Kimi may drop tools in long sessions; Arena chat keep **Direct** mode (Battle / Side-by-Side unsupported); Agent Mode runs supervised — it reads settled output, pauses at human prompts, and never votes for you.

## New in 2.17.0

See [CHANGELOG.md](CHANGELOG.md): **the Agent provider could type the prompt but not press Send.** 2.16.0 fixed empty-chat detection, so Start finally ran — and stopped at the last step with *"Arena Agent send control not found (send: no send candidates)"* while `editor=true` and `turns=1u/0a` proved the bootstrap had landed. `no send candidates` is emitted only when NONE of the four selectors matched **anywhere in the document**: they were English-only (`aria-label*="Send"`), and `arena.js` — driving the *same site* in Direct mode, where send works — uses `/send message|envoyer/i` instead. A localized `aria-label="Envoyer"` was invisible to one provider and obvious to the other. `button[type="submit"]` matched nothing because `/agent` has no `<form>`, so the one structural selector was dead by design. Now: the label regex is shared with `arena.js` and matched against aria-label, title **and** data-tooltip; the composer scope walks up to six ancestors instead of guessing two; a **plain `Enter`** is tried before the synthetic `Cmd+Enter` (ProseMirror submits on bare Enter and ignores the chord); and a failure reports a *census* — `N buttons scanned, M send-named, composer scope 6 up/2 btn, near: hidden:Envoyer` — plus a `agent.send.dump` of the composer neighbourhood. New `R7-no-send-control` names the real gate. The stop-button guard was deliberately **not** loosened: clicking Stop mid-generation is worse than a failed Start, so near-misses are logged instead of guessed.

## New in 2.16.0

See [CHANGELOG.md](CHANGELOG.md): **a blank Agent chat read as "No agent here"** — the bug immediately behind 2.15.0's provider fix. `chatIsEmpty()` was `allItems().length === 0`, and `allItems()` filtered onboarding chrome by a **marketing-copy regex**. Arena had since rewritten its suggestion cards ("Suggest improvements to my repo", "Help me organize my Drive files", "Find this week's important emails", "Connect more apps"), none of which the old pattern knew — so four cards counted as four *conversation turns*, the page looked like a chat RoLink hadn't started, and the bar fell through to orphan-adoption, which reported `R2-no-signature` because a suggestion card contains no tool call. **Clicking New Chat could not help**: Arena re-renders the same card grid on every empty chat, so the condition being escaped was recreated by the act of escaping it. Detection is now **structural** — a message role, an `<article>`, our injected chip, or real prose makes a turn; a card grid with no message role is chrome whatever it says — and the single boolean became a tri-state: `empty` / `chat` / `unreadable`. `generic.js` now honours a provider's `chatIsEmpty` override, a seam that simply did not exist before. A populated chat still reads as populated (asserted), because making *that* mistake would be worse: it would offer Start on a conversation in progress. The `R2` refusal now prints its census (`turns=4 (0u/4a) state=empty`), so phantom turns are obvious from a screenshot.

## New in 2.15.0

See [CHANGELOG.md](CHANGELOG.md): **agent mode was running the wrong provider, and had been all along.** Arena is a single-page app with two content-script entries — `arena.ai/*` → `providers/arena.js` (plain chat) and `arena.ai/agent*` → `providers/agent.js`. Chrome evaluates manifest `matches` **once, when the document loads**; an SPA never reloads, so clicking into `/agent` left the plain-chat provider resident and `agent.js` was never injected. The proof was on screen: on `arena.ai/agent` the bar said *"Switch the mode dropdown to Direct… for supervised Agent Mode, open arena.ai/agent instead"* — telling you to leave Agent Mode for the page you were on. Every agent-mode fix so far went into a file that was not running, which is why "still not working" kept surviving. Now: the plain-chat provider detects the Agent route and says the truthful thing with a one-click reload; `core/main.js` wraps `pushState`/`replaceState` and observes `popstate`, reloading **once per route** and **never mid-session**; a new `core/spa-route-guard.js` covers LMArena, where arriving from plain chat injected *nothing* and no bar appeared at all. The brand tooltip now names the running provider and pathname, so a screenshot answers what three rounds of bug reports could not.

## New in 2.14.0

See [CHANGELOG.md](CHANGELOG.md): **agent mode was reading commands and then throwing them away** — a month of "the command didn't go through to Studio." On `arena.ai/agent` and `lmarena.ai/agent` the command JSON is routinely rendered inside a *collapsed* container ("show steps", "view code", a folded tool-call card). A collapsed element has no client rects, and the code-anchored fallback that exists precisely for agent traces skipped anything it could not see: `if (!isShown(b)) continue`. The text was fully present in the DOM the entire time; it was discarded on layout, before the parser ever ran, with nothing in the UI distinguishing "found a command and dropped it" from "the model sent nothing." Blocks are now admitted when their text is really present, and command blocks that still yield no turn are counted so a future miss is visible in diagnostics. **`execute_luau` never returned a value** — `pcall` prepends a status, so a `(ok, value)` result arrived as `(true, true, value)` and the caller read the two booleans, reporting `returned:true` for `return "hello"`, `return 42`, tables *and* `nil`. `warn()` is now captured into `output` alongside `print()`. **`create_animation_from_description` failed on every R15 rig** — every curated preset is authored in R6 part names (`Torso`, `Right Arm`) and an R15 rig has none of them, so `NO_TRACKS: preset 'surrender' joints are not on the target rig` was guaranteed regardless of the description; presets now resolve R6→R15 and scoring is rig-aware. **`MOTION_TRACK_NOT_FOUND` demanded part names while `analyze_animatable_model` printed joint names** — both lookups now accept a joint name as an alias for its `Part1` and the error prints the joint→part map. **`PivotTo` landed the pivot, not the feet**, so a requested `y=3` put the HumanoidRootPart at `6.0`; the offset is measured and subtracted. **`create_cutscene` rejected valid `{x,y,z}`** spellings (and silently turned an array into `(0,0,0)`); it now accepts object, array, string, `Vector3` and `CFrame`. A new gate stops the recurring *definition-before-use* class — this bug has now shipped three times. **Plugin reinstall required.**

## New in 2.13.0

See [CHANGELOG.md](CHANGELOG.md): **every animation tool was broken again, by one line.** The plugin assigns its joint helpers onto a `Motion` table at ~line 832, then ~500 lines later rebuilt that table with a bare `Motion = { ... }` — which *replaces* the value, discarding `JOINT_CLASSES`, `IsJoint`, `JointsOf`, `JointFor` and `PoseChain`. Every call site then died with `attempt to call a nil value`: `create_animation_track` at its `Motion.PoseChain` line, `create_motion_animation` at its `Motion.IsJoint` line. It now mutates the table instead of replacing it. The guard test that was supposed to catch this only did `assertIn("Motion.PoseChain(", src)` — the text was present, so it passed; a new test pins the *ordering* (no member assigned above a rebuild, and every referenced `Motion.x` actually defined). Also fixed in this release: **`execute_luau` silently dropped its result field** when a snippet returned nothing (`jsonSafe` returned Lua `nil`, and a nil value in a table is an *absent key*, so `returned` and `hasReturn` vanished from the JSON entirely — it now travels as an explicit `[no return value]` sentinel); `inspect_instance` resolved to `get_instances`, handing callers a **children list while its prompt promised properties** (now resolves to `get_all_properties`); oversized envelopes were **cut mid-line with no marker** (now cut on a line boundary and flagged `textTruncated` with a note that the tool itself completed); and the preflight **mass-create estimate fired on any script that both looped and created instances**, so a 2-part styling script was flagged "~400 estimated instances" (the `Instance.new` must now actually sit inside a loop body). **Plugin reinstall required.**

## New in 2.12.0

See [CHANGELOG.md](CHANGELOG.md): **every animation RoLink has ever built was silently inert.** A `Pose` is matched to a joint by **part** names — `Pose.Name` must equal the joint's `Part1.Name`, nested under a `Pose` named `Part0.Name`. Roblox's Animator **ignores joint names entirely**. `create_animation_track` wrote flat `Pose`s named after joints (`"RightShoulder"`), so clips loaded, played at full weight for their full duration, and delivered zero rotation — which looks exactly like a broken rig. It now resolves the joint, walks `Part0` up to the root, and emits the nested tree the engine expects; joint names keep working as aliases. Verified in Studio: the same rig swept an arm from 0 to **-43.5°** once the tree was correct. Also fixed: `create_motion_animation` built an empty parent map (Motor6D-only walk) on `AnimationConstraint` rigs, the timeline editor treated every `AnimationConstraint` as `static`, and `MOTION_TRACK_NOT_FOUND` pointed at a tool that reports those rigs as un-animatable. **Plugin reinstall required.** `create_animation_track` now needs `characterPath` (or a single Humanoid rig in the workspace) because a pose is a part channel and it must know the rig.

## New in 2.11.5

See [CHANGELOG.md](CHANGELOG.md): **the probe from 2.11.4 was itself wrong, and it hid the answer.** It called `rig:FindFirstChild("RightShoulder")` — a *non-recursive* lookup — so it reported "rig has no child named RightShoulder" on a rig where joints live under the parts. It now walks the whole rig, prints every joint it finds with its class, and compares each `Pose` name against them, so a name mismatch is reported as a name mismatch instead of a vague "no child" failure. Two more real bugs turned up in the same output: `loop:false` was silently ignored (`KeyframeSequence.Loop` defaults to **true**, and the code only ever set it to `true`), and the repo's own block guard **false-failed on six of seven legitimate Luau if-expressions** — including the brand-new probe file. All three fixed, with drift-proven regression tests.

## New in 2.11.4

See [CHANGELOG.md](CHANGELOG.md): **`play_animation` told you to "press Play to see it move" — that advice was wrong.** Entering Play builds a fresh Play DataModel with new `Animator` instances, so a track loaded in Edit does not carry over and the rig stays still. A silent rig after Play therefore proved nothing about the animation, which sent a working fix hunting for a second bug. The note now says playback cannot be verified that way and points at `docs/probes/ProbePlay.server.lua` — a runtime probe that registers the sequence *inside* the Play DataModel and prints the joint's rotation over time, so the answer is a number instead of an impression. A test pins the honest wording.

## New in 2.11.3

See [CHANGELOG.md](CHANGELOG.md): **`create_animation_track` was completely broken** — every call failed with `attempt to call a nil value` at line 877, *after* it had already built the animation. The helper it called, `rlEasingList`, was declared 4,173 lines further down the file, so at call time the name was a missing global. `create_motion_animation` had the identical bug, plus two more helpers used before their declarations. All four are fixed, and the syntax guard now detects a helper called above its own declaration. **Plugin reinstall required.**

## New in 2.11.2

See [CHANGELOG.md](CHANGELOG.md): **2.11.1 shipped a plugin that Studio could not load either** — a second, unrelated cause. `rlSeamScore` was a `local function`, and the plugin then did `rlSeamScore.bridgeThreshold = 50`. In Lua a bare `local function` is a function *value*, so indexing it raises `attempt to index function with 'bridgeThreshold'` — at chunk scope, so the whole plugin chunk aborted and nothing loaded. It is now a table literal (`rlSeamScore.score/threshold/tip`). No parser can see this class of bug, so `scripts/check_luau_syntax.py` gained a semantic check for it. **Plugin reinstall required.**

## New in 2.11.1

See [CHANGELOG.md](CHANGELOG.md): **2.11.0 shipped a plugin that Studio could not load.** Three syntax errors were in `studio-plugin/RoLink.lua` — a misplaced parenthesis in a type annotation (line 660, the error Studio reported as `Expected ')' (to close '(' at column 78), got '->'`), a type annotation on a field assignment, and a table literal with no closing `}`. Any one of them stops the plugin from loading, so there was no toolbar and every tool reported `plugin_offline`. All three are fixed, and a new `scripts/check_luau_syntax.py` gate parses the plugin for these shapes so it cannot ship again. **Plugin reinstall required.**

## New in 2.11.0

See [CHANGELOG.md](CHANGELOG.md): Sprint 3 build engine — `import_distinctus_build` imports a community building kit (preflight → atomic apply → **read back and verify** → record), `revise_import` adjusts a placed kit by delta instead of re-importing, and `get_model_graph` reports the recorded builds and their revision history. Catalog 151 → 154 tools. Plugin reinstall required.

## New in 2.10.0

See [CHANGELOG.md](CHANGELOG.md): the broad-destroy confirmation gate had been silently failing open and now works; `run_task` atomic mode can no longer certify a rollback that never happened; 15 more fabricated receipts removed (`run_tests` no longer claims `testsPassed:true` for work it never ran); the TypeScript mirror brought to parity with Python. **Breaking:** tools that used to return fake success now return honest errors. Plugin reinstall required.

## New in 2.9.0

See [CHANGELOG.md](CHANGELOG.md): new `run_task` orchestrator (dependency-ordered task graphs with per-step verify and evidence; atomic mode snapshots + rolls back), catalog 150 → 151 tools. Plugin reinstall required.

## New in 2.8.0

See [CHANGELOG.md](CHANGELOG.md): Claude.ai is now a supported provider (generic-factory provider hardened with artifact-panel exclusion, stop-glyph detection, compact two-step bootstrap, and refusal de-escalation), plus a supervised LMArena Agent mode (`lmarena.ai/agent`) cloned from the Arena pattern. Legacy free-edition identifiers are fully renamed to RoLink. Plugin reinstall required.

## New in 2.6.0

See [CHANGELOG.md](CHANGELOG.md): complete prompt/argument coverage for all 147 tools (the 7 motion tools previously reached the model with no parameter guidance), a repaired Blender MCP test suite, and the motion + Blender work.

## New in 2.5.0

See [CHANGELOG.md](CHANGELOG.md): real Roblox motion-animation/effect controllers, model-animation tools 125–140, an opt-in Blender MCP integration under `blender/*`, the in-Studio timeline editor, and hardened provider startup.

## New in 2.4.0

See [CHANGELOG.md](CHANGELOG.md): execution-truth envelopes on every tool, `execute_luau` preflight + atomic batches, tools 120–124, Studio truth + project memory, HF Chat and Dola providers, proof-gated session start, account-restriction handling, and hardened Dola/HF reads.

## How it works

```
AI chat (in your browser)
  -> RoLink Extension -> Bridge (your PC, ws://127.0.0.1:17613) -> Roblox Studio
```

The extension runs inside the chat page. When you type a request, it sends commands to the Bridge running on your PC, which drives Roblox Studio through the built-in MCP server (`StudioMCP`, port `13469`). Extra MCP servers (Blender, Sketchfab, ...) can be attached alongside via `config.json`. `mcp-server/` (Node) is the advanced power layer: queue API, prompts, and tooling around the same catalog.

## Setup (everything, in order)

### 1. Download the zip and install the extension

Download the latest zip from the **Releases** page and extract it. The zip contains both the **Bridge** and the **extension folder**.

To load the extension:

- Go to `edge://extensions` (Edge) or `chrome://extensions` (Chrome)
- Enable **Developer mode** (top right toggle)
- Click **Load unpacked**
- Select the `rolink-extension` folder from the extracted zip
- After any update: press the extension's **reload icon** on `chrome://extensions`, then refresh your AI tabs (a page refresh alone does not load new files)

### 2. Start Roblox Studio and enable MCP

Open Studio and load a Place, then enable MCP (first time only):

- Click **Assistant AI** in the top bar
- Click **...** (top right of the Assistant panel)
- Click **Manage MCP Servers**
- Click **Enable Studio as MCP Server**

### 2b. Install the RoLink Studio plugin (unlocks all 160 tools)

Roblox's built-in MCP only speaks ~27 commands. The rest of the catalog runs
through our own plugin:

- **Windows:** double-click `install-plugin.bat` inside the extracted folder.
- **macOS:** copy `studio-plugin/RoLink.lua` to `~/Documents/Roblox/Plugins/` (create the folder if missing).
- In Studio, open your place, press **View > Command Bar**, and run:
  `game:GetService("HttpService").HttpEnabled = true` (once per place — lets the plugin reach the bridge).
- **Quit Studio completely first** — it caches plugins at startup, so installing while open changes nothing until a full restart. A **RoLink** toolbar button appears; the bridge prints `plugin polling` when it connects. Without this step, registry tools report a clear `plugin_offline` error instead of running.
- After every RoLink update, reinstall the plugin the same way (quit Studio → run installer → reopen).
- **Plugin not showing up, or red `user_RoLink.lua` errors in Output?** Two causes: (1) a stale copy — quit Studio fully (check Task Manager for `RobloxStudioBeta.exe`), delete every `*RoLink*.lua` in `%LOCALAPPDATA%\Roblox\Plugins`, run `install-plugin.bat` again (it refuses while Studio runs, purges duplicates, and byte-verifies with `INSTALL OK`); (2) a compile error in the file itself. Two guards cover this now, because the first one alone did not: `scripts/check_luau_blocks.py` balances blocks and caps physical lines at 900 chars (Studio's parser loses block tracking past ~1KB and misreports the error on a later branch), but it is blind to type annotations and braces — which is how 2.11.0 shipped a plugin that could not load. `scripts/check_luau_syntax.py` now checks those shapes and reports `file:line:column` the way Studio does. So if Studio still shows something like `Expected ')' (to close '(' at column 78), got '->'`, the installed copy is older than this release; relaunching will not help, only a reinstall will. Proof it worked: Output shows `RoLink 2.12.0 loaded [repo copy]` — no tag, no toolbar means the old file is still installed. Each Team Create collaborator installs locally; plugin errors are per-machine.

### 3. Run the Bridge

- **Windows:** double-click `start.bat` **inside the extracted folder for this version** (an old folder runs the old bridge — check the banner version below).
- **macOS:** double-click `MacOS_Start.command` inside the extracted folder. The first time, macOS shows a security warning — click **Done**, then **System Settings > Privacy & Security > Open Anyway** (once).

A small window opens — the Bridge is running.

### 4. Start a session

Open a new chat on https://chat.deepseek.com (recommended), https://chatgpt.com, https://gemini.google.com, https://www.kimi.ai, https://chat.z.ai, https://chat.qwen.ai, https://arena.ai, https://arena.ai/agent, https://lmarena.ai/agent, https://www.meta.ai, https://claude.ai, https://huggingface.co/chat, or https://dola.com. The RoLink bar appears above the input box. Click **Start session** and type what you want to build. The model should call `list_commands` first for the full live reference.

## Version check (all four must match)

| Where | What to look for |
| --- | --- |
| Bridge terminal banner | `BRIDGE START v2.12.0` (proves which folder you launched) |
| Bridge `plugin vX` line | Must equal the bridge version — a mismatch means Studio loaded a stale plugin; redo step 2b with Studio fully quit |
| Extension bar/popup | `v2.12.0` next to the RoLink name |
| Studio Output on launch | `RoLink 2.12.0 loaded` |

If any one differs, that component came from a different install — reinstall it from this release.

## What the AI can do

- Read and edit scripts, run Luau directly in Studio
- Inspect the game tree, create/move/clone instances, apply materials
- Build terrain, UI, particles, lighting, animations (keyframe tracks — easing names need their suffix: `quadIn`, not bare `quad`; max 1024 poses per track)
- Generate assets, levels, quests, sounds; browse the Creator Store. `search_asset` uses Roblox's live v2 Creator Store API in the bridge (no Studio call required), exposes script/price metadata, and `import_asset` inserts the real returned ID after stripping executable sources.
- Control play-testing, debug with breakpoints and watches
- Scan Output errors, inspect UI rects, map the viewport schematically
- Verify gameplay with scenario playtests, migrate systems atomically
- **Remember your project across sessions** (structured project memory: architecture, services, bugs, decisions)
- **Animate any model (beta)**: model-animation tools (analyze, keyframes, markers, preview, validate, retime/blend/fix, attack/idle/walk scaffolds) plus the in-Studio timeline editor (RoLink toolbar → Anim, beta)
- **Create and manage Roblox motion**: `create_motion_animation` builds a native Motor6D pose hierarchy and Play-time controller; `create_motion_effect` creates real tween/shake/FOV/pulse controllers with inspect/remove lifecycle tools. Easing (`quad/cubic/sine` families plus `bezierOut` overshoot and `springOut` settle, per-pose overrides, arc lift) plus `preview` velocity/loop-seam metrics and `validate`/`fix` audits turn sparse blocks into smooth motion. Studio plugins cannot prove rendered pixels, so results report verified paths/data and use Play for the visual check.

## Security: the bridge is local-only and origin-checked

The Bridge listens on `127.0.0.1`, which means every web page in your browser can
also reach that port. RoLink therefore treats the browser as untrusted:

- **Origin guard (always on).** A connection is accepted only from one of the
  supported provider origins (the sites listed above) or from a browser
  extension. Page JavaScript cannot forge or suppress the `Origin` header, so a
  random site you visit cannot drive your Studio session. Clients that send no
  `Origin` at all — the Studio plugin, `curl`, the test suite — are allowed,
  because they are not browsers.
- **No CORS on the queue port.** A web page cannot read any response, so even a
  blind request cannot be used to exfiltrate your project.
- **New MCP servers need consent.** Adding a server writes a command that the
  Bridge later launches, so the Bridge requires an explicit confirmation from
  the Settings page and refuses commands containing shell metacharacters.

The Bridge prints its posture at startup:

```
browser-origin guard: ON (19 provider origins + extensions; non-browser clients allowed)
bridge token: off (set ROLINK_REQUIRE_TOKEN=1 to require one)
```

**Optional token.** For defence in depth, start the Bridge with
`ROLINK_REQUIRE_TOKEN=1` (e.g. `set ROLINK_REQUIRE_TOKEN=1` before `start.bat`).
It then writes a token to `memory/bridge-token.txt`; paste that into
**⚙ Settings → Bridge token**. Both sides must match or the Bridge refuses the
connection. You do not need this to be safe — the origin guard is what closes
the browser hole — but it protects against other local processes on a shared
machine.

If you see `REJECTED websocket from origin ...` in the Bridge terminal, a page
that is not on the supported list tried to connect. That is the guard working.

## Panel status

| Dot | Meaning |
| --- | --- |
| Green | Bridge + Studio ready (a place is open) |
| Yellow | Bridge OK, but Studio isn't usable yet — open Roblox Studio, load a place, or enable its MCP server |
| Grey | Bridge offline — run start.bat (Windows) or MacOS_Start.command (macOS) |

## Requirements

- Windows or macOS
- Roblox Studio (MCP support built-in)
- Microsoft Edge or Chrome
- Python 3.9+ (auto-installed on Windows; install from python.org on macOS)
- Node 18+ only if you run `mcp-server/` directly (optional)

## Multi-MCP servers

`config.json` declares every MCP server (default: `roblox`). Add more from the bar `⋯ → MCP servers` (`Name, e.g. Blender` + `Start command, e.g. npx -y @some/mcp` + **Add server**) or the extension's **⚙ Settings → MCP servers** page; the Bridge restarts itself to reload custom entries. The `roblox` entry is the primary server and can't be removed.

### Blender (optional, separate namespace)

RoLink includes an opt-in **Blender (MCP for Blender)** preset. It adds only the reviewed stdio server configuration; it does not install Blender, modify a `.blend`, or start the addon automatically. Install [uv](https://docs.astral.sh/uv/getting-started/installation/) first, then:

1. Run `uvx mcp-for-blender install-addon`, then in Blender go to **Edit → Preferences → Add-ons**, enable **Interface: MCP for Blender**.
2. In Blender's 3D viewport press `N`, open the **MCP for Blender** tab, and click **Start MCP Server** (`127.0.0.1:9876`). Or add any server manually from the bar `⋯ → MCP servers` / **⚙ Settings**: Name `Blender`, Start command `uvx --python 3.11 mcp-for-blender`, **Add server** — same RoLink pattern, separate from Roblox tools.
3. In RoLink open **⚙ Settings** (bar button, popup, or `⋯ → Extension settings`) and click **Add** on the Blender preset — or it is already there from step 2.
4. Ask RoLink to `list_mcp_servers`, then use `list_commands` with `server: "blender"` (e.g. `blender/get_scene_info`, `blender/execute_blender_code`).

Blender tools are always advertised as `blender/<upstream-tool>` (for example `blender/get_scene_info` and `blender/get_viewport_screenshot`) and route only to the Blender MCP client. Roblox remains independent; a Blender failure never changes the Roblox session.

## License

GPL-3.0-or-later. See `LICENSE`.

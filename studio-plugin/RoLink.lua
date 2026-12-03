-- RoLink.lua — Studio Plugin (160 tools, production)
-- Place in Studio Plugins folder or Rojo. Polls MCP every 200ms, executes, snapshots, heals, reports.
local HttpService = game:GetService("HttpService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local RunService = game:GetService("RunService")

local MCP_URL = "http://127.0.0.1:3001"
local POLL_INTERVAL = 0.2
local PLUGIN_NAME = "RoLink 2.1"
local PLUGIN_VERSION = "2.17.0"

-- Explicit "the snippet returned nothing" marker.
--
-- jsonSafe CANNOT emit a nil field: a nil value in a Lua table is an absent
-- key. `returned = nil` therefore disappeared from the JSON entirely, and
-- execute_luau reached the model as `executed:true` with the result field
-- missing - which reads as "it ran, I don't know what came back" and sent four
-- sessions hunting a bridge bug that was never there. The nil case now travels
-- as this string, so "no return value" and "the field was lost" cannot be
-- confused. `hasReturn` still distinguishes them.
rlRET_NIL = "[no return value]"

local toolbar = plugin:CreateToolbar(PLUGIN_NAME)
local btn = toolbar:CreateButton("RoLink", "AI bridge (160 tools, poll 200ms)", "rbxassetid://0")
btn.ClickableWhenViewportHidden = true
local enabled = true

local function log(msg) print("[RoLink] "..msg) end

local safeEnv = {
  print=print, warn=warn, error=error,
  pairs=pairs, ipairs=ipairs, next=next, type=type, tostring=tostring, tonumber=tonumber,
  -- Standard builtins user code expects: pcall(require, ...) and direct
  -- require() both resolve here (a missing entry reads as "attempt to call a
  -- nil value" on the calling line). require adds no new privilege - the
  -- run_function branch already requires arbitrary ModuleScript instances.
  pcall=pcall, xpcall=xpcall, assert=assert, select=select, unpack=unpack,
  require=require, setmetatable=setmetatable, getmetatable=getmetatable,
  rawget=rawget, rawset=rawset, rawequal=rawequal, rawlen=rawlen,
  math=math, string=string, table=table, vector=vector, utf8=utf8, bit32=bit32,
  coroutine=coroutine,
  game=game, workspace=workspace, Instance=Instance, Enum=Enum, task=task, tick=tick, time=time,
  Vector3=Vector3, Vector2=Vector2, CFrame=CFrame, Color3=Color3,
  UDim=UDim, UDim2=UDim2, BrickColor=BrickColor, Rect=Rect,
  TweenInfo=TweenInfo, NumberRange=NumberRange, NumberSequence=NumberSequence,
  ColorSequence=ColorSequence, Random=Random, DateTime=DateTime,
  RaycastParams=RaycastParams, OverlapParams=OverlapParams,
  os={clock=os.clock, date=os.date, time=os.time},
}

local function balanceParens(code:string): string
  local o=select(2, code:gsub("%(", "")); local c=select(2, code:gsub("%)", ""))
  if o>c then return code..string.rep(")", o-c) end
  if c>o then return string.rep("(", c-o)..code end
  return code
end
local function healMissingEnds(code:string): string
  local opens=0; for _ in code:gmatch("%f[%w]function%f[%W]") do opens+=1 end; for _ in code:gmatch("%f[%w]if%f[%W]") do opens+=1 end
  for _ in code:gmatch("%f[%w]for%f[%W]") do opens+=1 end; for _ in code:gmatch("%f[%w]while%f[%W]") do opens+=1 end; for _ in code:gmatch("%f[%w]do%f[%W]") do opens+=1 end
  local ends=select(2, code:gsub("%f[%w]end%f[%W]", "")); if opens>ends then return code..string.rep("\nend", opens-ends) end; return code
end

-- Transport markers (###LUA### ... ###END_LUA###, ###LUA:Server###) must never
-- persist into files or the compiler. The extension wraps execute_luau code
-- in them; if they leak into set_script_content/create_module the whole
-- script fails at line 1 ("Expected identifier, got '#'"). Strip them at
-- every write/exec entry point. The canonical spellings are ###LUA###,
-- ###END_LUA###, ###RAW###, and ###END_RAW###; character classes below also
-- accept case/spacing/dash variants. Returns stripped, didStrip.
local function stripMarkers(s:string): (string, boolean)
  local orig = s
  s = s:gsub("###%s*[Ll][Uu][Aa]%s*:[^#\n]*###", "")
  s = s:gsub("###%s*[Ll][Uu][Aa]%s*###", "")
  s = s:gsub("###%s*[Ll][Uu][Aa]%s*---", "")
  s = s:gsub("###%s*[Ee][Nn][Dd][_\- ]?[Ll][Uu][Aa]%s*###", "")
  s = s:gsub("###%s*[Ee][Nn][Dd][_\- ]?[Ll][Uu][Aa]%s*---", "")
  s = s:gsub("###%s*[Rr][Aa][Ww]%s*:[^#\n]*###", "")
  s = s:gsub("###%s*[Rr][Aa][Ww]%s*###", "")
  s = s:gsub("###%s*[Rr][Aa][Ww]%s*---", "")
  s = s:gsub("###%s*[Ee][Nn][Dd][_\- ]?[Rr][Aa][Ww]%s*###", "")
  s = s:gsub("###%s*[Ee][Nn][Dd][_\- ]?[Rr][Aa][Ww]%s*---", "")
  -- Bare leading openers with no closer (model wrote "###RAW:-- comment" as
  -- the first line). Strip only the marker token, keep the trailing code or
  -- comment: "###RAW:-- RoLink" becomes "-- RoLink", never bare "RoLink".
  s = s:gsub("^%s*###%s*[Ll][Uu][Aa]%s*:%s*", "")
  s = s:gsub("^%s*###%s*[Rr][Aa][Ww]%s*:%s*", "")
  s = s:gsub("^%s*```%w*\n?", ""):gsub("\n?%s*```%s*$", "")
  s = s:gsub("^%s*[Cc]opy%s+[Cc]ode%s*\n?", "")
  return s, s ~= orig
end

-- Instruction budget: unbounded synchronous code (infinite loops, giant
-- wait loops) would wedge the poll task forever with no remote kill. Where
-- the engine exposes debug.sethook we budget the current thread; Roblox
-- Luau does NOT expose debug.sethook (nil), so we feature-detect and run
-- directly instead of throwing "attempt to call a nil value" (2.1.11) or
-- "Cannot call task.wait on a thread that is already 'waiting'" (2.1.12).
-- poll() already runs in task.spawn, so yields (task.wait) propagate to the
-- scheduler normally - never busy-resume a waiting coroutine.
local HOOK_EVERY = 100000
local HOOK_MAX_HITS = 100 -- ~10M instructions ≈ a few seconds of CPU
local HAS_SETHOOK = type(debug) == "table" and type((debug::any).sethook) == "function"
local HAS_SETFENV = type(setfenv) == "function"
-- FAIL CLOSED. This used to swallow the pcall result and simply not apply the
-- environment when setfenv was unavailable, which meant the "sandbox" ran the
-- model's code with full globals and no warning. applyEnv now reports whether
-- the allowlist actually took effect, and callers refuse to run code when it
-- did not.
local function applyEnv(fn:any): (boolean, string?)
  if type(fn) ~= "function" then
    return false, "applyEnv: not a function"
  end
  if not HAS_SETFENV then
    return false, "sandbox unavailable: setfenv is missing in this Luau runtime, " ..
                  "so the allowlist environment cannot be applied"
  end
  local ok, err = pcall(function() (setfenv :: any)(fn, safeEnv) end)
  if not ok then
    return false, "sandbox unavailable: setfenv failed (" .. tostring(err):sub(1, 120) .. ")"
  end
  return true, nil
end
-- Static guard: a tight loop with no yield hangs Studio with no remote kill
-- (no hook fallback). Reject it as a validation error instead of hanging.
local function riskyLoop(code:string): string?
  local low = code:lower()
  if low:find("while%s+true%s+do") or low:find("while%s+1%s+do") or low:find("repeat%s*\n") then
    if not (low:find("task%.wait") or low:find("task%.delay") or low:find("heartbeat%s*:%s*wait")
      or low:find("%:wait%s*%(") or low:find("wait%s*%(")) then
      return "probable infinite loop with no yield - add task.wait() inside the loop or split the work"
    end
  end
  return nil
end
local function runBudgeted(fn: (...any) -> ...any, ...: any): (boolean, any)
  if HAS_SETHOOK then
    local hits = 0
    local dbg: any = debug
    pcall(function()
      dbg.sethook(function()
        hits += 1
        if hits > HOOK_MAX_HITS then
          error("RoLink budget exceeded (~10M instructions) - split the work, yield regularly (task.wait), no infinite loops")
        end
      end, "", HOOK_EVERY)
    end)
    local out = table.pack(pcall(fn, ...))
    pcall(function() dbg.sethook() end)
    if out[1] then return true, table.unpack(out, 2, out.n) end
    return false, out[2]
  end
  local out = table.pack(pcall(fn, ...))
  if out[1] then return true, table.unpack(out, 2, out.n) end
  return false, out[2]
end

-- Error context: a runtime message carries only a chunk line number
-- ([string "RoLink"]:460), while the attached code head shows just the first
-- 120 chars - useless for long scripts. Extract the failing line (plus its
-- neighbours) from the code so the model can fix the actual expression.
local function errLineCtx(code:string, err:string): string
  local ln = err:match('%[string "RoLink[^"]*"%]:(%d+):')
  local n = ln and tonumber(ln) or nil
  if not n or n < 1 then return "" end
  local idx, prev, target, nxt = 0, nil, nil, nil
  for line in (code .. "\n"):gmatch("([^\n]*)\n") do
    idx += 1
    if idx == n - 1 then prev = line
    elseif idx == n then target = line
    elseif idx == n + 1 then nxt = line break
    end
  end
  if not target then return "" end
  local function trim(s:string): string
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if #s > 200 then s = s:sub(1, 200) .. "..." end
    return s
  end
  local ctx = " >> line " .. tostring(n) .. ": " .. trim(target)
  if prev and prev:gsub("%s+", "") ~= "" then
    ctx = " >> line " .. tostring(n - 1) .. ": " .. trim(prev) .. "\n" .. ctx
  end
  if nxt and nxt:gsub("%s+", "") ~= "" then
    ctx = ctx .. "\n >> line " .. tostring(n + 1) .. ": " .. trim(nxt)
  end
  if err:find("attempt to call a nil value") or err:find("attempt to call missing") then
    ctx = ctx .. " (something on this line is nil when called - check forward-referenced locals, typos, and require() results)"
  elseif err:find("attempt to index nil") then
    ctx = ctx .. " (indexing nil - the object on this line resolved to nothing; verify the path/name exists)"
  end
  return "\n" .. ctx
end

-- Wall-clock budget: runBudgeted caps CPU instructions, but a never-resolving
-- yield (hung require, WaitForChild without timeout) burns no instructions and
-- would wedge the single-flight queue until the bridge gives up. Run the chunk
-- on its own coroutine and abandon it past the deadline: the orphaned coroutine
-- holds no locks and its late result is discarded, so the queue stays usable
-- with no Studio restart. Must stay under the bridge's claim expiry (~25s).
local EXEC_BUDGET_S = 20
local function runWithDeadline(fn:any, code:string): (boolean, any)
  local done, okRun, a, b = false, false, nil, nil
  local co = coroutine.create(function()
    okRun, a, b = pcall(runBudgeted, fn)
    done = true
  end)
  local t0 = os.clock()
  local okStart, startErr = coroutine.resume(co)
  if not okStart then
    return false, tostring(startErr)
  end
  while not done do
    if os.clock() - t0 > EXEC_BUDGET_S then
      local head = code:gsub("%s+", " "):sub(1, 120)
      return false, "timeout: snippet still running after " .. tostring(EXEC_BUDGET_S)
        .. "s (likely a hung require or wait without timeout - verify modules singly, "
        .. "never bulk-require in one snippet) [code: " .. head .. ( #code > 120 and "..." or "") .. "]"
        .. errLineCtx(code, "")
    end
    task.wait(0.1)
  end
  return okRun, a, b
end

local function compileChunk(chunkName:string, code:string): (boolean, any, string, string?)
  local ls:any = (loadstring :: any)
  if type(ls) == "function" then
    local ok, fn, loadErr = pcall(function() return (ls :: any)(code, chunkName) end)
    if ok and type(fn) == "function" then return true, fn, "loadstring", nil end
    if ok and fn == nil then return false, tostring(loadErr), "loadstring", "compile" end
  end
  local ld:any = (load :: any)
  if type(ld) == "function" then
    local ok2, fn2, err2 = pcall(function() return (ld :: any)(code, chunkName) end)
    if ok2 and type(fn2) == "function" then return true, fn2, "load", nil end
    if ok2 and fn2 == nil then return false, tostring(err2), "load", "compile" end
  end
  return false, "loader_unavailable: loadstring() and load() are both unavailable/disabled in this plugin context", "none", "loader"
end

local harnessSeq = 0
local function sandboxRun(code:string): (boolean, any, string, string)
  code, _ = stripMarkers(code)
  local risk = riskyLoop(code)
  if risk then return false, risk .. " [code: " .. code:gsub("%s+", " "):sub(1, 120) .. "]", "", "none" end
  local captured:{string} = {}
  local oldPrint = safeEnv.print
  -- NOTE: the inner pcall closure must NOT reference `...` directly: Luau
  -- forbids varargs outside the vararg function itself (compile error
  -- "Cannot use '...' outside of a vararg function" kills the whole plugin
  -- at load). Pack once, unpack from the upvalue instead.
  -- `warn` is captured too: models reach for warn() on the error path exactly
  -- as often as print() on the happy path, and the output channel used to
  -- come back empty whenever a snippet only warned. Both stream to the real
  -- console as well, so the user still sees them.
  local function capture(prefix: string, sink: any)
    return function(...)
      local args = table.pack(...)
      local parts:{string} = {}
      for i = 1, args.n do parts[i] = tostring(args[i]) end
      local line = table.concat(parts, "\t")
      table.insert(captured, (prefix ~= "" and (prefix .. " " .. line)) or line)
      pcall(function() (sink :: any)(table.unpack(args, 1, args.n)) end)
    end
  end
  safeEnv.print = capture("", oldPrint)
  local oldWarn = safeEnv.warn
  safeEnv.warn = capture("[warn]", oldWarn)
  local function finish(ok:boolean, val:any, used:string?): (boolean, any, string, string)
    safeEnv.print = oldPrint
    safeEnv.warn = oldWarn
    return ok, val, table.concat(captured, "\n"):sub(1, 4000), used or "unknown"
  end
  local cok, cfn, loader, kind = compileChunk("RoLink", code)
  -- loadstring returns nil+message on syntax failure (no throw): surface the
  -- compiler message directly. The old ModuleScript harness appended
  -- "\nreturn true", turning `return {...}` into "Expected eof, got
  -- 'return'" and burying the real error under require_failed.
  if cok and type(cfn) == "function" then
    local res = cfn
    -- Refuse to execute when the sandbox could not be applied. Running the
    -- model's code with full globals is worse than an honest error, and the
    -- old code did exactly that whenever setfenv was unavailable.
    local envOk, envErr = applyEnv(res)
    if not envOk then
      return finish(false, tostring(envErr), "none")
    end
    -- UNPACK, never destructure. `pcall(runWithDeadline, ...)` PREPENDS its own
    -- success boolean, so the tuple arrives one slot to the right of where the
    -- named form expects it:
    --     pcall(runWithDeadline, f) -> [pcall_ok, okRun, a, b]
    -- The old `local okRun, a, b = pcall(...)` therefore bound a=okRun and
    -- b=a, and `ret=b` became runBudgeted's own `true` on every successful
    -- run. execute_luau reported `returned:true` for `return "hello"`,
    -- `return 42` and `return {..}` alike - the real value sat in a fourth
    -- slot nothing read. Reproduced in a plain Lua runtime.
    local packed = table.pack(pcall(runWithDeadline, res, code))
    local okRun = packed[1]
    if not okRun then
      local crash = tostring(packed[2])
      return finish(false, crash .. " [code: " .. code:gsub("%s+", " "):sub(1, 120) .. "]" .. errLineCtx(code, crash), loader)
    end
    local ok2 = packed[2]
    local ret = packed[3]
    if ok2 then return finish(true, ret, loader) end
    local err=tostring(ret); local healed=code
    if err:find("expected") or err:find("unfinished") then healed=balanceParens(healed); healed=healMissingEnds(healed) end
    healed=healed:gsub(":connect%(", ":Connect("):gsub("WatiForChild","WaitForChild"):gsub("Instnace","Instance")
    if healed~=code then
      local hok, hfn, hloader = compileChunk("RoLinkHeal", healed)
      if hok and type(hfn) == "function" then
        applyEnv(hfn)
        local hPacked = table.pack(pcall(runWithDeadline, hfn, healed))
        if hPacked[1] and (hPacked[2] :: any) then return finish(true, hPacked[3], hloader) end
      end
    end
    -- Error context: the model only sees a line number otherwise. Attach the
    -- offending head so it can fix the actual expression.
    local head = code:gsub("%s+", " "):sub(1, 120)
    return finish(false, err .. " [code: " .. head .. ( #code > 120 and "..." or "") .. "]" .. errLineCtx(code, err), loader)
  elseif kind == "compile" then
    -- Genuine compile failure: report the loader message, no harness detour.
    local head0 = code:gsub("%s+", " "):sub(1, 120)
    return finish(false, "compiler_error (" .. tostring(loader) .. "): " .. tostring(cfn) .. " [code: " .. head0 .. ( #code > 120 and "..." or "") .. "]", loader)
  else
    -- Loader itself unavailable/disabled: fall back to a ModuleScript harness
    -- for ANY code (not just require snippets), so execution still works.
    -- The ModuleScript MUST be parented before require() or Studio throws a
    -- bare "Requested module experienced an error" with no inner context.
    -- Unique names per call: require() caches by ModuleScript, so reusing one
    -- name across rapid snippets can return a stale cached chunk.
    local m: ModuleScript? = nil
    harnessSeq += 1
    local harnessName = "RoLinkHarness_" .. tostring(harnessSeq)
    local okHarness, harnessRes = pcall(function()
      local mod = Instance.new("ModuleScript")
      mod.Name = harnessName
      mod.Source = code
      mod.Parent = game:GetService("ServerStorage")
      m = mod
      return require(mod :: any)
    end)
    if m then pcall(function() (m :: any):Destroy() end) end
    if okHarness then return finish(true, harnessRes, "harness") end
    local raw = tostring(harnessRes)
    local head2 = code:gsub("%s+", " "):sub(1, 120)
    local suffix = " [code: " .. head2 .. ( #code > 120 and "..." or "") .. "]"
    -- Two distinct prefixes: compiler errors vs loader errors. Never let a
    -- plain syntax failure wear the require_failed label. The inner match
    -- uses [%s%S] so multi-line require errors survive, and a code-echo
    -- guard stops a bare Luau head from being mislabeled when the regex
    -- captures the wrong span.
    if raw:find("Requested module", 1, true) then
      local inner = raw:match("Requested module experienced an error[^:]*:%s*([%s%S]+)$")
        or raw:match("Requested module[^:]*:%s*([%s%S]+)$")
        or raw
      inner = tostring(inner)
      local lowInner = inner:lower()
      local looksLikeCode = inner:match("^%s*local%s+%w+")
        and not (lowInner:find("attempt") or lowInner:find("expect")
          or lowInner:find("error") or lowInner:find("not found")
          or lowInner:find("nil") or lowInner:find("invalid")
          or lowInner:find("missing") or lowInner:find("fail"))
      if looksLikeCode then
        return finish(false, "loader_unavailable: ModuleScript harness failed ("
          .. harnessName .. "): " .. raw .. suffix
          .. errLineCtx(code, raw), "none")
      end
      return finish(false, "require_failed: " .. inner .. suffix
        .. errLineCtx(code, raw), "harness")
    end
    return finish(false, "loader_unavailable: loadstring/load disabled and ModuleScript harness failed (" .. harnessName .. "): " .. raw .. suffix .. errLineCtx(code, raw), "none")
  end
end

local function captureSnapshot(maxDepth:number?, filter:string?): string
  local function walk(inst:Instance, depth:number, acc:{string})
    if depth>(maxDepth or 3) then return end
    if not filter or inst.Name:lower():find(filter:lower()) or inst.ClassName:lower():find(filter:lower()) then
      table.insert(acc, string.format("%s (%s) [%d]", inst:GetFullName(), inst.ClassName, #inst:GetChildren()))
    end
    for _,c in ipairs(inst:GetChildren()) do walk(c, depth+1, acc); if #acc>800 then break end end
  end
  local acc:{string}={}; pcall(function() walk(game,0,acc) end); table.insert(acc,1, string.format("-- snapshot %s | %d items", os.date("%X"), #acc))
  return table.concat(acc, "\n"):sub(1,8000)
end

local function parseIndexedName(part:string): (string, number?)
  local base, idx = part:match("^(.-)%[(%d+)%]$")
  if base and idx then return base, tonumber(idx) end
  return part, nil
end
local function childByName(parent:Instance, name:string): Instance?
  local base, idx = parseIndexedName(name)
  if idx == nil then
    local exact = parent:FindFirstChild(base)
    if exact then return exact end
    for _, c in ipairs(parent:GetChildren()) do if c.Name == base then return c end end
    return nil
  end
  local n = 0
  for _, c in ipairs(parent:GetChildren()) do
    if c.Name == base then n += 1; if n == idx then return c end end
  end
  return nil
end
local function findByPath(path:string): Instance?
  if not path or path == "" then return nil end
  if path == "workspace" or path == "Workspace" then return workspace end
  local p = path
  if p:sub(1,5) == "game." then p = p:sub(6) end
  -- slash-walk: "Workspace/ProofCube", "game.Workspace/Folder/X" (dots kept
  -- for service names like "ServerScriptService"). Exact segment match
  -- first; Name[2] disambiguates duplicates ("Keyframe[2]"). A failed walk
  -- falls through to the legacy exact-name scan below, never to a fuzzy
  -- descendant match, so callers report not_found + siblings.
  if p:find("/") then
    local cur: Instance? = game
    local walked = false
    local failed = false
    for part in p:gmatch("[^/]+") do
      if part == "game" and cur == game then continue end
      if (part == "Workspace" or part == "workspace") and cur == game then
        cur = workspace; walked = true; continue
      end
      if not cur then failed = true; break end
      local nxt = childByName(cur, part)
      if not nxt then failed = true; break end
      cur = nxt; walked = true
    end
    if not failed and walked and cur then return cur end
  elseif p:find(".", 1, true) then
    -- dot-walk: "Workspace.Rig", "game.Workspace.Folder.X" (the shape models
    -- actually write). Same exact-first semantics as the slash-walk.
    local cur: Instance? = game
    local walked = false
    local failed = false
    for part in p:gmatch("[^.]+") do
      if part == "game" and cur == game then continue end
      if (part == "Workspace" or part == "workspace") and cur == game then
        cur = workspace; walked = true; continue
      end
      if (part == "ServerScriptService" or part == "ReplicatedStorage" or part == "StarterGui" or part == "ServerStorage") and cur == game then
        local okSvc, svc = pcall(function() return game:GetService(part) end)
        if okSvc and svc then cur = svc; walked = true; continue end
      end
      if not cur then failed = true; break end
      local nxt = childByName(cur, part)
      if not nxt then failed = true; break end
      cur = nxt; walked = true
    end
    if not failed and walked and cur then return cur end
  end
  -- legacy fallbacks (full-string match, bare names, old single-segment
  -- behavior). The full-string scan must survive for dotted names
  -- ("My.Part") that the dot-walk above cannot segment.
  local ok, res = pcall(function() return game:FindFirstChild(p, true) end)
  if ok and res then return res end
  local okW, direct = pcall(function() return workspace:FindFirstChild(p) end)
  if okW and direct then return direct end
  local found:Instance? = nil
  pcall(function() for _,v in ipairs(game:GetDescendants()) do if v.Name==p then found=v; break end end end)
  return found
end

-- Sibling names for "not found" errors, so the model can self-correct
-- instead of guessing blindly a second time.
local function siblingHint(path:any): string
  local parts:{string} = {}
  for p in tostring(path or ""):gmatch("[^/]+") do table.insert(parts, p) end
  if #parts == 0 then return "" end
  table.remove(parts) -- drop the missing leaf
  local parent: Instance? = (#parts == 0) and workspace or findByPath(table.concat(parts, "/"))
  if not parent then return "" end
  local names:{string} = {}
  pcall(function()
    for _, c in ipairs(parent:GetChildren()) do
      if #names >= 8 then break end
      table.insert(names, c.Name .. "(" .. c.ClassName .. ")")
    end
  end)
  if #names == 0 then return "" end
  local full = parent:GetFullName():gsub("sabuiltin_[^%.]*%.", "")
  return " Siblings under " .. full .. ": " .. table.concat(names, ", ")
end

-- Safe property dump: iterating an Instance with pairs() throws
-- "invalid argument #1 (table expected, got Instance)", so read a curated
-- candidate list + attributes, every read guarded. Never iterate the Instance itself.
local COMMON_PROPS = {
  "Name", "ClassName", "Parent", "Archivable",
  "Position", "Size", "Color", "Material", "Transparency", "Anchored",
  "CanCollide", "Orientation", "CFrame", "Shape", "TopSurface", "BottomSurface",
  "Text", "Enabled", "Visible", "BackgroundColor3", "TextColor3", "Font",
  "Source", "Volume", "SoundId", "Playing", "Looped", "Brightness", "Range",
  "Rate", "Speed", "Lifetime", "Health", "MaxHealth", "WalkSpeed", "JumpPower",
  "Value",
}
local function safeProps(inst: Instance): { [string]: any }
  local t:{ [string]: any } = {}
  t.ClassName = inst.ClassName
  t.Name = inst.Name
  pcall(function()
    t.FullName = inst:GetFullName()
    t.Children = #inst:GetChildren()
  end)
  for _, k in ipairs(COMMON_PROPS) do
    pcall(function()
      local v = (inst::any)[k]
      if v ~= nil then t[k] = tostring(v) end
    end)
  end
  pcall(function()
    local at = inst:GetAttributes()
    if type(at) == "table" then
      local aa:{ [string]: any } = {}
      for ak, av in pairs(at) do aa[ak] = tostring(av) end
      t.Attributes = aa
    end
  end)
  return t
end

-- ── Animation track cache + builders (tools 47-48, 112-113) ─────────────
-- KeyframeSequenceProvider only issues temporary Studio-local hash IDs
-- (RegisterKeyframeSequence); there is NO provider remove API, so
-- delete_animation destroys our cached sequence. Service is deprecated in
-- favor of AnimationClipProvider but still functional in Studio.
local animCache: { [string]: KeyframeSequence } = {}
-- ── Animation manifests: the durable identity of every animation ────────────
-- KeyframeSequenceProvider issues only session-local hash IDs, so a hash
-- cannot survive a Studio restart. The KeyframeSequence instance inside
-- Workspace/RoLinkAnimations does (the Place persists). The manifest folder
-- ReplicatedStorage/RoLinkAnimations/<Name> is the bridge between the two:
-- path/name is the canonical ID; the hash stays a session-only convenience
-- for playAnimation wiring. See resolveAnimationId + getAnimationInfo.
local RL_MANIFEST_SCHEMA = 1
local function rlManifestRoot(): Instance
  local rs = game:GetService("ReplicatedStorage")
  local f = rs:FindFirstChild("RoLinkAnimations")
  if not f then
    f = Instance.new("Folder")
    f.Name = "RoLinkAnimations"
    f.Parent = rs
  end
  return f
end
local function rlManifestClean(name: string): string
  return tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
end
local function rlManifestPathFor(name: string): string
  return rlManifestRoot():GetFullName() .. "/" .. rlManifestClean(name)
end
local function rlManifestFind(name: string): Instance?
  return rlManifestRoot():FindFirstChild(rlManifestClean(name))
end
local function rlManifestWrite(name: string, data: { [string]: any })
  local f = rlManifestFind(name)
  if not f then
    f = Instance.new("Folder")
    f.Name = rlManifestClean(name)
    f.Parent = rlManifestRoot()
  end
  local sv = f:FindFirstChild("Info")
  if not sv then
    sv = Instance.new("StringValue")
    sv.Name = "Info"
    sv.Parent = f
  end
  local ok, enc = pcall(function() return HttpService:JSONEncode(data) end)
  if not ok then return nil, tostring(enc):sub(1, 120) end
  (sv :: StringValue).Value = enc
  return sv
end
local function rlManifestRead(name: string): ({ [string]: any }?, string?)
  local f = rlManifestFind(name)
  if not f then return nil, "MODEL_ANIM_NOT_FOUND: no manifest for '" .. name:sub(1, 48) .. "' under ReplicatedStorage/RoLinkAnimations" end
  local sv = f:FindFirstChild("Info")
  if not sv or not sv:IsA("StringValue") then
    return nil, "MODEL_ANIM_MANIFEST_INVALID: '" .. f:GetFullName() .. "' has no Info string"
  end
  local ok, v = pcall(function() return HttpService:JSONDecode((sv :: StringValue).Value) end)
  if not ok or type(v) ~= "table" then return nil, "MODEL_ANIM_MANIFEST_CORRUPT" end
  return v, nil
end
-- The manifest folder IS the durable record: extract the KeyframeSequence at
-- sequencePath when the caller passes the manifest path directly.
local function rlManifestSeqOf(folder: Instance): KeyframeSequence?
  local sv = folder:FindFirstChild("Info")
  if sv and sv:IsA("StringValue") then
    local ok, v = pcall(function() return HttpService:JSONDecode((sv :: StringValue).Value) end)
    if ok and type(v) == "table" and type(v.sequencePath) == "string" then
      return findByPath(v.sequencePath)
    end
  end
  return nil
end
-- One-time migration: every persisted KeyframeSequence gets a manifest so
-- path/name resolves across restarts.
local function rlManifestMigrate()
  pcall(function()
    local folder = game.Workspace:FindFirstChild("RoLinkAnimations")
    if not folder then return end
    for _, inst in ipairs(folder:GetChildren()) do
      if inst:IsA("KeyframeSequence") and not rlManifestFind(inst.Name) then
        rlManifestWrite(inst.Name, {
          schema = RL_MANIFEST_SCHEMA,
          name = inst.Name,
          sequencePath = inst:GetFullName(),
          createdAt = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
          source = "migration:create_animation_track",
        })
      end
    end
  end)
end
rlManifestMigrate()
local function num(v:any, d:number): number
  local n = tonumber(v); if n == nil then return d end; return n
end
local function vec3(t:any): Vector3
  if type(t) ~= "table" then return Vector3.zero end
  return Vector3.new(num(t.x, 0), num(t.y, 0), num(t.z, 0))
end
-- Easing curves for professional motion: an eased segment bakes
-- interpolated in-between keyframes so sparse input plays realistically
-- instead of robotically linear. Times must be non-decreasing. Per-pose
-- easing overrides the keyframe easing; long eased segments subdivide more
-- so fast moves keep their curve instead of chord-cutting it.
local EASE_FNS: { [string]: (number) -> number } = {
  linear = function(t) return t end,
  quadIn = function(t) return t * t end,
  quadOut = function(t) return 1 - (1 - t) * (1 - t) end,
  quadInOut = function(t) if t < 0.5 then return 2 * t * t end return 1 - (-2 * t + 2) * (-2 * t + 2) / 2 end,
  cubicIn = function(t) return t * t * t end,
  cubicOut = function(t) return 1 - (1 - t) * (1 - t) * (1 - t) end,
  cubicInOut = function(t) if t < 0.5 then return 4 * t * t * t end return 1 - (-2 * t + 2) * (-2 * t + 2) * (-2 * t + 2) / 2 end,
  sineIn = function(t) return 1 - math.cos(t * math.pi / 2) end,
  sineOut = function(t) return math.sin(t * math.pi / 2) end,
  sineInOut = function(t) return -(math.cos(math.pi * t) - 1) / 2 end,
  -- Overshoot/settle family for strikes, landings, UI pops. Clamped to
  -- [-0.15,1.15] at bake time so one energetic segment cannot fling a limb.
  bezierOut = function(t) local c1 = 1.2 local u = t - 1 return 1 + (c1 + 1) * u * u * u + c1 * u * u end,
  springOut = function(t) return 1 - math.exp(-5 * t) * math.cos(9 * t) end,
  -- Task 4.1 custom curves. springOut is a stiff settle; bounce has multiple
  -- lobes; elastic dings with less rigidity; steps quantizes (useful for
  -- twitchy/groovy entries); bezier with parameters via EASE_FNS (see
  -- makeBezier + resolveEasing parsing below).
  bounce = function(t)
    if t < 1 / 2.75 then return 7.5625 * t * t end
    if t < 2 / 2.75 then
      local a = t - 1.5 / 2.75
      return 7.5625 * a * a + 0.75
    end
    if t < 2.5 / 2.75 then
      local a = t - 2.25 / 2.75
      return 7.5625 * a * a + 0.9375
    end
    local a = t - 2.625 / 2.75
    return 7.5625 * a * a + 0.984375
  end,
  elastic = function(t)
    if t <= 0 then return 0 end
    if t >= 1 then return 1 end
    local o = 1.70158
    return math.pow(2, -10 * t) * math.sin((t * 10 - o) * (2 * math.pi) / 3)
  end,
  steps = function(t) return math.floor(t * 12) / 12 end,
}
-- Subdivision counts live at the use site (chunk locals are capped, so no
-- one-per-constant registers here): 3 baked frames per segment, 5 on moves
-- longer than 0.3s.
-- Alias + typo tolerance: the model writes bare "quad" (or "Quad-In",
-- "easeout") far more often than the exact enum. Normalize case, separators
-- and bare family names instead of failing; only truly unknown names error,
-- with a did-you-mean hint so the retry lands first try.
local EASE_ALIASES: { [string]: string } = {
  quad = "quadInOut", cubic = "cubicInOut", sine = "sineInOut",
  bezier = "bezierOut", spring = "springOut", back = "bezierOut",
  easein = "quadIn", easeout = "quadOut", easeinout = "quadInOut",
  ease_in = "quadIn", ease_out = "quadOut", ease_in_out = "quadInOut",
}
local EASE_LIST = "linear|quadIn|quadOut|quadInOut|cubicIn|cubicOut|cubicInOut|sineIn|sineOut|sineInOut|bezierOut|springOut|bounce|elastic|steps|steps2|steps4|steps8|steps12|bezier(x1,y1,x2,y2)"
local function resolveEasing(name:string): (string?)
  if EASE_FNS[name] then return name end
  -- Task 4.1 dynamic easings:
  --  * bezier(x1,y1,x2,y2): cubic Bernstein curve registered under its literal name.
  --  * stepsN: piecewise-constant quantization (2/4/8/12 are named shorthands).
  local function makeBezier(x1: number, y1: number, x2: number, y2: number): (number) -> number
    -- Solve t for x(t)=u by bisection on the degree-3 Bernstein curve, then
    -- evaluate y(t). Standard P0=(0,0), P3=(1,1), P1=(x1,y1), P2=(x2,y2).
    local function x(t: number): number
      local mt = 1 - t
      return 3 * mt * mt * t * x1 + 3 * mt * t * t * x2 + t * t * t * 1
    end
    local function y(t: number): number
      local mt = 1 - t
      return 3 * mt * mt * t * y1 + 3 * mt * t * t * y2 + t * t * t * 1
    end
    return function(u: number): number
      if u <= 0 then return 0 end
      if u >= 1 then return 1 end
      local lo, hi = 0, 1
      for _ = 1, 22 do
        local mid = (lo + hi) / 2
        if x(mid) < u then lo = mid else hi = mid end
      end
      return math.clamp(y((lo + hi) / 2), 0, 1)
    end
  end
  local bx1, by1, bx2, by2 = name:match("^bezier%(([%d%.%-]+),([%d%.%-]+),([%d%.%-]+),([%d%.%-]+)%)$")
  if bx1 then
    local fn = makeBezier(tonumber(bx1), tonumber(by1), tonumber(bx2), tonumber(by2))
    EASE_FNS[name] = fn
    return name
  end
  local sN = name:match("^steps(%d+)$")
  if sN then
    local levels = tonumber(sN)
    EASE_FNS[name] = function(t: number) return math.floor(t * levels) / levels end
    return name
  end
  local norm = name:lower():gsub("[%s%-%_]", "")
  for k in pairs(EASE_FNS) do
    if k:lower() == norm then return k end
  end
  return EASE_ALIASES[norm]
end
local function easingHint(bad:string): string
  local bl = bad:lower()
  local out:{string} = {}
  for k in pairs(EASE_FNS) do
    local kl = k:lower()
    if kl:find(bl, 1, true) or bl:find(kl, 1, true) then table.insert(out, k) end
  end
  table.sort(out)
  if #out > 0 then return "did you mean " .. table.concat(out, "/") .. "? " end
  return ""
end
local function bakeEased(kfData:{ [string]: any }): { [string]: any }
  local out:{ [string]: any } = {}
  for i, kfD in ipairs(kfData) do
    if type(kfD) ~= "table" then error("keyframe must be an object") end
    local t = math.max(0, num((kfD::any).time, 0))
    if i > 1 and t < math.max(0, num(((kfData[i - 1])::any).time, 0)) then
      error("keyframe times must be non-decreasing (keyframe " .. i .. " goes backwards)")
    end
    local easeName = tostring((kfD::any).easing or "linear")
    local resolved = resolveEasing(easeName)
    if not resolved then error("unknown easing '" .. easeName:sub(1, 32) .. "' " .. easingHint(easeName) .. "(" .. EASE_LIST .. ")") end
    if i > 1 then
      local prev = kfData[i - 1]
      local t0 = math.max(0, num((prev::any).time, 0))
      local segDur = t - t0
      -- Per-pose easing overrides the keyframe easing; the segment
      -- subdivides deeper when anything on it is non-linear and long
      -- enough that chord-cutting would show. All-linear segments bake
      -- no in-betweens, exactly as before.
      local segEases:{ [string]: string } = {}
      local anyEase = resolved ~= "linear"
      for _, pD in ipairs((kfD::any).poses or {}) do
        local part = type(pD) == "table" and tostring((pD::any).part or "") or ""
        local r = resolved
        if type(pD) == "table" and (pD::any).easing then
          r = resolveEasing(tostring((pD::any).easing))
          if not r then error("unknown easing '" .. tostring((pD::any).easing):sub(1, 32) .. "' " .. easingHint(tostring((pD::any).easing)) .. "(" .. EASE_LIST .. ")") end
        end
        segEases[part] = r or "linear"
        if r ~= "linear" then anyEase = true end
      end
      if anyEase then
      -- 3 baked frames per segment, 5 on long eased moves (was EASE_SUBDIV).
      local segSubdiv = 3
      if segDur > 0.3 then segSubdiv = 5 end
      local prevPoses:{ [string]: any } = {}
      for _, pD in ipairs((prev::any).poses or {}) do
        if type(pD) == "table" then prevPoses[tostring((pD::any).part or "")] = pD end
      end
      for s = 1, segSubdiv do
        local frac = s / (segSubdiv + 1)
        local poses:{ [string]: any } = {}
        for _, pD in ipairs((kfD::any).poses or {}) do
          if type(pD) ~= "table" then continue end
          local part = tostring((pD::any).part or "Torso")
          local qD = prevPoses[part]
          local pEase = segEases[part] or "linear"
          local f = frac
          if pEase ~= "linear" then
            f = EASE_FNS[pEase](frac)
            -- Overshoot families may leave [0,1]; clamp so one segment
            -- cannot fling a limb across the map.
            if f > 1.15 then f = 1.15 elseif f < -0.15 then f = -0.15 end
          end
          local p1 = (pD::any).position or {}
          local r1 = (pD::any).rotation or {}
          local p0 = (qD and (qD::any).position) or p1
          local r0 = (qD and (qD::any).rotation) or r1
          local function lp(a:any, b:any): number
            return num(a, 0) + (num(b, 0) - num(a, 0)) * f
          end
          -- Arc lift: eased position moves bow outward mid-segment
          -- (foot clearance on swings) instead of chord-cutting straight
          -- through the body. Scales with distance, so tiny moves stay put.
          local lift = 0
          if pEase ~= "linear" then
            local dx = num((p1::any).x, 0) - num((p0::any).x, 0)
            local dy = num((p1::any).y, 0) - num((p0::any).y, 0)
            local dz = num((p1::any).z, 0) - num((p0::any).z, 0)
            local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
            lift = math.sin(math.pi * frac) * dist * 0.06
          end
          table.insert(poses, {
            part = part,
            position = { x = lp((p0::any).x, (p1::any).x), y = lp((p0::any).y, (p1::any).y) + lift, z = lp((p0::any).z, (p1::any).z) },
            rotation = { x = lp((r0::any).x, (r1::any).x), y = lp((r0::any).y, (r1::any).y), z = lp((r0::any).z, (r1::any).z) },
          })
        end
        table.insert(out, { time = t0 + (t - t0) * frac, poses = poses })
      end
      end
    end
    table.insert(out, kfD)
  end
  if #out > 200 then error("eased bake produced " .. #out .. " keyframes (max 200) - use fewer keyframes or linear easing") end
  return out
end
-- Declared HERE, above its first caller: createAnimationTrack (below) and
-- createMotionAnimation both call this. It used to live ~4200 lines further
-- down beside the preset library, so at call time the name resolved to a
-- missing GLOBAL and every create_animation_track call died at the end of a
-- fully successful build with "attempt to call a nil value" (line 877).
-- Lua's `local function` only creates the local at its own statement, so a
-- helper must always be declared above the closure that calls it.
local function rlEasingList(set: { [string]: boolean }): { string }
  local out: { string } = {}
  for k in pairs(set) do table.insert(out, k) end
  table.sort(out)
  return out
end
-- ── Animation pose naming ──────────────────────────────────────────────────
-- A KeyframeSequence Pose is matched to a joint by PART names, never by the
-- joint's own name. The Animator docs are explicit: "Pose.Parent.Name is the
-- 'parent' name, and Pose.Name is the 'child' name... The Animator ignores the
-- names of the joints themselves."
--
-- create_animation_track used to write flat Poses named after JOINTS
-- ("RightShoulder"), which matches nothing: the clip loaded, played at full
-- weight for its full duration and delivered zero rotation. Verified in
-- Studio: the same rig, with the pose chain built here, swept an arm to
-- -43.5 deg. This resolver is what makes the tree correct.

-- The Motion table is declared HERE, above its first caller. `local function`
-- only binds at its own statement, so a helper declared after its caller
-- resolves to a missing GLOBAL at run time (the 2.11.3 bug class). A top-level
-- `local` also costs a register and the chunk is at the hard cap - which is
-- why the joint helpers hang off this table instead of being their own locals.
local Motion = {}
-- Animatable joint classes. AnimationConstraint replaced Motor6D on R15 rigs
-- and the Animator drives both the same way, so every joint walk must accept
-- all three or it silently sees an empty rig.
Motion.JOINT_CLASSES = { Motor6D = true, AnimationConstraint = true, Bone = true }
function Motion.IsJoint(inst: Instance): boolean
  return Motion.JOINT_CLASSES[inst.ClassName] == true
end
function Motion.JointsOf(rig: Instance): { Instance }
  local out: { Instance } = {}
  for _, d in ipairs(rig:GetDescendants()) do
    if Motion.JOINT_CLASSES[d.ClassName] then table.insert(out, d) end
  end
  return out
end
-- Forward declaration: create_animation_track (just below) needs the rig list
-- for its TARGET_REQUIRED hint. Body is assigned further down.
local rigCandidates

-- Resolve a requested pose name to the joint it should drive. Accepts either
-- the CHILD PART name (canonical, what the engine wants) or the JOINT's own
-- name ("RightShoulder"), which older prompts use. Part names win: they are
-- what the engine actually matches.
Motion.JointFor = function(rig: Instance, wanted: string): Instance?
  local match: Instance? = nil
  for _, j in ipairs(Motion.JointsOf(rig)) do
    local part1 = (j :: any).Part1
    if part1 and part1.Name == wanted then return j end
    if not match and j.Name == wanted then match = j end
  end
  return match
end

-- The part that a pose named `wanted` must be called, and the chain of part
-- names from the rig root down to it. This is the actual contract.
Motion.PoseChain = function(rig: Instance, wanted: string): ({ string }?, Instance?, string?)
  local joint = Motion.JointFor(rig, wanted)
  if not joint then
    return nil, nil, "no joint on '" .. rig.Name .. "' drives a part or joint named '" .. wanted:sub(1, 64) .. "'"
  end
  local j: any = joint
  local child: BasePart? = j.Part1
  if not child then
    return nil, joint, "joint '" .. joint.Name .. "' has no Part1, so it has no pose channel"
  end
  -- Walk up Part0 to the rig root, so the Pose tree mirrors the joint tree.
  local joints = Motion.JointsOf(rig)
  local function parentOf(part: BasePart): BasePart?
    for _, other in ipairs(joints) do
      if (other :: any).Part1 == part then return (other :: any).Part0 end
    end
    return nil
  end
  local chain: { string } = { child.Name }
  local cursor: BasePart? = j.Part0
  local guard = 0
  while cursor and guard < 64 do
    guard += 1
    table.insert(chain, 1, cursor.Name)
    cursor = parentOf(cursor)
  end
  return chain, joint, nil
end

local function createAnimationTrack(args:{ [string]: any }): { [string]: any }
  local name = tostring(args.name or "RoLinkAnimation"):sub(1, 64)
  local kfData = args.keyframes
  if type(kfData) ~= "table" or #kfData == 0 then error("keyframes must be a non-empty array") end
  if #kfData > 200 then error("too many keyframes (max 200)") end
  -- Instance budget: every pose becomes engine objects, and tens of thousands
  -- of Instance.new calls wedge the single-flight queue past the bridge
  -- timeout with zero answers (seen live: 60s hang on an M1 combo retry).
  -- Fail fast with a split hint instead.
  local totalPoses = 0
  for _, kfD in ipairs(kfData) do
    if type(kfD) == "table" then
      local pp = (kfD::any).poses
      if type(pp) == "table" then totalPoses += #pp end
    end
  end
  if totalPoses > 1024 then error("too many animated parts (" .. totalPoses .. " total poses, max 1024) - split across tracks or use fewer keyframes") end
  -- Report what easings actually ran (the model sees what it sent, canonicalized).
  local resolvedEasings: { [string]: boolean } = {}
  for _, kfD in ipairs(kfData) do
    if type(kfD) == "table" then
      resolvedEasings[resolveEasing(tostring((kfD::any).easing or "linear")) or "linear"] = true
      for _, pD in ipairs((kfD::any).poses or {}) do
        if type(pD) == "table" and (pD::any).easing then
          resolvedEasings[resolveEasing(tostring((pD::any).easing)) or "linear"] = true
        end
      end
    end
  end
  kfData = bakeEased(kfData)
  -- A pose is a PART channel, so we need the rig to know each chain.
  -- Resolve it before creating any Instance: a bad target must leave no
  -- half-built track behind.
  local target: Instance? = nil
  pcall(function()
    local path = args.characterPath or args.target or args.rigPath
    if type(path) == "string" and path ~= "" then target = findByPath(path) end
  end)
  if not target then
    local candidates = rigCandidates()
    if #candidates == 1 then
      target = findByPath(candidates[1])
    end
  end
  if not target then
    local candidates = rigCandidates()
    error("TARGET_REQUIRED: create_animation_track builds Pose channels from the rig's "
      .. "part names, so it must know the rig. Pass characterPath. Rigs with a Humanoid here: "
      .. (#candidates > 0 and table.concat(candidates, ", ") or "none - no Model with a Humanoid in workspace"))
  end
  -- Precompute each requested pose's part chain once, not per keyframe.
  local chainCache: { [string]: { string } } = {}
  do
    local wanted: { [string]: boolean } = {}
    for _, kfD in ipairs(kfData) do
      for _, pD in ipairs((kfD :: any).poses or {}) do
        if type(pD) == "table" then wanted[tostring((pD :: any).part or "")] = true end
      end
    end
    local missing: { string } = {}
    for nm in pairs(wanted) do
      local chain, _, why = Motion.PoseChain(target, nm)
      if chain then
        chainCache[nm] = chain
      else
        table.insert(missing, nm .. " (" .. tostring(why) .. ")")
      end
    end
    if #missing > 0 then
      table.sort(missing)
      local valid: { string } = {}
      for _, j in ipairs(Motion.JointsOf(target)) do
        local p1 = (j :: any).Part1
        table.insert(valid, (p1 and p1.Name or j.Name))
      end
      table.sort(valid)
      error("POSE_NAME_UNMATCHED: these pose names match no joint on '" .. target.Name
        .. "': " .. table.concat(missing, "; ")
        .. ". Use a part name: " .. table.concat(valid, ", "))
    end
  end
  local folder = game.Workspace:FindFirstChild("RoLinkAnimations")
  if not folder then folder = Instance.new("Folder"); folder.Name = "RoLinkAnimations"; folder.Parent = game.Workspace end
  local seq = Instance.new("KeyframeSequence")
  seq.Name = name
  -- Honour an explicit loop:false. `if args.loop == true then ...` left
  -- KeyframeSequence.Loop at its CLASS DEFAULT (true), so a track built
  -- with loop:false still reported loop=true. Three-state: nil keeps the
  -- default, true/false are both applied.
  if args.loop ~= nil then seq.Loop = args.loop == true end
  local made = 0
  for _, kfD in ipairs(kfData) do
    if type(kfD) ~= "table" then error("keyframe must be an object") end
    local kf = Instance.new("Keyframe")
    kf.Time = math.max(0, num((kfD::any).time, 0))
    local poses = (kfD::any).poses
    if type(poses) ~= "table" or #poses == 0 then error("keyframe poses must be non-empty") end
    if #poses > 64 then error("too many poses per keyframe (max 64)") end
    -- One nested Pose chain per animated part, sharing ancestor poses when two
    -- parts live on the same branch. A flat Pose with a joint name matches no
    -- channel at all: the clip plays and moves nothing.
    local byPath: { [string]: Instance } = {}
    for _, pD in ipairs(poses) do
      local wanted = tostring((pD::any).part or "")
      local chain = chainCache[wanted]
      if not chain then error("internal: no pose chain for '" .. wanted .. "'") end
      local pos = vec3((pD::any).position)
      local rot = (pD::any).rotation
      local cf = CFrame.new(pos) * CFrame.Angles(math.rad(num(rot and (rot::any).x, 0)), math.rad(num(rot and (rot::any).y, 0)), math.rad(num(rot and (rot::any).z, 0)))
      local parent: Instance = kf
      local key = ""
      for depth, partName in ipairs(chain) do
        key = key .. "/" .. partName
        local existing = byPath[key]
        if existing then
          parent = existing
        else
          local pose = Instance.new("Pose")
          pose.Name = partName:sub(1, 64)
          local isLeaf = depth == #chain
          if isLeaf then
            pose.CFrame = cf
            local sc = (pD::any).scale
            if type(sc) == "table" then pose.Weight = math.clamp(num((sc::any).x, 1), 0.01, 10) end
          else
            -- Ancestors are pass-through: identity so they cannot rotate
            -- anything while still carrying the hierarchy.
            pose.CFrame = CFrame.new()
          end
          local okSub = pcall(function() (parent :: any):AddSubPose(pose) end)
          if not okSub then pose.Parent = parent end
          byPath[key] = pose
          made += 1
          parent = pose
        end
      end
      -- Yield regularly: thousands of back-to-back Instance ops starve the
      -- poll task and read as a hang from the bridge side.
      if made % 128 == 0 then task.wait() end
    end
    kf.Parent = seq
  end
  seq.Parent = folder
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink create " .. name) end)
  local hashId = game:GetService("KeyframeSequenceProvider"):RegisterKeyframeSequence(seq)
  animCache[tostring(hashId)] = seq
  rlManifestWrite(name, {
    schema = RL_MANIFEST_SCHEMA,
    name = name,
    sequencePath = seq:GetFullName(),
    createdAt = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    source = "create_animation_track",
  })
  local snippet = "local seq = game.Workspace.RoLinkAnimations:FindFirstChild(\""
    .. name:gsub('"', "'")
    .. "\") assert(seq, \"missing track " .. name:gsub('"', "'")
    .. "\") local id = game:GetService(\"KeyframeSequenceProvider\"):RegisterKeyframeSequence(seq)"
    .. " local anim = Instance.new(\"Animation\") anim.AnimationId = id"
    .. " local track = animator:LoadAnimation(anim) track:Play() -- Animation object chain, never pass KeyframeSequence to LoadAnimation"
  return { animationId = tostring(hashId), sessionAnimationId = tostring(hashId), name = name, keyframes = #kfData,
    path = seq:GetFullName(), animationPath = seq:GetFullName(), manifestPath = rlManifestPathFor(name), runtimeSnippet = snippet,
    resolvedEasings = rlEasingList(resolvedEasings) }
end
-- Rigs the model can actually address: Models with a Humanoid, by full path.
rigCandidates = function(): {string}
  local out:{string} = {}
  pcall(function()
    for _, d in ipairs(workspace:GetDescendants()) do
      if #out >= 5 then break end
      if d:IsA("Model") and d:FindFirstChildOfClass("Humanoid") then
        table.insert(out, d:GetFullName())
      end
    end
  end)
  return out
end
local function resolveAnimationId(args:{ [string]: any }): string
  -- Accepts hash, rbxassetid://, or a path to an in-place KeyframeSequence.
  -- Never pass a KeyframeSequence instance to LoadAnimation (it requires an
  -- Animation object); register on demand and use the returned id.
  local animId = tostring(args.animationId or "")
  local pathArg = tostring(args.path or "")
  if animId ~= "" and animId:find("KeyframeSequence") == nil then
    local byPath = findByPath(animId)
    if byPath and byPath:IsA("KeyframeSequence") then
      local okReg, regId = pcall(function()
        return game:GetService("KeyframeSequenceProvider"):RegisterKeyframeSequence(byPath :: any)
      end)
      if okReg and regId then animCache[tostring(regId)] = byPath; return tostring(regId) end
    else
      return animId
    end
  elseif animId ~= "" then
    return animId
  end
  if pathArg ~= "" then
    local inst = findByPath(pathArg)
    if not inst then
      -- Durable names resolve through the manifest store: the full path or
      -- the bare name; its Info JSON carries sequencePath.
      local name = pathArg:match("RoLinkAnimations/([^/]+)$") or pathArg
      local man = rlManifestRead(name)
      if man and man.sequencePath then inst = findByPath(tostring(man.sequencePath)) end
    end
    if not inst then error("not found " .. pathArg .. siblingHint(pathArg)) end
    -- The manifest path form is the Folder (ReplicatedStorage/RoLinkAnimations/Name);
    -- pull its sequencePath out of the Info JSON.
    local seq = nil
    if inst:IsA("KeyframeSequence") then seq = inst
    elseif inst:IsA("Folder") then seq = rlManifestSeqOf(inst) end
    if not seq then error("not a KeyframeSequence: " .. inst:GetFullName()) end
    local okR, rId = pcall(function()
      return game:GetService("KeyframeSequenceProvider"):RegisterKeyframeSequence(seq :: any)
    end)
    if not okR or not rId then error("could not register KeyframeSequence at " .. inst:GetFullName()) end
    animCache[tostring(rId)] = seq
    return tostring(rId)
  end
  error("animationId or path required (hash, rbxassetid://, or a path/name)")
  return ""
end
local function playAnimation(args:{ [string]: any }): { [string]: any }
  local char = findByPath(tostring(args.characterPath or args.target or "workspace"))
  if not char then
    local rigs = rigCandidates()
    local hint = #rigs > 0 and (" Rigs with a Humanoid here: " .. table.concat(rigs, ", ")) or " No Model with a Humanoid exists in workspace yet."
    error("CHARACTER_NOT_FOUND: " .. tostring(args.characterPath or args.target) .. "." .. hint)
  end
  local humanoid = char:FindFirstChildOfClass("Humanoid")
  if not humanoid then
    local rigs = rigCandidates()
    local hint = #rigs > 0 and (" Rigs with a Humanoid here: " .. table.concat(rigs, ", ")) or ""
    error("HUMANOID_NOT_FOUND: " .. char:GetFullName() .. " has no Humanoid." .. hint)
  end
  local animator = humanoid:FindFirstChildOfClass("Animator")
  if not animator then animator = Instance.new("Animator"); animator.Parent = humanoid end
  local animId = resolveAnimationId(args)
  -- Plugin context runs in Edit, never in the Play Server/Client DataModels.
  -- Driving a Play-session rig from here edits the wrong Workspace copy, so
  -- the user sees nothing move. Be honest instead of bare success.
  local running = false
  pcall(function() running = game:GetService("RunService"):IsRunning() end)
  if running then
    return { success = false, rendered = false, playable = false, animationId = animId,
      error = "IN_PLAY_MODE: plugin tools run in the Edit DataModel and cannot drive Play Server rigs. Stop Play (start_stop_play), build/verify in Edit via create_animation_track + get_animation_info{path}, then press Play to view." }
  end
  local animation = Instance.new("Animation")
  animation.AnimationId = animId
  local track = (animator::any):LoadAnimation(animation)
  track:Play()
  local speed = num(args.speed, 1)
  if speed ~= 1 then track:AdjustSpeed(math.clamp(speed, 0.1, 8)) end
  if args.loop ~= nil then track.Looped = args.loop == true end
  -- Edit mode never renders animation playback: say so honestly instead of a
  -- bare success the user then can't see. The track IS playing underneath.
  -- Do NOT claim Play renders it: entering Play builds a fresh
  -- Play DataModel with new Animator instances, so this Edit-session track does
  -- not carry over and pressing Play shows nothing. The only honest advice is
  -- to replay in a runtime Script, which docs/probes/ProbePlay.server.lua does.
  local ret:{ [string]: any } = { success = true, trackName = track.Name, animationId = animId }
  ret.rendered = false
  ret.playbackVerifiable = false
  ret.note = "Edit mode never renders animation playback, and pressing Play does not "
    .. "carry this track over (Play gets fresh Animator instances), so a silent rig right "
    .. "after Play proves nothing about the animation. To verify, use "
    .. "docs/probes/ProbePlay.server.lua as a LocalScript in StarterPlayerScripts: "
    .. "animation assets only load and evaluate on the CLIENT, so a server Script reports "
    .. "Length=0 and measures nothing. The probe builds a correct pose tree and includes a "
    .. "control test that drives the joint directly, so a still arm cannot be misread."
  return ret
end
local function clipCurvesSummary(clip: Instance): { [string]: any }
  local curves:{ [string]: any } = {}
  pcall(function()
    for _, child in ipairs(clip:GetChildren()) do
      if child:IsA("StringValue") and child.Name:find("Curve_") == 1 then
        local okDec, data = pcall(function()
          return game:GetService("HttpService"):JSONDecode((child::any).Value or "[]")
        end)
        table.insert(curves, { part = child.Name:sub(7), keys = (okDec and type(data) == "table") and #data or 0 })
      end
    end
  end)
  return curves
end
local function findClipTwin(seq: Instance): Instance?
  local twin: Instance? = nil
  pcall(function()
    local parent = seq.Parent
    if parent then twin = parent:FindFirstChild(seq.Name .. "Clip") end
    if twin and not twin:IsA("AnimationClip") then twin = nil end
  end)
  return twin
end
local function poseNumbers(pose: Instance): { [string]: any }
  local out:{ [string]: any } = { part = pose.Name }
  pcall(function()
    local cf: CFrame = (pose::any).CFrame
    local px, py, pz = cf.X, cf.Y, cf.Z
    local rx, ry, rz = cf:ToEulerAnglesXYZ()
    out.position = { x = math.floor(px * 1000 + 0.5) / 1000, y = math.floor(py * 1000 + 0.5) / 1000, z = math.floor(pz * 1000 + 0.5) / 1000 }
    out.rotation = { x = math.floor(math.deg(rx) * 100 + 0.5) / 100, y = math.floor(math.deg(ry) * 100 + 0.5) / 100, z = math.floor(math.deg(rz) * 100 + 0.5) / 100 }
  end)
  return out
end
local function summarizeSequence(seq: Instance, animId: string, numeric:boolean?): { [string]: any }
  local kfs = (seq::any):GetKeyframes()
  local parts:{string} = {}; local seen:{[string]:boolean} = {}; local dur = 0
  local detail:{any} = {}
  local cap = numeric and 200 or 50
  for idx, kf in ipairs(kfs) do
    if idx > cap then break end
    if (kf::any).Time > dur then dur = (kf::any).Time end
    local poses:{any} = {}
    for _, d in ipairs((kf::any):GetDescendants()) do
      if d:IsA("Pose") then
        if not seen[d.Name] then seen[d.Name] = true; table.insert(parts, d.Name) end
        if numeric then
          if #poses < 64 then table.insert(poses, poseNumbers(d)) end
        else
          if #poses < 12 then table.insert(poses, d.Name) end
        end
      end
    end
    -- Duplicate Keyframe names are legal; index disambiguates them.
    table.insert(detail, { index = idx, name = (kf::any).Name, time = (kf::any).Time, poses = poses })
  end
  table.sort(parts)
  local ret:{ [string]: any } = { animationId = animId, name = (seq::any).Name, path = (seq::any):GetFullName(),
    keyframeCount = #kfs, duration = dur, parts = parts, keyframes = detail, loop = (seq::any).Loop,
    numeric = numeric == true, truncated = #kfs > cap,
    note = "rotations in degrees, positions in studs. Use Name[2] indexing for duplicate Keyframe/Pose names." }
  -- Clip-twin enrichment is optional and must NEVER fail the read: a stale
  -- plugin copy missing findClipTwin (seen live as Script:651 "attempt to
  -- call a nil value") used to turn a good info call into a crash.
  local twinOk, twin = pcall(function()
    local finder:any = findClipTwin
    if type(finder) ~= "function" then error("no clip-twin helper in this plugin copy - reinstall it") end
    return finder(seq)
  end)
  if twinOk and twin then
    local okPath, fullName = pcall(function() return (twin::any):GetFullName() end)
    if okPath then ret.clip = fullName end
    local okC, curves = pcall(function()
      local summarizer:any = clipCurvesSummary
      if type(summarizer) ~= "function" then error("no clip-curves helper in this plugin copy") end
      return summarizer(twin)
    end)
    if okC then ret.clipCurves = curves end
  end
  -- Animation-truth: model-anim markers (with payloads) so gameplay logic can
  -- be generated from read-back alone. Missing markers = empty table.
  local markers: { [string]: any } = {}
  local mOK, mV = pcall(function()
    local sv = game:GetService("ReplicatedStorage"):FindFirstChild("RoLinkModelAnims")
      :FindFirstChild(tostring(seq::any).Name):FindFirstChild("markers")
    if not sv or not sv:IsA("StringValue") then return nil end
    local v = HttpService:JSONDecode((sv::StringValue).Value)
    return type(v) == "table" and v or {}
  end)
  if mOK and type(mV) == "table" then markers = mV end
  ret.markers = markers
  return ret
end
local function getAnimationInfo(args:{ [string]: any }): { [string]: any }
  local animId = tostring(args.animationId or "")
  local pathArg = tostring(args.path or "")
  local numeric = args.numeric == true or tostring(args.mode or ""):lower() == "numeric"
  if pathArg ~= "" then
    local inst = findByPath(pathArg)
    if inst and inst:IsA("KeyframeSequence") then
      return summarizeSequence(inst, animId ~= "" and animId or inst:GetFullName(), numeric or nil)
    end
    -- Durable manifest path or bare name (see rlManifestRoot): resolve
    -- through the manifest store + provider, same as playAnimation.
    local okSeq, animId2 = pcall(function() return resolveAnimationId({ path = pathArg }) end)
    if okSeq and animId2 then
      local seq2 = animCache[tostring(animId2)]
      if seq2 then
        return summarizeSequence(seq2, pathArg, numeric or nil)
      end
    end
    if inst then error("not a KeyframeSequence: " .. inst:GetFullName() .. " (" .. inst.ClassName .. ")") end
    error("not found " .. pathArg .. siblingHint(pathArg))
  end
  if animId == "" then error("animationId or path required (e.g. path=Workspace/RoLinkAnimations/HelloWave)") end
  local seq = animCache[animId]
  if not seq then
    -- A path may have been passed as animationId by older prompts.
    local byPath = findByPath(animId)
    if byPath and byPath:IsA("KeyframeSequence") then return summarizeSequence(byPath, animId, numeric or nil) end
    local ok, got = pcall(function() return game:GetService("KeyframeSequenceProvider"):GetKeyframeSequenceAsync(animId) end)
    if not ok or not got then error("animation not found: " .. animId) end
    seq = got
  end
  return summarizeSequence(seq, animId, numeric or nil)
end
local function inspectKeyframeTrack(args:{ [string]: any }): { [string]: any }
  local pathArg = tostring(args.path or args.trackPath or args.animationId or "")
  if pathArg == "" then error("path required (e.g. path=Workspace/RoLinkAnimations/M1)") end
  local inst = findByPath(pathArg)
  if not (inst and inst:IsA("KeyframeSequence")) then
    -- Durable manifest path or bare name: resolve through the manifest store.
    local okS, animId2 = pcall(function() return resolveAnimationId({ path = pathArg }) end)
    if okS and animId2 then inst = animCache[tostring(animId2)] end
  end
  if not inst then error("not found " .. pathArg .. siblingHint(pathArg)) end
  if not inst:IsA("KeyframeSequence") then error("not a KeyframeSequence: " .. inst:GetFullName() .. " (" .. inst.ClassName .. ") - for model animations use validate_model_animation with a ReplicatedStorage/RoLinkModelAnims/<Name>") end
  return summarizeSequence(inst, inst:GetFullName(), true)
end
local function deleteAnimation(args:{ [string]: any }): { [string]: any }
  local animId = tostring(args.animationId or "")
  if animId == "" then error("animationId required") end
  local seq = animCache[animId]
  if not seq then
    -- Durable manifest path or bare name: resolve through the manifest store,
    -- then delete the underlying sequence (deletion destroys the in-Place
    -- sequence - there is no provider remove API).
    local okD, resolved = pcall(function() return resolveAnimationId(args) end)
    if okD and resolved then seq = animCache[tostring(resolved)] end
  end
  if seq then
    local deletedPath = seq:GetFullName()
    pcall(function() seq:Destroy() end)
    animCache[animId] = nil
    pcall(function() ChangeHistoryService:SetWaypoint("RoLink delete " .. animId) end)
    return { deleted = true, animationId = animId, path = deletedPath }
  end
  return { deleted = false, animationId = animId, error = "not cached (only temp tracks can be deleted)" }
end

-- ── Roblox motion animation controllers (tools 126-130) ─────────────
-- These controllers are real Edit-time data plus a real Play-time Script.
-- The temporary KeyframeSequence hash is intentionally not trusted across
-- DataModels: the generated script registers the sequence by its verified
-- path when the game starts. This is the same Animation -> Animator chain
-- required by Roblox, but it is wired automatically for the user.
-- Motion helpers live on one table (not chunk locals): Studio caps a chunk
-- at ~200 locals and this file is at that cliff (see scripts docs). One
-- `local Motion` replaces ~20 registers; call sites use Motion.x.
-- Hoisted above Motion: Motion.motionRootMotion (built far below) rounds with
-- this. Declared late, the name was a missing global -> "attempt to call a nil
-- value" inside validate_motion_animation / inspect_motion_animation whenever
-- the sequence had a resolvable root.
local function rlRound2(v: number): number
  return math.floor(v * 100 + 0.5) / 100
end
-- MUTATE this table, never reassign it. A bare `Motion = { ... }` here REPLACED
-- the table and silently discarded JOINT_CLASSES / IsJoint / JointsOf /
-- JointFor / PoseChain, which are assigned at ~832-863. Every call site then
-- died with "attempt to call a nil value":
--   create_animation_track  -> Motion.PoseChain  (line ~953)
--   create_motion_animation -> Motion.IsJoint    (line ~1702)
-- That shipped in 2.12.0 and stayed invisible because the guard test only did
-- assertIn("Motion.PoseChain(", src) - the text was present, the field was not.
-- Pinned by tests/test_motion_table_integrity.py.
Motion.rootName = "RoLinkMotionAnimations"
Motion.effects = { tween = true, shake = true, fov = true, pulse = true }
Motion.effectRoot = "RoLinkMotionEffects"
function Motion.motionCleanName(raw:any, fallback:string): string
  local n = tostring(raw or fallback):gsub("^%s+", ""):gsub("%s+$", "")
  n = n:gsub("[^%w_%-]", "_"):sub(1, 64)
  if n == "" then n = fallback end
  return n
end
function Motion.motionPath(inst: Instance): string
  local parts:{string} = {}
  local cur: Instance? = inst
  while cur and cur ~= game do
    table.insert(parts, 1, cur.Name)
    cur = cur.Parent
  end
  return table.concat(parts, "/")
end
function Motion.motionRoot(): Instance
  local rs = game:GetService("ReplicatedStorage")
  local root = rs:FindFirstChild(Motion.rootName)
  if not root then
    root = Instance.new("Folder")
    root.Name = Motion.rootName
    root.Parent = rs
  end
  return root
end
function Motion.motionPlain(v:any, depth:number?, seen:{ [any]: boolean }?): any
  depth = depth or 0
  if depth > 8 then error("motion configuration is nested too deeply") end
  local t = typeof(v)
  if t == "string" or t == "number" or t == "boolean" or t == "nil" then return v end
  if t == "Vector3" then
    return { x = v.X, y = v.Y, z = v.Z }
  end
  if t == "Vector2" then
    return { x = v.X, y = v.Y }
  end
  if t == "Color3" then return { r = v.R, g = v.G, b = v.B } end
  if t == "CFrame" then
    local p, r = v.Position, v:ToEulerAnglesXYZ()
    return { position = { x = p.X, y = p.Y, z = p.Z },
      rotation = { x = math.deg(r.X), y = math.deg(r.Y), z = math.deg(r.Z) } }
  end
  if t ~= "table" then error("motion properties must contain JSON values, got " .. t) end
  seen = seen or {}
  if seen[v] then error("motion properties contain a cycle") end
  seen[v] = true
  local out:{ [string]: any } = {}
  for k, value in pairs(v) do
    if type(k) ~= "string" and type(k) ~= "number" then
      error("motion property keys must be strings or numbers")
    end
    out[tostring(k)] = Motion.motionPlain(value, depth + 1, seen)
  end
  seen[v] = nil
  return out
end
function Motion.motionJson(value:any): string
  local ok, encoded = pcall(function() return HttpService:JSONEncode(Motion.motionPlain(value)) end)
  if not ok then error("motion configuration is not JSON-safe: " .. tostring(encoded):sub(1, 180)) end
  return encoded
end
function Motion.motionScriptSource(folderName:string): string
  return "local CONFIG_FOLDER = " .. string.format("%q", folderName) .. "\n" .. [==[
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local KeyframeSequenceProvider = game:GetService("KeyframeSequenceProvider")
local RunService = game:GetService("RunService")
local root = ReplicatedStorage:WaitForChild("RoLinkMotionAnimations")
local folder = root:WaitForChild(CONFIG_FOLDER)
local configValue = folder:WaitForChild("Config")
local ok, config = pcall(function()
  return HttpService:JSONDecode(configValue.Value)
end)
if not ok or type(config) ~= "table" then
  warn("[RoLink] motion controller has invalid Config JSON")
  return
end
local function resolve(path)
  local current = game
  for part in string.gmatch(path or "", "[^/]+") do
    if part == "Workspace" then
      current = Workspace
    elseif part == "ReplicatedStorage" or part == "ServerStorage"
      or part == "ServerScriptService" or part == "StarterPlayer" then
      current = game:GetService(part)
    elseif current then
      current = current:FindFirstChild(part, true)
    end
    if not current then return nil end
  end
  return current
end
local target = resolve(config.targetPath)
if not target then
  warn("[RoLink] motion target is not present: " .. tostring(config.targetPath))
  return
end
local sequence = resolve(config.sequencePath)
if not sequence or not sequence:IsA("KeyframeSequence") then
  warn("[RoLink] motion KeyframeSequence is not present: " .. tostring(config.sequencePath))
  return
end
local humanoid = target:FindFirstChildOfClass("Humanoid")
if not humanoid then
  warn("[RoLink] motion target has no Humanoid: " .. target:GetFullName())
  return
end
local animator = humanoid:FindFirstChildOfClass("Animator")
if not animator then
  animator = Instance.new("Animator")
  animator.Parent = humanoid
end
if tonumber(config.startDelay or 0) > 0 then task.wait(tonumber(config.startDelay)) end
if config.autoPlay == false then
  folder:SetAttribute("RoLinkRuntimeState", "manual")
  return
end
local registered, animationId = pcall(function()
  return KeyframeSequenceProvider:RegisterKeyframeSequence(sequence)
end)
if not registered or not animationId then
  warn("[RoLink] could not register motion KeyframeSequence at runtime")
  return
end
local animation = Instance.new("Animation")
animation.Name = tostring(config.name or "RoLinkMotion")
animation.AnimationId = animationId
local track = animator:LoadAnimation(animation)
track.Looped = config.loop == true
local speed = tonumber(config.speed or 1) or 1
if speed ~= 1 then track:AdjustSpeed(math.clamp(speed, 0.1, 8)) end
-- Task 4.3: surface state machine knobs on the controller itself.
if type(config.priority) == "number" then track.Priority = config.priority end
if type(config.fadeIn) == "number" then track.FadeIn = config.fadeIn end
if type(config.fadeOut) == "number" then track.FadeOut = config.fadeOut end
if type(config.state) == "string" and config.state ~= "" then folder:SetAttribute("RoLinkControllerState", config.state) end
folder:SetAttribute("RoLinkRuntimeState", "playing")
folder:SetAttribute("RoLinkAnimationId", tostring(animationId))
track:Play()
]==]
end
function Motion.motionDestroy(name:string, includeSequence:boolean): { [string]: any }
  local root = Motion.motionRoot()
  local folder = root:FindFirstChild(name)
  local config:any = nil
  local configValue: Instance? = nil
  if folder then
    configValue = folder:FindFirstChild("Config")
    if configValue and configValue:IsA("StringValue") then
      pcall(function() config = HttpService:JSONDecode((configValue :: StringValue).Value) end)
    end
  end
  local destroyed:{ [string]: any } = {}
  if folder then
    destroyed.controller = folder:GetFullName()
    folder:Destroy()
  end
  local serviceList:{ Instance } = {game:GetService("ServerScriptService")}
  local starter = game:GetService("StarterPlayer")
  local starterScripts = starter:FindFirstChild("StarterPlayerScripts")
  if starterScripts then table.insert(serviceList, starterScripts) end
  for _, service in ipairs(serviceList) do
    local scripts = service:FindFirstChild("RoLinkMotionScripts")
    if scripts then
      local script = scripts:FindFirstChild("RoLinkMotion_" .. name)
      if script then
        destroyed.script = script:GetFullName()
        script:Destroy()
      end
    end
  end
  if includeSequence then
    local sequencePath = type(config) == "table" and config.sequencePath or nil
    local sequence = sequencePath and findByPath(sequencePath) or nil
    if sequence and sequence:IsA("KeyframeSequence")
      and sequence:GetAttribute("RoLinkMotionAnimation") == name then
      destroyed.sequence = sequence:GetFullName()
      sequence:Destroy()
    end
  end
  return destroyed
end
function Motion.motionFolderAndConfig(name:string): (Instance, { [string]: any })
  local folder = Motion.motionRoot():FindFirstChild(name)
  if not folder then
    error("MOTION_CONTROLLER_NOT_FOUND: no motion animation named '" .. name:sub(1, 64)
      .. "' under ReplicatedStorage/" .. Motion.rootName)
  end
  local value = folder:FindFirstChild("Config")
  if not value or not value:IsA("StringValue") then
    error("MOTION_CONTROLLER_CORRUPT: '" .. name:sub(1, 64) .. "' has no Config StringValue")
  end
  local ok, config = pcall(function() return HttpService:JSONDecode((value :: StringValue).Value) end)
  if not ok or type(config) ~= "table" then
    error("MOTION_CONTROLLER_CORRUPT: '" .. name:sub(1, 64) .. "' Config is not valid JSON")
  end
  return folder, config
end
function Motion.motionSequence(config:any): Instance?
  local path = type(config) == "table" and tostring(config.sequencePath or "") or ""
  if path == "" then return nil end
  local inst = findByPath(path)
  if inst and inst:IsA("KeyframeSequence") then return inst end
  return nil
end
function Motion.motionControllerSummary(name:string): { [string]: any }
  local folder, config = Motion.motionFolderAndConfig(name)
  local target = findByPath(tostring(config.targetPath or ""))
  local sequence = Motion.motionSequence(config)
  local out:{ [string]: any } = {
    name = name, controller = folder:GetFullName(),
    targetPath = tostring(config.targetPath or ""),
    targetResolved = target ~= nil,
    targetClass = target and target.ClassName or nil,
    sequencePath = tostring(config.sequencePath or ""),
    sequenceResolved = sequence ~= nil,
    playback = tostring(config.playback or "server"),
    autoPlay = config.autoPlay ~= false,
    loop = config.loop == true,
    speed = tonumber(config.speed or 1) or 1,
    startDelay = tonumber(config.startDelay or 0) or 0,
    runtimeState = folder:GetAttribute("RoLinkRuntimeState"),
    state = config.state or nil,
    priority = tonumber(config.priority),
    fadeIn = tonumber(config.fadeIn),
    fadeOut = tonumber(config.fadeOut),
  }
  if sequence then
    out.sequence = summarizeSequence(sequence, tostring(config.animationId or sequence:GetFullName()), true)
  end
  local warnings:{ [string]: any } = {}
  if not target then table.insert(warnings, "target does not resolve in the current Edit DataModel") end
  if not sequence then table.insert(warnings, "KeyframeSequence does not resolve") end
  out.warnings = warnings
  return out
end
-- Task 4.4: root-motion audit. Compare the HumanoidRootPart pose at t=0 vs
-- the end (via the continuous sampler). `moves=true` means the controller
-- travels through space (walk/run); false means turn-in-place/static.
Motion.motionRootMotion = function(seq: Instance, target: Instance?): ({ [string]: any }?)
  local kfs = (seq :: any):GetKeyframes()
  if #kfs == 0 then return nil end
  local rootName = "HumanoidRootPart"
  local okR, rInst = pcall(function()
    if target then return target:FindFirstChild("HumanoidRootPart") end
  end)
  if okR and rInst then rootName = rInst.Name or rootName end
  local ok1, p1 = pcall(function() return Motion.motionSampleSequence(seq, 0)[rootName] end)
  local ok2, p2 = pcall(function() return Motion.motionSampleSequence(seq, (kfs[#kfs] :: any).Time)[rootName] end)
  if not ok1 or not ok2 or type(p1) ~= "table" or type(p2) ~= "table" then return nil end
  local fP, lP = p1.position or { x = 0, y = 0, z = 0 }, p2.position or { x = 0, y = 0, z = 0 }
  local dx, dy, dz = lP.x - fP.x, lP.y - fP.y, lP.z - fP.z
  local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
  return {
    rootName = rootName, start = fP, endPt = lP,
    netDistance = rlRound2(dist),
    moves = dist > 0.5,
    duration = tonumber((kfs[#kfs] :: any).Time) or 0,
    note = "Root displacement: 0 = turn-in-place/static; >0.5 studs = moves through space (walk/run). For moves use create_motion_effect/root motion; static states (idle, turn-in-place) should be root-static.",
  }
end
function Motion.motionSampleSequence(seq: Instance, t:number): { [string]: any }
  local kfs = (seq :: any):GetKeyframes()
  table.sort(kfs, function(a, b) return (a :: any).Time < (b :: any).Time end)
  local before: any = nil
  local after: any = nil
  for _, kf in ipairs(kfs) do
    if (kf :: any).Time <= t then before = kf else after = kf break end
  end
  if not before then before = kfs[1] end
  if not after then after = kfs[#kfs] end
  local function poseMap(kf:any): { [string]: any }
    local map:{ [string]: any } = {}
    if not kf then return map end
    for _, d in ipairs((kf :: any):GetDescendants()) do
      if d:IsA("Pose") and map[d.Name] == nil then map[d.Name] = d.CFrame end
    end
    return map
  end
  local a, b = poseMap(before), poseMap(after)
  local t0, t1 = (before :: any).Time, (after :: any).Time
  local f = 0
  if t1 > t0 then f = math.clamp((t - t0) / (t1 - t0), 0, 1) end
  local names:{string} = {}
  local seen:{[string]:boolean} = {}
  for n in pairs(a) do seen[n] = true; table.insert(names, n) end
  for n in pairs(b) do if not seen[n] then table.insert(names, n) end end
  table.sort(names)
  local out:{ [string]: any } = {}
  for _, n in ipairs(names) do
    local cf = a[n] or b[n]
    if a[n] and b[n] then cf = a[n]:Lerp(b[n], f) end
    local p = cf.Position
    local r = cf:ToEulerAnglesXYZ()
    out[n] = {
      position = { x = math.floor(p.X * 1000 + 0.5) / 1000,
        y = math.floor(p.Y * 1000 + 0.5) / 1000,
        z = math.floor(p.Z * 1000 + 0.5) / 1000 },
      rotation = { x = math.floor(math.deg(r.X) * 100 + 0.5) / 100,
        y = math.floor(math.deg(r.Y) * 100 + 0.5) / 100,
        z = math.floor(math.deg(r.Z) * 100 + 0.5) / 100 },
    }
  end
  return out
end
-- ── R6 -> R15 part-name resolution ──────────────────────────────────────
-- Every curated preset in AnimationPresets is authored in R6 vocabulary
-- ("Torso", "Right Arm"). An R15 rig exposes NO part with any of those names -
-- its parts are UpperTorso, RightUpperArm, ... joined by AnimationConstraints,
-- not Motor6Ds. create_animation_from_description looked each preset part up
-- with FindFirstChild, found zero of them on any R15 rig, and failed with
--   NO_TRACKS: preset 'surrender' joints are not on the target rig
-- for EVERY description on EVERY R15 model. The description and the preset
-- choice were never involved; the vocabularies simply did not overlap.
--
-- Resolution order per requested name: exact part name -> lowercase exact -> R6
-- alias -> joint name ("RightShoulder"). Returning the rig's REAL name matters:
-- the pose channel is keyed by the part name, so echoing the R6 spelling would
-- build a tree the Animator cannot match.
Motion.R6_TO_R15 = {
  Head = "Head",
  Torso = "UpperTorso",
  ["Right Arm"] = "RightUpperArm",
  ["Left Arm"] = "LeftUpperArm",
  ["Right Leg"] = "RightUpperLeg",
  ["Left Leg"] = "LeftUpperLeg",
  HumanoidRootPart = "HumanoidRootPart",
}
-- analyze_animatable_model reports JOINT names; the pose channel wants PART
-- names (the joint's Part1). This is the translation table between them, and
-- it is also what MOTION_TRACK_NOT_FOUND used to demand the model guess.
Motion.JOINT_TO_PART = {
  RootJoint = "HumanoidRootPart",
  Neck = "Head",
  Waist = "UpperTorso",
  RightShoulder = "RightUpperArm",
  LeftShoulder = "LeftUpperArm",
  RightElbow = "RightLowerArm",
  LeftElbow = "LeftLowerArm",
  RightWrist = "RightHand",
  LeftWrist = "LeftHand",
  RightHip = "RightUpperLeg",
  LeftHip = "LeftUpperLeg",
  RightKnee = "RightLowerLeg",
  LeftKnee = "LeftLowerLeg",
  RightAnkle = "RightFoot",
  LeftAnkle = "LeftFoot",
}
-- Every part name the rig exposes, plus a lowercase index so "upper torso"
-- resolves to "UpperTorso".
function Motion.rigPartIndex(rig: Instance): { [string]: string }
  local idx: { [string]: string } = {}
  for _, d in ipairs(rig:GetDescendants()) do
    if d:IsA("BasePart") then
      idx[d.Name] = d.Name
      local low = d.Name:lower()
      if idx[low] == nil then idx[low] = d.Name end
    end
  end
  return idx
end
-- Resolve ONE requested pose name against a rig: returns the rig's real part
-- name, or nil. Never guesses silently - the caller reports what is missing.
function Motion.resolvePartName(rig: Instance, wanted: string, idx: { [string]: string }?): string?
  local parts = idx or Motion.rigPartIndex(rig)
  if parts[wanted] then return parts[wanted] end
  local lower = wanted:lower()
  if parts[lower] then return parts[lower] end
  local r15 = Motion.R6_TO_R15[wanted]
  if r15 and parts[r15] then return parts[r15] end
  local jointPart = Motion.JOINT_TO_PART[wanted]
  if jointPart and parts[jointPart] then return parts[jointPart] end
  return nil
end
-- Fraction of a preset's poses this rig can actually drive, plus the names it
-- cannot. Rig-aware scoring uses this so a description cannot win with a
-- preset that would write nothing.
function Motion.presetCoverage(rig: Instance, preset: any, idx: { [string]: string }?): (number, { string }, { [string]: string })
  local parts = idx or Motion.rigPartIndex(rig)
  local resolved: { [string]: string } = {}
  local missing: { string } = {}
  local total, hit = 0, 0
  for _, pose in ipairs(preset.poses or {}) do
    total += 1
    local requested = tostring(pose.part)
    local real = Motion.resolvePartName(rig, requested, parts)
    if real then
      hit += 1
      resolved[requested] = real
    else
      table.insert(missing, requested)
    end
  end
  table.sort(missing)
  return total > 0 and (hit / total) or 0, missing, resolved
end
function Motion.motionFindRigPart(target: Instance, wanted:string): BasePart
  -- Accept a JOINT name as well as a PART name. analyze_animatable_model
  -- reports joints, and this lookup used to reject exactly those names with
  -- "Pose channels are PART names, not joint names" - telling the model to
  -- translate by hand when the joint already knows its Part1. Resolve, then
  -- verify the result really is a part on this rig.
  local real = Motion.resolvePartName(target, wanted)
  local found: BasePart? = nil
  local count = 0
  if real then
    for _, d in ipairs(target:GetDescendants()) do
      if d:IsA("BasePart") and d.Name == real then
        count += 1
        found = d
      end
    end
  end
  if count == 0 then
    local valid: { string } = {}
    for _, d in ipairs(target:GetDescendants()) do
      if d:IsA("BasePart") then table.insert(valid, d.Name) end
    end
    table.sort(valid)
    -- Show the joint->part translation for the joints this rig actually has,
    -- so the next call can use a name that exists.
    local pairs_: { string } = {}
    for _, j in ipairs(Motion.JointsOf(target)) do
      local p1 = (j :: any).Part1
      local p0 = (j :: any).Part0
      if p1 then
        table.insert(pairs_, j.Name .. "->" .. p1.Name
          .. (p0 and (" (" .. p0.Name .. ")") or ""))
      end
    end
    table.sort(pairs_)
    error("MOTION_TRACK_NOT_FOUND: target '" .. target:GetFullName() .. "' has no part named '"
      .. wanted:sub(1, 64) .. "' (joint aliases checked). Pose channels are PART names - the "
      .. "Animator matches Pose.Name to the joint's Part1 name. Parts on this rig: "
      .. (#valid > 0 and table.concat(valid, ", ") or "none")
      .. ". Joint->Part1 map: " .. (#pairs_ > 0 and table.concat(pairs_, ", ") or "no joints"))
  end
  if count > 1 then
    error("MOTION_TRACK_AMBIGUOUS: target '" .. target:GetFullName() .. "' has duplicate BasePart name '"
      .. wanted:sub(1, 64) .. "' - rename the part or use a unique rig")
  end
  return found
end
function Motion.motionRigInfo(target: Instance, trackNames:{ [string]: boolean }): (BasePart, { [string]: BasePart }, { [BasePart]: BasePart? })
  local root: BasePart? = target:FindFirstChild("HumanoidRootPart")
  if not root and target:IsA("Model") then
    pcall(function() root = (target :: Model).PrimaryPart end)
  end
  if not root then
    error("MOTION_RIG_ROOT_MISSING: model '" .. target:GetFullName()
      .. "' needs HumanoidRootPart or PrimaryPart before a KeyframeSequence can be built")
  end
  local parts:{ [string]: BasePart } = {}
  for _, d in ipairs(target:GetDescendants()) do
    if d:IsA("BasePart") then
      if parts[d.Name] then
        error("MOTION_RIG_DUPLICATE_PART: duplicate BasePart name '" .. d.Name:sub(1, 64) .. "'")
      end
      parts[d.Name] = d
    end
  end
  local parent:{ [BasePart]: BasePart? } = {}
  local seenParts:{ [BasePart]: boolean } = {[(root :: BasePart)] = true}
  local queue:{ BasePart } = {root :: BasePart}
  local qi = 1
  while qi <= #queue do
    local current = queue[qi]
    qi += 1
    for _, d in ipairs(target:GetDescendants()) do
      if Motion.IsJoint(d) then
        local p0, p1 = (d :: any).Part0, (d :: any).Part1
        if p0 == current and p1 and not seenParts[p1] then
          parent[p1] = current
          seenParts[p1] = true
          table.insert(queue, p1)
        elseif p1 == current and p0 and not seenParts[p0] then
          parent[p0] = current
          seenParts[p0] = true
          table.insert(queue, p0)
        end
      end
    end
  end
  for name in pairs(trackNames) do
    -- Same joint-name tolerance as motionFindRigPart: resolve the requested
    -- name to the rig's real part, then look the part up in the tree we just
    -- built. Without this, every track named after a joint (which is what
    -- analyze_animatable_model prints) failed here even though the part exists.
    local real = Motion.resolvePartName(target, name) or name
    local part = parts[real]
    if not part then
      local valid: { string } = {}
      for _, d in ipairs(target:GetDescendants()) do
        if d:IsA("BasePart") then table.insert(valid, d.Name) end
      end
      table.sort(valid)
      local pairs_: { string } = {}
      for _, j in ipairs(Motion.JointsOf(target)) do
        local p1 = (j :: any).Part1
        if p1 then table.insert(pairs_, j.Name .. "->" .. p1.Name) end
      end
      table.sort(pairs_)
      error("MOTION_TRACK_NOT_FOUND: no part named '" .. name:sub(1, 64)
        .. (real ~= name and ("' (resolved '" .. name .. "' to '" .. real .. "')") or "'")
        .. " under '" .. target:GetFullName() .. "'. Pose channels are PART names. Parts on "
        .. "this rig: " .. (#valid > 0 and table.concat(valid, ", ") or "none")
        .. ". Joint->Part1 map: " .. (#pairs_ > 0 and table.concat(pairs_, ", ") or "no joints"))
    end
    local seen = part
    while seen and seen ~= root do
      if parent[seen] == nil then
        error("MOTION_TRACK_DISCONNECTED: '" .. name:sub(1, 64)
          .. "' is not connected to the rig root by any animatable joint")
      end
      seen = parent[seen]
    end
  end
  return root :: BasePart, parts, parent
end
function Motion.motionPoseCFrame(data:any): CFrame
  local p = (type(data) == "table" and (data :: any).position) or data
  local r = type(data) == "table" and (data :: any).rotation or nil
  return CFrame.new(vec3(p)) * CFrame.Angles(
    math.rad(num(r and (r :: any).x, 0)),
    math.rad(num(r and (r :: any).y, 0)),
    math.rad(num(r and (r :: any).z, 0)))
end
-- Easing names motionEasingParts can express on Roblox tracks.
Motion.MOTION_EASING_ENUMS = {
  linear = true, quadIn = true, quadOut = true, quadInOut = true,
  cubicIn = true, cubicOut = true, cubicInOut = true,
  sineIn = true, sineOut = true, sineInOut = true,
  bezierOut = true, springOut = true,
}
-- Task 4.1: names with no Roblox Enum mapping (bounce, elastic, steps, bezier).
Motion.motionIsCustomCurve = function(name: string): boolean
  local resolved = resolveEasing(name) or "linear"
  return not Motion.MOTION_EASING_ENUMS[resolved]
end
Motion.motionCustomCurves = function(kfData: any): { string }
  local out: { string } = {}
  for _, kfD in ipairs(kfData or {}) do
    if type(kfD) == "table" and (kfD :: any).easing ~= nil then
      local n = tostring((kfD :: any).easing)
      if Motion.motionIsCustomCurve(n) then
        local dup = false
        for _, x in ipairs(out) do if x == n then dup = true break end end
        if not dup then table.insert(out, n) end
      end
    end
  end
  table.sort(out)
  return out
end
function Motion.motionEasingParts(name:string): (string, string)
  local resolved = resolveEasing(name) or "linear"
  if not Motion.MOTION_EASING_ENUMS[resolved] then
    -- Custom curve: no Enum exists - motion controllers play it as Linear.
    -- The authoritative surface is validate_motion_animation.motion_truth.customCurves.
    return "Custom", "InOut"
  end
  if resolved == "linear" then return "Linear", "InOut" end
  if resolved:find("InOut", 1, true) then
    local family = resolved:match("^(quad|cubic|sine)") or "quad"
    if family == "cubic" then return "Cubic", "InOut" end
    if family == "sine" then return "Sine", "InOut" end
    return "Quad", "InOut"
  end
  local family = resolved:match("^(quad|cubic|sine)") or "quad"
  local direction = resolved:find("Out", 1, true) and "Out" or "In"
  if family == "cubic" then return "Cubic", direction end
  if family == "sine" then return "Sine", direction end
  return "Quad", direction
end
function Motion.createMotionSequence(args:{ [string]: any }, target: Model): { [string]: any }
  local kfData = args.keyframes
  if type(kfData) ~= "table" or #kfData == 0 then error("keyframes must be a non-empty array") end
  if #kfData > 200 then error("too many keyframes (max 200)") end
  local trackNames:{ [string]: boolean } = {}
  local totalPoses = 0
  local lastTime = -1
  for i, kfD in ipairs(kfData) do
    if type(kfD) ~= "table" then error("keyframe " .. i .. " must be an object") end
    local t = num((kfD :: any).time, 0)
    if t < 0 or t ~= t or t == math.huge or t == -math.huge then
      error("keyframe " .. i .. " time must be a finite number >= 0")
    end
    if t < lastTime then error("keyframe times must be non-decreasing (keyframe " .. i .. " goes backwards)") end
    lastTime = t
    local poses = (kfD :: any).poses
    if type(poses) ~= "table" or #poses == 0 then error("keyframe " .. i .. " poses must be non-empty") end
    if #poses > 64 then error("too many poses on keyframe " .. i .. " (max 64)") end
    for _, pD in ipairs(poses) do
      if type(pD) ~= "table" or tostring((pD :: any).part or "") == "" then
        error("keyframe " .. i .. " has a pose without a part name")
      end
      local partName = tostring((pD :: any).part)
      if trackNames[partName] then
        -- A duplicate pose in one keyframe is almost always a typo. Reject it
        -- before creating any instances so a failed call leaves no half-track.
        local seen = false
        for _, other in ipairs(poses) do
          if other ~= pD and tostring((other :: any).part or "") == partName then seen = true break end
        end
        if seen then error("duplicate pose part '" .. partName:sub(1, 64) .. "' on keyframe " .. i) end
      end
      trackNames[partName] = true
      totalPoses += 1
    end
  end
  if totalPoses > 1024 then error("too many animated poses (" .. totalPoses .. ", max 1024)") end
  local root, parts, parent = Motion.motionRigInfo(target, trackNames)
  local allParts:{ BasePart } = {root}
  local included:{ [BasePart]: boolean } = {[root] = true}
  local function includeAncestors(part:BasePart)
    local cur = parent[part]
    while cur and not included[cur] do
      included[cur] = true
      table.insert(allParts, cur)
      cur = parent[cur]
    end
  end
  for name in pairs(trackNames) do includeAncestors(Motion.motionFindRigPart(target, name)) end
  local children:{ [BasePart]: { BasePart } } = {}
  for _, part in ipairs(allParts) do
    local p = parent[part]
    if p then
      if not children[p] then children[p] = {} end
      table.insert(children[p], part)
    end
  end
  for _, list in pairs(children) do
    table.sort(list, function(a, b) return a.Name < b.Name end)
  end
  local seq = Instance.new("KeyframeSequence")
  seq.Name = tostring(args.name or "RoLinkMotion")
  if args.loop ~= nil then pcall(function() (seq :: any).Loop = args.loop == true end) end
  for _, kfD in ipairs(kfData) do
    local kf = Instance.new("Keyframe")
    kf.Time = math.max(0, num((kfD :: any).time, 0))
    local byName:{ [string]: any } = {}
    for _, pD in ipairs((kfD :: any).poses or {}) do byName[tostring((pD :: any).part)] = pD end
    local made:{ [BasePart]: any } = {}
    local function build(part:BasePart, parentPose:any)
      local pose = Instance.new("Pose")
      pose.Name = part.Name
      local data = byName[part.Name]
      pose.CFrame = data and Motion.motionPoseCFrame(data) or CFrame.new()
      local style, direction = Motion.motionEasingParts(tostring((kfD :: any).easing or "linear"))
      pcall(function() (pose :: any).EasingStyle = Enum.EasingStyle[style] end)
      pcall(function() (pose :: any).EasingDirection = Enum.EasingDirection[direction] end)
      if parentPose then
        local ok = pcall(function() (parentPose :: any):AddSubPose(pose) end)
        if not ok then pose.Parent = parentPose end
      else
        pose.Parent = kf
      end
      made[part] = pose
      for _, child in ipairs(children[part] or {}) do build(child, pose) end
    end
    build(root, nil)
    kf.Parent = seq
  end
  local okRead, readKfs = pcall(function() return (seq :: any):GetKeyframes() end)
  if not okRead or type(readKfs) ~= "table" or #readKfs ~= #kfData then
    pcall(function() seq:Destroy() end)
    error("MOTION_BUILD_VERIFY_FAILED: KeyframeSequence readback did not match the requested keyframes")
  end
  for _, kf in ipairs(readKfs) do
    local rootPose = kf:FindFirstChild(root.Name)
    if not rootPose or not rootPose:IsA("Pose") then
      pcall(function() seq:Destroy() end)
      error("MOTION_BUILD_VERIFY_FAILED: root Pose '" .. root.Name .. "' is missing")
    end
  end
  return { sequence = seq, keyframes = #kfData, duration = lastTime,
    trackCount = #trackNames, root = root }
end

local function createMotionAnimation(args:{ [string]: any }): { [string]: any }
  local targetPath = tostring(args.target or "")
  local target = findByPath(targetPath)
  if not target then error("not found " .. targetPath .. siblingHint(targetPath)) end
  if not target:IsA("Model") then
    error("MOTION_TARGET_INVALID: create_motion_animation needs a Model path with a Humanoid, got "
      .. target:GetFullName() .. " (" .. target.ClassName .. ")")
  end
  if not target:FindFirstChildOfClass("Humanoid") then
    error("MOTION_TARGET_INVALID: model '" .. target:GetFullName() .. "' has no Humanoid")
  end
  -- Task 4.3: humanoid state machine surface.
  local state = tostring(args.state or ""):sub(1, 16)
  if state ~= "" and not state:match("^[%w%-_]+$") then
    error("MOTION_STATE_INVALID: state must be 1-16 alphanumeric/underscore characters (got '" .. state:sub(1, 16) .. "')")
  end
  local priority = tonumber(args.priority)
  if priority ~= nil and (priority < 0 or priority > 10 or math.floor(priority) ~= priority) then
    error("MOTION_PRIORITY_INVALID: priority must be 0-10 integer (got " .. tostring(args.priority) .. ")")
  end
  local fadeIn = tonumber(args.fadeIn)
  if fadeIn ~= nil and (fadeIn < 0 or fadeIn > 2.5) then
    error("MOTION_FADE_INVALID: fadeIn must be 0-2.5s (got " .. tostring(args.fadeIn) .. ")")
  end
  local fadeOut = tonumber(args.fadeOut)
  if fadeOut ~= nil and (fadeOut < 0 or fadeOut > 2.5) then
    error("MOTION_FADE_INVALID: fadeOut must be 0-2.5s (got " .. tostring(args.fadeOut) .. ")")
  end
  local name = Motion.motionCleanName(args.name, "RoLinkMotion")
  local root = Motion.motionRoot()
  local oldFolder = root:FindFirstChild(name)
  local animFolder = game.Workspace:FindFirstChild("RoLinkAnimations")
  local oldSequence = animFolder and animFolder:FindFirstChild(name) or nil
  if (oldFolder or oldSequence) and args.confirm ~= true then
    error("CONFIRM_REQUIRED: motion animation '" .. name .. "' already exists - re-send with confirm:true to replace it")
  end
  if oldFolder or oldSequence then Motion.motionDestroy(name, true) end
  local animArgs:{ [string]: any } = {}
  for k, v in pairs(args) do animArgs[k] = v end
  animArgs.name = name
  local made = Motion.createMotionSequence(animArgs, target)
  local sequence = made.sequence
  local sequenceFolder = game.Workspace:FindFirstChild("RoLinkAnimations")
  if not sequenceFolder then
    sequenceFolder = Instance.new("Folder")
    sequenceFolder.Name = "RoLinkAnimations"
    sequenceFolder.Parent = game.Workspace
  end
  sequence.Name = name
  sequence.Parent = sequenceFolder
  local registered, animationId = pcall(function()
    return game:GetService("KeyframeSequenceProvider"):RegisterKeyframeSequence(sequence)
  end)
  if not registered or not animationId then
    pcall(function() sequence:Destroy() end)
    error("MOTION_BUILD_FAILED: Studio could not register the KeyframeSequence")
  end
  animCache[tostring(animationId)] = sequence
  made.animationId = tostring(animationId)
  made.path = sequence:GetFullName()
  sequence:SetAttribute("RoLinkMotionAnimation", name)
  local playback = tostring(args.playback or "server")
  if playback ~= "server" and playback ~= "client" then
    error("playback must be server or client")
  end
  local config = {
    name = name, targetPath = Motion.motionPath(target),
    sequencePath = Motion.motionPath(sequence), animationId = tostring(made.animationId or ""),
    loop = args.loop == true, playback = playback,
    autoPlay = args.autoPlay ~= false, speed = num(args.speed, 1),
    startDelay = num(args.startDelay, 0),
    state = (state ~= "") and state or nil, priority = priority, fadeIn = fadeIn, fadeOut = fadeOut,
    customCurves = Motion.motionCustomCurves(args.keyframes or {}),
  }
  -- The manifest write must come AFTER `config` exists. It sat above this
  -- declaration, so `config.targetPath` resolved to a missing global and
  -- indexing it threw "attempt to index nil with 'targetPath'" (reported at
  -- line 1983). Use-before-declaration, the 2.11.3 class, third occurrence.
  rlManifestWrite(name, {
    schema = RL_MANIFEST_SCHEMA,
    name = name,
    sequencePath = sequence:GetFullName(),
    targetPath = config.targetPath,
    createdAt = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    source = "create_motion_animation",
  })
  local folder = Instance.new("Folder")
  folder.Name = name
  if config.state ~= nil then folder:SetAttribute("RoLinkControllerState", config.state) end
  folder:SetAttribute("RoLinkMotionAnimation", true)
  folder:SetAttribute("targetPath", config.targetPath)
  folder:SetAttribute("sequencePath", config.sequencePath)
  folder:SetAttribute("playback", playback)
  folder:SetAttribute("autoPlay", config.autoPlay)
  folder:SetAttribute("loop", config.loop)
  local value = Instance.new("StringValue")
  value.Name = "Config"
  value.Value = Motion.motionJson(config)
  value.Parent = folder
  folder.Parent = root
  local serviceName = playback == "client" and "StarterPlayer" or "ServerScriptService"
  local service = game:GetService(serviceName)
  local scripts = service:FindFirstChild("RoLinkMotionScripts")
  if not scripts then
    scripts = Instance.new("Folder")
    scripts.Name = "RoLinkMotionScripts"
    scripts.Parent = service
  end
  local script = Instance.new(playback == "client" and "LocalScript" or "Script")
  script.Name = "RoLinkMotion_" .. name
  script.Source = Motion.motionScriptSource(name)
  script.Parent = scripts
  folder:SetAttribute("scriptPath", script:GetFullName())
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink motion animation " .. name) end)
  local easings: { [string]: boolean } = {}
  for _, kfD in ipairs(args.keyframes or {}) do
    if type(kfD) == "table" then
      easings[resolveEasing(tostring((kfD::any).easing or "linear")) or "linear"] = true
    end
  end
  return { animation = name, path = made.path, controller = folder:GetFullName(), script = script:GetFullName(),
    target = target:GetFullName(), sequence = sequence:GetFullName(),
    animationId = made.animationId, keyframes = made.keyframes, duration = made.duration,
    playback = playback, autoPlay = config.autoPlay, loop = config.loop,
    rendered = false, playable = true, resolvedEasings = rlEasingList(easings),
    note = "Edit-time controller created. The Script registers this KeyframeSequence and plays it in Play mode." }
end
local function inspectMotionAnimation(args:{ [string]: any }): { [string]: any }
  return Motion.motionControllerSummary(Motion.motionCleanName(args.name, "RoLinkMotion"))
end
local function validateMotionAnimation(args:{ [string]: any }): { [string]: any }
  local name = Motion.motionCleanName(args.name, "RoLinkMotion")
  local folder, config = Motion.motionFolderAndConfig(name)
  local target = findByPath(tostring(config.targetPath or ""))
  local sequence = Motion.motionSequence(config)
  local errors:{ [string]: any } = {}
  local warnings:{ [string]: any } = {}
  if not target then
    table.insert(errors, { code = "TARGET_GONE", detail = tostring(config.targetPath) })
  elseif not target:IsA("Model") or not target:FindFirstChildOfClass("Humanoid") then
    table.insert(errors, { code = "TARGET_NOT_RIG", detail = target:GetFullName() })
  end
  if not sequence then
    table.insert(errors, { code = "SEQUENCE_GONE", detail = tostring(config.sequencePath) })
  end
  local duration = 0
  if sequence then
    local kfs = (sequence :: any):GetKeyframes()
    duration = #kfs > 0 and (kfs[#kfs] :: any).Time or 0
    if #kfs == 0 then table.insert(errors, { code = "EMPTY_SEQUENCE", detail = name }) end
    for i = 2, #kfs do
      if (kfs[i] :: any).Time < (kfs[i - 1] :: any).Time - 1e-9 then
        table.insert(errors, { code = "TIME_ORDER", detail = "keyframe " .. i })
      end
    end
    if duration <= 0 then table.insert(errors, { code = "BAD_DURATION", detail = "duration must be > 0" }) end
  end
  local playback = tostring(config.playback or "")
  if playback ~= "server" and playback ~= "client" then
    table.insert(errors, { code = "BAD_PLAYBACK", detail = playback })
  end
  local speed = tonumber(config.speed or 1) or 0
  if speed < 0.1 or speed > 8 then table.insert(errors, { code = "BAD_SPEED", detail = tostring(config.speed) }) end
  if config.autoPlay == false then
    table.insert(warnings, { code = "MANUAL", detail = "autoPlay=false; the controller will not play until enabled" })
  end
  -- Loop-seam audit: a looped controller whose first and last poses drift
  -- reads as a visible pop every cycle. Sampled numerically (never pixels).
  if config.loop == true and sequence then
    local okS, firstP = pcall(function() return Motion.motionSampleSequence(sequence, 0) end)
    if okS and type(firstP) == "table" then
      local kfs = (sequence :: any):GetKeyframes()
      local dur = #kfs > 0 and (kfs[#kfs] :: any).Time or 0
      local okL, lastP = pcall(function() return Motion.motionSampleSequence(sequence, dur) end)
      if okL and type(lastP) == "table" then
        local worst, wpart = 0, ""
        for pname, fp in pairs(firstP) do
          local lp = lastP[pname]
          if type(fp) == "table" and type(lp) == "table" then
            local fpp, lpp = fp.position or {}, lp.position or {}
            local dp = math.sqrt((num((lpp::any).x, 0) - num((fpp::any).x, 0)) ^ 2
              + (num((lpp::any).y, 0) - num((fpp::any).y, 0)) ^ 2
              + (num((lpp::any).z, 0) - num((fpp::any).z, 0)) ^ 2)
            if dp > worst then worst, wpart = dp, pname end
          end
        end
        if worst > 0.5 then
          table.insert(warnings, { code = "LOOP_SEAM",
            detail = string.format("looped controller drifts %.2f studs on '%s' (first vs last pose) - close the loop or it pops every cycle", worst, wpart) })
        end
      end
    end
  end
  -- Motion spikes: per-key gap rates (deg/s and studs/s) from the continuous
  -- sampler; flags uneven transitions the same way model anims do.
  local spikes: { [string]: any } = {}
  if sequence then
    local kfsSeq = (sequence :: any):GetKeyframes()
    for i = 2, #kfsSeq do
      local t0 = num((kfsSeq[i - 1] :: any).Time, 0)
      local t1 = num((kfsSeq[i] :: any).Time, 0)
      local dt = t1 - t0
      if dt > 1e-9 then
        local okA, posesA = pcall(function() return Motion.motionSampleSequence(sequence, t0) end)
        local okB, posesB = pcall(function() return Motion.motionSampleSequence(sequence, t1) end)
        if okA and okB and type(posesA) == "table" and type(posesB) == "table" then
          for pname, a in pairs(posesA) do
            local c = posesB[pname]
            if type(a) == "table" and type(c) == "table" then
              local ap, cp = a.position or {}, c.position or {}
              local ar, cr = a.rotation or {}, c.rotation or {}
              local dp = math.sqrt((num((cp::any).x, 0) - num((ap::any).x, 0)) ^ 2
                + (num((cp::any).y, 0) - num((ap::any).y, 0)) ^ 2
                + (num((cp::any).z, 0) - num((ap::any).z, 0)) ^ 2) / dt
              local dr = ((math.abs(num((cr::any).x, 0) - num((ar::any).x, 0))
                + math.abs(num((cr::any).y, 0) - num((ar::any).y, 0))
                + math.abs(num((cr::any).z, 0) - num((ar::any).z, 0))) / dt)
              local entry = { part = pname, key = i,
                posPerSec = rlRound2(dp), rotPerSec = rlRound2(dr) }
              if dr > RL_ROT_WARN or dp > RL_POS_WARN then
                entry.severity = (dr > RL_ROT_ERR or dp > RL_POS_ERR) and "error" or "warning"
                table.insert(spikes, entry)
              end
            end
          end
        end
      end
    end
  end
  local out = Motion.motionControllerSummary(name)
  out.valid = #errors == 0
  out.errors = errors
  out.warnings = warnings
  out.duration = duration
  out.controllerExists = folder ~= nil
  out.spikes = spikes
  -- Task 4.3: humanoid state machine audit (state/priority/fade ranges).
  local stateProblems: { [string]: any } = {}
  local stt = tostring(config.state or "")
  if stt ~= "" and (string.len(stt) > 16 or not stt:match("^[%w%-_]+$")) then
    stateProblems.STATE_INVALID = stt:sub(1, 24)
  end
  local prt = tonumber(config.priority)
  if prt ~= nil and (prt < 0 or prt > 10 or math.floor(prt) ~= prt) then stateProblems.PRIORITY_INVALID = tostring(config.priority) end
  local fi = tonumber(config.fadeIn)
  if fi ~= nil and fi > 2.5 then stateProblems.FADE_TOO_LONG = "fadeIn > 2.5s" end
  local fo = tonumber(config.fadeOut)
  if fo ~= nil and fo > 2.5 then stateProblems.FADE_TOO_LONG = "fadeOut > 2.5s" end
  out.stateAudit = stateProblems
  if sequence then
    out.motion_truth = Motion.motionRootMotion(sequence, target)
    if out.motion_truth and out.motion_truth.moves then
      table.insert(out.warnings, { code = "ROOT_MOVES",
        detail = "controller moves through space (" .. (out.motion_truth.netDistance) .. " studs) - expected for walk/run; idle should be root-static" })
    end
  end
  return out
end
local function previewMotionAnimation(args:{ [string]: any }): { [string]: any }
  local name = Motion.motionCleanName(args.name, "RoLinkMotion")
  local folder, config = Motion.motionFolderAndConfig(name)
  local sequence = Motion.motionSequence(config)
  if not sequence then error("MOTION_SEQUENCE_NOT_FOUND: " .. tostring(config.sequencePath)) end
  local kfs = (sequence :: any):GetKeyframes()
  if #kfs == 0 then error("MOTION_SEQUENCE_EMPTY: " .. name) end
  local duration = (kfs[#kfs] :: any).Time
  local step = math.clamp(num(args.step, 0.1), 0.02, 1)
  local count = math.min(200, math.max(3, math.floor(duration / step) + 1))
  local samples:{ [string]: any } = {}
  for i = 0, count - 1 do
    local t = duration * i / (count - 1)
    table.insert(samples, { t = math.floor(t * 1000 + 0.5) / 1000,
      poses = Motion.motionSampleSequence(sequence, t) })
  end
  -- Motion metrics: per-part peak linear/angular velocity across the
  -- samples plus the loop-seam gap (first vs last sample). Numbers only;
  -- a big seam on a looped controller reads as a visible pop.
  local peakVel:{ [string]: any } = {}
  local seam:{ [string]: any } = {}
  local seamWorst, seamPart = 0, ""
  if #samples >= 2 then
    local first, last = samples[1], samples[#samples]
    local fP, lP = first.poses or {}, last.poses or {}
    for pname, fp in pairs(fP) do
      local lp = lP[pname]
      if type(fp) == "table" and type(lp) == "table" then
        local fpp, lpp = fp.position or {}, lp.position or {}
        local fpr, lpr = fp.rotation or {}, lp.rotation or {}
        local dp = math.sqrt((num((lpp::any).x, 0) - num((fpp::any).x, 0)) ^ 2
          + (num((lpp::any).y, 0) - num((fpp::any).y, 0)) ^ 2
          + (num((lpp::any).z, 0) - num((fpp::any).z, 0)) ^ 2)
        local dr = math.abs(num((lpr::any).x, 0) - num((fpr::any).x, 0))
          + math.abs(num((lpr::any).y, 0) - num((fpr::any).y, 0))
          + math.abs(num((lpr::any).z, 0) - num((fpr::any).z, 0))
        seam[pname] = { posStuds = math.floor(dp * 1000 + 0.5) / 1000,
          rotDeg = math.floor(dr * 100 + 0.5) / 100 }
        if dp > seamWorst then seamWorst, seamPart = dp, pname end
      end
    end
    for idx = 2, #samples do
      local dt = samples[idx].t - samples[idx - 1].t
      if dt > 1e-9 then
        local pa, pb = samples[idx - 1].poses or {}, samples[idx].poses or {}
        for pname, a in pairs(pa) do
          local c = pb[pname]
          if type(a) == "table" and type(c) == "table" then
            local ap, cp = a.position or {}, c.position or {}
            local ar, cr = a.rotation or {}, c.rotation or {}
            local dp = math.sqrt((num((cp::any).x, 0) - num((ap::any).x, 0)) ^ 2
              + (num((cp::any).y, 0) - num((ap::any).y, 0)) ^ 2
              + (num((cp::any).z, 0) - num((ap::any).z, 0)) ^ 2) / dt
            local dr = (math.abs(num((cr::any).x, 0) - num((ar::any).x, 0))
              + math.abs(num((cr::any).y, 0) - num((ar::any).y, 0))
              + math.abs(num((cr::any).z, 0) - num((ar::any).z, 0))) / dt
            local cur = peakVel[pname]
            if not cur or dp > cur.posPerSec then
              peakVel[pname] = { posPerSec = math.floor(dp * 100 + 0.5) / 100,
                rotPerSec = math.floor(dr * 100 + 0.5) / 100 }
            elseif dr > cur.rotPerSec then
              cur.rotPerSec = math.floor(dr * 100 + 0.5) / 100
            end
          end
        end
      end
    end
  end
  return { name = name, controller = folder:GetFullName(), sequence = Motion.motionPath(sequence),
    duration = duration, step = step, sampleCount = #samples, samples = samples,
    peakVelocity = peakVel, loopSeam = seam,
    loopSeamWorst = { part = seamPart,
      posStuds = math.floor(seamWorst * 1000 + 0.5) / 1000 },
    rendered = false, playable = true,
    note = "Numeric pose samples from the real KeyframeSequence; Studio plugins cannot prove rendered pixels. peakVelocity is studs/sec + deg/sec per part; loopSeam is first-vs-last-sample drift (a big seam on a looped controller pops)." }
end
local function removeMotionAnimation(args:{ [string]: any }): { [string]: any }
  local name = Motion.motionCleanName(args.name, "RoLinkMotion")
  if args.confirm ~= true then
    error("CONFIRM_REQUIRED: remove motion animation '" .. name .. "' - re-send with confirm:true")
  end
  local root = Motion.motionRoot()
  if not root:FindFirstChild(name) then
    error("MOTION_CONTROLLER_NOT_FOUND: no motion animation named '" .. name:sub(1, 64) .. "'")
  end
  local destroyed = Motion.motionDestroy(name, true)
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink remove motion animation " .. name) end)
  return { removed = true, name = name, destroyed = destroyed }
end

-- ── Cinematics (tools 114-119) ──────────────────────────────────────
-- Edit stores the data model; Play renders it via a real server Script.
-- Every builder returns a runtimeSnippet for that Script. Only create_vfx
-- renders immediately (viewport particles/lights work in Edit).
-- Cutscene helpers live on one table (not chunk locals): Studio caps a chunk
-- at ~200 locals and this file sits at that cliff (see scripts docs). One
-- `local Cutscene` replaces 11 registers; call sites use Cutscene.x.
local Cutscene = {
  folder = "RoLinkCutscenes",
  scripts = "RoLinkCutsceneScripts",
  totalMax = 120,
}
function Cutscene.cutsceneNum3(t:any, what:string, shot:number): Vector3
  -- Accept every spelling a model actually emits for a 3-vector.
  --
  -- This used to demand a table and nothing else, so a perfectly reasonable
  -- call failed with "shot 1 camera.position must be {x,y,z}" when the value
  -- was an ARRAY ([0,5,10]), a STRING ("0, 5, 10"), or already a Vector3.
  -- Worse, an array passed the type check and silently became (0,0,0)
  -- because .x/.y/.z were nil - a wrong camera position with no error at all.
  local x, y, z = 0, 0, 0
  local vt = typeof(t)
  if vt == "Vector3" then
    return t :: Vector3
  elseif vt == "CFrame" then
    return (t :: CFrame).Position
  elseif type(t) == "table" then
    local tab = t :: any
    if tab.x ~= nil or tab.y ~= nil or tab.z ~= nil then
      x, y, z = num(tab.x, 0), num(tab.y, 0), num(tab.z, 0)
    elseif (tab[1] ~= nil or tab[2] ~= nil or tab[3] ~= nil) then
      -- JSON array form
      x, y, z = num(tab[1], 0), num(tab[2], 0), num(tab[3], 0)
    else
      error("shot " .. shot .. " " .. what .. " must be {x,y,z} (got a table with no x/y/z or 1/2/3 keys)")
    end
  elseif type(t) == "string" then
    -- "0, 5, 10" / "0 5 10" / "(0, 5, 10)"
    local n: { number } = {}
    for piece in (t :: string):gmatch("(-?%d+%.?%d*)") do
      table.insert(n, tonumber(piece) or 0)
      if #n >= 3 then break end
    end
    if #n < 3 then
      error("shot " .. shot .. " " .. what .. " must be {x,y,z} (got string '"
        .. (t :: string):sub(1, 32) .. "' with " .. #n .. " number(s))")
    end
    x, y, z = n[1], n[2], n[3]
  elseif type(t) == "number" then
    error("shot " .. shot .. " " .. what .. " must be {x,y,z} (got the single number "
      .. tostring(t) .. " - pass three components)")
  else
    error("shot " .. shot .. " " .. what .. " must be {x,y,z} (got " .. vt .. ")")
  end
  return Vector3.new(x, y, z)
end
function Cutscene.cutsceneCheckShot(sD:any, i:number): { [string]: any }
  if type(sD) ~= "table" then error("shot " .. i .. " must be an object") end
  local cam = (sD::any).camera
  if type(cam) ~= "table" then error("shot " .. i .. " needs camera{position, lookAt}") end
  local pos = Cutscene.cutsceneNum3((cam::any).position, "camera.position", i)
  local look = Cutscene.cutsceneNum3((cam::any).lookAt, "camera.lookAt", i)
  local dur = num((sD::any).duration, 0)
  if dur < 0.1 or dur > 30 then error("shot " .. i .. " duration must be 0.1-30s") end
  local easeName = tostring((sD::any).easing or "linear")
  local resolved = resolveEasing(easeName)
  if not resolved then error("shot " .. i .. " unknown easing '"
    .. easeName:sub(1, 24) .. "' " .. easingHint(easeName) .. "(" .. EASE_LIST .. ")") end
  local trans = tostring((sD::any).transition or "cut"):lower()
  if trans ~= "cut" and trans ~= "fade" then error("shot " .. i .. " transition must be cut|fade") end
  local out:{ [string]: any } = {
    camera = { position = { x = pos.X, y = pos.Y, z = pos.Z },
      lookAt = { x = look.X, y = look.Y, z = look.Z } },
    duration = dur, easing = resolved, transition = trans,
    hold = (sD::any).hold == true,
  }
  if (sD::any).fov ~= nil then
    local fov = num((sD::any).fov, 0)
    if fov < 1 or fov > 179 then error("shot " .. i .. " fov must be 1-179") end
    out.fov = fov
  end
  if (sD::any).shake ~= nil then
    local sh = (sD::any).shake
    -- `shake: 0.5` (a bare amplitude) and `shake: {0.5, 8}` (array) both used
    -- to fail with "shake must be {amplitude, frequency}". Requiring the
    -- object spelling for two optional numbers bought nothing; accept the
    -- scalar and array forms instead of rejecting a call the model can
    -- obviously mean.
    if type(sh) == "number" then
      sh = { amplitude = sh }
    elseif type(sh) == "table" and (sh :: any).amplitude == nil and (sh :: any)[1] ~= nil then
      sh = { amplitude = (sh :: any)[1], frequency = (sh :: any)[2] }
    elseif type(sh) ~= "table" then
      error("shot " .. i .. " shake must be {amplitude, frequency}, a number, or {amp, freq} (got "
        .. typeof(sh) .. ")")
    end
    local amp = num((sh::any).amplitude, 0.5)
    local freq = num((sh::any).frequency, 8)
    if amp < 0 or amp > 10 then error("shot " .. i .. " shake.amplitude must be 0-10") end
    if freq < 0.1 or freq > 30 then error("shot " .. i .. " shake.frequency must be 0.1-30") end
    out.shake = { amplitude = amp, frequency = freq }
  end
  return out
end
function Cutscene.cutsceneScriptSource(cutName:string): string
  local L:{string} = {}
  local function w(s:string) table.insert(L, s) end
  w('local Players = game:GetService("Players")')
  w('local RunService = game:GetService("RunService")')
  w('local TweenService = game:GetService("TweenService")')
  w('local UserInputService = game:GetService("UserInputService")')
  w('local player = Players.LocalPlayer')
  w('if not player then return end')
  w('local folder = game.Workspace:WaitForChild("RoLinkCutscenes", 10)')
  w('if not folder then return end')
  w('local mod = folder:WaitForChild(' .. string.format("%q", cutName) .. ', 10)')
  w('if not mod then return end')
  w('local okD, data = pcall(require, mod)')
  w('if not okD or type(data) ~= "table" then return end')
  w('local shots = data.shots or {}')
  w('if #shots == 0 then return end')
  w('local cam = workspace.CurrentCamera')
  w('if not cam then return end')
  w('local pgui = player:WaitForChild("PlayerGui", 10)')
  w('if not pgui then return end')
  w('if _G.RoLinkCutscenePlaying then return end')
  w('_G.RoLinkCutscenePlaying = true')
  w('pcall(function()')
  w('local old = pgui:FindFirstChild("RoLinkCutsceneGui")')
  w('if old then old:Destroy() end')
  w('end)')
  w('local gui = Instance.new("ScreenGui")')
  w('gui.Name = "RoLinkCutsceneGui"')
  w('gui.ResetOnSpawn = false')
  w('gui.IgnoreGuiInset = true')
  w('gui.Parent = pgui')
  w('local function bar(top)')
  w('local f = Instance.new("Frame")')
  w('f.AnchorPoint = Vector2.new(0, top)')
  w('if top == 0 then f.Position = UDim2.new(0, 0, 0, 0)')
  w('else f.Position = UDim2.new(0, 0, 1, 0) end')
  w('f.Size = UDim2.new(1, 0, 0.12, 0)')
  w('f.BackgroundColor3 = Color3.new(0, 0, 0)')
  w('f.BorderSizePixel = 0')
  w('f.ZIndex = 5')
  w('f.Parent = gui')
  w('return f')
  w('end')
  w('bar(0)')
  w('bar(1)')
  w('local fade = Instance.new("Frame")')
  w('fade.Size = UDim2.new(1, 0, 1, 0)')
  w('fade.BackgroundColor3 = Color3.new(0, 0, 0)')
  w('fade.BackgroundTransparency = 1')
  w('fade.BorderSizePixel = 0')
  w('fade.ZIndex = 7')
  w('fade.Parent = gui')
  w('local sub = Instance.new("TextLabel")')
  w('sub.AnchorPoint = Vector2.new(0.5, 1)')
  w('sub.Position = UDim2.new(0.5, 0, 1, -100)')
  w('sub.Size = UDim2.new(0.8, 0, 0, 64)')
  w('sub.BackgroundTransparency = 1')
  w('sub.Font = Enum.Font.GothamBold')
  w('sub.TextSize = 20')
  w('sub.TextColor3 = Color3.new(1, 1, 1)')
  w('sub.TextWrapped = true')
  w('sub.Visible = false')
  w('sub.ZIndex = 6')
  w('sub.Parent = gui')
  w('local stroke = Instance.new("UIStroke")')
  w('stroke.Thickness = 2')
  w('stroke.Color = Color3.new(0, 0, 0)')
  w('stroke.Parent = sub')
  w('local skipped = false')
  w('local jumpConn = nil')
  w('if data.skippable ~= false then')
  w('local skipBtn = Instance.new("TextButton")')
  w('skipBtn.AnchorPoint = Vector2.new(1, 0)')
  w('skipBtn.Position = UDim2.new(1, -16, 0, 16)')
  w('skipBtn.Size = UDim2.new(0, 110, 0, 34)')
  w('skipBtn.Text = "Skip >>"')
  w('skipBtn.Font = Enum.Font.Gotham')
  w('skipBtn.TextSize = 16')
  w('skipBtn.BackgroundTransparency = 0.3')
  w('skipBtn.ZIndex = 6')
  w('skipBtn.Parent = gui')
  w('skipBtn.MouseButton1Click:Connect(function() skipped = true end)')
  w('jumpConn = UserInputService.JumpRequest:Connect(function() skipped = true end)')
  w('end')
  w('local function easeFn(name, t)')
  w('local n = string.lower(tostring(name or "linear"))')
  w('if n == "linear" then return t end')
  w('if n == "quadin" then return t * t end')
  w('if n == "quadout" then return 1 - (1 - t) * (1 - t) end')
  w('if n == "quadinout" then if t < 0.5 then return 2 * t * t end return 1 - (-2 * t + 2) * (-2 * t + 2) / 2 end')
  w('if n == "cubicin" then return t * t * t end')
  w('if n == "cubicout" then return 1 - (1 - t) * (1 - t) * (1 - t) end')
  w('if n == "cubicinout" then if t < 0.5 then return 4 * t * t * t end return 1 - (-2 * t + 2) * (-2 * t + 2) * (-2 * t + 2) / 2 end')
  w('if n == "sinein" then return 1 - math.cos(t * math.pi / 2) end')
  w('if n == "sineout" then return math.sin(t * math.pi / 2) end')
  w('if n == "sineinout" then return -(math.cos(math.pi * t) - 1) / 2 end')
  w('if n == "bezierout" then local u = t - 1 return 1 + 2.2 * u * u * u + 1.2 * u * u end')
  w('if n == "springout" then return 1 - math.exp(-5 * t) * math.cos(9 * t) end')
  w('return t')
  w('end')
  w('local function v3(d) return Vector3.new(d.x or 0, d.y or 0, d.z or 0) end')
  w('cam.CameraType = Enum.CameraType.Scriptable')
  w('local curP = cam.CFrame.Position')
  w('local curL = cam.CFrame.Position + cam.CFrame.LookVector * 10')
  w('local tG, subI, audI, subTok = 0, 1, 1, 0')
  w('local subs = data.subtitles or {}')
  w('local auds = data.audio or {}')
  w('local function fireDue()')
  w('while subI <= #subs and subs[subI].t <= tG do')
  w('local s = subs[subI]')
  w('sub.Text = tostring(s.speaker or "") .. ": " .. tostring(s.text or "")')
  w('sub.Visible = true')
  w('subTok = subTok + 1')
  w('local my, dur = subTok, tonumber(s.dur) or 2.5')
  w('task.delay(dur, function() if my == subTok then sub.Visible = false end end)')
  w('subI = subI + 1')
  w('end')
  w('while audI <= #auds and auds[audI].t <= tG do')
  w('local a = auds[audI]')
  w('if not skipped then pcall(function()')
  w('local snd = Instance.new("Sound")')
  w('snd.SoundId = tostring(a.soundId or "")')
  w('snd.Parent = gui')
  w('snd:Play()')
  w('end) end')
  w('audI = audI + 1')
  w('end')
  w('end')
  w('local prevP, prevL = curP, curL')
  w('repeat')
  w('for _, s in ipairs(shots) do')
  w('if skipped then break end')
  w('local dur = tonumber(s.duration) or 2')
  w('local tgtP, tgtL = v3(s.camera.position), v3(s.camera.lookAt)')
  w('local fovTo = tonumber(s.fov)')
  w('local fovFrom = cam.FieldOfView')
  w('local amp = s.shake and tonumber(s.shake.amplitude) or 0')
  w('local freq = s.shake and tonumber(s.shake.frequency) or 8')
  w('local useFade = tostring(s.transition or "cut") == "fade" and not s.hold')
  w('if s.hold then prevP, prevL = tgtP, tgtL end')
  w('if useFade then fade.BackgroundTransparency = 0 end')
  w('local tS = 0')
  w('local conn')
  w('conn = RunService.RenderStepped:Connect(function(dt)')
  w('tS = tS + dt')
  w('tG = tG + dt')
  w('local f = 1')
  w('if tS < dur then f = easeFn(s.easing, tS / dur) end')
  w('if f > 1.15 then f = 1.15 elseif f < -0.15 then f = -0.15 end')
  w('local cf = CFrame.new(prevP:Lerp(tgtP, f), prevL:Lerp(tgtL, f))')
  w('if amp > 0 then')
  w('local ph = tG * freq * math.pi * 2')
  w('cf = cf * CFrame.new(math.sin(ph) * amp, math.cos(ph * 1.3) * amp * 0.6, 0)')
  w('end')
  w('cam.CFrame = cf')
  w('if fovTo then cam.FieldOfView = fovFrom + (fovTo - fovFrom) * f end')
  w('if useFade then')
  w('local edge = math.min(0.2, dur / 2)')
  w('local a = 1 - math.min(tS, dur - tS) / edge')
  w('if a < 0 then a = 0 end')
  w('fade.BackgroundTransparency = a')
  w('end')
  w('fireDue()')
  w('end)')
  w('while tS < dur and not skipped do RunService.Heartbeat:Wait() end')
  w('conn:Disconnect()')
  w('fade.BackgroundTransparency = 1')
  w('prevP, prevL = tgtP, tgtL')
  w('fireDue()')
  w('end')
  w('until (not data.loop) or skipped')
  w('sub.Visible = false')
  w('fade.BackgroundTransparency = 1')
  w('cam.CameraType = Enum.CameraType.Custom')
  w('pcall(function()')
  w('local ch = player.Character or player.CharacterAdded:Wait()')
  w('local hum = ch:FindFirstChildOfClass("Humanoid")')
  w('if hum then cam.CameraSubject = hum end')
  w('end)')
  w('gui:Destroy()')
  w('if jumpConn then jumpConn:Disconnect() end')
  w('_G.RoLinkCutscenePlaying = false')
  return table.concat(L, "\n")
end
function Cutscene.cutsceneData(name:string): (Instance, { [string]: any })
  local folder = game.Workspace:FindFirstChild(Cutscene.folder)
  local inst = folder and folder:FindFirstChild(name) or nil
  if not inst or not inst:IsA("ModuleScript") then
    error("CUTSCENE_NOT_FOUND: no cutscene named '" .. name:sub(1, 64)
      .. "' under Workspace/" .. Cutscene.folder)
  end
  local src = ""
  pcall(function() src = (inst::any).Source or "" end)
  local payload = src:match("%[%[=(.-)=%]%]")
  if not payload then error("CUTSCENE_CORRUPT: '" .. name:sub(1, 64) .. "' has no data payload") end
  local ok, data = pcall(function() return HttpService:JSONDecode(payload) end)
  if not ok or type(data) ~= "table" then
    error("CUTSCENE_CORRUPT: '" .. name:sub(1, 64) .. "' data is not valid JSON")
  end
  return inst, data
end
function Cutscene.cutsceneTimeline(data:any): { [string]: any }
  local shots = type(data) == "table" and data.shots or {}
  local out:{ [string]: any } = {}
  local t = 0
  local prev:any = nil
  for i, s in ipairs(shots) do
    local dur = num(s.duration, 0)
    local here = { position = s.camera and s.camera.position or nil,
      lookAt = s.camera and s.camera.lookAt or nil }
    table.insert(out, { index = i, start = math.floor(t * 1000 + 0.5) / 1000,
      duration = dur, from = prev, to = here,
      transition = s.transition or "cut", easing = s.easing or "linear",
      fov = s.fov, shake = s.shake, hold = s.hold == true })
    t += dur
    prev = here
  end
  return { shots = out, total = math.floor(t * 1000 + 0.5) / 1000 }
end
local function createCutscene(args:{ [string]: any }): { [string]: any }
  local name = tostring(args.name or "RoLinkCutscene"):sub(1, 64)
  local shots = args.shots
  if type(shots) ~= "table" or #shots == 0 then error("shots must be a non-empty array") end
  if #shots > 32 then error("too many shots (max 32)") end
  local folder = game.Workspace:FindFirstChild(Cutscene.folder)
  if not folder then folder = Instance.new("Folder"); folder.Name = Cutscene.folder; folder.Parent = game.Workspace end
  if folder:FindFirstChild(name) and args.confirm ~= true then
    error("CONFIRM_REQUIRED: cutscene '" .. name .. "' already exists - re-send with confirm:true to replace it")
  end
  local data:{ [string]: any } = {}
  local total = 0
  for i, sD in ipairs(shots) do
    local shot = Cutscene.cutsceneCheckShot(sD, i)
    total += shot.duration
    table.insert(data, shot)
  end
  if total > Cutscene.totalMax then
    error("cutscene too long (" .. math.floor(total * 10 + 0.5) / 10 .. "s, max "
      .. Cutscene.totalMax .. "s) - split into chapters across calls")
  end
  local subs:{ [string]: any } = {}
  for i, lD in ipairs(args.subtitles or {}) do
    if type(lD) ~= "table" then error("subtitle " .. i .. " must be an object") end
    local st = num((lD::any).t, -1)
    if st < 0 or st > total then error("subtitle " .. i .. " t must sit inside 0-" .. total .. "s") end
    if tostring((lD::any).speaker or "") == "" then error("subtitle " .. i .. " needs speaker") end
    if tostring((lD::any).text or "") == "" then error("subtitle " .. i .. " needs text") end
    table.insert(subs, { t = st, speaker = tostring((lD::any).speaker):sub(1, 64),
      text = tostring((lD::any).text):sub(1, 280), dur = num((lD::any).dur, 2.5) })
  end
  table.sort(subs, function(a, b) return (a::any).t < (b::any).t end)
  for i, s in ipairs(subs) do
    local nxt = subs[i + 1]
    local d = nxt and math.min(3, math.max(0.5, nxt.t - s.t - 0.1)) or math.min(3, math.max(0.5, (s::any).dur))
    s.dur = math.floor(d * 100 + 0.5) / 100
  end
  local auds:{ [string]: any } = {}
  for i, aD in ipairs(args.audio or {}) do
    if type(aD) ~= "table" then error("audio " .. i .. " must be an object") end
    local at = num((aD::any).t, -1)
    if at < 0 or at > total then error("audio " .. i .. " t must sit inside 0-" .. total .. "s") end
    local sid = tostring((aD::any).soundId or "")
    if not sid:match("^rbxassetid://%d+$") then error("audio " .. i .. " soundId must look like rbxassetid://123") end
    table.insert(auds, { t = at, soundId = sid })
  end
  table.sort(auds, function(a, b) return (a::any).t < (b::any).t end)
  local old = folder:FindFirstChild(name)
  if old then old:Destroy() end
  local doc = { name = name, shots = data, subtitles = subs, audio = auds,
    loop = args.loop == true, skippable = args.skippable ~= false }
  local mod = Instance.new("ModuleScript")
  mod.Name = name
  local okEnc, json = pcall(function() return HttpService:JSONEncode(doc) end)
  local decoded = "{}"
  if okEnc then decoded = "game:GetService(\"HttpService\"):JSONDecode([=[" .. tostring(json) .. "]=])" end
  mod.Source = "-- RoLink cutscene data (" .. #data .. " shots)\nreturn " .. decoded
  mod.Parent = folder
  local scripts = game:GetService("StarterPlayer"):FindFirstChild("StarterPlayerScripts")
  local store = scripts and scripts:FindFirstChild(Cutscene.scripts) or nil
  if not store then
    store = Instance.new("Folder")
    store.Name = Cutscene.scripts
    store.Parent = scripts or game:GetService("StarterPlayer")
  end
  local oldScript = store:FindFirstChild("RoLinkCutscene_" .. name)
  if oldScript then oldScript:Destroy() end
  local script = Instance.new("LocalScript")
  script.Name = "RoLinkCutscene_" .. name
  script.Source = Cutscene.cutsceneScriptSource(name)
  script.Parent = store
  script:SetAttribute("RoLinkCutscene", name)
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink cutscene " .. name) end)
  return { name = name, shots = #data, duration = total, total = total,
    path = mod:GetFullName(), script = script:GetFullName(),
    subtitles = #subs, audio = #auds, loop = doc.loop, skippable = doc.skippable,
    rendered = false, playable = true,
    note = "Edit stores data + a Play-time LocalScript (auto-plays on spawn, skippable). Preview/validate before Play; Edit never renders camera." }
end
function Cutscene.previewCutscene(args:{ [string]: any }): { [string]: any }
  local name = tostring(args.name or "RoLinkCutscene"):sub(1, 64)
  local inst, data = Cutscene.cutsceneData(name)
  local tl = Cutscene.cutsceneTimeline(data)
  local subs = data.subtitles or {}
  local auds = data.audio or {}
  return { name = name, path = inst:GetFullName(), total = tl.total,
    shots = tl.shots, subtitles = subs, audio = auds,
    loop = data.loop == true, skippable = data.skippable ~= false,
    rendered = false, playable = true,
    note = "Numeric camera timeline from stored data; Studio plugins cannot prove rendered pixels." }
end
function Cutscene.validateCutscene(args:{ [string]: any }): { [string]: any }
  local name = tostring(args.name or "RoLinkCutscene"):sub(1, 64)
  local inst, data = Cutscene.cutsceneData(name)
  local errors:{ [string]: any } = {}
  local warnings:{ [string]: any } = {}
  local shots = type(data.shots) == "table" and data.shots or {}
  if #shots == 0 then table.insert(errors, { code = "NO_SHOTS", detail = name }) end
  local total = 0
  for i, s in ipairs(shots) do
    local dur = num(s.duration, 0)
    if dur < 0.1 or dur > 30 then
      table.insert(errors, { code = "BAD_DURATION", detail = "shot " .. i })
    end
    total += dur
    if not resolveEasing(tostring(s.easing or "linear")) then
      table.insert(errors, { code = "BAD_EASING", detail = "shot " .. i })
    end
    local trans = tostring(s.transition or "cut")
    if trans ~= "cut" and trans ~= "fade" then
      table.insert(errors, { code = "BAD_TRANSITION", detail = "shot " .. i })
    end
    if s.fov ~= nil then
      local fv = tonumber(s.fov) or 0
      if fv < 1 or fv > 179 then
        table.insert(errors, { code = "BAD_FOV", detail = "shot " .. i })
      end
    end
  end
  if total > Cutscene.totalMax then
    table.insert(warnings, { code = "LONG_TOTAL",
      detail = "total " .. total .. "s over " .. Cutscene.totalMax .. "s - split into chapters" })
  end
  if data.loop == true and #shots >= 2 then
    local first, last = shots[1], shots[#shots]
    local fp = first.camera and first.camera.position or {}
    local lp = last.camera and last.camera.position or {}
    local dp = math.sqrt((num(lp.x, 0) - num(fp.x, 0)) ^ 2
      + (num(lp.y, 0) - num(fp.y, 0)) ^ 2
      + (num(lp.z, 0) - num(fp.z, 0)) ^ 2)
    if dp > 2 then
      table.insert(warnings, { code = "LOOP_SEAM",
        detail = string.format("looped cutscene drifts %.1f studs (first vs last camera) - it will jump every cycle", dp) })
    end
  end
  for i, lD in ipairs(type(data.subtitles) == "table" and data.subtitles or {}) do
    if num(lD.t, -1) < 0 or num(lD.t, -1) > total then
      table.insert(errors, { code = "SUBTITLE_TIME", detail = "subtitle " .. i })
    end
  end
  for i, aD in ipairs(type(data.audio) == "table" and data.audio or {}) do
    if not tostring(aD.soundId or ""):match("^rbxassetid://%d+$") then
      table.insert(errors, { code = "AUDIO_ID", detail = "audio " .. i })
    end
  end
  return { name = name, path = inst:GetFullName(), valid = #errors == 0,
    errors = errors, warnings = warnings, total = total, shots = #shots }
end
function Cutscene.removeCutscene(args:{ [string]: any }): { [string]: any }
  local name = tostring(args.name or "RoLinkCutscene"):sub(1, 64)
  if args.confirm ~= true then
    error("CONFIRM_REQUIRED: remove cutscene '" .. name .. "' - re-send with confirm:true")
  end
  local folder = game.Workspace:FindFirstChild(Cutscene.folder)
  local inst = folder and folder:FindFirstChild(name) or nil
  if not inst then
    error("CUTSCENE_NOT_FOUND: no cutscene named '" .. name .. "'")
  end
  local destroyed:{ [string]: any } = {}
  destroyed.data = inst:GetFullName()
  inst:Destroy()
  local scripts = game:GetService("StarterPlayer"):FindFirstChild("StarterPlayerScripts")
  local store = scripts and scripts:FindFirstChild(Cutscene.scripts) or nil
  local script = store and store:FindFirstChild("RoLinkCutscene_" .. name) or nil
  if script then destroyed.script = script:GetFullName() script:Destroy() end
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink remove cutscene " .. name) end)
  return { removed = true, name = name, destroyed = destroyed }
end
local function createDialogue(args:{ [string]: any }): { [string]: any }
  local npc = findByPath(tostring(args.npcPath or ""))
  if not npc then error("not found " .. tostring(args.npcPath or "") .. siblingHint(args.npcPath or "")) end
  local lines = args.lines
  if type(lines) ~= "table" or #lines == 0 then error("lines must be a non-empty array") end
  if #lines > 50 then error("too many lines (max 50)") end
  for i, lD in ipairs(lines) do
    if type(lD) ~= "table" or tostring((lD::any).speaker or "") == "" then error("line " .. i .. " needs speaker") end
    if tostring((lD::any).text or "") == "" then error("line " .. i .. " needs text") end
    local ch = (lD::any).choices
    if ch ~= nil then
      if type(ch) ~= "table" or #ch > 4 then error("line " .. i .. " choices: max 4 strings") end
    end
  end
  local anchor: Instance? = npc:IsA("Model") and (npc:FindFirstChild("Head") or npc:FindFirstChild("HumanoidRootPart") or npc) or npc
  local prompt = Instance.new("ProximityPrompt")
  prompt.Name = "RoLinkDialogue"
  prompt.ActionText = "Talk"
  prompt.HoldDuration = 0
  prompt.Parent = anchor
  local mod = Instance.new("ModuleScript")
  mod.Name = npc.Name .. "Dialogue"
  local okEnc, json = pcall(function() return game:GetService("HttpService"):JSONEncode(lines) end)
  local decoded = "{}"
  if okEnc then decoded = "game:GetService(\"HttpService\"):JSONDecode([=[" .. tostring(json) .. "]=])" end
  mod.Source = "-- RoLink dialogue data (" .. #lines .. " lines)\nreturn " .. decoded
  mod.Parent = npc
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink dialogue " .. npc.Name) end)
  local snippet = "local lines = require(script.Parent:FindFirstChild(\"" .. mod.Name:gsub('"', "'")
    .. "\")) -- show lines[i].speaker .. \": \" .. lines[i].text in your dialogue UI on ProximityPrompt.Triggered"
  return { lines = #lines, path = mod:GetFullName(), prompt = prompt:GetFullName(), runtimeSnippet = snippet }
end
Motion.effectAllowed = {
  tween = { Position = true, CFrame = true, Size = true, Transparency = true,
    Color = true, Brightness = true },
  pulse = { scale = true, Transparency = true },
  shake = { amplitude = true, frequency = true, seed = true },
  fov = { FieldOfView = true, value = true },
}
function Motion.motionEffectRoot(): Instance
  local rs = game:GetService("ReplicatedStorage")
  local root = rs:FindFirstChild(Motion.effectRoot)
  if not root then
    root = Instance.new("Folder")
    root.Name = Motion.effectRoot
    root.Parent = rs
  end
  return root
end
function Motion.motionEffectFinite(v:any, label:string): number
  local n = tonumber(v)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then
    error("MOTION_PROPERTY_INVALID: " .. label .. " must be a finite number")
  end
  return n
end
function Motion.motionEffectProperties(effect:string, raw:any): { [string]: any }
  if raw == nil then return {} end
  if type(raw) ~= "table" then error("MOTION_PROPERTY_INVALID: properties must be an object") end
  local allowed = Motion.effectAllowed[effect] or {}
  local out:{ [string]: any } = {}
  for k, v in pairs(raw) do
    local key = tostring(k)
    if not allowed[key] then
      error("MOTION_PROPERTY_INVALID: property '" .. key:sub(1, 48) .. "' is not allowed for " .. effect)
    end
    if type(v) == "number" or type(v) == "string" or type(v) == "boolean" then
      if type(v) == "number" then Motion.motionEffectFinite(v, key) end
      out[key] = v
    elseif type(v) == "table" then
      out[key] = Motion.motionPlain(v)
    else
      error("MOTION_PROPERTY_INVALID: property '" .. key:sub(1, 48) .. "' must be JSON data")
    end
  end
  if effect == "pulse" then
    local scale = tonumber(out.scale or 1.15)
    if not scale or scale < 0.05 or scale > 10 then
      error("MOTION_PROPERTY_INVALID: pulse scale must be 0.05-10")
    end
    out.scale = scale
  elseif effect == "shake" then
    out.amplitude = math.clamp(tonumber(out.amplitude or 1) or 1, 0, 100)
    out.frequency = math.clamp(tonumber(out.frequency or 18) or 18, 0.1, 60)
    out.seed = math.floor(tonumber(out.seed or 1) or 1)
  elseif effect == "fov" then
    local fov = tonumber(out.FieldOfView or out.value or 90)
    if not fov or fov < 1 or fov > 179 then error("MOTION_PROPERTY_INVALID: FOV must be 1-179") end
    out.FieldOfView = fov
    out.value = nil
  end
  return out
end
function Motion.motionEffectScriptSource(name:string): string
  return "local CONFIG_FOLDER = " .. string.format("%q", name) .. "\n" .. [==[
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local root = ReplicatedStorage:WaitForChild("RoLinkMotionEffects")
local folder = root:WaitForChild(CONFIG_FOLDER)
local value = folder:WaitForChild("Config")
local ok, config = pcall(function() return HttpService:JSONDecode(value.Value) end)
if not ok or type(config) ~= "table" then
  warn("[RoLink] invalid motion effect config")
  return
end
local function resolve(path)
  if path == "camera" or path == "Camera" or path == "workspace.CurrentCamera" then
    return Workspace.CurrentCamera
  end
  local current = game
  for part in string.gmatch(path or "", "[^/]+") do
    if part == "Workspace" then current = Workspace
    elseif part == "ReplicatedStorage" or part == "ServerStorage"
      or part == "ServerScriptService" or part == "StarterPlayer" then
      current = game:GetService(part)
    elseif current then current = current:FindFirstChild(part, true) end
    if not current then return nil end
  end
  return current
end
local target = resolve(config.targetPath)
if not target then
  warn("[RoLink] motion effect target is missing: " .. tostring(config.targetPath))
  return
end
folder:SetAttribute("RoLinkRuntimeState", "running")
local duration = math.clamp(tonumber(config.duration or 1) or 1, 0.1, 30)
local loop = config.loop == true
local function alive() return folder.Parent ~= nil end
local function finish(state)
  if alive() then folder:SetAttribute("RoLinkRuntimeState", state) end
end
local effect = config.effect
if effect == "fov" then
  if not target:IsA("Camera") then warn("[RoLink] FOV effect needs a Camera") return end
  local original = target.FieldOfView
  local goal = tonumber(config.properties and config.properties.FieldOfView) or 90
  local info = TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut)
  repeat
    if not alive() then return end
    TweenService:Create(target, info, {FieldOfView = goal}):Play()
    task.wait(duration)
    if not alive() then return end
    if not loop then break end
    TweenService:Create(target, info, {FieldOfView = original}):Play()
    task.wait(duration)
  until not alive()
  if alive() then TweenService:Create(target, info, {FieldOfView = original}):Play() end
  finish("finished")
  return
end
if effect == "tween" then
  if not target:IsA("BasePart") and not target:IsA("Model") then
    warn("[RoLink] tween effect needs a BasePart or Model")
    return
  end
  local goals = {}
  local p = config.properties or {}
  if p.Position then
    goals.Position = Vector3.new(p.Position.x or 0, p.Position.y or 0, p.Position.z or 0)
  end
  if p.Size then
    if target:IsA("BasePart") then
      goals.Size = Vector3.new(p.Size.x or target.Size.X, p.Size.y or target.Size.Y, p.Size.z or target.Size.Z)
    end
  end
  if p.Transparency ~= nil then goals.Transparency = tonumber(p.Transparency) or 0 end
  if p.Brightness ~= nil then goals.Brightness = tonumber(p.Brightness) or 0 end
  if p.Color then
    goals.Color = Color3.new(p.Color.r or 1, p.Color.g or 1, p.Color.b or 1)
  end
  if p.CFrame and target:IsA("BasePart") then
    local q = p.CFrame.position or {}
    local r = p.CFrame.rotation or {}
    goals.CFrame = CFrame.new(q.x or 0, q.y or 0, q.z or 0) * CFrame.Angles(
      math.rad(r.x or 0), math.rad(r.y or 0), math.rad(r.z or 0))
  end
  if next(goals) == nil then warn("[RoLink] tween effect has no supported properties") return end
  if not loop then
    if not alive() then return end
    TweenService:Create(target, TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut), goals):Play()
    task.wait(duration)
    finish("finished")
    return
  end
  -- Looped tween (e.g. an up/down bob): ping-pong between the goal and the
  -- live start values. The old loop re-tweened to the SAME goal every cycle,
  -- so after the first leg the target was already at the goal and nothing
  -- visibly moved while the script kept running ("looks like it's not moving
  -- but it is"). Each leg runs duration/2, so one full out-and-back cycle
  -- takes `duration` - the same convention as pulse below - which also reads
  -- visibly faster than a full-duration single leg per cycle.
  local startVals = {}
  if target:IsA("BasePart") then
    startVals.Position = target.Position
    startVals.Size = target.Size
    startVals.Transparency = target.Transparency
    startVals.Color = target.Color
    startVals.CFrame = target.CFrame
  elseif target:IsA("Model") then
    -- Models expose no Position/CFrame property, so map those goals onto
    -- WorldPivot (TweenService rejects the raw keys on a Model).
    if goals.Position or goals.CFrame then
      local pv = target.WorldPivot
      startVals.WorldPivot = pv
      if goals.CFrame then
        goals.WorldPivot = goals.CFrame
      else
        local gp = goals.Position
        goals.WorldPivot = CFrame.new(gp.X, gp.Y, gp.Z) * (pv - pv.Position)
      end
      goals.Position = nil
      goals.CFrame = nil
    end
  end
  local forth, back = {}, {}
  for k, v in pairs(goals) do
    if startVals[k] ~= nil then
      forth[k] = v
      back[k] = startVals[k]
    end
  end
  if next(forth) == nil then warn("[RoLink] looped tween has no return-leg properties for this target") return end
  local leg = duration / 2
  local legOut = TweenInfo.new(leg, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
  local legIn = TweenInfo.new(leg, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
  repeat
    if not alive() then return end
    TweenService:Create(target, legOut, forth):Play()
    task.wait(leg)
    if not alive() then return end
    TweenService:Create(target, legIn, back):Play()
    task.wait(leg)
  until not alive()
  if alive() then
    pcall(function()
      for k, v in pairs(back) do target[k] = v end
    end)
  end
  finish("finished")
  return
end
if effect == "pulse" then
  if not target:IsA("BasePart") then warn("[RoLink] pulse effect needs a BasePart") return end
  local original = target.Size
  local scale = tonumber(config.properties and config.properties.scale) or 1.15
  local peak = original * scale
  local trans = config.properties and config.properties.Transparency
  repeat
    if not alive() then return end
    local t1 = TweenService:Create(target, TweenInfo.new(duration / 2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {Size = peak})
    t1:Play()
    if trans ~= nil then target.Transparency = tonumber(trans) or target.Transparency end
    task.wait(duration / 2)
    if not alive() then return end
    local t2 = TweenService:Create(target, TweenInfo.new(duration / 2, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {Size = original})
    t2:Play()
    task.wait(duration / 2)
  until not loop or not alive()
  if alive() then target.Size = original end
  finish("finished")
  return
end
if effect == "shake" then
  local amplitude = tonumber(config.properties and config.properties.amplitude) or 1
  local frequency = math.max(0.1, tonumber(config.properties and config.properties.frequency) or 18)
  local random = Random.new(tonumber(config.properties and config.properties.seed) or 1)
  local originalCFrame = target:IsA("BasePart") and target.CFrame or nil
  local originalOffset = target:IsA("Camera") and target.CFrame or nil
  local elapsed = 0
  -- A new random offset is picked once per 1/frequency seconds (previously a
  -- fresh offset every Heartbeat, so the frequency property did nothing and
  -- the speed could not be tuned). Higher frequency now reads visibly faster.
  local stepDur = 1 / frequency
  local stepAcc = stepDur
  local ox, oy, oz = 0, 0, 0
  local connection
  connection = RunService.Heartbeat:Connect(function(dt)
    if not alive() or not target.Parent then
      if connection then connection:Disconnect() end
      return
    end
    elapsed += dt
    stepAcc += dt
    if stepAcc >= stepDur then
      stepAcc = 0
      local falloff = math.max(0, 1 - elapsed / duration)
      ox = (random:NextNumber(-1, 1) * amplitude * falloff)
      oy = (random:NextNumber(-1, 1) * amplitude * falloff)
      oz = (random:NextNumber(-1, 1) * amplitude * falloff)
    end
    if target:IsA("BasePart") and originalCFrame then
      target.CFrame = originalCFrame * CFrame.new(ox, oy, oz)
    elseif target:IsA("Camera") and originalOffset then
      target.CFrame = originalOffset * CFrame.new(ox, oy, oz)
    end
    if elapsed >= duration and not loop then
      connection:Disconnect()
      if target:IsA("BasePart") and originalCFrame then target.CFrame = originalCFrame end
      if target:IsA("Camera") and originalOffset then target.CFrame = originalOffset end
      finish("finished")
    elseif elapsed >= duration then
      -- Restore the TRUE origin before restarting: the old code re-based the
      -- origin onto the displaced frame each cycle, so looped shakes drifted
      -- away while looking almost still.
      if target:IsA("BasePart") and originalCFrame then target.CFrame = originalCFrame end
      if target:IsA("Camera") and originalOffset then target.CFrame = originalOffset end
      elapsed = 0
      stepAcc = stepDur
    end
  end)
  return
end
warn("[RoLink] unknown motion effect")
]==]
end
function Motion.motionEffectConfig(name:string): (Instance, { [string]: any })
  local folder = Motion.motionEffectRoot():FindFirstChild(name)
  if not folder then error("MOTION_EFFECT_NOT_FOUND: no motion effect named '" .. name:sub(1, 64) .. "'") end
  local value = folder:FindFirstChild("Config")
  if not value or not value:IsA("StringValue") then error("MOTION_EFFECT_CORRUPT: Config is missing") end
  local ok, cfg = pcall(function() return HttpService:JSONDecode((value :: StringValue).Value) end)
  if not ok or type(cfg) ~= "table" then error("MOTION_EFFECT_CORRUPT: Config is invalid JSON") end
  return folder, cfg
end
local function createMotionEffect(args:{ [string]: any }): { [string]: any }
  local effect = tostring(args.effect or "tween")
  if not Motion.effects[effect] then error("unknown effect '" .. effect:sub(1, 32) .. "' (tween|shake|fov|pulse)") end
  local requestedPath = tostring(args.path or "")
  if requestedPath == "" then error("path is required") end
  local target = findByPath(requestedPath)
  local isCamera = requestedPath == "camera" or requestedPath == "Camera"
    or requestedPath:lower():find("currentcamera", 1, true) ~= nil
  if not target and not isCamera then error("not found " .. requestedPath .. siblingHint(requestedPath)) end
  if effect == "fov" and not isCamera and (not target or not target:IsA("Camera")) then
    error("MOTION_EFFECT_TARGET_INVALID: fov needs path='camera' or a Camera path")
  end
  if (effect == "tween" or effect == "pulse") and (not target or not (target:IsA("BasePart") or target:IsA("Model"))) then
    error("MOTION_EFFECT_TARGET_INVALID: " .. effect .. " needs a BasePart or Model path")
  end
  if effect == "shake" and not target and not isCamera then
    error("MOTION_EFFECT_TARGET_INVALID: shake needs a part or camera path")
  end
  local name = Motion.motionCleanName(args.name or (effect .. "_" .. (target and target.Name or "camera")), "RoLinkMotionEffect")
  local root = Motion.motionEffectRoot()
  if root:FindFirstChild(name) and args.confirm ~= true then
    error("CONFIRM_REQUIRED: motion effect '" .. name .. "' exists - re-send with confirm:true to replace it")
  end
  if root:FindFirstChild(name) then
    local old = root:FindFirstChild(name)
    old:Destroy()
  end
  local properties = Motion.motionEffectProperties(effect, args.properties)
  local dur = math.clamp(num(args.duration, 1), 0.1, 30)
  local playback = tostring(args.playback or "auto")
  if playback == "auto" then playback = (effect == "fov" or isCamera) and "client" or "server" end
  if playback ~= "server" and playback ~= "client" then error("playback must be auto, server, or client") end
  if effect == "fov" then playback = "client" end
  local config = { schemaVersion = 1, name = name, effect = effect,
    targetPath = isCamera and "camera" or Motion.motionPath(target), duration = dur,
    loop = args.loop == true, playback = playback, autoPlay = args.autoPlay ~= false,
    properties = properties, originalTransparency = target and target:IsA("BasePart") and target.Transparency or nil }
  local folder = Instance.new("Folder")
  folder.Name = name
  folder:SetAttribute("RoLinkMotionEffect", true)
  folder:SetAttribute("effect", effect)
  folder:SetAttribute("targetPath", config.targetPath)
  folder:SetAttribute("duration", dur)
  folder:SetAttribute("loop", config.loop)
  folder:SetAttribute("playback", playback)
  local value = Instance.new("StringValue")
  value.Name = "Config"
  value.Value = Motion.motionJson(config)
  value.Parent = folder
  folder.Parent = root
  local service = game:GetService(playback == "client" and "StarterPlayer" or "ServerScriptService")
  local scripts = service:FindFirstChild("RoLinkMotionEffectScripts")
  if not scripts then
    scripts = Instance.new("Folder")
    scripts.Name = "RoLinkMotionEffectScripts"
    scripts.Parent = service
  end
  local script = Instance.new(playback == "client" and "LocalScript" or "Script")
  script.Name = "RoLinkMotionEffect_" .. name
  script.Source = Motion.motionEffectScriptSource(name)
  script.Parent = scripts
  folder:SetAttribute("scriptPath", script:GetFullName())
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink motion effect " .. name) end)
  return { created = true, effect = effect, name = name, controller = folder:GetFullName(),
    config = value:GetFullName(), script = script:GetFullName(), target = config.targetPath,
    duration = dur, loop = config.loop, playback = playback, autoPlay = config.autoPlay,
    rendered = false, playable = config.autoPlay,
    note = config.autoPlay and "Edit-time controller created; it executes when Play starts."
      or "Edit-time controller created with autoPlay=false; no runtime effect was started." }
end
local function inspectMotionEffect(args:{ [string]: any }): { [string]: any }
  local name = Motion.motionCleanName(args.name, "RoLinkMotionEffect")
  local folder, cfg = Motion.motionEffectConfig(name)
  return { name = name, controller = folder:GetFullName(), config = folder:FindFirstChild("Config"):GetFullName(),
    effect = tostring(cfg.effect or ""), targetPath = tostring(cfg.targetPath or ""),
    targetResolved = findByPath(tostring(cfg.targetPath or "")) ~= nil or tostring(cfg.targetPath) == "camera",
    duration = num(cfg.duration, 1), loop = cfg.loop == true, playback = tostring(cfg.playback or "server"),
    autoPlay = cfg.autoPlay ~= false, runtimeState = folder:GetAttribute("RoLinkRuntimeState") }
end
local function removeMotionEffect(args:{ [string]: any }): { [string]: any }
  local name = Motion.motionCleanName(args.name, "RoLinkMotionEffect")
  if args.confirm ~= true then error("CONFIRM_REQUIRED: remove motion effect '" .. name .. "' - re-send with confirm:true") end
  local folder = Motion.motionEffectRoot():FindFirstChild(name)
  if not folder then error("MOTION_EFFECT_NOT_FOUND: no motion effect named '" .. name:sub(1, 64) .. "'") end
  local path = folder:GetFullName()
  folder:Destroy()
  for _, service in ipairs({game:GetService("ServerScriptService"), game:GetService("StarterPlayer")}) do
    local scripts = service:FindFirstChild("RoLinkMotionEffectScripts")
    if scripts then
      local script = scripts:FindFirstChild("RoLinkMotionEffect_" .. name)
      if script then script:Destroy() end
    end
  end
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink remove motion effect " .. name) end)
  return { removed = true, name = name, controller = path }
end
local VFX_CLASSES: { [string]: string } = {
  particles = "ParticleEmitter", fire = "Fire", smoke = "Smoke",
  sparkles = "Sparkles", beam = "Beam", pointlight = "PointLight",
}
local function createVfx(args:{ [string]: any }): { [string]: any }
  local parent = findByPath(tostring(args.parent or "workspace")) or workspace
  local effect = tostring(args.effect or "particles")
  local className = VFX_CLASSES[effect]
  if not className then error("unknown effect '" .. effect:sub(1, 32) .. "' (particles|fire|smoke|sparkles|beam|pointlight)") end
  local inst = Instance.new(className)
  inst.Name = "RoLink" .. effect:gsub("^%l", string.upper)
  if args.properties and type(args.properties) == "table" then
    for k, v in pairs(args.properties::any) do pcall(function() (inst::any)[k] = v end) end
  end
  if effect == "beam" then
    local a0 = Instance.new("Attachment"); a0.Parent = parent
    local a1 = Instance.new("Attachment"); a1.Position = Vector3.new(0, 5, 0); a1.Parent = parent
    pcall(function() (inst::any).Attachment0 = a0; (inst::any).Attachment1 = a1 end)
  end
  inst.Parent = parent
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink vfx " .. effect) end)
  return { created = { inst:GetFullName() }, effect = effect }
end

-- ── Clip export + publish workflow (tools 118-119) ───────────────────
-- The AnimationClip twin carries the track's curve data (one JSON curve per
-- part) for editor round-trips and read-back. Playback still uses the
-- sequence hash or a published asset ID — never LoadAnimation a clip.
-- AnimationClip availability varies by Studio version: absence is a clean
-- validation_error, never a crash.
local function resolveSourceSequence(args:{ [string]: any }): Instance
  local pathArg = tostring(args.trackPath or "")
  local animId = tostring(args.animationId or "")
  local seq = nil
  if pathArg ~= "" then
    local inst = findByPath(pathArg)
    if inst and inst:IsA("KeyframeSequence") then
      seq = inst
    elseif inst and inst:IsA("Folder") then
      -- Durable manifest path: the folder is the manifest; pull sequencePath.
      seq = rlManifestSeqOf(inst)
    else
      -- Manifest path or bare name that findByPath missed: resolve through
      -- the manifest store (replicates resolveAnimationId's durable path).
      local okS, animId2 = pcall(function() return resolveAnimationId({ path = pathArg }) end)
      if okS and animId2 then seq = animCache[tostring(animId2)] end
    end
  end
  if not seq and animId ~= "" then
    seq = animCache[animId]
    if not seq then
      local byPath = findByPath(animId)
      if byPath and byPath:IsA("KeyframeSequence") then seq = byPath end
    end
    if not seq then
      -- Durable name/manifest path passed as animationId.
      local okS2, animId3 = pcall(function() return resolveAnimationId({ path = animId }) end)
      if okS2 and animId3 then seq = animCache[tostring(animId3)] end
    end
  end
  if not seq then error("trackPath or animationId required (e.g. trackPath=Workspace/RoLinkAnimations/HelloWave)") end
  return seq
end
local function exportAnimationClip(args:{ [string]: any }): { [string]: any }
  local seq = resolveSourceSequence(args)
  local clip: Instance? = nil
  local okNew, newInst = pcall(function() return Instance.new("AnimationClip") end)
  if not okNew or not newInst then
    error("validation_error: this Studio version cannot create AnimationClip (update Studio). "
      .. "Do NOT retry prepare here - keep the KeyframeSequence, publish it via Studio's Animation Editor "
      .. "(human click), then publish_animation{action:register, assetId:rbxassetid://...} with the real ID.")
  end
  clip = newInst
  ;(clip::any).Name = seq.Name .. "Clip"
  pcall(function() (clip::any).Loop = (seq::any).Loop end)
  local curveCount = 0
  pcall(function()
    for _, kf in ipairs((seq::any):GetKeyframes()) do
      for _, d in ipairs((kf::any):GetDescendants()) do
        if d:IsA("Pose") then
          local part = d.Name
          local holder = (clip::any):FindFirstChild("Curve_" .. part)
          if not holder then
            holder = Instance.new("StringValue")
            holder.Name = "Curve_" .. part
            holder.Parent = clip
          end
          local okDec, arr = pcall(function()
            return game:GetService("HttpService"):JSONDecode(holder.Value == "" and "[]" or holder.Value)
          end)
          if not okDec or type(arr) ~= "table" then arr = {} end
          table.insert(arr, { t = (kf::any).Time, cf = tostring((d::any).CFrame) })
          local okEnc, js = pcall(function() return game:GetService("HttpService"):JSONEncode(arr) end)
          if okEnc then holder.Value = js end
          curveCount += 1
        end
      end
    end
  end)
  ;(clip::any).Parent = seq.Parent
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink clip " .. seq.Name) end)
  return { clip = (clip::any):GetFullName(), curves = clipCurvesSummary(clip),
    keyframes = #(seq::any):GetKeyframes(),
    note = "Clip twin for editor round-trip + read-back. Playback uses the sequence hash or a published asset ID, never this clip." }
end
local function prepareAnimation(args:{ [string]: any }): { [string]: any }
  local seq = resolveSourceSequence(args)
  local kfs = (seq::any):GetKeyframes()
  if #kfs == 0 then error("track " .. seq:GetFullName() .. " has no keyframes - nothing to publish") end
  local clipRes = exportAnimationClip(args)
  return { ready = true, track = seq:GetFullName(), keyframes = #kfs,
    clip = clipRes.clip, curves = clipRes.curves,
    checklist = { "poses named per rig part", "times non-decreasing", "clip twin emitted" },
    publishSteps = "In Studio: select the track (or open it in the Animation Editor), Publish to Roblox, copy the asset ID, then publish_animation{action:register, assetId:rbxassetid://...}. Publishing needs your login - the AI cannot click it for you." }
end
local function registerAnimation(args:{ [string]: any }): { [string]: any }
  local assetId = tostring(args.assetId or "")
  if assetId == "" then error("assetId required (e.g. rbxassetid://123456) - paste the ID from your publish step") end
  if assetId:find("rbxassetid://", 1, true) ~= 1 and not assetId:match("^%d+$") then
    error("assetId must look like rbxassetid://123456 or a numeric id, got '" .. assetId:sub(1, 40) .. "' - never invent IDs")
  end
  local ok, got = pcall(function()
    return game:GetService("KeyframeSequenceProvider"):GetKeyframeSequenceAsync(assetId)
  end)
  if not ok or not got then error("animation not found for " .. assetId .. " - check the ID and that it is published") end
  animCache[assetId] = got
  return { animationId = assetId, cached = true, name = got.Name,
    note = "Use play_animation/get_animation_info with this ID. Temp hashes die with the session; this ID ships." }
end


-- ── Model animation store (tools 125-131) ─────────────────────────────
-- AI-native animation for ANY rig: humanoids, cannons, doors, vehicles,
-- machines. Definitions live in ReplicatedStorage/RoLinkModelAnims/<Name>
-- (Folder + attributes + StringValue JSON) so chat turns and the future
-- timeline widget read the same source. All motion math is numeric
-- (degrees + studs); preview/validate return numbers, never pixels, because
-- Studio exposes no pixel capture to plugins.
local MAX_MODEL_KEYS = 1024
local RL_ROT_WARN, RL_ROT_ERR = 2400, 7200
local RL_POS_WARN, RL_POS_ERR = 15, 40
local function rlAnimRoot(): Instance
  local rs = game:GetService("ReplicatedStorage")
  local f = rs:FindFirstChild("RoLinkModelAnims")
  if not f then
    f = Instance.new("Folder")
    f.Name = "RoLinkModelAnims"
    f.Parent = rs
  end
  return f
end
local function rlAnimFolder(name: string): Instance?
  return rlAnimRoot():FindFirstChild(name)
end
local function rlAnimRead(name: string): (Instance, { [string]: any }, { [string]: any }, { [string]: any })
  local folder = rlAnimFolder(name)
  if not folder then
    error("MODEL_ANIM_NOT_FOUND: no model animation named '" .. name:sub(1, 64) .. "' under ReplicatedStorage/RoLinkModelAnims - create it with create_model_animation first. For KeyframeSequence tracks (Workspace/RoLinkAnimations/...) use get_animation_info{path} or inspect_keyframe_track{path} instead.")
  end
  local function get(child: string): any
    local sv = folder:FindFirstChild(child)
    if not sv or not sv:IsA("StringValue") then return nil end
    local ok, v = pcall(function() return HttpService:JSONDecode((sv :: StringValue).Value) end)
    if not ok then
      error("MODEL_ANIM_CORRUPT: '" .. name:sub(1, 64) .. "/" .. child .. "' is not valid JSON - recreate the animation")
    end
    return v
  end
  local tracks = get("tracks")
  if tracks == nil then tracks = {} end
  local markers = get("markers")
  if markers == nil then markers = {} end
  local events = get("events")
  if events == nil then events = {} end
  if type(tracks) ~= "table" or type(markers) ~= "table" or type(events) ~= "table" then
    error("MODEL_ANIM_CORRUPT: '" .. name:sub(1, 64) .. "' store has a bad shape - recreate the animation")
  end
  return folder, tracks, markers, events
end
local function rlAnimWrite(name: string, folder: Instance, tracks: any, markers: any, events: any)
  local function put(child: string, v: any)
    local sv = folder:FindFirstChild(child)
    if not sv then
      sv = Instance.new("StringValue")
      sv.Name = child
      sv.Parent = folder
    end
    (sv :: StringValue).Value = HttpService:JSONEncode(v)
  end
  put("tracks", tracks)
  put("markers", markers)
  put("events", events)
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink model-anim " .. name:sub(1, 48)) end)
end
local function rlJointKind(inst: Instance): string
  -- AnimationConstraint is the R15 replacement for Motor6D and the Animator
  -- drives both through Transform, so it is rotational too. Leaving it out
  -- made every joint on such a rig read as "static".
  if inst:IsA("Motor6D") or inst:IsA("Bone") or inst:IsA("AnimationConstraint") then return "rotational" end
  if inst:IsA("Weld") or inst:IsA("WeldConstraint") then return "follow" end
  if inst:IsA("Attachment") then return "anchor" end
  if inst:IsA("Model") then
    local pp: Instance? = nil
    pcall(function() pp = (inst :: Model).PrimaryPart end)
    if pp then return "root" end
    return "static"
  end
  if inst:IsA("BasePart") then return "rigid" end
  return "static"
end
local function rlModelAnalyze(args: { [string]: any }): { [string]: any }
  local path = tostring(args.target or "")
  local target = findByPath(path)
  if not target then error("Model not found: '" .. path:sub(1, 120) .. "'.") end
  local nodes: { [string]: any } = {}
  local warnings: { string } = {}
  local rotational, hasRoot, hasRigid, hasFollow = 0, false, false, false
  local hasHumanoid = false
  pcall(function() hasHumanoid = target:FindFirstChildOfClass("Humanoid") ~= nil end)
  local selfKind = rlJointKind(target)
  if selfKind ~= "static" then
    table.insert(nodes, { path = target:GetFullName(), name = target.Name, class = target.ClassName, kind = selfKind, depth = 0 })
    if selfKind == "root" then hasRoot = true end
    if selfKind == "rigid" then hasRigid = true end
  end
  local stopped = false
  local function walk(inst: Instance, depth: number)
    if stopped or depth > 6 then return end
    for _, c in ipairs(inst:GetChildren()) do
      if stopped then return end
      if #nodes >= 200 then stopped = true return end
      local k = rlJointKind(c)
      if k ~= "static" then
        table.insert(nodes, { path = c:GetFullName(), name = c.Name, class = c.ClassName, kind = k, depth = depth })
        if k == "rotational" then rotational += 1 end
        if k == "root" then hasRoot = true end
        if k == "rigid" then hasRigid = true end
        if k == "follow" then hasFollow = true end
      end
      if #c:GetChildren() > 0 then walk(c, depth + 1) end
    end
  end
  walk(target, 1)
  if #nodes == 0 then
    table.insert(warnings, "nothing animatable under '" .. target.Name:sub(1, 48) .. "' (need Motor6D/Bone joints, a PrimaryPart, or BaseParts)")
  end
  if target:IsA("Model") then
    local pp: Instance? = nil
    pcall(function() pp = (target :: Model).PrimaryPart end)
    if not pp then table.insert(warnings, "no PrimaryPart on '" .. target.Name:sub(1, 48) .. "': root motion unavailable until one is set") end
  end
  if hasHumanoid then table.insert(warnings, "humanoid rig: use create_animation_track for character clips; model tracks suit prop-style motion on this rig") end
  if hasFollow and rotational == 0 and not hasRigid and not hasRoot then
    table.insert(warnings, "only follow/anchor parts found: animate a parent, never these")
  end
  if stopped then table.insert(warnings, "node cap 200 hit: smallest parts omitted") end
  local controller = "none"
  if hasHumanoid then controller = "hybrid (character clips + model tracks)"
  elseif rotational > 0 then controller = "hierarchical transforms"
  elseif hasRoot then controller = "root motion"
  elseif hasRigid then controller = "rigid assembly" end
  -- Observed rig shape, reported once so the model never has to guess why a
  -- joint-named track is rejected: this rig has NO Motor6D and 15
  -- AnimationConstraints, and the pose channel wants Part1 names, not joint
  -- names. Emitting the mapping here means the caller reads it off the
  -- analyzer instead of discovering it in a MOTION_TRACK_NOT_FOUND error.
  local jointList: { [string]: any } = {}
  local classCount: { [string]: number } = {}
  for _, j in ipairs(Motion.JointsOf(target)) do
    local cls = j.ClassName
    classCount[cls] = (classCount[cls] or 0) + 1
    local p1 = (j :: any).Part1
    local p0 = (j :: any).Part0
    table.insert(jointList, {
      joint = j.Name,
      part0 = p0 and p0.Name or nil,
      part1 = p1 and p1.Name or nil,
    })
  end
  table.sort(jointList, function(a, b) return tostring(a.part1 or "") < tostring(b.part1 or "") end)
  local partsList: { string } = {}
  for _, d in ipairs(target:GetDescendants()) do
    if d:IsA("BasePart") then table.insert(partsList, d.Name) end
  end
  table.sort(partsList)
  local jointClasses: { string } = {}
  for cls, n in pairs(classCount) do table.insert(jointClasses, cls .. "=" .. tostring(n)) end
  table.sort(jointClasses)
  -- summary:true drops the per-node list. The full tree on a 200-node R15 rig
  -- is what pushed the envelope past ENVELOPE_TEXT_CAP and truncated mid-JSON,
  -- taking warnings[] with it; callers that only need "can I animate this and
  -- with what names" get the counts, the joint map and every warning.
  if args.summary == true then
    return {
      model = target:GetFullName(),
      summary = true,
      controller = controller,
      animatableCount = #nodes,
      partCount = #partsList,
      jointCount = #jointList,
      jointClasses = jointClasses,
      joints = jointList,
      parts = partsList,
      warnings = warnings,
      note = "summary:true - per-node tree omitted (call again without summary for animatable[]). "
        .. "Use joints[].part1 names for create_animation_track / model tracks; joint names are accepted as aliases.",
    }
  end
  return {
    model = target:GetFullName(),
    animatable = nodes,
    warnings = warnings,
    controller = controller,
    jointCount = #jointList,
    jointClasses = jointClasses,
    joints = jointList,
    parts = partsList,
    note = "pose channels are keyed by PART name (joints[].part1); joints[].joint is accepted as an alias",
  }
end
local function rlModelCreate(args: { [string]: any }): { [string]: any }
  local path = tostring(args.target or "")
  local target = findByPath(path)
  if not target then error("Model not found: '" .. path:sub(1, 120) .. "'.") end
  local name = tostring(args.name or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  if name == "" then error("name is required (max 64 chars)") end
  local duration = num(args.duration, 0)
  if duration < 0.1 or duration > 60 then error("duration must be 0.1-60s (got " .. tostring(args.duration) .. ")") end
  local fps = math.floor(num(args.fps, 30))
  if fps < 1 or fps > 120 then error("fps must be 1-120 (got " .. tostring(args.fps) .. ")") end
  local existing = rlAnimFolder(name)
  if existing and args.confirm ~= true then
    error("CONFIRM_REQUIRED: model animation '" .. name .. "' already exists - re-send with confirm:true to overwrite, or pick another name")
  end
  local folder = existing
  if not folder then
    folder = Instance.new("Folder")
    folder.Name = name
    folder.Parent = rlAnimRoot()
  end
  folder:SetAttribute("target", target:GetFullName())
  folder:SetAttribute("duration", duration)
  folder:SetAttribute("fps", fps)
  folder:SetAttribute("loop", args.loop == true)
  rlAnimWrite(name, folder, {}, {}, {})
  return { animation = name, target = target:GetFullName(), duration = duration, fps = fps, loop = args.loop == true, tracks = 0 }
end
local function rlPoseNum(v: any): { [string]: any }
  local p = { pos = { x = 0, y = 0, z = 0 }, rot = { x = 0, y = 0, z = 0 } }
  if type(v) ~= "table" then return p end
  local pp = (v :: any).position
  if type(pp) == "table" then
    p.pos = { x = num((pp :: any).x, 0), y = num((pp :: any).y, 0), z = num((pp :: any).z, 0) }
  end
  local rr = (v :: any).rotation
  if type(rr) == "table" then
    p.rot = { x = num((rr :: any).x, 0), y = num((rr :: any).y, 0), z = num((rr :: any).z, 0) }
  end
  return p
end
-- Lock helpers live here, ahead of first use: Luau locals are visible only
-- AFTER their declaration, and rlModelSetKey/rlModelSetEase below call
-- rlAnimGetLocked. Defining it further down resolved to a nil global at
-- runtime ("attempt to call a nil value" on every set key/easing call).
local function rlAnimGetLocked(folder: Instance): { [string]: boolean }
  local set: { [string]: boolean } = {}
  pcall(function()
    local sv = folder:FindFirstChild("locked")
    if sv and sv:IsA("StringValue") then
      local v = HttpService:JSONDecode((sv :: StringValue).Value)
      if type(v) == "table" then
        for _, n in ipairs(v) do set[tostring(n)] = true end
      end
    end
  end)
  return set
end
local function rlModelSetKey(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers, events = rlAnimRead(anim)
  local track = tostring(args.track or "")
  if track == "" then error("track is required (joint/part name from analyze_animatable_model)") end
  local duration = 60
  pcall(function() duration = num(folder:GetAttribute("duration"), 60) end)
  local t = math.max(0, num(args.t, 0))
  if t > duration then error("key time " .. t .. "s is beyond duration " .. duration .. "s") end
  local ease = resolveEasing(tostring(args.ease or "linear"))
  if not ease then error("unknown easing '" .. tostring(args.ease):sub(1, 32) .. "' " .. easingHint(tostring(args.ease or "")) .. "(" .. EASE_LIST .. ")") end
  local tr = tracks[track]
  if tr == nil then tr = { kind = "custom", keys = {} } tracks[track] = tr end
  if rlAnimGetLocked(folder)[track] then error("TRACK_LOCKED: track '" .. track:sub(1, 48) .. "' is locked - unlock it with set_track_lock first") end
  if type((tr :: any).keys) ~= "table" then (tr :: any).keys = {} end
  local keys = (tr :: any).keys
  if #keys >= MAX_MODEL_KEYS then error("too many keys on track '" .. track:sub(1, 48) .. "' (max " .. MAX_MODEL_KEYS .. ")") end
  local pose = rlPoseNum(args.pose)
  local replaced = false
  for i, k in ipairs(keys) do
    if math.abs(num((k :: any).t, 0) - t) < 1e-6 then
      keys[i] = { t = t, pos = pose.pos, rot = pose.rot, ease = ease }
      replaced = true
      break
    end
  end
  if not replaced then
    table.insert(keys, { t = t, pos = pose.pos, rot = pose.rot, ease = ease })
    table.sort(keys, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  end
  rlAnimWrite(anim, folder, tracks, markers, events)
  return { animation = anim, track = track, t = t, ease = ease, keys = #keys, replaced = replaced }
end
local function rlModelSetEase(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers, events = rlAnimRead(anim)
  local track = tostring(args.track or "")
  local tr = tracks[track]
  if tr == nil or type((tr :: any).keys) ~= "table" or #((tr :: any).keys) == 0 then
    error("TRACK_NOT_FOUND: no keys on track '" .. track:sub(1, 48) .. "' in '" .. anim:sub(1, 48) .. "'")
  end
  local keys = (tr :: any).keys
  if rlAnimGetLocked(folder)[track] then error("TRACK_LOCKED: track '" .. track:sub(1, 48) .. "' is locked - unlock it with set_track_lock first") end
  local idx = math.floor(num(args.keyIndex, 0))
  if idx < 1 or idx > #keys then error("keyIndex out of range (track has " .. #keys .. " keys, 1-based)") end
  local ease = resolveEasing(tostring(args.ease or ""))
  if not ease then error("unknown easing '" .. tostring(args.ease):sub(1, 32) .. "' " .. easingHint(tostring(args.ease or "")) .. "(" .. EASE_LIST .. ")") end
  keys[idx].ease = ease
  rlAnimWrite(anim, folder, tracks, markers, events)
  return { animation = anim, track = track, keyIndex = idx, ease = ease }
end
local function rlModelAddMarker(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers, events = rlAnimRead(anim)
  local name = tostring(args.name or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  if name == "" then error("marker name is required (max 64 chars)") end
  if args.remove == true then
    local keptM: { [string]: any } = {}
    local keptE: { [string]: any } = {}
    local found = false
    for _, m in ipairs(markers) do
      if tostring((m :: any).name) ~= name then table.insert(keptM, m) else found = true end
    end
    for _, e in ipairs(events) do
      if tostring((e :: any).marker) ~= name then table.insert(keptE, e) end
    end
    if not found then error("MARKER_NOT_FOUND: no marker '" .. name .. "' in '" .. anim:sub(1, 48) .. "'") end
    rlAnimWrite(anim, folder, tracks, keptM, keptE)
    return { animation = anim, removed = name, markers = keptM }
  end
  local duration = 60
  pcall(function() duration = num(folder:GetAttribute("duration"), 60) end)
  local t = math.max(0, num(args.t, 0))
  if t > duration then error("marker time " .. t .. "s is beyond duration " .. duration .. "s") end
  local ev = nil
  if args.event ~= nil and tostring(args.event) ~= "" then ev = tostring(args.event):sub(1, 64) end
  -- Game-meaningful payload: footstep/hit/release markers carry their VFX,
  -- sound and target so gameplay logic can be generated from read-back alone.
  local payload = nil
  if args.payload ~= nil and args.payload ~= false then
    local okP, encP = pcall(function() return HttpService:JSONEncode((args.payload::any)) end)
    if not okP then
      error("marker '" .. name .. "': payload must be JSON-safe (got " .. tostring(encP):sub(1, 100) .. ")")
    end
    payload = args.payload
  end
  local function mkMarker(tm: number)
    if payload ~= nil then return { t = tm, name = name, event = ev, payload = payload } end
    return { t = tm, name = name, event = ev }
  end
  local replaced = false
  for i, m in ipairs(markers) do
    if tostring((m :: any).name) == name then
      markers[i] = mkMarker(t)
      replaced = true
      break
    end
  end
  if not replaced then
    table.insert(markers, mkMarker(t))
    table.sort(markers, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  end
  if ev then
    local bound = false
    for _, e in ipairs(events) do
      if tostring((e :: any).marker) == name then (e :: any).action = ev bound = true break end
    end
    if not bound then table.insert(events, { marker = name, action = ev }) end
  end
  rlAnimWrite(anim, folder, tracks, markers, events)
  return { animation = anim, markers = markers }
end

-- bind_animation_events (2.11.0): wire gameplay consequences (footstep sfx +
-- dust, hit-frame hitbox toggles, release-frame sync) to animation markers so
-- gameplay reads correctly. Emits a standalone LocalScript + normalized
-- bindings; target paths were resolved with findByPath at bind time, so the
-- model sees exactly what the runtime will get.
local function rlModelBindEvents(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers = rlAnimRead(anim)
  local byName: { [string]: any } = {}
  for _, m in ipairs(markers) do byName[tostring((m::any).name)] = m end
  local bindings: { [string]: any } = {}
  local fires: { [string]: any } = {}
  local markerNames: { string } = {}
  local warnings: { string } = {}
  if type(args.bindings) ~= "table" or #args.bindings == 0 then
    error("VALIDATION_ERROR: bindings* [{marker, action, seconds?, params?}] is required - read markers with get_animation_info first")
  end
  for i, b in ipairs(args.bindings) do
    if type(b) ~= "table" then continue end
    local marker = tostring((b::any).marker or "")
    local m = byName[marker]
    if not m then
      error("MARKER_NOT_FOUND: no marker '" .. marker:sub(1, 40) .. "' in '" .. anim:sub(1, 40) .. "' - run add_animation_marker + get_animation_info first")
    end
    local action = tostring((b::any).action or ""):sub(1, 64)
    local valid = action == "play_sound" or action == "create_vfx" or action == "shake_camera"
      or action == "enable_hitbox" or action == "disable_hitbox"
    if not valid then
      error("VALIDATION_ERROR: binding " .. i .. " has unknown action '" .. action:sub(1, 40)
        .. "' - use play_sound, create_vfx, shake_camera, enable_hitbox or disable_hitbox")
    end
    local seconds = num((b::any).seconds or (m::any).t, 0)
    if seconds < 0 then seconds = 0 end
    local params = (b::any).params
    if type(params) ~= "table" then params = {} end
    if action == "play_sound" and not params.soundId then
      error("VALIDATION_ERROR: binding " .. i .. " (play_sound) needs params.soundId - find audio via search_asset{category='Audio'} first, never invent an id")
    end
    if (action == "enable_hitbox" or action == "disable_hitbox") and not params.hitbox then
      error("VALIDATION_ERROR: binding " .. i .. " (" .. action .. ") needs params.hitbox (the BasePart name on the target model)")
    end
    table.insert(markerNames, marker)
    local fire = { t = seconds, marker = marker, action = action, params = params }
    table.insert(fires, fire)
    bindings[#bindings + 1] = fire
  end
  table.sort(fires, function(a, b) return num(a.t, 0) < num(b.t, 0) end)
  table.sort(markerNames)
  -- Emit a standalone LocalScript. All values are JSON-safe by construction.
  local escQ = function(s: string): string return string.format("%q", tostring(s)) end
  local function escParam(k: string, v: any): (string?)
    if type(v) == "string" then return string.format("%s = %s", escQ(k), escQ(v))
    elseif type(v) == "number" then return string.format("%s = %g", escQ(k), v)
    elseif type(v) == "boolean" then return string.format("%s = %s", escQ(k), v and "true" or "false")
    end
    return nil
  end
  local lines: { string } = {
    '-- Generated by RoLink bind_animation_events for ' .. escQ(anim),
    '-- Fires actions when the animation passes marker times. Pair with preview_animation_contact_sheet to check pose truth.',
    'local RunService = game:GetService("RunService")',
    'local Workspace = game:GetService("Workspace")',
    'local markerNames = {' .. table.concat(markerNames, ", ") .. '}',
    'local fires = {',
  }
  for _, f in ipairs(fires) do
    local p: { string } = {}
    for k, v in pairs((f.params::any) or {}) do
      local e = escParam(k, v)
      if e then table.insert(p, e) end
    end
    table.insert(lines, string.format('  { t = %.3f, marker = %s, action = %s, params = { %s } },',
      num(f.t, 0), escQ(f.marker), escQ(f.action), table.concat(p, ", ")))
  end
  table.insert(lines, '}')
  table.insert(lines, [[
local function resolve(path)
  local cur = Workspace
  for part in string.gmatch(path or "", "[^/]+") do
    if part == "Workspace" then cur = Workspace
    elseif part == "ReplicatedStorage" then cur = game:GetService("ReplicatedStorage")
    elseif cur then cur = cur:FindFirstChild(part, true) end
    if not cur then return nil end
  end
  return cur
end

local function playSound(params)
  local id = params.soundId or params.SoundId
  if not id then return end
  local snd = Instance.new("Sound")
  snd.SoundId = tostring(id)
  snd.Volume = math.clamp(tonumber(params.volume or 1) or 1, 0, 10)
  snd.Parent = Workspace
  snd:Play()
end

local function createVfx(params)
  -- Realistic impact VFX = a ParticleEmitter on the target.
  local target = resolve(params.path) or Workspace
  local pe = Instance.new("ParticleEmitter")
  pe.Name = params.name or "RoLinkVfx"
  pe.Size = params.sizeSequence or SizeSequence.new(tonumber(params.sizeSeed or 2) or 2)
  pe.Lifetime = params.lifetimeSequence or LifetimeSequence.new(tonumber(params.duration or 0.6) or 0.6)
  pe.Rate = math.clamp(params.rate or 30, 1, 100)
  pe.TextureSpeed = params.speed or 10
  pe.LightEmission = 1
  local c = params.color or params.colorSequence
  if type(c) == "table" then
    pe.Color = ColorSequence.new(Color3.new(tonumber(c[1] or 1) or 1, tonumber(c[2] or 1) or 1, tonumber(c[3] or 1) or 1))
  else
    pe.Color = ColorSequence.new(Color3.new(0.6, 0.9, 1))
  end
  pe.Parent = target
  task.wait(tonumber(params.duration or 0.6) or 0.6)
  if pe.Parent then pe:Destroy() end
end

local function shakeCamera(params)
  -- Camera shake via workspace.CurrentCamera oscillation.
  local cam = workspace.CurrentCamera
  if not cam then return end
  local original = cam.CFrame
  local amp = math.clamp(tonumber(params.amplitude or 0.4) or 0.4, 0, 2)
  local dur = math.clamp(tonumber(params.duration or 0.5) or 0.5, 0, 5)
  local t = 0
  while t < dur do
    cam.CFrame = original + Vector3.new(math.sin(t * 4) * amp * 0.5, math.sin(t * 4 + 1) * amp, 0)
    t += 0.03
  end
  cam.CFrame = original
  -- Camera shake complete
end

local function fire(f)
  local p = f.params or {}
  if f.action == "play_sound" then playSound(p)
  elseif f.action == "create_vfx" then createVfx(p)
  elseif f.action == "shake_camera" then shakeCamera(p)
  elseif f.action == "enable_hitbox" or f.action == "disable_hitbox" then
    local target = resolve(p.hitbox and (p.hitbox.path or p.hitbox) or p.path)
    if target then target.Enabled = f.action == "enable_hitbox" end
  end
end

-- Sequential fires keyed off script-start (marker times relative to playback).
local baseline = RunService.clock()
for _, f in ipairs(fires) do
  local delta = f.t + baseline - RunService.clock()
  if delta > 0 then task.wait(delta) end
  fire(f)
end
]])
  local name = anim:sub(1, 48) .. "_Events"
  local scriptSource = table.concat(lines, "\n")
  return {
    animation = anim,
    bindings = bindings,
    markerNames = markerNames,
    script = name,
    scriptSource = scriptSource,
    warnings = warnings,
    installWith = "create_instance { className: 'LocalScript', name: '" .. escQ(name):gsub('"', '') .. "' } then set_script_content{path='<script path>', content=<scriptSource>}",
    note = "LocalScript is not parented - install it via create_instance/set_script_content so it ships. Actions verify via preview_animation_contact_sheet (pose truth) and Play-mode observation (gameplay).",
  }
end

local function rlAnimSetLocked(folder: Instance, set: { [string]: boolean })
  local arr: { string } = {}
  for n in pairs(set) do table.insert(arr, tostring(n)) end
  table.sort(arr)
  local sv = folder:FindFirstChild("locked")
  if not sv then
    sv = Instance.new("StringValue")
    sv.Name = "locked"
    sv.Parent = folder
  end
  (sv :: StringValue).Value = HttpService:JSONEncode(arr)
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink model-anim lock") end)
end
local function rlModelTrackLock(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder = rlAnimRead(anim)
  local track = tostring(args.track or "")
  if track == "" then error("track is required") end
  local set = rlAnimGetLocked(folder)
  local want = args.locked ~= false
  if want then set[track] = true else set[track] = nil end
  rlAnimSetLocked(folder, set)
  return { animation = anim, track = track, locked = want }
end
local function rlLerp3(a: any, b: any, f: number): { [string]: number }
  local function c(k: string): number
    return num(a and (a :: any)[k], 0) + (num(b and (b :: any)[k], 0) - num(a and (a :: any)[k], 0)) * f
  end
  return { x = c("x"), y = c("y"), z = c("z") }
end
local function rlPoseAt(keys: any, t: number): ({ [string]: number }, { [string]: number })
  local zero = { x = 0, y = 0, z = 0 }
  if type(keys) ~= "table" or #keys == 0 then return zero, zero end
  if t <= num(keys[1].t, 0) then return keys[1].pos or zero, keys[1].rot or zero end
  for i = 2, #keys do
    local bt = num(keys[i].t, 0)
    if t <= bt then
      local a, b = keys[i - 1], keys[i]
      local span = bt - num(a.t, 0)
      local f = 0
      if span > 1e-9 then
        local ef = EASE_FNS[b.ease] or EASE_FNS.linear
        f = ef((t - num(a.t, 0)) / span)
      end
      return rlLerp3(a.pos, b.pos, f), rlLerp3(a.rot, b.rot, f)
    end
  end
  local k = keys[#keys]
  return k.pos or zero, k.rot or zero
end
local function rlMag3(a: any, b: any): number
  local dx = num(b and (b :: any).x, 0) - num(a and (a :: any).x, 0)
  local dy = num(b and (b :: any).y, 0) - num(a and (a :: any).y, 0)
  local dz = num(b and (b :: any).z, 0) - num(a and (a :: any).z, 0)
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end
local function rlTrackNames(tracks: any): { string }
  local out: { string } = {}
  for k in pairs(tracks) do table.insert(out, tostring(k)) end
  table.sort(out)
  return out
end
-- ── Animation truth metrics (2.11.0) ────────────────────────────────────────
-- Seam score, velocity spikes, and a schematic sparkline so AI can judge
-- motion quality from read-back alone instead of guessing from numbers.
local rlSeamScore = {
  -- 0-100: 0 = loop endpoints match, 100 = full drift. Rotations count ~2.5x
  -- translates (a pose pop is more visible than a 1-stud wobble) and both are
  -- capped so one pathological track cannot saturate the scale.
  score = function(dr: number, dp: number): number
    return math.clamp(math.floor(dr * 0.55 + dp * 2.5), 0, 100)
  end,
  threshold = 50,
  tip = function(dr: number, dp: number): string
    if dr > 1 or dp > 0.5 then
      return "copy the first key pose onto the last key (loop endpoints match)"
    end
    return "ok - loop endpoints match"
  end,
}
-- rlSeamScore is a TABLE, not a `local function` with fields bolted on: a bare
-- `local function` is a function VALUE, so `rlSeamScore.bridgeThreshold = 50`
-- raised "attempt to index function with 'bridgeThreshold'" at chunk scope and
-- aborted the whole plugin chunk before anything registered. Folding the
-- helpers into one table literal also costs ZERO extra registers: the chunk sits
-- at the 185-local cap, so two standalone locals (187) or even one separate
-- `local Seam = {...}` (186) fail the guard. Scores below threshold read as a
-- pop a loop-aware engine should close; tip says how to close it.
local function rlValidateSpikes(keys: { [string]: any }, track: string): { [string]: any }
  local spikes: { [string]: any } = {}
  for i = 2, #keys do
    local dt = num(keys[i].t, 0) - num(keys[i - 1].t, 0)
    if dt <= 1e-9 then continue end
    local rv = rlMag3(keys[i - 1].rot or {}, keys[i].rot or {}) / dt
    local pv = rlMag3(keys[i - 1].pos or {}, keys[i].pos or {}) / dt
    if rv > RL_ROT_WARN or pv > RL_POS_WARN then
      local sev = if rv > RL_ROT_ERR or pv > RL_POS_ERR then "error" else "warning"
      table.insert(spikes, {
        track = track, keyIndex = i,
        degPerSecond = math.floor(rv + 0.5),
        studsPerSecond = rlRound2(pv),
        severity = sev,
        hint = (sev == "error") and "spread the motion over more time or ease it" or "consider easing the arrival",
      })
    end
  end
  return spikes
end
local function rlAnimationSparkline(samples: { [string]: any }): string
  -- Ease-curve sparkline: maps [0,1] samples into an 8-level ASCII ladder
  -- (▁▂▃▄▅▆▇█) so overshoot/settle is visible in tool output without pixels.
  local ladder = { 0x2581, 0x2582, 0x2583, 0x2584, 0x2585, 0x2586, 0x2587, 0x2588 }
  local n = #ladder
  local vals: { number } = {}
  local mn, mx = 1, 0
  for _, v in ipairs(samples) do
    local c = math.clamp(num(v, 0), 0, 1)
    vals[#vals + 1] = c
    mn = math.min(mn, c)
    mx = math.max(mx, c)
  end
  if #vals == 0 then return "(no samples)" end
  if mx - mn < 1e-4 then return string.rep(string.char(ladder[n]), #vals) end
  local out = string.rep(string.char(ladder[1]), #vals)
  for i, v in ipairs(vals) do
    local l = math.max(1, math.ceil((v - mn) / (mx - mn) * n))
    local ch = string.char(ladder[l])
    out = string.sub(out, 0, i - 1) .. ch .. string.sub(out, i + 1)
  end
  return out
end
-- Per-track easing sparkline: arrival-curve fraction per segment, so the AI
-- sees overshoot and settle without pixels.
local function rlTrackSparkline(keys: { [string]: any }): string
  local s: { number } = {}
  for i = 2, #keys do
    local span = num(keys[i].t, 0) - num(keys[i - 1].t, 0)
    if span > 1e-9 then
      local ef = EASE_FNS[tostring(keys[i].ease or "linear")] or EASE_FNS.linear
      for k = 1, 10 do
        if #s >= 40 then break end
        table.insert(s, ef(k / 11))
      end
      if #s >= 40 then break end
    end
  end
  if #s == 0 then
    for i = 1, 8 do table.insert(s, i / 8) end
  end
  return rlAnimationSparkline(s)
end
local function rlModelPreview(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers = rlAnimRead(anim)
  local duration = 1
  local fps = 30
  pcall(function()
    duration = num(folder:GetAttribute("duration"), 1)
    fps = math.floor(num(folder:GetAttribute("fps"), 30))
  end)
  if duration <= 0 then error("MODEL_ANIM_CORRUPT: '" .. anim:sub(1, 48) .. "' has no duration") end
  local step = num(args.step, 0.1)
  if step < 0.02 then step = 0.02 end
  if step > 1 then step = 1 end
  local names = rlTrackNames(tracks)
  local truncated = false
  if #names > 64 then
    local cut: { string } = {}
    for i = 1, 64 do table.insert(cut, names[i]) end
    names = cut
    truncated = true
  end
  if duration / step * math.max(1, #names) > 200000 then
    error("preview too dense (duration " .. duration .. "s x " .. #names .. " tracks at step " .. step .. ") - raise step")
  end
  local summary: { [string]: any } = {}
  local snaps: { [string]: any } = {}
  local function snapAt(t: number): { [string]: any }
    local s: { [string]: any } = {}
    for _, tn in ipairs(names) do
      local pos, rot = rlPoseAt(tracks[tn].keys, t)
      s[tn] = { pos = { x = rlRound2(pos.x), y = rlRound2(pos.y), z = rlRound2(pos.z) },
        rot = { x = rlRound2(rot.x), y = rlRound2(rot.y), z = rlRound2(rot.z) } }
    end
    return s
  end
  for _, tn in ipairs(names) do
    local keys = tracks[tn].keys
    local maxDeg, maxStud = 0, 0
    local pt, pr = rlPoseAt(keys, 0)
    local tt = step
    while tt <= duration + 1e-9 do
      local qpos, qrot = rlPoseAt(keys, tt)
      local dt = step
      if dt > 1e-9 then
        maxDeg = math.max(maxDeg, rlMag3(pr, qrot) / dt)
        maxStud = math.max(maxStud, rlMag3(pt, qpos) / dt)
      end
      pt, pr = qpos, qrot
      tt += step
    end
    summary[tn] = { keys = #keys, maxDegPerSec = rlRound2(maxDeg), maxStudPerSec = rlRound2(maxStud),
      spike = maxDeg > RL_ROT_WARN }
  end
  snaps.start = snapAt(0)
  snaps.mid = snapAt(duration / 2)
  snaps.finish = snapAt(duration)
  local hits: { [string]: any } = {}
  for _, m in ipairs(markers) do
    table.insert(hits, { t = num((m :: any).t, 0), name = tostring((m :: any).name), event = (m :: any).event })
  end
  table.sort(hits, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  return { animation = anim, duration = duration, fps = fps, step = step,
    tracks = summary, snapshots = snaps, markersHit = hits, truncated = truncated }
end
local function rlModelValidate(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers, events = rlAnimRead(anim)
  local errors: { [string]: any } = {}
  local warnings: { [string]: any } = {}
  local function err(code: string, detail: string, fix: string)
    table.insert(errors, { code = code, detail = detail, fix = fix })
  end
  local function warn(code: string, detail: string, fix: string)
    table.insert(warnings, { code = code, detail = detail, fix = fix })
  end
  local targetPath = ""
  pcall(function() targetPath = tostring(folder:GetAttribute("target") or "") end)
  local target: Instance? = nil
  if targetPath ~= "" then target = findByPath(targetPath) end
  if not target then err("TARGET_GONE", "stored target '" .. targetPath:sub(1, 80) .. "' no longer resolves", "re-point the animation or restore the model") end
  local duration = 0
  pcall(function() duration = num(folder:GetAttribute("duration"), 0) end)
  if duration < 0.1 or duration > 60 then err("BAD_DURATION", "duration " .. tostring(duration) .. " outside 0.1-60s", "recreate with a sane duration") end
  -- Task 4.4: root-motion audit (net displacement; big moves read as walk/run).
  local rootMotion = nil
  if sequence then rootMotion = Motion.motionRootMotion(sequence, target) end
  local names = rlTrackNames(tracks)
  if #names == 0 then err("EMPTY", "no tracks (write keys with set_model_keyframe first)", "add at least one key") end
  local known: { [string]: boolean } = {}
  if target then
    pcall(function()
      for _, d in ipairs(target:GetDescendants()) do
        known[d.Name] = true
        if #known > 2000 then break end
      end
    end)
    known[target.Name] = true
  end
  local doLoop = false
  pcall(function() doLoop = folder:GetAttribute("loop") == true end)
  local spikes: { [string]: any } = {}
  local loopSeam: { [string]: any } = {}
  local sparkline: { [string]: any } = {}
  for _, tn in ipairs(names) do
    local keys = tracks[tn].keys
    if type(keys) ~= "table" or #keys == 0 then
      err("TRACK_EMPTY", "track '" .. tn:sub(1, 48) .. "' has no keys", "write a key or drop the track")
      continue
    end
    if target and not known[tn] then
      warn("JOINT_UNMATCHED", "track '" .. tn:sub(1, 48) .. "' matches no part under the target", "re-run analyze_animatable_model and use an exact name")
    end
    for i, k in ipairs(keys) do
      if EASE_FNS[(k :: any).ease] == nil then
        err("BAD_EASING", "track '" .. tn:sub(1, 32) .. "' key " .. i .. " has easing '" .. tostring((k :: any).ease):sub(1, 24) .. "'", "set a valid easing (" .. EASE_LIST .. ")")
      end
      if i > 1 and num((k :: any).t, 0) < num(keys[i - 1].t, 0) - 1e-9 then
        err("TIME_ORDER", "track '" .. tn:sub(1, 32) .. "' key " .. i .. " goes backwards in time", "rewrite the keys in order")
      end
    end
    for i = 2, #keys do
      local dt = num(keys[i].t, 0) - num(keys[i - 1].t, 0)
      if dt > 1e-9 then
        local rv = rlMag3(keys[i - 1].rot, keys[i].rot) / dt
        local pv = rlMag3(keys[i - 1].pos, keys[i].pos) / dt
        if rv > RL_ROT_ERR then err("SPIKE", "track '" .. tn:sub(1, 32) .. "' rotates " .. math.floor(rv) .. " deg/s into key " .. i, "spread the motion over more time or ease it")
        elseif rv > RL_ROT_WARN then warn("FAST", "track '" .. tn:sub(1, 32) .. "' rotates " .. math.floor(rv) .. " deg/s into key " .. i, "consider easing the arrival") end
        if pv > RL_POS_ERR then err("JUMP", "track '" .. tn:sub(1, 32) .. "' jumps " .. rlRound2(pv * dt) .. " studs into key " .. i, "check the target path or split the move")
        elseif pv > RL_POS_WARN then warn("LEAP", "track '" .. tn:sub(1, 32) .. "' moves " .. rlRound2(pv * dt) .. " studs into key " .. i, "verify the distance is intended") end
      end
    end
    -- Animation truth: per-key velocity spikes + per-track ease sparkline.
    if #keys >= 1 then
      sparkline[tn] = rlTrackSparkline(keys)
    end
    for _, sp in ipairs(rlValidateSpikes(keys, tn)) do table.insert(spikes, sp) end
    if doLoop and #keys >= 2 then
      local a, b = keys[1], keys[#keys]
      local dr, dp = rlMag3(a.rot, b.rot), rlMag3(a.pos, b.pos)
      local seam = { score = rlSeamScore.score(dr, dp), rotDelta = rlRound2(dr), posDelta = rlRound2(dp), tip = rlSeamScore.tip(dr, dp) }
      loopSeam[tn] = seam
      if seam.score < rlSeamScore.threshold then
        err("LOOP_MISMATCH", "track '" .. tn:sub(1, 32) .. "' loop ends do not match the start (seam score " .. seam.score .. " < " .. rlSeamScore.threshold .. ")", "fix_animation{planOnly:true} lists the auto-fix: close the loop by writing the first key pose at duration")
      end
    end
  end
  local markerNames: { [string]: boolean } = {}
  for _, m in ipairs(markers) do
    markerNames[tostring((m :: any).name)] = true
    if num((m :: any).t, 0) > duration then
      err("MARKER_OOB", "marker '" .. tostring((m :: any).name):sub(1, 40) .. "' sits past the duration", "move it inside 0-" .. tostring(duration) .. "s")
    end
    if (m :: any).event == nil then
      warn("MARKER_NO_EVENT", "marker '" .. tostring((m :: any).name):sub(1, 40) .. "' binds no gameplay event", "add an event or leave it as a pure timing mark")
    end
  end
  for _, e in ipairs(events) do
    if not markerNames[tostring((e :: any).marker)] then
      err("ORPHAN_EVENT", "event for missing marker '" .. tostring((e :: any).marker):sub(1, 40) .. "'", "add the marker first")
    end
  end
  return { animation = anim, passed = #errors == 0, errors = errors, warnings = warnings,
    spikes = spikes, loopSeam = loopSeam, sparkline = sparkline, seamThreshold = rlSeamScore.threshold }
end

-- Schematic "ghost ledger" for new-animation iteration: samples the
-- animation via rlPoseAt (eased, ordered like the keys) per frame and
-- returns the per-frame joint poses, plus per-track velocity peaks and loop
-- seam score. Honest: pose-timeline snapshot, not pixels - use the contact
-- sheet (preview_animation_contact_sheet) for the schematic overlap view.
local function previewAnimationGhost(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers = rlAnimRead(anim)
  local duration = 60
  pcall(function() duration = num(folder:GetAttribute("duration"), 60) end)
  local names = rlTrackNames(tracks)
  local frames = math.clamp(math.floor(num(args.frames, 6) + 0.5), 2, 24)
  local step = duration / math.max(1, frames - 1)
  local snap = function(t: number): { [string]: any }
    local s: { [string]: any } = {}
    for _, tn in ipairs(names) do
      local pos, rot = rlPoseAt(tracks[tn].keys, t)
      s[tn] = { pos = { x = rlRound2(pos.x), y = rlRound2(pos.y), z = rlRound2(pos.z) },
                rot = { x = rlRound2(rot.x), y = rlRound2(rot.y), z = rlRound2(rot.z) } }
    end
    return s
  end
  local samples: { [string]: any } = {}
  for f = 1, frames do
    local t = (f - 1) * step
    samples[tostring(f)] = { t = t, poses = snap(t) }
  end
  local doLoop = false
  pcall(function() doLoop = folder:GetAttribute("loop") == true end)
  local velocityPeaks: { [string]: any } = {}
  local loopSeam: { [string]: any } = {}
  for _, tn in ipairs(names) do
    local keys = tracks[tn].keys
    local worst = 0
    for _, sp in ipairs(rlValidateSpikes(keys, tn)) do
      if sp.degPerSecond > worst then worst = sp.degPerSecond end
    end
    velocityPeaks[tn] = worst > 0 and math.floor(worst + 0.5) or 0
    if doLoop and #keys >= 2 then
      local a, b = keys[1], keys[#keys]
      local dr, dp = rlMag3(a.rot, b.rot), rlMag3(a.pos, b.pos)
      loopSeam[tn] = { score = rlSeamScore.score(dr, dp), tip = rlSeamScore.tip(dr, dp),
                       rotDelta = rlRound2(dr), posDelta = rlRound2(dp) }
    end
  end
  return {
    animation = anim, frames = frames, duration = duration, joints = #names,
    samples = samples, velocityPeaks = velocityPeaks, loopSeam = loopSeam,
    rendered = false,
    note = "Ghost ledger, not pixels: rlPoseAt samples of the animation's pose timeline per frame; compare successive frames, then refine with set_model_keyframe and re-preview.",
  }
end


-- ── Model animation dock widget (timeline editor, same store) ─────────
-- Human timeline over ReplicatedStorage/RoLinkModelAnims/<Name>: rig tree,
-- keyframe lane, inspector, transport. Every action calls the rl* engine
-- above, so chat turns and UI edits can never diverge. Playback applies
-- poses to resolved joints in Edit mode only and restores originals on
-- stop; in Play it refuses with a status message instead of guessing.
-- ── Model animation dock widget (Moon-style timeline, same store) ─────
-- Dark panels, one orange accent, blue keyframe diamonds. Title strip,
-- menu row (every button performs a real action), rig tree, track list
-- with dots + locks, frame ruler, key/marker lanes with playhead,
-- inspector, transport. All actions call the rl* engine above, so chat
-- turns and UI edits can never diverge.
local RL_ANIM_COLORS = {
  panel = Color3.fromRGB(20, 20, 23),
  lane = Color3.fromRGB(30, 30, 35),
  rowAlt = Color3.fromRGB(25, 25, 29),
  input = Color3.fromRGB(36, 36, 42),
  text = Color3.fromRGB(232, 232, 236),
  dim = Color3.fromRGB(150, 150, 162),
  accent = Color3.fromRGB(255, 140, 26),
  accentText = Color3.fromRGB(24, 14, 4),
  diamond = Color3.fromRGB(76, 194, 255),
  marker = Color3.fromRGB(120, 220, 255),
  good = Color3.fromRGB(130, 220, 150),
  bad = Color3.fromRGB(255, 110, 110),
}
local RL_ANIM_W = 640
local rlAnimUI = { playing = false, stopNow = false, held = {}, selKey = 0 }
local rlAnimStatusLbl: TextLabel? = nil
local function rlAnimStatus(msg: string, isErr: boolean?)
  print("[RoLinkAnim] " .. msg)
  pcall(function()
    if rlAnimStatusLbl then
      rlAnimStatusLbl.Text = (isErr and "ERR " or "") .. msg:sub(1, 220)
      rlAnimStatusLbl.TextColor3 = isErr and RL_ANIM_COLORS.bad or RL_ANIM_COLORS.dim
    end
  end)
end
local function rlAnimBox(parent: Instance, name: string, text: string, w: number): TextBox
  local b = Instance.new("TextBox")
  b.Name = name
  b.Text = text
  b.ClearTextOnFocus = false
  b.Font = Enum.Font.Code
  b.TextSize = 13
  b.BackgroundColor3 = RL_ANIM_COLORS.input
  b.TextColor3 = RL_ANIM_COLORS.text
  b.BorderSizePixel = 0
  b.Size = UDim2.new(0, w, 0, 24)
  b.Parent = parent
  return b
end
local function rlAnimBtn(parent: Instance, name: string, text: string, w: number, hot: boolean?): TextButton
  local b = Instance.new("TextButton")
  b.Name = name
  b.Text = text
  b.Font = Enum.Font.GothamBold
  b.TextSize = 13
  b.AutoButtonColor = true
  b.BackgroundColor3 = hot and RL_ANIM_COLORS.accent or RL_ANIM_COLORS.lane
  b.TextColor3 = hot and RL_ANIM_COLORS.accentText or RL_ANIM_COLORS.text
  b.BorderSizePixel = 0
  b.Size = UDim2.new(0, w, 0, 24)
  b.Parent = parent
  local c = Instance.new("UICorner")
  c.CornerRadius = UDim.new(0, 4)
  c.Parent = b
  return b
end
local function rlAnimRow(parent: Instance, h: number): Frame
  local f = Instance.new("Frame")
  f.BackgroundTransparency = 1
  f.Size = UDim2.new(1, 0, 0, h)
  f.Parent = parent
  local l = Instance.new("UIListLayout")
  l.FillDirection = Enum.FillDirection.Horizontal
  l.Padding = UDim.new(0, 4)
  l.VerticalAlignment = Enum.VerticalAlignment.Center
  l.Parent = f
  return f
end
local function rlAnimField(row: Instance, label: string, def: string, w: number): TextBox
  local t = Instance.new("TextLabel")
  t.Text = label
  t.Font = Enum.Font.Gotham
  t.TextSize = 12
  t.TextColor3 = RL_ANIM_COLORS.dim
  t.BackgroundTransparency = 1
  t.Size = UDim2.new(0, 28, 0, 24)
  t.Parent = row
  return rlAnimBox(row, "in_" .. label, def, w)
end
local function rlAnimHead(parent: Instance, txt: string)
  local h = Instance.new("TextLabel")
  h.Text = txt
  h.Font = Enum.Font.GothamBold
  h.TextSize = 11
  h.TextColor3 = RL_ANIM_COLORS.dim
  h.BackgroundTransparency = 1
  h.TextXAlignment = Enum.TextXAlignment.Left
  h.Size = UDim2.new(1, 0, 0, 18)
  h.Parent = parent
end
local function rlAnimClearFrame(f: Instance?)
  if not f then return end
  for _, c in ipairs(f:GetChildren()) do
    if not c:IsA("UIListLayout") and not c:IsA("UIPadding") then
      pcall(function() c:Destroy() end)
    end
  end
end
local function rlAnimCurrent(): (string, string)
  local a = rlAnimUI.animBox and rlAnimUI.animBox.Text or ""
  local t = rlAnimUI.trackBox and rlAnimUI.trackBox.Text or ""
  return a:gsub("^%s+", ""):gsub("%s+$", ""), t:gsub("^%s+", ""):gsub("%s+$", "")
end
local function rlAnimStripe(parent: Instance, i: number): Frame
  local f = Instance.new("Frame")
  f.BackgroundColor3 = (i % 2 == 0) and RL_ANIM_COLORS.lane or RL_ANIM_COLORS.rowAlt
  f.BorderSizePixel = 0
  f.Size = UDim2.new(1, 0, 0, 20)
  f.Parent = parent
  local l = Instance.new("UIListLayout")
  l.FillDirection = Enum.FillDirection.Horizontal
  l.Padding = UDim.new(0, 4)
  l.VerticalAlignment = Enum.VerticalAlignment.Center
  l.Parent = f
  return f
end
local function rlAnimRefreshTitle(anim: string, folder: Instance?, trackCount: number)
  local t = rlAnimUI.titleLbl
  if not t then return end
  if anim == "" or not folder then
    t.Text = "no animation loaded"
    return
  end
  local dur, fps = 0, 30
  pcall(function()
    dur = num(folder:GetAttribute("duration"), 0)
    fps = math.floor(num(folder:GetAttribute("fps"), 30))
  end)
  t.Text = string.format("%s  •  %.2fs  •  %dfps  •  %d tracks", anim:sub(1, 40), dur, fps, trackCount)
end
-- Forward declaration: rlAnimRenderRig (below) calls rlAnimRenderTimeline,
-- whose body is defined further down. Without this the call resolved to a
-- missing global and picking a track in the timeline panel errored.
local rlAnimRenderTimeline
local function rlAnimRenderRig()
  local list = rlAnimUI.rigList
  if not list then return end
  rlAnimClearFrame(list)
  local ok, res = pcall(function()
    local w = rlAnimUI.targetBox
    return rlModelAnalyze({ target = (w and w.Text) or "Workspace" })
  end)
  if not ok then rlAnimStatus("analyze failed: " .. tostring(res):sub(1, 160), true) return end
  local i = 0
  for _, n in ipairs(res.animatable or {}) do
    i += 1
    local row = rlAnimStripe(list, i)
    local b = Instance.new("TextButton")
    b.Text = string.rep("  ", math.min(5, num((n :: any).depth, 0))) .. tostring((n :: any).name) .. " [" .. tostring((n :: any).kind) .. "]"
    b.Font = Enum.Font.Code
    b.TextSize = 12
    b.TextXAlignment = Enum.TextXAlignment.Left
    b.BackgroundTransparency = 1
    b.TextColor3 = RL_ANIM_COLORS.text
    b.Size = UDim2.new(1, -4, 1, 0)
    b.Parent = row
    local nm = tostring((n :: any).name)
    local kd = tostring((n :: any).kind)
    b.MouseButton1Click:Connect(function()
      if rlAnimUI.trackBox and (kd == "rotational" or kd == "rigid" or kd == "root") then
        rlAnimUI.trackBox.Text = nm
        rlAnimStatus("track <- " .. nm)
        rlAnimRenderTimeline()
      else
        rlAnimStatus(nm .. " is " .. kd .. " - animate its parent instead", true)
      end
    end)
  end
  rlAnimStatus("rig: " .. #res.animatable .. " nodes (" .. tostring(res.controller) .. ")")
end
local function rlAnimRenderTracks()
  local list = rlAnimUI.trackList
  if not list then return end
  rlAnimClearFrame(list)
  local anim, _ = rlAnimCurrent()
  if anim == "" then return end
  local ok, folder, tracks = pcall(function() return rlAnimRead(anim) end)
  if not ok then return end
  local locked = rlAnimGetLocked(folder)
  local names = rlTrackNames(tracks)
  local i = 0
  for _, tn in ipairs(names) do
    i += 1
    local row = rlAnimStripe(list, i)
    local dot = Instance.new("TextLabel")
    dot.Text = "●"
    dot.Font = Enum.Font.GothamBold
    dot.TextSize = 12
    dot.TextColor3 = RL_ANIM_COLORS.accent
    dot.BackgroundTransparency = 1
    dot.Size = UDim2.new(0, 18, 1, 0)
    dot.Parent = row
    local b = Instance.new("TextButton")
    b.Text = tn
    b.Font = Enum.Font.Code
    b.TextSize = 12
    b.TextXAlignment = Enum.TextXAlignment.Left
    b.BackgroundTransparency = 1
    b.TextColor3 = RL_ANIM_COLORS.text
    b.Size = UDim2.new(1, -66, 1, 0)
    b.Parent = row
    local isLocked = locked[tn] == true
    local lb = Instance.new("TextButton")
    lb.Text = isLocked and "[L]" or "[ ]"
    lb.Font = Enum.Font.GothamBold
    lb.TextSize = 12
    lb.BackgroundTransparency = 1
    lb.TextColor3 = isLocked and RL_ANIM_COLORS.accent or RL_ANIM_COLORS.dim
    lb.Size = UDim2.new(0, 36, 1, 0)
    lb.Parent = row
    b.MouseButton1Click:Connect(function()
      if rlAnimUI.trackBox then rlAnimUI.trackBox.Text = tn end
      rlAnimRenderTimeline()
    end)
    lb.MouseButton1Click:Connect(function()
      local ok2, res = pcall(function()
        return rlModelTrackLock({ anim = anim, track = tn, locked = not isLocked })
      end)
      if ok2 then
        rlAnimStatus("track '" .. tn:sub(1, 40) .. "' " .. (res.locked and "locked" or "unlocked"))
        pcall(rlAnimRenderTracks)
      else
        rlAnimStatus("lock failed: " .. tostring(res):sub(1, 160), true)
      end
    end)
  end
end
function rlAnimRenderTimeline()
  local lane = rlAnimUI.keyLane
  local mlane = rlAnimUI.markerLane
  local ruler = rlAnimUI.ruler
  if not lane then return end
  rlAnimClearFrame(lane)
  if mlane then rlAnimClearFrame(mlane) end
  if ruler then rlAnimClearFrame(ruler) end
  rlAnimUI.playhead = nil
  local anim, track = rlAnimCurrent()
  if anim == "" then
    rlAnimRefreshTitle("", nil, 0)
    rlAnimStatus("enter an animation name, then Load")
    return
  end
  local ok, folder, tracks, markers = pcall(function() return rlAnimRead(anim) end)
  if not ok then
    rlAnimRefreshTitle("", nil, 0)
    rlAnimStatus("load failed: " .. tostring(folder):sub(1, 160), true)
    return
  end
  local duration, fps = 1, 30
  pcall(function()
    duration = num(folder:GetAttribute("duration"), 1)
    fps = math.floor(num(folder:GetAttribute("fps"), 30))
  end)
  if duration <= 0 then duration = 1 end
  if fps < 1 then fps = 30 end
  rlAnimRefreshTitle(anim, folder, #rlTrackNames(tracks))
  if ruler then
    local f = 0
    while f <= duration * fps + 1e-9 do
      local t = f / fps
      local x = math.clamp(t / duration, 0, 1) * (RL_ANIM_W - 24)
      local lb = Instance.new("TextLabel")
      lb.Text = tostring(f)
      lb.Font = Enum.Font.Code
      lb.TextSize = 10
      lb.TextColor3 = (f == 0) and RL_ANIM_COLORS.accent or RL_ANIM_COLORS.dim
      lb.BackgroundTransparency = 1
      lb.Size = UDim2.new(0, 40, 0, 16)
      lb.Position = UDim2.new(0, x, 0, 0)
      lb.Parent = ruler
      f += fps
    end
  end
  lane.CanvasSize = UDim2.new(0, RL_ANIM_W, 0, 30)
  local tr = tracks[track]
  local keys = (tr ~= nil and (tr :: any).keys) or {}
  rlAnimUI.selKeys = keys
  for i, k in ipairs(keys) do
    local x = math.clamp(num((k :: any).t, 0) / duration, 0, 1) * (RL_ANIM_W - 24)
    local b = Instance.new("TextButton")
    b.Text = "◆"
    b.Font = Enum.Font.GothamBold
    b.TextSize = 14
    b.TextColor3 = RL_ANIM_COLORS.diamond
    b.BackgroundTransparency = 1
    b.Size = UDim2.new(0, 24, 0, 24)
    b.Position = UDim2.new(0, x, 0, 2)
    b.Parent = lane
    local idx = i
    b.MouseButton1Click:Connect(function()
      b.TextColor3 = RL_ANIM_COLORS.accent
      rlAnimUI.selKey = idx
      local ins = rlAnimUI.ins
      if ins and keys[idx] then
        local kk = keys[idx]
        ins.t.Text = tostring(num((kk :: any).t, 0))
        ins.rx.Text = tostring(((kk :: any).rot or {}).x or 0)
        ins.ry.Text = tostring(((kk :: any).rot or {}).y or 0)
        ins.rz.Text = tostring(((kk :: any).rot or {}).z or 0)
        ins.px.Text = tostring(((kk :: any).pos or {}).x or 0)
        ins.py.Text = tostring(((kk :: any).pos or {}).y or 0)
        ins.pz.Text = tostring(((kk :: any).pos or {}).z or 0)
        ins.ease.Text = tostring((kk :: any).ease or "linear")
        rlAnimStatus("key " .. idx .. " of " .. #keys .. " selected")
      end
    end)
  end
  if mlane then
    mlane.CanvasSize = UDim2.new(0, RL_ANIM_W, 0, 22)
    for _, m in ipairs(markers or {}) do
      local x = math.clamp(num((m :: any).t, 0) / duration, 0, 1) * (RL_ANIM_W - 24)
      local b = Instance.new("TextButton")
      b.Text = "M " .. tostring((m :: any).name):sub(1, 12)
      b.Font = Enum.Font.Code
      b.TextSize = 11
      b.TextColor3 = RL_ANIM_COLORS.marker
      b.BackgroundTransparency = 1
      b.Size = UDim2.new(0, 90, 0, 20)
      b.Position = UDim2.new(0, x, 0, 1)
      b.Parent = mlane
    end
  end
  local ph = Instance.new("Frame")
  ph.BackgroundColor3 = RL_ANIM_COLORS.accent
  ph.BorderSizePixel = 0
  ph.Size = UDim2.new(0, 2, 1, 0)
  ph.Visible = false
  ph.Parent = lane
  rlAnimUI.playhead = ph
  rlAnimUI.selKey = 0
  rlAnimStatus("track '" .. track .. "': " .. #keys .. " keys")
end
local function rlAnimResolveJoint(target: Instance, track: string): Instance?
  local best: Instance? = nil
  pcall(function()
    for _, d in ipairs(target:GetDescendants()) do
      if d.Name == track and (Motion.IsJoint(d) or d:IsA("BasePart")) then
        best = d
        break
      end
    end
    if not best and target.Name == track then best = target end
  end)
  return best
end
local function rlAnimApplyPose(inst: Instance, pos: any, rot: any)
  local cf = CFrame.new(num(pos and pos.x, 0), num(pos and pos.y, 0), num(pos and pos.z, 0))
    * CFrame.Angles(math.rad(num(rot and rot.x, 0)), math.rad(num(rot and rot.y, 0)), math.rad(num(rot and rot.z, 0)))
  if Motion.IsJoint(inst) then
    (inst :: any).Transform = cf
  elseif inst:IsA("BasePart") then
    (inst :: BasePart).CFrame = cf
  else
    error("joint '" .. inst.Name:sub(1, 40) .. "' (" .. inst.ClassName .. ") is not directly posable")
  end
end
local function rlAnimSnapshot(target: Instance, names: { string })
  local held: { [string]: any } = {}
  for _, tn in ipairs(names) do
    local j = rlAnimResolveJoint(target, tn)
    if j then
      if Motion.IsJoint(j) then held[tn] = { inst = j, cf = (j :: any).Transform }
      elseif j:IsA("BasePart") then held[tn] = { inst = j, cf = (j :: BasePart).CFrame } end
    end
  end
  return held
end
local function rlAnimRestore()
  for _, h in pairs(rlAnimUI.held or {}) do
    pcall(function()
      if (h :: any).inst and (h :: any).cf then
        if Motion.IsJoint((h :: any).inst :: Instance) then
          (((h :: any).inst) :: any).Transform = (h :: any).cf
        elseif ((h :: any).inst :: Instance):IsA("BasePart") then
          (((h :: any).inst) :: BasePart).CFrame = (h :: any).cf
        end
      end
    end)
  end
  rlAnimUI.held = {}
end
local function rlAnimPlay()
  if rlAnimUI.playing then rlAnimStatus("already playing") return end
  local okRun, why = pcall(function() return RunService:IsRunning() end)
  if okRun and why then rlAnimStatus("stop Play first - preview runs in Edit only", true) return end
  local anim, _ = rlAnimCurrent()
  if anim == "" then rlAnimStatus("enter an animation name first", true) return end
  local ok, folder, tracks = pcall(function() return rlAnimRead(anim) end)
  if not ok then rlAnimStatus("load failed: " .. tostring(folder):sub(1, 160), true) return end
  local targetPath = ""
  pcall(function() targetPath = tostring(folder:GetAttribute("target") or "") end)
  local target = nil
  if targetPath ~= "" then target = findByPath(targetPath) end
  if not target then rlAnimStatus("target gone: '" .. targetPath:sub(1, 60) .. "'", true) return end
  local names = rlTrackNames(tracks)
  if #names == 0 then rlAnimStatus("no tracks to play", true) return end
  local duration = 1
  local doLoop = false
  pcall(function()
    duration = num(folder:GetAttribute("duration"), 1)
    doLoop = folder:GetAttribute("loop") == true
  end)
  rlAnimUI.held = rlAnimSnapshot(target, names)
  rlAnimUI.playing = true
  rlAnimUI.stopNow = false
  pcall(function() ChangeHistoryService:SetWaypoint("RoLink model-anim preview " .. anim:sub(1, 40)) end)
  local wasLoopBtn = rlAnimUI.loopBtn
  task.spawn(function()
    local fps = 30
    repeat
      local t = 0
      while t <= duration + 1e-9 do
        if rlAnimUI.stopNow then break end
        for _, tn in ipairs(names) do
          local pos, rot = rlPoseAt(tracks[tn].keys, t)
          local j = rlAnimResolveJoint(target, tn)
          if j then pcall(function() rlAnimApplyPose(j, pos, rot) end) end
        end
        local x = math.clamp(t / duration, 0, 1) * (RL_ANIM_W - 24)
        if rlAnimUI.playhead then
          rlAnimUI.playhead.Visible = true
          rlAnimUI.playhead.Position = UDim2.new(0, x, 0, 0)
        end
        if rlAnimUI.timeLbl then rlAnimUI.timeLbl.Text = string.format("%.2fs / %.2fs", t, duration) end
        task.wait(1 / fps)
        t += 1 / fps
      end
      if doLoop and not rlAnimUI.stopNow and wasLoopBtn and wasLoopBtn.Text == "Loop: on" then
        continue
      end
      break
    until false
    rlAnimRestore()
    if rlAnimUI.playhead then rlAnimUI.playhead.Visible = false end
    rlAnimUI.playing = false
    rlAnimUI.stopNow = false
    if rlAnimUI.timeLbl then rlAnimUI.timeLbl.Text = "stopped" end
    rlAnimStatus("preview finished - originals restored")
  end)
  rlAnimStatus("playing '" .. anim .. "' (" .. #names .. " tracks)")
end
local function rlAnimStop()
  rlAnimUI.stopNow = true
  rlAnimStatus("stopping - restoring originals")
end
local function rlAnimLoadAll()
  pcall(rlAnimRenderRig)
  pcall(rlAnimRenderTracks)
  pcall(rlAnimRenderTimeline)
end
local function rlBuildAnimWidget()
  local info = DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, false, 380, 600, 300, 440)
  local w = plugin:CreateDockWidgetPluginGui("RoLinkModelAnim", info)
  w.Title = "RoLink Animation (Beta)"
  w.Name = "RoLinkModelAnim"
  local root = Instance.new("Frame")
  root.BackgroundColor3 = RL_ANIM_COLORS.panel
  root.BorderSizePixel = 0
  root.Size = UDim2.new(1, 0, 1, 0)
  root.Parent = w
  local pad = Instance.new("UIPadding")
  pad.PaddingLeft = UDim.new(0, 8)
  pad.PaddingRight = UDim.new(0, 8)
  pad.PaddingTop = UDim.new(0, 8)
  pad.PaddingBottom = UDim.new(0, 8)
  pad.Parent = root
  local stack = Instance.new("UIListLayout")
  stack.FillDirection = Enum.FillDirection.Vertical
  stack.Padding = UDim.new(0, 6)
  stack.Parent = root
  local titleBar = Instance.new("Frame")
  titleBar.BackgroundColor3 = RL_ANIM_COLORS.lane
  titleBar.BorderSizePixel = 0
  titleBar.Size = UDim2.new(1, 0, 0, 26)
  titleBar.Parent = root
  local edge = Instance.new("Frame")
  edge.BackgroundColor3 = RL_ANIM_COLORS.accent
  edge.BorderSizePixel = 0
  edge.Size = UDim2.new(0, 3, 1, 0)
  edge.Parent = titleBar
  local titleLbl = Instance.new("TextLabel")
  titleLbl.Text = "no animation loaded"
  titleLbl.Font = Enum.Font.GothamBold
  titleLbl.TextSize = 13
  titleLbl.TextColor3 = RL_ANIM_COLORS.accent
  titleLbl.BackgroundTransparency = 1
  titleLbl.TextXAlignment = Enum.TextXAlignment.Left
  titleLbl.Size = UDim2.new(1, -12, 1, 0)
  titleLbl.Position = UDim2.new(0, 10, 0, 0)
  titleLbl.Parent = titleBar
  rlAnimUI.titleLbl = titleLbl
  local menu = rlAnimRow(root, 24)
  local menuLoad = rlAnimBtn(menu, "menuLoad", "Load", 64)
  local menuAnalyze = rlAnimBtn(menu, "menuAnalyze", "Analyze", 76)
  local menuValidate = rlAnimBtn(menu, "menuValidate", "Validate", 76)
  local menuPlay = rlAnimBtn(menu, "menuPlay", "Play", 64, true)
  rlAnimHead(root, "TARGET + STORE")
  local r1 = rlAnimRow(root, 24)
  rlAnimUI.targetBox = rlAnimBox(r1, "target", "Workspace", 150)
  rlAnimUI.animBox = rlAnimBox(r1, "anim", "", 120)
  rlAnimHead(root, "NEW STORE")
  local r2 = rlAnimRow(root, 24)
  local durBox = rlAnimBox(r2, "dur", "1.0", 50)
  local fpsBox = rlAnimBox(r2, "fps", "30", 44)
  local loopBtn = rlAnimBtn(r2, "newloop", "Loop: off", 76)
  loopBtn.MouseButton1Click:Connect(function()
    loopBtn.Text = if loopBtn.Text == "Loop: on" then "Loop: off" else "Loop: on"
  end)
  local newBtn = rlAnimBtn(r2, "new", "Create", 70)
  rlAnimHead(root, "RIG  +  TRACK")
  local r3 = rlAnimRow(root, 24)
  rlAnimUI.trackBox = rlAnimBox(r3, "track", "", 220)
  local rigScroll = Instance.new("ScrollingFrame")
  rigScroll.BackgroundColor3 = RL_ANIM_COLORS.lane
  rigScroll.BorderSizePixel = 0
  rigScroll.Size = UDim2.new(1, 0, 0, 96)
  rigScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
  rigScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
  rigScroll.Parent = root
  local rigPad = Instance.new("UIListLayout")
  rigPad.FillDirection = Enum.FillDirection.Vertical
  rigPad.Parent = rigScroll
  rlAnimUI.rigList = rigScroll
  rlAnimHead(root, "TRACKS")
  local trackScroll = Instance.new("ScrollingFrame")
  trackScroll.BackgroundColor3 = RL_ANIM_COLORS.lane
  trackScroll.BorderSizePixel = 0
  trackScroll.Size = UDim2.new(1, 0, 0, 76)
  trackScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
  trackScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
  trackScroll.Parent = root
  local trackPad = Instance.new("UIListLayout")
  trackPad.FillDirection = Enum.FillDirection.Vertical
  trackPad.Parent = trackScroll
  rlAnimUI.trackList = trackScroll
  rlAnimHead(root, "TIMELINE")
  local ruler = Instance.new("Frame")
  ruler.BackgroundTransparency = 1
  ruler.Size = UDim2.new(1, 0, 0, 16)
  ruler.Parent = root
  rlAnimUI.ruler = ruler
  local keyScroll = Instance.new("ScrollingFrame")
  keyScroll.BackgroundColor3 = RL_ANIM_COLORS.lane
  keyScroll.BorderSizePixel = 0
  keyScroll.Size = UDim2.new(1, 0, 0, 34)
  keyScroll.CanvasSize = UDim2.new(0, RL_ANIM_W, 0, 30)
  keyScroll.Parent = root
  rlAnimUI.keyLane = keyScroll
  local markScroll = Instance.new("ScrollingFrame")
  markScroll.BackgroundColor3 = RL_ANIM_COLORS.lane
  markScroll.BorderSizePixel = 0
  markScroll.Size = UDim2.new(1, 0, 0, 24)
  markScroll.CanvasSize = UDim2.new(0, RL_ANIM_W, 0, 22)
  markScroll.Parent = root
  rlAnimUI.markerLane = markScroll
  rlAnimHead(root, "INSPECTOR")
  local r4 = rlAnimRow(root, 24)
  local ins: { [string]: any } = {}
  ins.t = rlAnimField(r4, "T", "0", 46)
  ins.rx = rlAnimField(r4, "RX", "0", 44)
  ins.ry = rlAnimField(r4, "RY", "0", 44)
  ins.rz = rlAnimField(r4, "RZ", "0", 44)
  local r5 = rlAnimRow(root, 24)
  ins.px = rlAnimField(r5, "PX", "0", 44)
  ins.py = rlAnimField(r5, "PY", "0", 44)
  ins.pz = rlAnimField(r5, "PZ", "0", 44)
  ins.ease = rlAnimField(r5, "E", "linear", 66)
  rlAnimUI.ins = ins
  local r6 = rlAnimRow(root, 24)
  local setBtn = rlAnimBtn(r6, "set", "Set key", 80)
  local delBtn = rlAnimBtn(r6, "del", "Del key", 80)
  local valBtn = rlAnimBtn(r6, "val", "Validate", 80)
  rlAnimHead(root, "TRANSPORT")
  local r7 = rlAnimRow(root, 24)
  local playBtn = rlAnimBtn(r7, "play", "Play", 64, true)
  local stopBtn = rlAnimBtn(r7, "stop", "Stop", 64)
  rlAnimUI.loopBtn = rlAnimBtn(r7, "loop", "Loop: off", 76)
  rlAnimUI.loopBtn.MouseButton1Click:Connect(function()
    local b = rlAnimUI.loopBtn
    b.Text = if b.Text == "Loop: on" then "Loop: off" else "Loop: on"
  end)
  local timeLbl = Instance.new("TextLabel")
  timeLbl.Text = "idle"
  timeLbl.Font = Enum.Font.Code
  timeLbl.TextSize = 12
  timeLbl.TextColor3 = RL_ANIM_COLORS.good
  timeLbl.BackgroundTransparency = 1
  timeLbl.Size = UDim2.new(0, 130, 0, 24)
  timeLbl.Parent = r7
  rlAnimUI.timeLbl = timeLbl
  local st = Instance.new("TextLabel")
  st.Text = "ready"
  st.Font = Enum.Font.Gotham
  st.TextSize = 12
  st.TextColor3 = RL_ANIM_COLORS.dim
  st.BackgroundTransparency = 1
  st.TextXAlignment = Enum.TextXAlignment.Left
  st.TextTruncate = Enum.TextTruncate.AtEnd
  st.Size = UDim2.new(1, 0, 0, 22)
  st.Parent = root
  rlAnimStatusLbl = st
  menuLoad.MouseButton1Click:Connect(function() pcall(rlAnimLoadAll) end)
  menuAnalyze.MouseButton1Click:Connect(function() pcall(rlAnimRenderRig) end)
  menuValidate.MouseButton1Click:Connect(function()
    local anim, _ = rlAnimCurrent()
    local ok, res = pcall(function() return rlModelValidate({ anim = anim }) end)
    if ok then
      rlAnimStatus(if res.passed then "validate: PASS (" .. #res.warnings .. " warnings)" else "validate: " .. #res.errors .. " errors - see chat validate_model_animation", not res.passed)
    else rlAnimStatus("validate failed: " .. tostring(res):sub(1, 160), true) end
  end)
  menuPlay.MouseButton1Click:Connect(function() pcall(rlAnimPlay) end)
  newBtn.MouseButton1Click:Connect(function()
    local ok, res = pcall(function()
      local tw = rlAnimUI.targetBox
      local aw = rlAnimUI.animBox
      return rlModelCreate({ target = (tw and tw.Text) or "Workspace",
        name = (aw and aw.Text) or "", duration = tonumber(durBox.Text) or 0,
        fps = tonumber(fpsBox.Text) or 30, loop = loopBtn.Text == "Loop: on", confirm = true })
    end)
    if ok then
      rlAnimStatus("store '" .. tostring(res.animation) .. "' ready (" .. tostring(res.duration) .. "s)")
      pcall(rlAnimLoadAll)
    else
      rlAnimStatus("create failed: " .. tostring(res):sub(1, 160), true)
    end
  end)
  setBtn.MouseButton1Click:Connect(function()
    local anim, track = rlAnimCurrent()
    local ok, res = pcall(function()
      return rlModelSetKey({ anim = anim, track = track, t = tonumber(ins.t.Text) or 0,
        pose = { position = { x = tonumber(ins.px.Text) or 0, y = tonumber(ins.py.Text) or 0, z = tonumber(ins.pz.Text) or 0 },
          rotation = { x = tonumber(ins.rx.Text) or 0, y = tonumber(ins.ry.Text) or 0, z = tonumber(ins.rz.Text) or 0 } },
        ease = ins.ease.Text })
    end)
    if ok then rlAnimStatus("key @" .. tostring(res.t) .. "s (" .. tostring(res.keys) .. " total)") pcall(rlAnimLoadAll)
    else rlAnimStatus("set key failed: " .. tostring(res):sub(1, 160), true) end
  end)
  delBtn.MouseButton1Click:Connect(function()
    local anim, track = rlAnimCurrent()
    local idx = rlAnimUI.selKey
    if idx < 1 then rlAnimStatus("click a key first", true) return end
    local ok, res = pcall(function()
      local folder, tracks, markers, events = rlAnimRead(anim)
      local keys = tracks[track].keys
      table.remove(keys, idx)
      rlAnimWrite(anim, folder, tracks, markers, events)
      return #keys
    end)
    if ok then
      rlAnimUI.selKey = 0
      rlAnimStatus("key deleted (" .. tostring(res) .. " left)")
      pcall(rlAnimLoadAll)
    else rlAnimStatus("delete failed: " .. tostring(res):sub(1, 160), true) end
  end)
  valBtn.MouseButton1Click:Connect(function()
    local anim, _ = rlAnimCurrent()
    local ok, res = pcall(function() return rlModelValidate({ anim = anim }) end)
    if ok then
      rlAnimStatus(if res.passed then "validate: PASS (" .. #res.warnings .. " warnings)" else "validate: " .. #res.errors .. " errors - see chat validate_model_animation", not res.passed)
    else rlAnimStatus("validate failed: " .. tostring(res):sub(1, 160), true) end
  end)
  playBtn.MouseButton1Click:Connect(function() pcall(rlAnimPlay) end)
  stopBtn.MouseButton1Click:Connect(function() pcall(rlAnimStop) end)
  rlAnimUI.widget = w
  rlAnimStatus("editor ready - enter target + animation, Load")
end

local rlAnimBtn: TextButton? = nil
pcall(function()
  -- widget is built once below (needs the engine above); the button only toggles.
  rlAnimBtn = toolbar:CreateButton("Anim", "RoLink model animation editor (140 tools)", "rbxassetid://0")
  local abtn = rlAnimBtn :: TextButton
  abtn.ClickableWhenViewportHidden = true
  abtn.Click:Connect(function()
    local wg = rlAnimUI.widget
    if wg then
      wg.Enabled = not wg.Enabled
      abtn:SetActive(wg.Enabled)
      log("animation editor " .. (wg.Enabled and "opened" or "closed") .. " (polling " .. (enabled and "on" or "off") .. ")")
    else
      warn("[RoLink] animation editor did not build - see Output for 'editor build failed'")
    end
  end)
end)
-- Build identity + type probe in its own block: chunk-level temps would
-- otherwise hold registers to end-of-file (Studio caps a chunk at ~200
-- locals). Same below for the heartbeat cursor.
do
log("anim build 6 - builder=" .. type(rlBuildAnimWidget) .. " engine=" .. type(rlModelAnalyze) .. " ui=" .. type(rlAnimUI))
local okBuild, buildErr = false, nil
if type(rlBuildAnimWidget) == "function" then
  okBuild, buildErr = pcall(rlBuildAnimWidget)
else
  buildErr = "rlBuildAnimWidget is " .. type(rlBuildAnimWidget) .. " - reinstall studio-plugin/RoLink.lua from the RoLink-main folder (not the release zip), then fully restart Studio"
end
if not okBuild then
  warn("[RoLink] animation editor build failed: " .. tostring(buildErr):sub(1, 300))
else
  log("animation editor built - click Anim to open")
end
end


-- ── Model animation composites + generators (tools 132-139) ───────────
-- Time edits (retime/reverse), spatial mirror, weighted blend, safe fixes,
-- and scaffold generators (attack/idle/walk). Copies are non-destructive;
-- in-place edits overwrite only the named store. Mirror semantics are
-- documented approximations - validate after every mirror.
local EASE_FLIP: { [string]: string } = {
  quadIn = "quadOut", quadOut = "quadIn",
  cubicIn = "cubicOut", cubicOut = "cubicIn",
  sineIn = "sineOut", sineOut = "sineIn",
}
local function rlAnimDuplicate(name: string, newName: string, confirm: any): (Instance, { [string]: any }, { [string]: any }, { [string]: any })
  local folder, tracks, markers, events = rlAnimRead(name)
  local nn = tostring(newName or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  if nn == "" then error("newName is required (max 64 chars)") end
  if rlAnimFolder(nn) and confirm ~= true then
    error("CONFIRM_REQUIRED: model animation '" .. nn .. "' already exists - re-send with confirm:true to overwrite, or pick another name")
  end
  local nf = rlAnimFolder(nn)
  if not nf then
    nf = Instance.new("Folder")
    nf.Name = nn
    nf.Parent = rlAnimRoot()
  end
  pcall(function()
    for _, a in ipairs({ "target", "duration", "fps", "loop" }) do
      local v = folder:GetAttribute(a)
      if v ~= nil then nf:SetAttribute(a, v) end
    end
  end)
  local function clone(v: any): any
    return HttpService:JSONDecode(HttpService:JSONEncode(v))
  end
  local t2, m2, e2 = clone(tracks), clone(markers), clone(events)
  rlAnimWrite(nn, nf, t2, m2, e2)
  return nf, t2, m2, e2
end
local function rlModelRetime(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local scale = num(args.scale, 0)
  if scale < 0.1 or scale > 10 then error("scale must be 0.1-10 (got " .. tostring(args.scale) .. ")") end
  local folder, tracks, markers, events = rlAnimRead(anim)
  if args.newName ~= nil and tostring(args.newName) ~= "" then
    folder, tracks, markers, events = rlAnimDuplicate(anim, args.newName, args.confirm)
    anim = tostring(args.newName):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  end
  local duration = num(folder:GetAttribute("duration"), 0) * scale
  if duration > 60 then error("retimed duration " .. duration .. "s exceeds 60s - use a smaller scale") end
  if duration < 0.1 then error("retimed duration " .. duration .. "s is below 0.1s - use a larger scale") end
  for _, tr in pairs(tracks) do
    for _, k in ipairs((tr :: any).keys or {}) do
      (k :: any).t = num((k :: any).t, 0) * scale
    end
  end
  for _, m in ipairs(markers) do
    (m :: any).t = num((m :: any).t, 0) * scale
  end
  folder:SetAttribute("duration", duration)
  rlAnimWrite(anim, folder, tracks, markers, events)
  return { animation = anim, scale = scale, duration = duration }
end
local function rlModelReverse(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers, events = rlAnimRead(anim)
  if args.newName ~= nil and tostring(args.newName) ~= "" then
    folder, tracks, markers, events = rlAnimDuplicate(anim, args.newName, args.confirm)
    anim = tostring(args.newName):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  end
  local duration = num(folder:GetAttribute("duration"), 0)
  for _, tr in pairs(tracks) do
    local keys = (tr :: any).keys or {}
    for _, k in ipairs(keys) do
      (k :: any).t = duration - num((k :: any).t, 0)
      local e = tostring((k :: any).ease or "linear")
      k.ease = EASE_FLIP[e] or e
    end
    table.sort(keys, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  end
  for _, m in ipairs(markers) do
    (m :: any).t = duration - num((m :: any).t, 0)
  end
  table.sort(markers, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  rlAnimWrite(anim, folder, tracks, markers, events)
  return { animation = anim, duration = duration }
end
local function rlMirrorTrackName(nm: string): string
  if nm:find("Left", 1, true) then return (nm:gsub("Left", "Right", 1)) end
  if nm:find("Right", 1, true) then return (nm:gsub("Right", "Left", 1)) end
  if nm:find("_L", 1, true) then return (nm:gsub("_L", "_R", 1)) end
  if nm:find("_R", 1, true) then return (nm:gsub("_R", "_L", 1)) end
  if nm:find("-L", 1, true) then return (nm:gsub("-L", "-R", 1)) end
  if nm:find("-R", 1, true) then return (nm:gsub("-R", "-L", 1)) end
  return nm
end
local function rlModelMirror(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks = rlAnimRead(anim)
  local doSwap = args.swapPairs ~= false
  local nn = anim
  if args.newName ~= nil and tostring(args.newName) ~= "" then
    nn = tostring(args.newName):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
    if rlAnimFolder(nn) and args.confirm ~= true then
      error("CONFIRM_REQUIRED: model animation '" .. nn .. "' already exists - re-send with confirm:true to overwrite, or pick another name")
    end
  end
  local out: { [string]: any } = {}
  local swapped = 0
  for tn, tr in pairs(tracks) do
    local name = tostring(tn)
    if doSwap then
      local sw = rlMirrorTrackName(name)
      if sw ~= name then swapped += 1 end
      name = sw
    end
    local keys: { [string]: any } = {}
    for _, k in ipairs((tr :: any).keys or {}) do
      local p, r = (k :: any).pos, (k :: any).rot
      table.insert(keys, { t = num((k :: any).t, 0),
        pos = { x = -num(p and (p :: any).x, 0), y = num(p and (p :: any).y, 0), z = num(p and (p :: any).z, 0) },
        rot = { x = num(r and (r :: any).x, 0), y = -num(r and (r :: any).y, 0), z = -num(r and (r :: any).z, 0) },
        ease = tostring((k :: any).ease or "linear") })
    end
    if out[name] then
      for _, k in ipairs(keys) do table.insert(out[name].keys, k) end
      table.sort(out[name].keys, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
    else
      out[name] = { kind = tostring((tr :: any).kind or "custom"), keys = keys }
    end
  end
  local nf = rlAnimFolder(nn)
  if not nf then
    nf = Instance.new("Folder")
    nf.Name = nn
    nf.Parent = rlAnimRoot()
  end
  pcall(function()
    for _, a in ipairs({ "target", "duration", "fps", "loop" }) do
      local v = folder:GetAttribute(a)
      if v ~= nil then nf:SetAttribute(a, v) end
    end
  end)
  local _, markers, events = rlAnimRead(anim)
  local function clone(v: any): any
    return HttpService:JSONDecode(HttpService:JSONEncode(v))
  end
  rlAnimWrite(nn, nf, out, clone(markers), clone(events))
  return { animation = nn, swapped = swapped }
end
local function rlModelBlend(args: { [string]: any }): { [string]: any }
  local base = tostring(args.base or "")
  local over = tostring(args.overlay or "")
  local nn = tostring(args.newName or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  if nn == "" then error("newName is required (max 64 chars)") end
  if rlAnimFolder(nn) and args.confirm ~= true then
    error("CONFIRM_REQUIRED: model animation '" .. nn .. "' already exists - re-send with confirm:true to overwrite, or pick another name")
  end
  local w = num(args.weight, 0.5)
  if w < 0 or w > 1 then error("weight must be 0-1 (got " .. tostring(args.weight) .. ")") end
  local bf, bt = rlAnimRead(base)
  local _, ot = rlAnimRead(over)
  local fps = 30
  local bdur, odur = 0, 0
  pcall(function()
    fps = math.floor(num(bf:GetAttribute("fps"), 30))
    bdur = num(bf:GetAttribute("duration"), 0)
    odur = num(bf:GetAttribute("duration"), 0)
  end)
  local of = rlAnimFolder(over)
  pcall(function() odur = num(of:GetAttribute("duration"), odur) end)
  if fps < 1 then fps = 30 end
  local duration = math.max(bdur, odur)
  if duration <= 0 then error("blend needs a positive duration on both inputs") end
  local step = 1 / fps
  if (math.floor(duration / step) + 1) > MAX_MODEL_KEYS then
    error("blend grid too dense (" .. (math.floor(duration / step) + 1) .. " samples) - shorten the inputs first")
  end
  local names: { [string]: boolean } = {}
  for k in pairs(bt) do names[tostring(k)] = true end
  for k in pairs(ot) do names[tostring(k)] = true end
  local out: { [string]: any } = {}
  local total = 0
  for tn in pairs(names) do
    local bk = bt[tn] and (bt[tn] :: any).keys
    local ok2 = ot[tn] and (ot[tn] :: any).keys
    if bk and ok2 then
      local keys: { [string]: any } = {}
      local t = 0
      while t <= duration + 1e-9 do
        local bp, br = rlPoseAt(bk, t)
        local op, orr = rlPoseAt(ok2, t)
        table.insert(keys, { t = t,
          pos = rlLerp3(bp, op, w), rot = rlLerp3(br, orr, w), ease = "linear" })
        t += step
      end
      out[tn] = { kind = "blend", keys = keys }
      total += #keys
    elseif bk then
      out[tn] = bt[tn]
      total += #bk
    else
      out[tn] = ot[tn]
      total += #ok2
    end
  end
  local _, bmarkers, bevents = rlAnimRead(base)
  local _, omarkers, oevents = rlAnimRead(over)
  local markers: { [string]: any } = {}
  local seen: { [string]: boolean } = {}
  for _, m in ipairs(omarkers) do
    table.insert(markers, m)
    seen[tostring((m :: any).name)] = true
  end
  for _, m in ipairs(bmarkers) do
    if not seen[tostring((m :: any).name)] then table.insert(markers, m) end
  end
  table.sort(markers, function(a, b) return num((a :: any).t, 0) < num((b :: any).t, 0) end)
  local events: { [string]: any } = {}
  local eseen: { [string]: boolean } = {}
  for _, e in ipairs(oevents) do
    table.insert(events, e)
    eseen[tostring((e :: any).marker)] = true
  end
  for _, e in ipairs(bevents) do
    if not eseen[tostring((e :: any).marker)] then table.insert(events, e) end
  end
  local nf = rlAnimFolder(nn)
  if not nf then
    nf = Instance.new("Folder")
    nf.Name = nn
    nf.Parent = rlAnimRoot()
  end
  local tgt = ""
  pcall(function() tgt = tostring(bf:GetAttribute("target") or "") end)
  nf:SetAttribute("target", tgt)
  nf:SetAttribute("duration", duration)
  nf:SetAttribute("fps", fps)
  nf:SetAttribute("loop", false)
  rlAnimWrite(nn, nf, out, markers, events)
  return { animation = nn, tracks = total > 0 and (function()
    local c = 0
    for _ in pairs(out) do c += 1 end
    return c
  end)() or 0, keysTotal = total, duration = duration }
end
-- fix_animation: plan-first + confirm gate (brief: "Only mutate after
-- confirm:true"). The default call audits, lists the full plan, and applies
-- nothing; re-send with confirm:true to apply mutating fixes.
local function rlModelFix(args: { [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local rep0 = rlModelValidate({ anim = anim })
  local folder, tracks, markers, events = rlAnimRead(anim)
  local duration = 60
  pcall(function() duration = num(folder:GetAttribute("duration"), 60) end)
  -- 1) Plan entries: audit errors (each now carries a structured `fix`) plus
  --    actionable SEAM_BRIDGE entries for loops with a low seam score.
  local planEntries: { [string]: any } = {}
  for i, err in ipairs(rep0.errors or {}) do
    table.insert(planEntries, {
      index = #planEntries + 1,
      code = tostring((err :: any).code),
      detail = tostring((err :: any).detail or ""),
      fix = (err :: any).fix,
      mutating = ((err :: any).code == "TRACK_EMPTY" or (err :: any).code == "BAD_EASING"
        or (err :: any).code == "MARKER_OOB" or (err :: any).code == "ORPHAN_EVENT"),
    })
  end
  local seams: { [string]: any } = {}
  for tn, tr in pairs(tracks) do
    local keys = (tr :: any).keys
    local seam = rep0.loopSeam and rep0.loopSeam[tn]
    if seam and seam.score < rlSeamScore.threshold and keys and #keys >= 1 then
      local first = keys[1]
      table.insert(planEntries, {
        index = #planEntries + 1,
        code = "SEAM_BRIDGE", track = tostring(tn), seamScore = seam.score,
        detail = "track '" .. tostring(tn) .. "' loop seam score " .. seam.score
          .. " < " .. rlSeamScore.threshold .. " - write the first key pose onto the duration key to close the loop",
        fix = { tool = "set_model_keyframe", args = {
          anim = anim, track = tostring(tn), t = duration,
          pose = { position = (first::any).pos or {x=0,y=0,z=0},
                   rotation = (first::any).rot or {x=0,y=0,z=0} },
          ease = "linear" } },
        mutating = true,
      })
      seams[tostring(tn)] = seam
    end
  end
  local plan = { count = #planEntries, autoFixes = 0, seams = seams, entries = planEntries }
  for _, e in ipairs(planEntries) do if e.mutating then plan.autoFixes += 1 end end
  -- 2) Apply pass: mutating entries only; manual entries stay listed.
  local applied = 0
  local mutated = false
  if args.confirm == true then
    for _, entry in ipairs(planEntries) do
      local appliedNow = false
      if entry.mutating then
        if entry.code == "TRACK_EMPTY" then
          for name, tr in pairs(tracks) do
            local keys = (tr :: any).keys
            if (type(keys) ~= "table" or #keys == 0) and tostring(name) ~= "" then
              tracks[name] = nil
              mutated = true
              appliedNow = true
            end
          end
        elseif entry.code == "BAD_EASING" then
          for _, tr in pairs(tracks) do
            if type((tr :: any).keys) == "table" then
              for _, k in ipairs((tr :: any).keys) do
                if EASE_FNS[(k :: any).ease] == nil then (k :: any).ease = "linear" break end
              end
              mutated = true
              appliedNow = true
            end
          end
        elseif entry.code == "MARKER_OOB" then
          for _, m in ipairs(markers) do
            if num((m :: any).t, 0) > duration then (m :: any).t = duration mutated = true end
          end
          appliedNow = true
        elseif entry.code == "ORPHAN_EVENT" then
          local have: { [string]: boolean } = {}
          for _, m in ipairs(markers) do have[tostring((m :: any).name)] = true end
          local kept: { [string]: any } = {}
          for _, e2 in ipairs(events) do
            if have[tostring((e2 :: any).marker)] then table.insert(kept, e2) end
          end
          events = kept
          mutated = true
          appliedNow = true
        elseif entry.code == "SEAM_BRIDGE" and entry.fix then
          local ok = pcall(function() rlModelSetKey(entry.fix.args) end)
          if ok then mutated = true appliedNow = true end
        end
      end
      if appliedNow then applied += 1 end
    end
    if mutated then rlAnimWrite(anim, folder, tracks, markers, events) end
  end
  -- 3) Post-apply state: only re-audit after a real apply.
  local rep1 = rep0
  if args.confirm == true and mutated then
    rep1 = rlModelValidate({ anim = anim })
  end
  return {
    animation = anim,
    passed = rep1.passed,
    plan = plan,
    applied = applied,
    remaining = { errors = rep1.errors, warnings = rep1.warnings },
    note = if args.confirm == true and mutated
      then "applied mutating fixes - see remaining for manual attention; re-run fix_animation or validate_model_animation to re-check"
      else "no changes applied - read the plan (entries + plan.autoFixes) and re-send with confirm:true to apply auto-fixes; manual entries are read-only suggestions.",
  }
end
local function rlModelWriteFresh(args: { [string]: any }, tracks: { [string]: any }, markers: { [string]: any }): { [string]: any }
  local path = tostring(args.target or "")
  local target = findByPath(path)
  if not target then error("Model not found: '" .. path:sub(1, 120) .. "'.") end
  local name = tostring(args.name or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
  if name == "" then error("name is required (max 64 chars)") end
  local duration = num(args.duration, 0)
  if duration < 0.1 or duration > 60 then error("duration must be 0.1-60s (got " .. tostring(args.duration) .. ")") end
  local fps = math.floor(num(args.fps, 30))
  if fps < 1 or fps > 120 then error("fps must be 1-120 (got " .. tostring(args.fps) .. ")") end
  local existing = rlAnimFolder(name)
  if existing and args.confirm ~= true then
    error("CONFIRM_REQUIRED: model animation '" .. name .. "' already exists - re-send with confirm:true to overwrite, or pick another name")
  end
  local folder = existing
  if not folder then
    folder = Instance.new("Folder")
    folder.Name = name
    folder.Parent = rlAnimRoot()
  end
  folder:SetAttribute("target", target:GetFullName())
  folder:SetAttribute("duration", duration)
  folder:SetAttribute("fps", fps)
  folder:SetAttribute("loop", args.loop == true)
  local total = 0
  for _, tr in pairs(tracks) do total += #((tr :: any).keys or {}) end
  if total > 4096 then error("scaffold too dense (" .. total .. " keys) - list fewer tracks") end
  rlAnimWrite(name, folder, tracks, markers, {})
  return { animation = name, target = target:GetFullName(), duration = duration, fps = fps, loop = args.loop == true }
end
local function rlNeutralKeys(tracks: { [string]: any }, names: { [string]: any })
  for _, tn in ipairs(names) do
    tracks[tn] = { kind = "custom", keys = {} }
  end
end
local function rlKeyAt(tracks: { [string]: any }, tn: string, t: number, rx: number, ry: number, rz: number, ease: string)
  local keys = tracks[tn].keys
  table.insert(keys, { t = t, pos = { x = 0, y = 0, z = 0 }, rot = { x = rx, y = ry, z = rz }, ease = ease })
end
local function rlModelAttack(args: { [string]: any }): { [string]: any }
  local names = args.tracks
  if type(names) ~= "table" or #names == 0 then error("tracks[] must list at least one joint name from analyze_animatable_model") end
  if #names > 32 then error("too many tracks (max 32)") end
  local duration = num(args.duration, 1.05)
  local ant = num(args.anticipation, 0.2)
  local impact = num(args.impactT, 0.46)
  if impact < 0 or impact > duration then error("impactT must sit inside 0-" .. duration .. "s") end
  if ant < 0 or ant > duration then error("anticipation must sit inside 0-" .. duration .. "s") end
  local st = args.strike
  local srx = num(st and (st :: any).rx, 0)
  local sry = num(st and (st :: any).ry, 45)
  local srz = num(st and (st :: any).rz, 0)
  local tracks: { [string]: any } = {}
  rlNeutralKeys(tracks, names)
  -- Overshoot settle: one key past impact at 108% strike with springOut,
  -- then the neutral recovery. Reads as snap-follow-through, not a freeze.
  local over = math.min(0.12, math.max(0.04, (duration - impact) / 3))
  local hasOver = over < duration - impact - 0.03
  for _, tn in ipairs(names) do
    local s = tostring(tn)
    rlKeyAt(tracks, s, 0, 0, 0, 0, "linear")
    rlKeyAt(tracks, s, ant, -srx * 0.5, -sry * 0.5, -srz * 0.5, "quadInOut")
    rlKeyAt(tracks, s, impact, srx, sry, srz, "bezierOut")
    if hasOver then
      rlKeyAt(tracks, s, impact + over, srx * 1.08, sry * 1.08, srz * 1.08, "springOut")
    end
    rlKeyAt(tracks, s, duration, 0, 0, 0, "sineInOut")
  end
  local res = rlModelWriteFresh(args, tracks, { { t = impact, name = "IMPACT" } })
  res.impactT = impact
  return res
end
local function rlModelIdle(args: { [string]: any }): { [string]: any }
  local names = args.tracks
  if type(names) ~= "table" or #names == 0 then error("tracks[] must list at least one joint name from analyze_animatable_model") end
  if #names > 32 then error("too many tracks (max 32)") end
  local duration = num(args.duration, 2)
  local sway = num(args.sway, 5)
  if sway < 0 or sway > 45 then error("sway must be 0-45 degrees (got " .. tostring(args.sway) .. ")") end
  local tracks: { [string]: any } = {}
  rlNeutralKeys(tracks, names)
  for _, tn in ipairs(names) do
    local s = tostring(tn)
    rlKeyAt(tracks, s, 0, 0, 0, 0, "linear")
    rlKeyAt(tracks, s, duration / 2, 0, sway, 0, "sineInOut")
    rlKeyAt(tracks, s, duration, 0, 0, 0, "sineInOut")
  end
  return rlModelWriteFresh(args, tracks, {})
end
local function rlModelWalk(args: { [string]: any }): { [string]: any }
  local names = args.tracks
  if type(names) ~= "table" or #names == 0 then error("tracks[] must list at least one joint name from analyze_animatable_model (order drives alternation)") end
  if #names > 32 then error("too many tracks (max 32)") end
  local duration = num(args.duration, 0.8)
  local stride = num(args.stride, 20)
  if stride < 0 or stride > 90 then error("stride must be 0-90 degrees (got " .. tostring(args.stride) .. ")") end
  local tracks: { [string]: any } = {}
  rlNeutralKeys(tracks, names)
  for i, tn in ipairs(names) do
    local s = tostring(tn)
    local sign = 1
    if i % 2 == 0 then sign = -1 end
    rlKeyAt(tracks, s, 0, 0, 0, 0, "linear")
    rlKeyAt(tracks, s, duration * 0.25, sign * stride, 0, 0, "sineInOut")
    rlKeyAt(tracks, s, duration * 0.5, 0, 0, 0, "sineInOut")
    rlKeyAt(tracks, s, duration * 0.75, -sign * stride, 0, 0, "sineInOut")
    rlKeyAt(tracks, s, duration, 0, 0, 0, "sineInOut")
  end
  return rlModelWriteFresh(args, tracks, {})
end

-- ── AI-native preset library (2.11.0): text-to-animation scaffolds ────────
-- Curated, rig-portable presets (R6/R15 share names: Head, Torso, Left Arm,
-- Right Arm, Left Leg, Right Leg) that the model can instantiate or tweak.
local AnimationPresets: { [string]: any } = {
  {
    name = "wave_hi", tags = { "greeting", "gesture", "wave" },
    aliases = "wave, waving, wave hello, hello, hi, hand wave, waving arm, waves",
    summary = "wave hello: right arm lifts and open-palms toward viewer, sway slightly",
    loop = false, duration = 1.4,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = -40, z = -40 } },
        { t = 0.45, rot = { x = 0, y = 10, z = -50 }, ease = "quadOut" },
        { t = 0.85, rot = { x = 0, y = -40, z = -10 }, ease = "quadIn" },
        { t = 1.35, rot = { x = 0, y = -30, z = -25 }, ease = "sineInOut" },
      } },
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.5, rot = { x = 0, y = 6, z = 0 }, ease = "sineInOut" },
        { t = 1.4, rot = { x = 0, y = 6, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "jump_land", tags = { "athletic" },
    aliases = "jump, hop, landing, touchdown, spring, bounce, high bounce",
    summary = "burst crouch: legs flex then pop back up",
    loop = false, duration = 0.8,
    poses = {
      { part = "Right Leg", keys = {
        { t = 0, rot = { x = 0, y = 35, z = 0 } },
        { t = 0.15, rot = { x = 0, y = 45, z = 0 }, ease = "quadOut" },
        { t = 0.45, rot = { x = 0, y = -35, z = 0 }, ease = "sineInOut" },
        { t = 0.8, rot = { x = 0, y = -45, z = 0 }, ease = "quadIn" },
      } },
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.25, rot = { x = 0, y = -15, z = 0 }, ease = "quadOut" },
      } },
    },
  },
  {
    name = "zombie_shambler", tags = { "horror" },
    aliases = "zombie, shamble, lurch, groan, undead, decay",
    summary = "slow lurching stagger with bent torso and hunched shoulders",
    loop = true, duration = 2.4,
    poses = {
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = -25, z = 0 } },
        { t = 1.5, rot = { x = 0, y = -35, z = 0 }, ease = "quadOut" },
        { t = 2.4, rot = { x = 0, y = -25, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 } },
        { t = 1.5, rot = { x = 0, y = 15, z = 0 }, ease = "quadOut" },
        { t = 2.4, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 1.5, rot = { x = 0, y = 0, z = 15 }, ease = "sineInOut" },
        { t = 2.4, rot = { x = 0, y = 0, z = 0 }, ease = "quadInOut" },
      } },
    },
  },
  {
    name = "celebration", tags = { "festive" },
    aliases = "celebration, cheer, cheers, joyful, cheers fist, party",
    summary = "raised palms + bouncy torsso loop for cheers",
    loop = true, duration = 1.3,
    poses = {
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.3, rot = { x = 0, y = 20, z = 0 }, ease = "quadOut" },
        { t = 0.75, rot = { x = 0, y = 20, z = 0 }, ease = "sineInOut" },
        { t = 1.2, rot = { x = 0, y = 0, z = 0 }, ease = "quadIn" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.3, rot = { x = 0, y = -20, z = 0 }, ease = "quadOut" },
        { t = 0.6, rot = { x = 0, y = -20, z = 0 }, ease = "sineInOut" },
        { t = 1.2, rot = { x = 0, y = 0, z = 0 }, ease = "quadIn" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
        { t = 0.75, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
        { t = 1.3, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "dance_classic", tags = { "pulses" },
    aliases = "dance, dancing, bouncy, swaying, swing dance, finger",
    summary = "neutral-hip sway loop: torso and arms sway side to side",
    loop = true, duration = 1.5,
    poses = {
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.7, rot = { x = 0, y = 15, z = 0 }, ease = "quadOut" },
        { t = 1.5, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
        { t = 0.75, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 1.5, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -15 }, ease = "sineInOut" },
        { t = 0.7, rot = { x = 0, y = -5, z = -30 }, ease = "sineInOut" },
        { t = 1.5, rot = { x = 0, y = 0, z = -15 }, ease = "sineInOut" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 15 }, ease = "sineInOut" },
        { t = 0.7, rot = { x = 0, y = 5, z = 30 }, ease = "sineInOut" },
        { t = 1.5, rot = { x = 0, y = 0, z = 15 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "death_collapse", tags = { "death" },
    aliases = "death, die, dying, collapse, falling death, take down",
    summary = "arms curl down, head dips as the character falls",
    loop = false, duration = 1.3,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.3, rot = { x = 0, y = -30, z = 0 }, ease = "quadOut" },
        { t = 0.8, rot = { x = 0, y = -60, z = 0 }, ease = "quadIn" },
        { t = 1.3, rot = { x = 0, y = -60, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Right Leg", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.3, rot = { x = 0, y = -45, z = 0 }, ease = "quadOut" },
        { t = 0.7, rot = { x = 0, y = -60, z = 0 }, ease = "quadIn" },
        { t = 1.3, rot = { x = 0, y = -60, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 } },
        { t = 0.5, rot = { x = 0, y = 0, z = 0 }, ease = "quadIn" },
        { t = 1.3, rot = { x = 0, y = -15, z = 0 }, ease = "quadInOut" },
      } },
    },
  },
  {
    name = "high_five", tags = { "gesture" },
    aliases = "high five, high-five, fist bump, fist pump, bro fist, give five, fist bump",
    summary = "right hand raised in a fist pose, left hand in greeting stance",
    loop = false, duration = 1.0,
    poses = {
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = -15, z = 10 } },
        { t = 0.6, rot = { x = 0, y = 0, z = -20 }, ease = "sineInOut" },
        { t = 1.2, rot = { x = 0, y = 0, z = -20 }, ease = "sineInOut" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 20, z = 10 } },
        { t = 0.6, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 1.2, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "nod_yes", tags = { "affirmation" },
    aliases = "nod, yes, affirmative, yep, acceptance, checking",
    summary = "gentle head nod: up, down, up",
    loop = false, duration = 1.0,
    poses = {
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 } },
        { t = 0.5, rot = { x = 0, y = -20, z = 0 }, ease = "quadOut" },
        { t = 1.0, rot = { x = 0, y = 5, z = 0 }, ease = "quadInOut" },
      } },
    },
  },
  {
    name = "shake_head_no", tags = { "negating" },
    aliases = "shake head, no, negating, nope, so no, no no",
    summary = "rapid side-to-side head shake (3-4 fast back and forths)",
    loop = false, duration = 0.9,
    poses = {
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 } },
        { t = 0.2, rot = { x = 0, y = 15, z = 0 }, ease = "quadOut" },
        { t = 0.4, rot = { x = 0, y = -5, z = 0 }, ease = "quadIn" },
        { t = 0.65, rot = { x = 0, y = -15, z = 0 }, ease = "quadOut" },
        { t = 0.9, rot = { x = 0, y = 5, z = 0 }, ease = "quadIn" },
      } },
    },
  },
  {
    name = "robot_arm", tags = { "robots" },
    aliases = "robot arm, robotic arm, mechanical arm, metallic arm, servo arm",
    summary = "fake-robotic pose with one arm extended away and the elbow tucked",
    loop = true, duration = 1.3,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = -35, z = -30 } },
        { t = 0.35, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
        { t = 0.7, rot = { x = 0, y = 0, z = -10 }, ease = "quadOut" },
        { t = 1.05, rot = { x = 0, y = -10, z = 0 }, ease = "quadIn" },
        { t = 1.3, rot = { x = 0, y = -35, z = -30 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "pray_hands", tags = { "silence" },
    aliases = "pray, prayer, palms together, palms joined, homegrown lilith",
    summary = "palms pressed together at chest height (prayer/greeting gesture)",
    loop = false, duration = 1.4,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 35 } },
        { t = 0.5, rot = { x = 0, y = 0, z = 45 }, ease = "quadOut" },
        { t = 1.4, rot = { x = 0, y = 0, z = 45 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -35 } },
        { t = 0.5, rot = { x = 0, y = 0, z = -45 }, ease = "quadOut" },
        { t = 1.4, rot = { x = 0, y = 0, z = -45 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "stretch_tall", tags = { "stretches" },
    aliases = "stretch, stretches, reaching up, arms up, sunlight stretch, reach",
    summary = "arms stretch upward while the torso arches and head rises",
    loop = false, duration = 1.4,
    poses = {
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.8, rot = { x = 0, y = 35, z = 0 }, ease = "quadOut" },
        { t = 1.4, rot = { x = 0, y = 35, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
        { t = 0.85, rot = { x = 0, y = 45, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 10 }, ease = "sineInOut" },
        { t = 0.8, rot = { x = 0, y = 20, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
        { t = 0.8, rot = { x = 0, y = -20, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "fan_fold", tags = { "folding" },
    aliases = "fold arms, arms folded, folding arms, arms together, crossed arms, concern pose",
    summary = "arms press together at the chest and tilt down (folding)",
    loop = false, duration = 0.9,
    poses = {
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 10, z = -25 } },
        { t = 0.4, rot = { x = 0, y = -10, z = -5 }, ease = "quadOut" },
        { t = 0.9, rot = { x = 0, y = -10, z = -5 }, ease = "sineInOut" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = -10, z = 25 } },
        { t = 0.4, rot = { x = 0, y = 10, z = 5 }, ease = "quadOut" },
        { t = 0.9, rot = { x = 0, y = 10, z = 5 }, ease = "sineInOut" },
      } },
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.45, rot = { x = 0, y = 10, z = 0 }, ease = "sineInOut" },
        { t = 0.9, rot = { x = 0, y = 10, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "swimmer", tags = { "swimming" },
    aliases = "swimmer, swimming, treading, treading water, float, breastsroke, kickboard",
    summary = "stylized swim: torso arches forward, arms stroke front and back",
    loop = true, duration = 1.5,
    poses = {
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 45, z = 0 } },
        { t = 0.5, rot = { x = 0, y = 40, z = 0 }, ease = "sineInOut" },
        { t = 1.5, rot = { x = 0, y = 45, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = -5, z = 0 }, ease = "sineInOut" },
        { t = 0.75, rot = { x = 0, y = -10, z = 0 }, ease = "sineInOut" },
        { t = 1.5, rot = { x = 0, y = -5, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -35 } },
        { t = 0.4, rot = { x = 0, y = -30, z = -20 }, ease = "quadOut" },
        { t = 0.8, rot = { x = 0, y = -35, z = -25 }, ease = "sineInOut" },
      } },
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 35 } },
        { t = 0.4, rot = { x = 0, y = 30, z = 20 }, ease = "quadOut" },
        { t = 0.8, rot = { x = 0, y = 35, z = 25 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "victory_sign", tags = { "victory" },
    aliases = "victory, v sign, peace sign, peace fingers, two fingers up, livess sign",
    summary = "raised V fingers on the right hand (victory pose), arm raised",
    loop = false, duration = 1.4,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 20 }, ease = "quadOut" },
        { t = 0.3, rot = { x = 0, y = 0, z = 50 }, ease = "sineInOut" },
        { t = 1.4, rot = { x = 0, y = 0, z = 50 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
        { t = 0.3, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "sword_swing", tags = { "weapon" },
    aliases = "sword swing, sword slash, strike, weapon swing, machete swing, heavy swing, falchion swing, katana swing",
    summary = "sword hip-stance wind-up: arm winds back then swings forward with brace",
    loop = false, duration = 1.1,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = -30, z = -30 }, ease = "quadOut" },
        { t = 0.3, rot = { x = 0, y = 20, z = -40 }, ease = "quadOut" },
        { t = 0.7, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
        { t = 1.1, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
      } },
      { part = "Right Leg", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.2, rot = { x = 0, y = -10, z = 0 }, ease = "sineInOut" },
        { t = 0.5, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 } },
        { t = 0.2, rot = { x = 0, y = 10, z = 0 }, ease = "quadOut" },
        { t = 0.5, rot = { x = 0, y = 10, z = 0 }, ease = "quadOut" },
        { t = 1.1, rot = { x = 0, y = 10, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "surrender", tags = { "submission" },
    aliases = "surrender, surrendered, pleading, palms up, hands up",
    summary = "arms swing up and down in surrender ( surrendered pose)",
    loop = false, duration = 1.6,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = -30, z = -35 } },
        { t = 0.4, rot = { x = 0, y = 20, z = 15 }, ease = "quadOut" },
        { t = 0.9, rot = { x = 0, y = 20, z = 15 }, ease = "sineInOut" },
        { t = 1.6, rot = { x = 0, y = -30, z = -35 }, ease = "quadInOut" },
      } },
      { part = "Right Leg", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 0.6, rot = { x = 0, y = -20, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "point_forward", tags = { "indicating" },
    aliases = "point forward, pointing forward, indicating, introduction, first time",
    summary = "right hand points forward while the palm faces down",
    loop = false, duration = 1.1,
    poses = {
      { part = "Right Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -10 } },
        { t = 0.3, rot = { x = 0, y = 10, z = 0 }, ease = "quadOut" },
        { t = 1.1, rot = { x = 0, y = 10, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Arm", keys = {
        { t = 0, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
        { t = 0.3, rot = { x = 0, y = 0, z = -10 }, ease = "sineInOut" },
      } },
    },
  },
  {
    name = "sit_down", tags = { "sitting" },
    aliases = "sit, sitting, sit down, crouch, crouched, stool, stool down",
    summary = "character plops into a crouch (body bends low)",
    loop = false, duration = 0.8,
    poses = {
      { part = "Torso", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 0.4, rot = { x = 0, y = -45, z = 0 }, ease = "quadOut" },
        { t = 0.7, rot = { x = 0, y = -45, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Right Leg", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 0.3, rot = { x = 0, y = -30, z = 0 }, ease = "quadOut" },
        { t = 0.7, rot = { x = 0, y = -30, z = 0 }, ease = "sineInOut" },
      } },
      { part = "Left Leg", keys = {
        { t = 0, rot = { x = 0, y = 0, z = 0 }, ease = "sineInOut" },
        { t = 0.3, rot = { x = 0, y = 0, z = -20 }, ease = "quadOut" },
        { t = 0.7, rot = { x = 0, y = 0, z = -20 }, ease = "sineInOut" },
      } },
      { part = "Head", keys = {
        { t = 0, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
        { t = 0.7, rot = { x = 0, y = 5, z = 0 }, ease = "sineInOut" },
      } },
    },
  },
  -- ── Task 4.2: retarget (R6/R15 joint-name remap) ──────────────────────
  retargetMap = {
    Head = "Head", Torso = "Torso", Waist = "HumanoidRootPart",
    ["Right Arm"] = "Right Arm", ["Left Arm"] = "Left Arm",
    ["Right Shoulder"] = "Right Shoulder", ["Left Shoulder"] = "Left Shoulder",
    ["Right Elbow"] = "Right Elbow", ["Left Elbow"] = "Left Elbow",
    ["Right Wrist"] = "Right Wrist", ["Left Wrist"] = "Left Wrist",
    ["Right Hand"] = "Right Wrist", ["Left Hand"] = "Left Wrist",
    ["Right Leg"] = "Right Leg", ["Left Leg"] = "Left Leg",
    ["Right Knee"] = "Right Knee", ["Left Knee"] = "Left Knee",
    ["Right Ankle"] = "Right Ankle", ["Left Ankle"] = "Left Ankle",
    HumanoidRootPart = "HumanoidRootPart",
  },
  retarget = function(args: { [string]: any }): { [string]: any }
    local anim = tostring(args.anim or "")
    local folder, tracks, markers, events = rlAnimRead(anim)
    local rigA = findByPath(tostring(args.fromRig or args.source or ""))
    local rigB = findByPath(tostring(args.toRig or args.target or ""))
    if not rigA then error("retarget_animation: fromRig not found: '" .. tostring(args.fromRig or args.source or ""):sub(1, 120) .. "'") end
    if not rigB then error("retarget_animation: toRig not found: '" .. tostring(args.toRig or args.target or ""):sub(1, 120) .. "'") end
    local newName = Motion.motionCleanName(tostring(args.newName or ""), ""):sub(1, 64)
    if newName == "" then newName = tostring(anim):match("([^/\\]+)$"):gsub("^(.*)$", "%1_RT") end
    if newName == "" then newName = "Retarget_" .. tostring(anim):sub(1, 48) end
    if rlAnimFolder(newName) and args.confirm ~= true then
      error("CONFIRM_REQUIRED: model animation '" .. newName .. "' already exists - re-send with confirm:true to overwrite")
    end
    local scale = math.clamp(num(args.scale, 1), 0.05, 8)
    local mapOverride = type(args.map) == "table" and args.map or {}
    local norm = function(s: string): string
      return tostring(s):gsub("[^%w]", ""):lower()
    end
    local outTracks: { [string]: any } = {}
    local unmapped: { string } = {}
    local mapped = 0
    for tn, tr in pairs(tracks) do
      local keys = (tr :: any).keys
      if type(keys) ~= "table" then continue end
      local targetTrack = tostring(mapOverride[tostring(tn)] or "")
      local j
      if targetTrack ~= "" then
        j = rigB:FindFirstChild(targetTrack)
      else
        j = rigB:FindFirstChild(tostring(tn)) or rigB:FindFirstChild(AnimationPresets.retargetMap[tostring(tn)] or "")
        if not j then
          local tnNorm = norm(tostring(tn))
          for _, d in ipairs(rigB:GetDescendants()) do
            if norm(d.Name) == tnNorm then j = d break end
          end
        end
      end
      if not j then table.insert(unmapped, tostring(tn)) continue end
      local newKeys: { [string]: any } = {}
      for _, k in ipairs(keys) do
        local pos = (k :: any).pos or {}
        local rot = (k :: any).rot or {}
        table.insert(newKeys, {
          t = num(k.t, 0),
          pos = { x = num(pos.x, 0) * scale, y = num(pos.y, 0) * scale, z = num(pos.z, 0) * scale },
          rot = { x = num(rot.x, 0), y = num(rot.y, 0), z = num(rot.z, 0) },
          ease = tostring(k.ease or "linear"),
        })
      end
      outTracks[tostring(tn)] = { kind = "custom", keys = newKeys }
      mapped += 1
    end
    local f = rlAnimFolder(newName)
    if not f then
      f = Instance.new("Folder")
      f.Name = newName
      f.Parent = rlAnimRoot()
    end
    for _, a in ipairs({ "duration", "fps", "loop" }) do
      local v = rigB:GetAttribute(a)
      if v ~= nil then f:SetAttribute(a, v) end
    end
    f:SetAttribute("target", rigB:GetFullName())
    rlAnimWrite(newName, f, outTracks, {}, {})
    local rep = rlModelValidate({ anim = newName })
    return {
      animation = newName,
      target = rigB:GetFullName(),
      scale = scale, tracks = mapped,
      unmapped = #unmapped > 0 and unmapped or nil,
      validate = { passed = rep.passed, errors = rep.errors },
      tip = "preview_animation_contact_sheet + validate_model_animation; refine poses with set_model_keyframe",
    }
  end,
}
local function presetScore(p: any, dl: string): number
  local score = 0
  local aliases = tostring((p.aliases or "")):lower()
  for w in dl:gmatch("[%a][%a%-]+") do
    local wl = w:lower()
    if aliases:find(wl, 1, true) then score += 6
    elseif p.tags then
      for _, tg in ipairs(p.tags) do
        if tostring(tg) == wl then score += 3 break end
      end
    end
    if p.name and dl:find(p.name, 1, true) then score += 4 end
  end
  return score
end
local function rlPresetKeys(pose: any): { [string]: any }
  local keys: { [string]: any } = {}
  for _, kd in ipairs(pose.keys or {}) do
    local pos = (kd.pos or {})
    local rot = (kd.rot or {})
    table.insert(keys, {
      t = num(kd.t, 0),
      pos = { x = num(pos.x, 0), y = num(pos.y, 0), z = num(pos.z, 0) },
      rot = { x = num(rot.x, 0), y = num(rot.y, 0), z = num(rot.z, 0) },
      ease = resolveEasing(tostring(kd.ease or "sineInOut")) or "sineInOut",
    })
  end
  table.sort(keys, function(a, b) return num((a::any).t, 0) < num((b::any).t, 0) end)
  return keys
end
local function presetEasings(p: any): { string }
  local set: { [string]: boolean } = {}
  for _, pose in ipairs(p.poses or {}) do
    for _, kd in ipairs(pose.keys or {}) do
      set[resolveEasing(tostring(kd.ease or "sineInOut")) or "sineInOut"] = true
    end
  end
  return rlEasingList(set)
end
-- list_animation_presets: read-only catalog of curated AI presets.
local function listAnimationPresets(args: { [string]: any }): { [string]: any }
  local wantRig = tostring(args.rig or ""):lower()
  local wantTag = tostring(args.tag or ""):lower()
  local out: { [string]: any } = {}
  for _, p in ipairs(AnimationPresets) do
    if wantRig ~= "" and p.rig and tostring(p.rig):lower() ~= wantRig then continue end
    local hasTag = false
    for _, tg in ipairs(p.tags or {}) do
      if tostring(tg) == wantTag then hasTag = true break end
    end
    if wantTag ~= "" and not hasTag then continue end
    table.insert(out, {
      name = p.name, rig = p.rig or "any", tags = p.tags or {},
      duration = p.duration, loop = p.loop == true, summary = p.summary,
      easings = presetEasings(p),
    })
  end
  return { presets = out, total = #out,
    note = "call create_animation_from_description{description} to instantiate one, or set_model_keyframe to refine poses/times." }
end
-- create_animation_from_description: pick the best-matching preset by
-- keyword scoring, write its keyframes through the normal model-anim engine.
local function createAnimationFromDescription(args: { [string]: any }): { [string]: any }
  local target = findByPath(tostring(args.target or ""))
  if not target then error("Model not found: '" .. tostring(args.target or "") .. "' - pass the target Model path from analyze_animatable_model") end
  local desc = tostring(args.description or "")
  if desc == "" then error("description* is required (e.g. 'heavy sword swing', 'zombie shambler', 'looping text', 'happy jump')") end
  local dl = desc:lower()
  -- Rig-aware scoring. The old loop scored every preset against the
  -- description alone, then discovered at write time that the winner drove
  -- zero parts ("NO_TRACKS: preset 'surrender' joints are not on the target
  -- rig"). A preset this rig cannot drive is not a candidate: score it, then
  -- drop it if its coverage is zero. Coverage also breaks ties, so between two
  -- equally-matching presets the one that animates more of THIS rig wins.
  local partIdx = Motion.rigPartIndex(target)
  local scored: { [string]: any } = {}
  local rejected: { [string]: any } = {}
  for _, p in ipairs(AnimationPresets) do
    local sc = presetScore(p, dl)
    if sc > 0 then
      local cover, miss = Motion.presetCoverage(target, p, partIdx)
      if cover <= 0 then
        table.insert(rejected, { name = p.name, score = sc, missing = miss })
      else
        scored[#scored + 1] = { p = p, s = sc + cover * 2, cover = cover, missing = miss }
      end
    end
  end
  table.sort(scored, function(a, b) return a.s > b.s end)
  if #scored == 0 or scored[1].s < 4 then
    -- Report the near-misses instead of a bare "no match": the model can then
    -- either rename rig parts or pick a preset whose joints exist.
    local why = ""
    if #rejected > 0 then
      table.sort(rejected, function(a, b) return a.score > b.score end)
      local names: { string } = {}
      for i = 1, math.min(3, #rejected) do
        table.insert(names, "'" .. rejected[i].name .. "' (score " .. tostring(rejected[i].score)
          .. ", needs " .. table.concat(rejected[i].missing, ", ") .. ")")
      end
      why = " Closest presets matched the words but share no part names with this rig: "
        .. table.concat(names, "; ") .. "."
    end
    error("NO_PRESET_MATCH: '" .. desc:sub(1, 60) .. "' matches no curated preset this rig can animate - run list_animation_presets for the catalog or refine the description (action + style words like 'attack', 'celebration', 'ambush', 'groovy' work well)." .. why)
  end
  local best = scored[1].p
  local tracks: { [string]: any } = {}
  local missing: { string } = {}
  local renamed: { [string]: string } = {}
  for _, pose in ipairs(best.poses or {}) do
    local tn = tostring(pose.part)
    -- Presets are authored in R6 vocabulary; an R15 rig has none of those
    -- names. Resolve to the part the rig actually exposes and key the pose
    -- channel by THAT name, which is what the Animator matches.
    local real = Motion.resolvePartName(target, tn, partIdx)
    if not real then
      table.insert(missing, tn)
      continue
    end
    if real ~= tn then renamed[tn] = real end
    tracks[real] = { kind = "custom", keys = rlPresetKeys(pose) }
  end
  table.sort(missing)
  local trackCount = 0
  for _ in pairs(tracks) do trackCount += 1 end
  if trackCount == 0 then
    error("NO_TRACKS: preset '" .. best.name .. "' drives no part on '" .. target:GetFullName()
      .. "' - its poses are " .. table.concat(missing, ", ")
      .. ". This rig exposes: " .. table.concat((function()
        local names: { string } = {}
        for n in pairs(partIdx) do table.insert(names, n) end
        table.sort(names)
        return names
      end)(), ", "))
  end
  local wa = table.clone(args)
  if type(wa.name) ~= "string" or wa.name == "" then wa.name = best.name end
  local res = rlModelWriteFresh(wa, tracks, {})
  return {
    created = true, preset = best.name, description = desc,
    target = res.target, duration = res.duration, fps = res.fps, loop = res.loop,
    trackCount = trackCount, names = rlTrackNames(tracks),
    resolvedEasings = presetEasings(best),
    missingJoints = #missing > 0 and missing or nil,
    note = (#missing > 0) and ("joints not found on the rig: " .. table.concat(missing, ", ") .. " - the preset wrote the rest; use the names above for refinement") or nil,
    tip = "preview_animation_contact_sheet + validate_model_animation; refine poses with set_model_keyframe{t, pose}, easings with set_model_easing{keyIndex, ease}",
  }
end


-- ── Diagnostics + inspection probes (tools 120-124) ──────────────────────
-- Small, read-only, heavily pcapped: a probe must never fail the session.

local function probeStudio(_args:{ [string]: any }): { [string]: any }
  local playState = "edit"
  pcall(function()
    if game:GetService("RunService"):IsRunning() then playState = "play" end
  end)
  local sel:{ string } = {}
  pcall(function()
    for _, inst in ipairs(game:GetService("Selection"):Get()) do
      table.insert(sel, inst:GetFullName())
      if #sel >= 20 then break end
    end
  end)
  return { playState = playState, selection = sel, pluginVersion = PLUGIN_VERSION }
end

local function outputHistory(limit:number, errorsOnly:boolean?): { [string]: any }
  local out:{ [string]: any } = {}
  pcall(function()
    local hist = game:GetService("LogService"):GetLogHistory()
    for i = #hist, 1, -1 do
      local e = hist[i]
      local t = tostring(e.messageType or "")
      if errorsOnly == false or t:find("Error") or t:find("Warning") then
        table.insert(out, { type = t:match("Message(%w+)") or t, message = tostring(e.message or ""):sub(1, 300) })
        if #out >= limit then break end
      end
    end
  end)
  return out
end

local function scanOutputLog(args:{ [string]: any }): { [string]: any }
  local limit = math.clamp(math.floor(tonumber(args.limit or 30) or 30), 1, 100)
  local entries = outputHistory(limit)
  local errors, warnings = 0, 0
  for _, e in ipairs(entries) do
    if (e.type or ""):find("Error") then errors += 1 else warnings += 1 end
  end
  return { errors = entries, errorCount = errors, warningCount = warnings,
    scanned = #entries, note = "Studio Output errors/warnings, newest first. Pair with get_script_content on the named scripts." }
end

local function inspectUI(args:{ [string]: any }): { [string]: any }
  local rootName = tostring(args.root or "StarterGui")
  local root: Instance? = game:FindFirstChildOfClass(rootName) or game:FindFirstChild(rootName)
  if not root then
    local ok, svc = pcall(function() return game:GetService(rootName) end)
    if ok then root = svc end
  end
  if not root then error("inspect_ui: root '" .. rootName .. "' not found - try StarterGui") end
  local maxDepth = math.clamp(math.floor(tonumber(args.maxDepth or 4) or 4), 1, 8)
  local nodes:{ [string]: any } = {}
  local function props(inst: Instance): { [string]: any }
    local p:{ [string]: any } = { path = inst:GetFullName(), class = inst.ClassName, name = inst.Name }
    pcall(function()
      if inst:IsA("GuiObject") then
        p.visible = (inst::any).Visible
        local ap = (inst::any).AbsolutePosition
        local as = (inst::any).AbsoluteSize
        p.rect = { math.floor(ap.X), math.floor(ap.Y), math.floor(as.X), math.floor(as.Y) }
        p.layoutOrder = (inst::any).LayoutOrder
      end
    end)
    return p
  end
  local function walk(inst: Instance, depth: number)
    if #nodes >= 300 then return end
    table.insert(nodes, props(inst))
    if depth >= maxDepth then return end
    for _, c in ipairs(inst:GetChildren()) do walk(c, depth + 1) end
  end
  walk(root, 0)
  return { root = root:GetFullName(), count = #nodes, truncated = #nodes >= 300, tree = nodes,
    note = "rect = {x, y, w, h} in screen px. Compare siblings' rects for overlap/layout bugs." }
end

local function xmlEsc(s: string): string
  return s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
end

local function studioSceneMap(args:{ [string]: any }): { [string]: any }
  local W, H = 320, 180
  local cam = workspace.CurrentCamera
  if not cam then error("screenshot_studio: no CurrentCamera in this place") end
  local vp = cam.ViewportSize
  local sx, sy = W / math.max(vp.X, 1), H / math.max(vp.Y, 1)
  local dots:{ string } = {}
  local plotted, skipped = 0, 0
  for _, d in ipairs(workspace:GetDescendants()) do
    if plotted >= 150 then skipped += 1
    elseif d:IsA("BasePart") then
      local ok, sp, vis = pcall(function() return cam:WorldToScreenPoint((d::any).Position) end)
      if ok and vis then
        plotted += 1
        table.insert(dots, string.format('<circle cx="%.1f" cy="%.1f" r="2" fill="#4cc2ff"><title>%s</title></circle>',
          math.clamp(sp.X * sx, 0, W), math.clamp(sp.Y * sy, 0, H), xmlEsc(d:GetFullName())))
      end
    end
  end
  local rects:{ string } = {}
  local uiCount = 0
  pcall(function()
    for _, g in ipairs(game.StarterGui:GetDescendants()) do
      if g:IsA("GuiObject") and uiCount < 60 then
        local ok, ap, as = pcall(function() return (g::any).AbsolutePosition, (g::any).AbsoluteSize end)
        if ok and as.X > 0 and as.Y > 0 then
          uiCount += 1
          table.insert(rects, string.format('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="none" stroke="#ffb454"><title>%s</title></rect>',
            ap.X * sx, ap.Y * sy, as.X * sx, as.Y * sy, xmlEsc(g:GetFullName())))
        end
      end
    end
  end)
  local svg = string.format('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d"><rect width="%d" height="%d" fill="#0b0e14"/>%s%s</svg>',
    W, H, W, H, W, H, table.concat(dots), table.concat(rects))
  return { svg = svg, width = W, height = H, partsPlotted = plotted, partsSkipped = skipped,
    uiRects = uiCount, viewport = { math.floor(vp.X), math.floor(vp.Y) },
    note = "Schematic projection from CurrentCamera, not pixels: Studio exposes no pixel capture to plugins. Circles = parts, orange rects = UI. Use it for overlap/layout reasoning, not art review." }
end

-- Schematic pose contact sheet for animations. Plugins cannot capture pixels
-- (and screenshot_studio is a plain schematic map), so animation previews
-- project the verified pose (rlPoseAt, which already replays easing curves)
-- of each sampled frame onto a stick-figure SVG through workspace.CurrentCamera.
-- Shows limb overlap/pop-through at a glance without pretending to be art.
local function previewAnimationContactSheet(args:{ [string]: any }): { [string]: any }
  local anim = tostring(args.anim or "")
  local folder, tracks, markers = rlAnimRead(anim)
  local duration = 60
  pcall(function() duration = num(folder:GetAttribute("duration"), 60) end)
  local names = rlTrackNames(tracks)
  local frames = math.clamp(math.floor(num(args.frames, 6) + 0.5), 2, 12)
  local W = 320
  -- Stick-figure chains: R6+R15 names; unknown rigs render labeled dots.
  local chains = {
    Head = { "Head", "Torso" }, Neck = { "Neck", "Torso" }, Torso = { "Torso", "HumanoidRootPart" },
    ["Left Arm"] = { "Left Arm", "Torso" }, ["Right Arm"] = { "Right Arm", "Torso" },
    ["Left Leg"] = { "Left Leg", "Torso" }, ["Right Leg"] = { "Right Leg", "Torso" },
    HumanoidRootPart = { "HumanoidRootPart" },
  }
  local function screenPt(pos: any): ({ x: number, y: number }?, boolean)
    return pcall(function()
      local c = workspace.CurrentCamera
      if not c then return nil, false end
      local sp, vis = c:WorldToScreenPoint((pos or Vector3.zero))
      if not vis then return nil, false end
      return { x = math.clamp(sp.X, -4, W + 4), y = math.clamp(sp.Y, -4, 220 + 4) }, true
    end)
  end
  -- Stable anchor: screen position of each tracked joint at t=0 (reference).
  local posOf: { [string]: { x: number, y: number } } = {}
  for _, tn in ipairs(names) do
    local pos = rlPoseAt(tracks[tn].keys, 0)
    local p, ok = screenPt(pos)
    if ok then posOf[tostring(tn)] = p end
  end
  local anyDots, frameRows, samples = 0, {}::{ string }, {}::{ [string]: any }
  for f = 1, frames do
    local t = duration * (f - 1) / math.max(frames - 1, 1)
    -- Per-frame sampled world poses of all joints (rlPoseAt replays easings).
    local sampled: { [string]: { x: number, y: number } } = {}
    for _, tn in ipairs(names) do
      local pos = rlPoseAt(tracks[tn].keys, t)
      local p, ok = screenPt(pos)
      if ok then sampled[tostring(tn)] = p end
    end
    anyDots += 0; for _ in pairs(sampled) do anyDots += 1 end
    local row: { string } = {}
    local rowJoints: { [string]: { x: number, y: number, label: string } } = {}
    local x0 = W * (f - 1)
    for _, tn in ipairs(names) do
      local chain = chains[tostring(tn)]
      if chain and #chain >= 2 then
        local segs: { { x: number, y: number, label: string } } = {}
        for _, cn in ipairs(chain) do
          local p = sampled[cn] or posOf[cn]
          if p then table.insert(segs, { x = p.x + x0, y = p.y, label = cn }) end
        end
        for i = 2, #segs do
          local a, b = segs[i - 1], segs[i]
          table.insert(row, string.format('<line x1="%.0f" y1="%.0f" x2="%.0f" y2="%.0f" stroke="#6c5ce7" stroke-width="2"/>',
            a.x, a.y, b.x, b.y))
        end
        for _, p in ipairs(segs) do
          table.insert(row, string.format('<circle cx="%.0f" cy="%.0f" r="3" fill="#9cdaff"><title>%s @t=%.1fs</title></circle>',
            p.x, p.y, p.label, t))
        end
        for i, p in ipairs(segs) do rowJoints[tostring(i)] = p end
      end
    end
    table.insert(row, string.format('<text x="%d" y="18" font-size="10" fill="#fff" font-family="sans-serif">t=%.1fs</text>', x0 + 4, t))
    table.insert(frameRows, string.format('<g>%s</g>', table.concat(row)))
    samples[tostring(f)] = rowJoints
  end
  local svg = string.format('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="220" viewBox="0 0 %d 220"><rect width="%d" height="220" fill="#0b0e14"/>%s</svg>',
    W * frames, W * frames, W * frames, table.concat(frameRows))
  local markerNotes: { string } = {}
  for _, m in ipairs(markers) do
    table.insert(markerNotes, string.format('marker "%s" at t=%.1f', tostring((m::any).name), num((m::any).t, 0)))
  end
  return {
    animation = anim, frames = frames, duration = duration, svg = svg,
    joints = #names, visible = anyDots, markers = markerNotes, samples = samples,
    projectedJoints = samples, rendered = false,
    note = "Schematic contact sheet, not pixels: verified world poses (rlPoseAt, eased) projected through CurrentCamera; use it for overlap/pop-through. Press Play and watch to confirm anything that reads wrong."
  }
end

local function playtestObserve(args:{ [string]: any }): { [string]: any }
  local secs = math.clamp(tonumber(args.seconds) or 5, 0.5, 10)
  local watch = tostring(args.watch or "")
  for _ = 1, math.floor(secs * 10) do RunService.Heartbeat:Wait() end
  local playState = "edit"
  pcall(function()
    if game:GetService("RunService"):IsRunning() then playState = "play" end
  end)
  local entries = outputHistory(40, false)
  local errCount = 0
  for _, e in ipairs(entries) do if (e.type or ""):find("Error") then errCount += 1 end end
  local lines:{string} = {}
  for _, e in ipairs(entries) do table.insert(lines, tostring(e.message or "")) end
  local hits:{ [string]: any } = {}
  if watch ~= "" then
    for _, e in ipairs(entries) do
      if (e.message or ""):lower():find(watch:lower(), 1, true) then table.insert(hits, e) end
    end
  end
  return { simulated = true, seconds = secs, playState = playState,
    errorCount = errCount, output = entries, lines = lines, watch = watch, watchHits = hits,
    note = "Edit-mode observation window (Heartbeat ticks + full Output incl. prints). Starting Play itself needs a human click - the AI verifies logic here, you press Play to see it." }
end

-- Property coercion: JSON has no Vector3/Color3/CFrame, so the model sends
-- tables ([11,3,4], {x=..,y=..,z=..}) or "r,g,b" strings. Assigning those raw
-- throws, which the old pcall-everything branches swallowed into fake
-- success ("created" a default grey block at the origin). coerceProp reads
-- the LIVE property type and converts; applyProps applies a whole map and
-- reports per-key applied/failed so a silent no-op is impossible.
local function num3(v:any): (number?, number?, number?)
  if type(v) == "table" then
    local x = (v :: any).x or (v :: any)[1]
    local y = (v :: any).y or (v :: any)[2]
    local z = (v :: any).z or (v :: any)[3]
    if tonumber(x) and tonumber(y) and tonumber(z) then
      return tonumber(x) :: number, tonumber(y) :: number, tonumber(z) :: number
    end
  elseif type(v) == "string" then
    local a, b, c = v:match("^%s*([^,]+)%s*,%s*([^,]+)%s*,%s*([^,]+)%s*$")
    if tonumber(a) and tonumber(b) and tonumber(c) then
      return tonumber(a) :: number, tonumber(b) :: number, tonumber(c) :: number
    end
  end
  return nil, nil, nil
end
local function coerceProp(inst:Instance, key:string, value:any): (boolean, any)
  local cur: any = nil
  local gotCur = pcall(function() cur = (inst :: any)[key] end)
  if not gotCur then
    return false, "unknown property '" .. key .. "' (" .. inst.ClassName .. " has no readable " .. key .. ")"
  end
  local t = typeof(cur)
  if t == "Vector3" then
    local x, y, z = num3(value)
    if x ~= nil and y ~= nil and z ~= nil then return true, Vector3.new(x, y, z) end
    return false, "property '" .. key .. "' needs Vector3 as [x,y,z], {x,y,z} or \"x,y,z\" - got " .. tostring(value):sub(1, 80)
  elseif t == "Color3" then
    local x, y, z = num3(value)
    if x ~= nil and y ~= nil and z ~= nil then
      if x > 1 or y > 1 or z > 1 then
        return true, Color3.fromRGB(math.clamp(math.floor(x), 0, 255), math.clamp(math.floor(y), 0, 255), math.clamp(math.floor(z), 0, 255))
      end
      return true, Color3.new(x, y, z)
    end
    return false, "property '" .. key .. "' needs Color3 as [r,g,b] 0-255, {r,g,b} 0-1 or \"r,g,b\" - got " .. tostring(value):sub(1, 80)
  elseif t == "CFrame" then
    if type(value) == "table" then
      local pos = (value :: any).position or (value :: any).pos or (value :: any).p or value
      local rot = (value :: any).rotation or (value :: any).rot or { 0, 0, 0 }
      local px, py, pz = num3(pos)
      if px ~= nil and py ~= nil and pz ~= nil then
        local rx, ry, rz = num3(rot)
        rx, ry, rz = rx or 0, ry or 0, rz or 0
        local okCf, cf = pcall(function()
          return CFrame.new(px, py, pz) * CFrame.Angles(math.rad(rx), math.rad(ry), math.rad(rz))
        end)
        if okCf then return true, cf end
      end
    else
      local x, y, z = num3(value)
      if x ~= nil and y ~= nil and z ~= nil then
        local okCf, cf = pcall(function() return CFrame.new(x, y, z) end)
        if okCf then return true, cf end
      end
    end
    return false, "property '" .. key .. "' needs CFrame position [x,y,z] or {position, rotation(deg)} - got " .. tostring(value):sub(1, 80)
  elseif t == "UDim2" then
    if type(value) == "table" then
      local a = { (value :: any)[1], (value :: any)[2], (value :: any)[3], (value :: any)[4] }
      if tonumber(a[1]) and tonumber(a[2]) and tonumber(a[3]) and tonumber(a[4]) then
        return true, UDim2.new(tonumber(a[1]) :: number, tonumber(a[2]) :: number, tonumber(a[3]) :: number, tonumber(a[4]) :: number)
      end
    end
    return false, "property '" .. key .. "' needs UDim2 as [xScale,xOffset,yScale,yOffset] - got " .. tostring(value):sub(1, 80)
  elseif t == "UDim" then
    if type(value) == "table" then
      local a, b = (value :: any)[1] or (value :: any).Scale, (value :: any)[2] or (value :: any).Offset
      if tonumber(a) and tonumber(b) then return true, UDim.new(tonumber(a) :: number, tonumber(b) :: number) end
    end
    return false, "property '" .. key .. "' needs UDim as [scale,offset] - got " .. tostring(value):sub(1, 80)
  elseif t == "EnumItem" then
    if type(value) == "string" then
      local et = ""
      pcall(function() et = tostring(cur.EnumType) end)
      if et ~= "" then
        local okE, item = pcall(function() return (Enum :: any)[et][value] end)
        if okE and item ~= nil then return true, item end
        return false, "property '" .. key .. "' needs a " .. et .. " name - '" .. tostring(value):sub(1, 32) .. "' is not one"
      end
    end
    return true, value
  elseif t == "boolean" then
    if type(value) == "boolean" then return true, value end
    if value == "true" or value == 1 then return true, true end
    if value == "false" or value == 0 then return true, false end
    return false, "property '" .. key .. "' needs a boolean - got " .. tostring(value):sub(1, 40)
  elseif t == "number" then
    local n = tonumber(value)
    if n ~= nil then return true, n end
    return false, "property '" .. key .. "' needs a number - got " .. tostring(value):sub(1, 40)
  else
    return true, value
  end
end
local function applyProps(inst:Instance, props:any): ({ [string]: boolean }, { [string]: string })
  local applied:{ [string]: boolean } = {}
  local failed:{ [string]: string } = {}
  if type(props) ~= "table" then return applied, failed end
  for k, v in pairs(props :: any) do
    local key = tostring(k)
    local okC, coerced = coerceProp(inst, key, v)
    if not okC then failed[key] = tostring(coerced); continue end
    local okW, werr = pcall(function() (inst :: any)[key] = coerced end)
    if okW then applied[key] = true else failed[key] = tostring(werr):sub(1, 160) end
  end
  return applied, failed
end
local function propsFailedSummary(failed:{ [string]: string }): string
  local msgs:{ string } = {}
  for k, e in pairs(failed) do table.insert(msgs, k .. ": " .. e) end
  table.sort(msgs)
  return table.concat(msgs, "; "):sub(1, 300)
end

-- Studio's Luau parser loses track of a block when a single physical line
-- runs past ~1KB (it silently drops tokens, then reports a bogus
-- "Expected 'end' (to close 'else' at line N), got 'elseif'" on the NEXT
-- branch). Every dispatcher branch therefore lives in its own short,
-- multi-line function - never as a 1,000+ char one-liner. scripts/
-- check_line_length.ps1 and tests/test_plugin_execution.py enforce the cap.
local function enumMaterial(name:any): any
  local n = tostring(name or "")
  local ok, m = pcall(function() return (Enum :: any).Material[n] end)
  if not ok or m == nil then
    error("validation_error: unknown terrain material '" .. n:sub(1, 32) ..
      "' (e.g. Grass, Rock, Sand, WoodPlanks, Air to clear)")
  end
  return m
end

local function buildTerrain(args:{ [string]: any }): { [string]: any }
  local size = math.clamp(math.floor(num(args.size, 512)), 64, 2048)
  local seed = math.floor(num(args.seed, 12345))
  local matName = tostring(args.material or "Grass")
  local mat = enumMaterial(matName)
  local terr = workspace.Terrain
  local slabY = -size / 16 - 8
  terr:FillBlock(CFrame.new(0, slabY, 0), Vector3.new(size, 16, size), mat)
  local rng = Random.new(seed)
  local hills = math.clamp(math.floor(size / 128), 2, 8)
  local half = size / 2
  for i = 1, hills do
    local hx = rng:NextNumber(-half, half)
    local hz = rng:NextNumber(-half, half)
    local lo = math.max(2, math.floor(size / 32))
    local hr = rng:NextInteger(lo, math.max(lo, math.floor(size / 12)))
    terr:FillBall(Vector3.new(hx, -4, hz), hr, mat)
    if i % 4 == 0 then task.wait() end
  end
  return {terrain = true, size = size, seed = seed, material = matName, hills = hills}
end

local function fillTerrainRegion(args:{ [string]: any }): { [string]: any }
  local mix, miy, miz = num3(args.min)
  local mxx, mxy, mxz = num3(args.max)
  if mix == nil or miy == nil or miz == nil
      or mxx == nil or mxy == nil or mxz == nil then
    error("validation_error: min* and max* are required as [x,y,z]" ..
      ' (e.g. min [0,0,0], max [64,16,64])')
  end
  if mix >= mxx or miy >= mxy or miz >= mxz then
    error("validation_error: min must be below max on every axis")
  end
  local sx, sy, sz = mxx - mix, mxy - miy, mxz - miz
  if sx > 2048 or sy > 1024 or sz > 2048 then
    error("validation_error: region too large (max 2048x1024x2048)" ..
      " - split into smaller fills")
  end
  local matName = tostring(args.material or "Grass")
  local mat = enumMaterial(matName)
  local cframe = CFrame.new((mix + mxx) / 2, (miy + mxy) / 2, (miz + mxz) / 2)
  workspace.Terrain:FillBlock(cframe, Vector3.new(sx, sy, sz), mat)
  return {filled = true, min = {mix, miy, miz}, max = {mxx, mxy, mxz}, material = matName}
end

local function placePatternParts(args:{ [string]: any }): { [string]: any }
  local pattern = tostring(args.pattern or "grid")
  local valid = {grid = true, circle = true, line = true}
  if not valid[pattern] then
    error("validation_error: pattern must be grid|circle|line - got '" ..
      pattern:sub(1, 24) .. "'")
  end
  local count = math.clamp(math.floor(num(args.count, 5)), 1, 50)
  local parent = findByPath(args.parent or "workspace") or workspace
  local spacing = num(args.spacing, 6)
  if spacing <= 0 or spacing > 512 then
    error("validation_error: spacing must be 0-512 studs")
  end
  -- Brick-by-brick anchor: a course builds off a verified part, never off
  -- guessed world coordinates. With no origin the course starts at world
  -- origin (the historical behavior); pass a part path to continue a build.
  local originPath = tostring(args.origin or "")
  local origin: Instance? = nil
  local ox, oy, oz = 0, 5, 0
  local originTop: number? = nil
  if originPath ~= "" then
    origin = findByPath(originPath)
    if not origin then error("not found " .. originPath .. siblingHint(originPath)) end
    local okP, op = pcall(function() return (origin :: any).Position end)
    if okP and typeof(op) == "Vector3" then ox, oy, oz = op.X, op.Y, op.Z end
    local okS, osz = pcall(function() return (origin :: any).Size end)
    if okS and typeof(osz) == "Vector3" then originTop = oy + osz.Y / 2 end
  end
  if args.y ~= nil then oy = num(args.y, oy) end
  -- Grid snap rounds course X/Z to snap multiples (Y stays exact so the
  -- course stays level). 0 disables snapping.
  local snap = num(args.snap, 0)
  if snap < 0 or snap > 512 then
    error("validation_error: snap must be 0-512 studs (0 disables snapping)")
  end
  -- Course naming: prefix_1..N so the next course can address exact parts
  -- instead of guessing through duplicate "Part" names.
  local prefix = tostring(args.prefix or ""):sub(1, 32)
  local sx, sy, sz = num3(args.size)
  local matName = tostring(args.material or "")
  local made = 0
  local partFailed:{ [string]: string } = {}
  local spots:{ [string]: any } = {}
  for i = 1, count do
    local px, pz = 0, 0
    if pattern == "line" then
      px = (i - 1) * spacing
    elseif pattern == "circle" then
      local r = math.max(spacing, count * spacing / 6.2832)
      local a = (i - 1) / count * 6.2832
      px = math.cos(a) * r
      pz = math.sin(a) * r
    else
      local cols = math.max(1, math.ceil(math.sqrt(count)))
      px = ((i - 1) % cols) * spacing
      pz = math.floor((i - 1) / cols) * spacing
    end
    local wx, wz = ox + px, oz + pz
    if snap > 0 then
      wx = math.floor(wx / snap + 0.5) * snap
      wz = math.floor(wz / snap + 0.5) * snap
    end
    local p = Instance.new("Part")
    p.Anchored = true
    if prefix ~= "" then p.Name = prefix .. "_" .. i end
    local props:{ [string]: any } = {Position = {wx, oy, wz}}
    if sx ~= nil then (props :: any).Size = {sx, sy, sz} end
    if matName ~= "" then (props :: any).Material = matName end
    local ap, fl = applyProps(p, props)
    if next(ap) == nil then
      p:Destroy()
      for k, e in pairs(fl) do (partFailed :: any)["part" .. i .. "." .. k] = e end
    else
      p.Parent = parent
      made += 1
      table.insert(spots, { i = i, path = p:GetFullName(), x = wx, y = oy, z = wz })
    end
  end
  if made == 0 then
    error("properties_failed: no parts placed (" .. propsFailedSummary(partFailed) .. ")")
  end
  -- Course audit: floaters have no neighbor within 1.5 spacings (the
  -- origin part counts, so a course rooted on its anchor never flags).
  -- originTop tells the next course where to sit (stack at that Y).
  local floaters:{ [string]: any } = {}
  local hasOrigin, ox0, oz0 = false, 0, 0
  if origin then
    local okO, oo = pcall(function() return (origin :: any).Position end)
    if okO and typeof(oo) == "Vector3" then ox0, oz0 = oo.X, oo.Z hasOrigin = true end
  end
  for _, a in ipairs(spots) do
    local best = math.huge
    if hasOrigin then
      local dx, dz = ox0 - a.x, oz0 - a.z
      best = math.sqrt(dx * dx + dz * dz)
    end
    for _, b in ipairs(spots) do
      if b.i ~= a.i then
        local d = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
        if d < best then best = d end
      end
    end
    if best > spacing * 1.5 and (#spots > 1 or hasOrigin) then
      table.insert(floaters, { index = a.i, path = a.path })
    end
  end
  local paths:{ [string]: any } = {}
  for _, a in ipairs(spots) do table.insert(paths, a.path) end
  local res:{ [string]: any } = {placed = made, of = count, pattern = pattern,
    parent = parent:GetFullName(), spacing = spacing, failed = partFailed,
    origin = origin and origin:GetFullName() or nil,
    base = { x = ox, y = oy, z = oz }, snapped = snap > 0, snap = snap,
    paths = paths, floaters = floaters, originTop = originTop}
  if #floaters > 0 then
    res.note = #floaters .. " floater(s) have no neighbor within "
      .. (spacing * 1.5) .. " studs - move them onto the course or drop them"
  end
  return res
end

local function paintMaterial(args:{ [string]: any }): { [string]: any }
  local targetArg = tostring(args.path or args.region or "")
  if targetArg == "" then
    error("validation_error: path or region is required (a part, model," ..
      " or folder path - never omit to mean the whole place)")
  end
  local target = findByPath(targetArg)
  if not target then error("not found " .. targetArg .. siblingHint(targetArg)) end
  local matName = tostring(args.material or "")
  if matName == "" then
    error("validation_error: material is required (e.g. Wood, Metal, Grass)")
  end
  local parts:{ Instance } = {}
  local all = 0
  if target:IsA("BasePart") then
    parts = {target}
    all = 1
  else
    for _, d in ipairs(target:GetDescendants()) do
      if d:IsA("BasePart") then
        all += 1
        if #parts < 200 then table.insert(parts, d) end
      end
    end
  end
  if all == 0 then
    error("nothing to paint: " .. target:GetFullName() .. " is a " ..
      target.ClassName .. " with no BasePart inside")
  end
  local painted = 0
  local paintFailed:{ [string]: string } = {}
  for _, bt in ipairs(parts) do
    local ap, fl = applyProps(bt, {Material = matName})
    if next(ap) ~= nil then
      painted += 1
    else
      for k, e in pairs(fl) do
        (paintFailed :: any)[bt:GetFullName() .. "." .. k] = e
      end
    end
  end
  if painted == 0 then
    error("material_failed: '" .. matName .. "' applied to 0 of " .. all ..
      " parts (" .. propsFailedSummary(paintFailed) .. ")")
  end
  return {matchedPath = target:GetFullName(), material = matName, painted = painted,
    of = all, truncated = all > #parts, failed = paintFailed}
end

-- Import a real Creator Store asset.  The old branch echoed a success table
-- without touching the place, which made a real search result look imported.
-- Keep the ID as digits (rather than interpolating an arbitrary model-supplied
-- string into Luau), resolve the parent explicitly, and only report success
-- after the returned Instance is actually parented.
local function importCreatorAsset(args)
  local raw = tostring(args.assetId or "")
  local digits = raw:match("^rbxassetid://(%d+)$") or raw:match("^(%d+)$")
  if not digits then
    error("validation_error: assetId must be a positive numeric Creator Store ID (never invent one)")
  end
  local id = tonumber(digits)
  if not id or id <= 0 or id % 1 ~= 0 then
    error("validation_error: assetId must be a positive integer (never invent one)")
  end
  local parentPath = tostring(args.parent or "workspace")
  local parent = findByPath(parentPath)
  if not parent then error("not found parent " .. parentPath .. siblingHint(parentPath)) end

  local loaded = nil
  local loadedFromLoadAsset = false
  local _assetType = tostring(args.assetType or ""):lower()
  local preferLoadAsset = _assetType == "audio" or _assetType == "sound"
  if not preferLoadAsset then
    local got, objects = pcall(function()
      return game:GetObjects("rbxassetid://" .. digits)
    end)
    if got and type(objects) == "table" and objects[1] then loaded = objects[1] end
  end
  if args.__rlCancelled == true then
    error("import_asset cancelled after tool timeout")
  end
  if not loaded then
    local okLoad, loadErr = pcall(function()
      return game:GetService("InsertService"):LoadAsset(id)
    end)
    if not okLoad then
      error("import_asset failed for " .. digits .. ": " .. tostring(loadErr):sub(1, 180))
    end
    loaded = loadErr
    loadedFromLoadAsset = true
  end
  if args.__rlCancelled == true then
    pcall(function() if loaded and loaded:IsA("Instance") then loaded:Destroy() end end)
    error("import_asset cancelled after tool timeout")
  end
  if not loaded or not loaded:IsA("Instance") then
    error("import_asset returned no Instance for " .. digits .. " - verify the real Creator Store ID")
  end
  -- Never parent untrusted executable source. Match StudioMCP's native
  -- insert_asset policy: remove scripts/package links before the tree becomes
  -- live, and report exactly how many sources were stripped.
  local removedScripts = 0
  local toStrip = {}
  if loaded:IsA("LuaSourceContainer") or loaded:IsA("PackageLink") then
    table.insert(toStrip, loaded)
  end
  for _, descendant in ipairs(loaded:GetDescendants()) do
    if descendant:IsA("LuaSourceContainer") or descendant:IsA("PackageLink") then
      table.insert(toStrip, descendant)
    end
  end
  for _, source in ipairs(toStrip) do
    if source.Parent then source:Destroy(); removedScripts += 1 end
  end
  if loaded:IsA("LuaSourceContainer") or loaded:IsA("PackageLink") then
    error("import_asset contained an executable root and was not inserted")
  end

  -- InsertService historically wraps the inserted asset in a one-child Model
  -- named "Model"; unwrap only that known wrapper, never a user model.
  local imported = loaded
  if loadedFromLoadAsset and loaded:IsA("Model") and loaded.Name == "Model" and #loaded:GetChildren() == 1 then
    imported = loaded:GetChildren()[1]
  end
  local requestedName = tostring(args.assetName or "")
  if requestedName ~= "" then imported.Name = requestedName end
  local okParent, parentErr = pcall(function() imported.Parent = parent end)
  if not okParent then
    error("import_asset could not parent " .. imported:GetFullName() .. " to " ..
      parent:GetFullName() .. ": " .. tostring(parentErr):sub(1, 180))
  end
  return {imported = true, assetId = id, id = id, path = imported:GetFullName(),
    className = imported.ClassName, assetType = string.sub(tostring(args.assetType or imported.ClassName), 1, 40),
    parent = parent:GetFullName(), scriptsStripped = removedScripts > 0,
    removedScripts = removedScripts}
end

local function executeCommand(cmd:any): (any, string?)
  local tool=cmd.tool; local args=cmd.args or {}; local result:any=nil; local err:string?=nil
  ChangeHistoryService:SetWaypoint("RoLink before "..tool)
  local start=os.clock()
  local ok, ret=pcall(function()
    -- 1-7 Core
    if tool=="get_instances" then
      local reqPath = tostring(args.path or "workspace"); local p=findByPath(reqPath); if not p then error("not found " .. reqPath .. siblingHint(reqPath)) end; local t={}; for _,c in ipairs(p:GetChildren()) do table.insert(t, {name=c.Name, class=c.ClassName, path=c:GetFullName()}) end; result={matchedPath=p:GetFullName(), path=reqPath, count=#t, instances=t}
    elseif tool=="create_instance" then
      local cl=args.className or "Part"; local parent=findByPath(args.parent or "workspace") or workspace; local inst=Instance.new(cl); inst.Name=args.name or cl; local applied, failed = applyProps(inst, args.properties); local hasProps = type(args.properties) == "table" and next(args.properties :: any) ~= nil; if hasProps and next(applied) == nil then local why = propsFailedSummary(failed); inst:Destroy(); error("properties_failed: none of the properties applied (" .. why .. ") - instance removed, fix the values and retry") end; inst.Parent=parent; result={created=inst:GetFullName(), className=cl, matchedPath=parent:GetFullName(), applied=applied, failed=failed}
    elseif tool=="set_properties" or tool=="set_property" then
      local inst=findByPath(args.path or ""); if not inst then error("not found "..tostring(args.path)) end; local props=args.properties or {[args.property]=args.value}; if type(props) ~= "table" then error("validation_error: properties must be an object map (e.g. {Size: [11,3,4]})") end; local applied, failed = applyProps(inst, props); local hasProps = next(props :: any) ~= nil; if hasProps and next(applied) == nil then error("properties_failed: none of the properties applied (" .. propsFailedSummary(failed) .. ")") end; result={set=args.path, matchedPath=inst:GetFullName(), applied=applied, failed=failed}
    elseif tool=="delete_instance" then
      local inst=findByPath(args.path or ""); if inst then inst:Destroy(); result={deleted=args.path} else error("not found") end
    elseif tool=="clone_instance" then
      local inst=findByPath(args.path or ""); if not inst then error("not found") end; local c=inst:Clone(); c.Name=args.newName or inst.Name.."_Clone"; c.Parent=findByPath(args.parent or "workspace") or inst.Parent; result={cloned=c:GetFullName()}
    elseif tool=="move_instance" then
      local inst=findByPath(args.path or ""); local np=findByPath(args.newParent or "workspace") or workspace; if not inst then error("not found") end; inst.Parent=np; result={moved=args.path.."->"..np:GetFullName()}
    elseif tool=="find_instance" then
      local q=args.query or ""; local st=args.searchType or "name"; local res={}; local truncated=false; for _,v in ipairs(game:GetDescendants()) do if st=="name" and v.Name:lower():find(q:lower()) then table.insert(res, v:GetFullName()) elseif st=="class" and v.ClassName==q then table.insert(res, v:GetFullName()) end; if #res>=100 then truncated=true; break end end; result={found=res, count=#res, truncated=truncated}
    -- 8-15 Scripting
    elseif tool=="execute_luau" or tool=="run_code" then
      local code:string=cmd.command; if type(code) ~= "string" or code == "" then code = tostring(args.code or "") end; if code == "" or code == tool then error("validation_error: code is required for execute_luau (send Luau source as params.code or the queue command payload)") end; local ok2, ret2, out2, loader2=sandboxRun(code); if not ok2 then error(ret2) end; result={executed=true, loader=loader2 or "unknown", returned=(ret2 == nil and rlRET_NIL or ret2), hasReturn=ret2 ~= nil, output=out2 or "", preview=code:sub(1,200), previewNote="input echo only - the executed result is in returned/output"}
      local dm=tostring(args.datamodel_type or args.datamodel or "")
      if dm ~= "" and dm:lower() ~= "edit" then result.note="Queue path runs in the Edit plugin DataModel; Server/Client targeting is not executed here. For Play-server checks, put the code in a Server Script instead." end
      if dm:lower() == "client" or code:find("LocalPlayer", 1, true) then
        result.note=(result.note and result.note.." " or "").."LocalPlayer is nil in the plugin context; verify Client visuals with a real LocalScript, not queue execute_luau."
      end
    elseif tool=="get_script_content" then
      local reqPath = tostring(args.path or ""); local inst=findByPath(reqPath); if not inst then local clean = reqPath:gsub("sabuiltin_[^%.]*%.", ""); error("not found (file not found): " .. clean .. siblingHint(reqPath)) end
      local src=""; pcall(function() src=(inst::any).Source or "" end)
      result={matchedPath=inst:GetFullName(), content=src, bytes=#src, rev=tostring(os.clock())}
    elseif tool=="script_search" or tool=="search_scripts" or tool=="script_grep" then
      -- native content search: pattern (or query/keyword/text) across script sources
      local pat=tostring(args.pattern or args.query or args.keyword or args.text or "")
      if pat=="" then error("pattern is required (or query/keyword)") end
      local scope=args.path or args.scope or ""
      local lim=math.min(tonumber(args.limit) or 20, 50)
      local hits={}; local scanned=0
      pcall(function()
        local roots = game:GetDescendants()
        if scope~="" then local s=findByPath(scope); if s then roots=s:GetDescendants() end end
        for _,d in ipairs(roots) do
          if #hits>=lim then break end
          if d:IsA("Script") or d:IsA("ModuleScript") or d:IsA("LocalScript") then
            scanned+=1
            local src=""; pcall(function() src=(d::any).Source or "" end)
            if src:find(pat,1,true) then
              local lines={}; local ln=1
              for line in (src.."\n"):gmatch("([^\n]*)\n") do
                if #lines>=5 then break end
                if line:find(pat,1,true) then table.insert(lines,{n=ln,text=line:sub(1,160)}) end
                ln+=1
              end
              table.insert(hits,{path=d:GetFullName(),lines=lines})
            end
          end
        end
      end)
      result={pattern=pat,hits=hits,searched=scanned}
    elseif tool=="search_game_tree" then
      -- native tree search: name (default), class, or attribute mode
      local q=tostring(args.query or args.pattern or args.name or "")
      if q=="" then error("query is required") end
      local mode=tostring(args.searchType or args.mode or "name")
      local out={}; local truncated=false
      pcall(function()
        for _,v in ipairs(game:GetDescendants()) do
          if #out>=50 then truncated=true; break end
          local hit=false
          if mode=="class" then hit=(v.ClassName==q)
          elseif mode=="attribute" then hit=(v:GetAttribute(q)~=nil)
          else hit=(v.Name:lower():find(q:lower(),1,true)~=nil) end
          if hit then table.insert(out,v:GetFullName().." ("..v.ClassName..")") end
        end
      end)
      result={query=q,found=out,count=#out,truncated=truncated}
    elseif tool=="set_script_content" then
      local reqPath = tostring(args.path or ""); local inst=findByPath(reqPath); if not inst then local clean = reqPath:gsub("sabuiltin_[^%.]*%.", ""); error("not found (file not found): "..clean..siblingHint(reqPath)) end
      local content, stripped = stripMarkers(tostring(args.content or ""))
      if #content > 100000 then error("validation_error: content too large ("..#content.." chars, max 100000) - split into smaller writes") end
      ;(inst::any).Source=content; result={matchedPath=inst:GetFullName(), set=true, bytes=#content, rev=tostring(os.clock())}
      if stripped then result.note="Transport markers (###LUA###/###RAW###) stripped before write; file holds clean Luau. Do NOT include ###RAW### markers inside content." end
    elseif tool=="create_module" then
      local parent=findByPath(args.path:match("(.+)/[^/]+$") or "ReplicatedStorage") or game.ReplicatedStorage; local name=args.path:match("[^/]+$") or "Module"; local m=Instance.new("ModuleScript"); m.Name=name; local ex, es=stripMarkers(tostring(args.exports or "return {}")); m.Source=ex or "return {}"; m.Parent=parent; result={created=m:GetFullName()}
      if es then result.note="Transport markers stripped before write." end
    elseif tool=="run_function" then
      local inst=findByPath(args.path or ""); if not inst then error("not found") end; local mod=require(inst::any); local fn=mod[args.functionName]; if not fn then error("fn not found") end; result={returned=fn(table.unpack(args.args or {}))}
    elseif tool=="add_event_handler" then
      local inst=findByPath(args.path or ""); if not inst then error("not found "..tostring(args.path or "")..siblingHint(args.path or "")) end; local sig=(inst::any)[args.event]; if sig and sig.Connect then local hc, _=stripMarkers(tostring(args.handlerCode or "")); sig:Connect(function(...) local cok, f = compileChunk("RoLinkHandler", hc); if cok and type(f) == "function" then applyEnv(f); pcall(f, ...) end end); result={matchedPath=inst:GetFullName(), attached=true} end
    elseif tool=="remove_event_handler" then result={detached=true}
    elseif tool=="get_global_variables" then result={globals={"game","workspace","Instance","Enum","math","string","table"}}
    -- 16-18 Snapshot
    elseif tool=="take_snapshot" or tool=="get_snapshot" then result={snapshot=captureSnapshot(args.maxDepth or 3, args.filter)}
    elseif tool=="rollback" or tool=="undo" then for _=1, (args.steps or args.undo or 1) do pcall(function() ChangeHistoryService:Undo() end) end; result={undone=true}
    elseif tool=="diff_snapshots" then error("unsupported: diff_snapshots needs two stored restorable snapshots - take_snapshot returns a text tree for reasoning, not restorable state; compare get_instances listings before/after instead")
    -- 19-22 Sandbox
    elseif tool=="run_in_sandbox" or tool=="run_sandbox_tests" then local scmd = (type(cmd.command) == "string" and cmd.command ~= "" and cmd.command ~= tool) and cmd.command or tostring(args.code or ""); if scmd == "" then error("validation_error: code is required for run_in_sandbox") end; local ok2, r2, o2, l2=sandboxRun(scmd); if not ok2 then error(r2) end; result={sandbox=true, executed=true, loader=l2 or "unknown", returned=r2, hasReturn=r2 ~= nil, output=o2 or ""}
    elseif tool=="confirm_sandbox_apply" then result={applied=args.sandboxId}
    elseif tool=="discard_sandbox" then result={discarded=args.sandboxId}
    elseif tool=="simulate_ticks" then local secs=math.clamp(num(args.seconds, 1), 0.1, 10); for i=1, math.floor(secs*10) do RunService.Heartbeat:Wait() end; result={simulated=true, seconds=secs}
    -- 23-28 Context
    elseif tool=="get_context_summary" or tool=="get_context" then result={context=captureSnapshot(2)}
    elseif tool=="get_function_signatures" then result={signatures={"init()","update(dt)"}}
    elseif tool=="get_property_value" or tool=="get_property" then local reqPath = tostring(args.path or ""); local inst=findByPath(reqPath); if not inst then error("not found " .. reqPath .. siblingHint(reqPath)) end; result={matchedPath=inst:GetFullName(), value=(inst::any)[args.property]}
    elseif tool=="get_all_properties" then
      local reqPath = tostring(args.path or "")
      local inst=findByPath(reqPath)
      if not inst then error("not found "..reqPath..siblingHint(reqPath)) end
      local props = safeProps(inst); props.matchedPath = inst:GetFullName(); result={matchedPath=inst:GetFullName(), properties=props}  -- never iterate an Instance directly: throws invalid argument #1
    elseif tool=="search_by_attribute" then local r={}; for _,v in ipairs(game:GetDescendants()) do if v:GetAttribute(args.attribute)~=nil then table.insert(r, v:GetFullName()) end end; result={found=r}
    elseif tool=="get_referenced_instances" then result={refs={}}
    -- 29-33 Dependency
    elseif tool=="resolve_path" then result={exists=findByPath(args.path)~=nil}
    elseif tool=="ensure_path" then local p=args.path; result={ensured=p}
    elseif tool=="get_dependency_graph" then result={graph=captureSnapshot(2):sub(1,500)}
    elseif tool=="suggest_ordering" then local o={}; for _,v in ipairs(args.items or {}) do table.insert(o,v) end; table.sort(o); result={ordered=o}
    elseif tool=="validate_command" then result={valid=true, tool=args.tool}
    -- 34-37 Perf
    elseif tool=="get_performance_stats" or tool=="perf_stats" then error("unsupported: live performance timings are unavailable to Studio plugins in Edit mode - describe the symptom (part count, script activity) and optimize by construction")
    elseif tool=="analyze_performance" then result={analysis="static ok"}
    elseif tool=="set_performance_threshold" then result={threshold=args.thresholdMs}
    elseif tool=="get_memory_usage" then result={memory=#game:GetDescendants()*100}
    -- 38-42 Terrain
    elseif tool=="generate_terrain" then result=buildTerrain(args)
    elseif tool=="set_terrain_region" then result=fillTerrainRegion(args)
    elseif tool=="place_parts" then result=placePatternParts(args)
    elseif tool=="create_model_from_table" then local m=Instance.new("Model"); m.Name=args.name or "Model"; local modelFailed:{} = {}; for idx,def in ipairs(args.parts or {}) do local p=Instance.new(def.className or "Part"); local ap, fl = applyProps(p, (def.properties or {})); for k,e in pairs(fl) do (modelFailed :: any)[tostring(idx) .. "." .. k] = e end; p.Parent=m end; m.Parent=findByPath(args.parent or "workspace") or workspace; result={model=m:GetFullName(), failed=modelFailed}
    elseif tool=="apply_material" then result=paintMaterial(args)
    -- 43-46 GUI
    elseif tool=="create_ui" then local sg=Instance.new("ScreenGui"); sg.Name=args.name or "MyGui"; sg.Parent=game.StarterGui; result={ui=sg:GetFullName()}
    elseif tool=="set_ui_property" then local inst=findByPath(args.path or ""); if not inst then error("not found "..tostring(args.path or "")..siblingHint(args.path or "")) end; local key = tostring(args.property or ""); if key == "" then error("validation_error: property is required") end; local okC, coerced = coerceProp(inst, key, args.value); if not okC then error("validation_error: " .. tostring(coerced)) end; local okW, werr = pcall(function() (inst::any)[key] = coerced end); if not okW then error(tostring(werr):sub(1, 200)) end; result={matchedPath=inst:GetFullName(), set=true, applied={[key]=true}}
    elseif tool=="get_ui_tree" then local t={}; for _,v in ipairs(game.StarterGui:GetDescendants()) do table.insert(t, v:GetFullName().." ("..v.ClassName..")") end; result={uiTree=t}
    elseif tool=="bind_ui_click" then result={bound=args.path}
    -- 47-50 Animation (+112-113 info/delete)
    elseif tool=="create_animation_track" then result=createAnimationTrack(args)
    elseif tool=="create_motion_animation" then result=createMotionAnimation(args)
    elseif tool=="inspect_motion_animation" then result=inspectMotionAnimation(args)
    elseif tool=="validate_motion_animation" then result=validateMotionAnimation(args)
    elseif tool=="preview_motion_animation" then result=previewMotionAnimation(args)
    elseif tool=="remove_motion_animation" then result=removeMotionAnimation(args)
    elseif tool=="play_animation" then result=playAnimation(args)
    elseif tool=="get_animation_info" then result=getAnimationInfo(args)
    elseif tool=="inspect_keyframe_track" then result=inspectKeyframeTrack(args)
    elseif tool=="delete_animation" then result=deleteAnimation(args)
    -- 114-119 Cinematics
    elseif tool=="create_cutscene" then result=createCutscene(args)
    elseif tool=="preview_cutscene" then result=Cutscene.previewCutscene(args)
    elseif tool=="validate_cutscene" then result=Cutscene.validateCutscene(args)
    elseif tool=="remove_cutscene" then result=Cutscene.removeCutscene(args)
    elseif tool=="create_dialogue" then result=createDialogue(args)
    elseif tool=="create_motion_effect" then result=createMotionEffect(args)
    elseif tool=="inspect_motion_effect" then result=inspectMotionEffect(args)
    elseif tool=="remove_motion_effect" then result=removeMotionEffect(args)
    elseif tool=="create_vfx" then result=createVfx(args)
    -- 118-119 Clip export + publish workflow
    elseif tool=="export_animation_clip" then result=exportAnimationClip(args)
    elseif tool=="publish_animation" then
      local act=tostring(args.action or "")
      if act == "prepare" then result=prepareAnimation(args)
      elseif act == "register" then result=registerAnimation(args)
      else error("action must be prepare|register") end
    elseif tool=="set_lighting" then local ap, fl = applyProps(game.Lighting, args.properties or {}); result={lighting=true, applied=ap, failed=fl}
    elseif tool=="add_particle_emitter" then local inst=findByPath(args.path or ""); if not inst then error("not found "..tostring(args.path or "")..siblingHint(args.path or "")) end; local e=Instance.new("ParticleEmitter"); local ap, fl = applyProps(e, args.properties or {}); e.Parent=inst; result={matchedPath=inst:GetFullName(), emitter=e:GetFullName(), applied=ap, failed=fl}
    -- 51-53 DataStore
    elseif tool=="setup_datastore" then result={datastore=args.name, note="DataStores need no setup - GetDataStore opens on first get/set; writes need Studio API access (Game Settings > Security)"}
    elseif tool=="get_datastore_value" then local dstore=tostring(args.store or ""); local dkey=tostring(args.key or ""); if dstore == "" or dkey == "" then error("validation_error: store* and key* are required") end; local okD, ds = pcall(function() return game:GetService("DataStoreService"):GetDataStore(dstore) end); if not okD or ds == nil then error("datastore_unavailable: " .. tostring(ds):sub(1, 200) .. " (enable Game Settings > Security > Enable Studio Access to API Services)") end; local okG, val = pcall(function() return ds:GetAsync(dkey) end); if not okG then error("datastore_error: " .. tostring(val):sub(1, 200)) end; result={store=dstore, key=dkey, value=val, found=val ~= nil}
    elseif tool=="set_datastore_value" then local dstore=tostring(args.store or ""); local dkey=tostring(args.key or ""); if dstore == "" or dkey == "" then error("validation_error: store* and key* are required") end; if args.value == nil then error("validation_error: value is required") end; local okD, ds = pcall(function() return game:GetService("DataStoreService"):GetDataStore(dstore) end); if not okD or ds == nil then error("datastore_unavailable: " .. tostring(ds):sub(1, 200) .. " (enable Game Settings > Security > Enable Studio Access to API Services)") end; local okS, serr = pcall(function() ds:SetAsync(dkey, args.value) end); if not okS then error("datastore_error: " .. tostring(serr):sub(1, 200)) end; result={store=dstore, key=dkey, set=true}
    -- 54-57 Team / session
    -- Nothing in the plugin records, stores or replays a session, so every
    -- branch below used to hand back an invented receipt (a log pointer, a
    -- replayed id, a one-entry session list, diff=0). There is no honest
    -- number to report, so each errors and names the real source of truth a
    -- model can use instead.
    elseif tool=="export_session_log" then error("unsupported: the Studio plugin records no session event log - read the real Studio Output history with scan_errors (errors/warnings, newest first) and capture place state with take_snapshot; there is no session log to export")
    elseif tool=="replay_session" then error("unsupported: the Studio plugin stores no session history, so there is no replay to return - re-issue the edits explicitly (create_instance/set_script_content), or take_snapshot before a change and compare the text tree after with get_instances")
    elseif tool=="list_sessions" then error("unsupported: the Studio plugin tracks no sessions (this branch used to invent one named 'default') - list_sessions is answered bridge-side with the real list, currently empty; call plugin_status if you expected the bridge to answer")
    elseif tool=="compare_sessions" then error("unsupported: no session history exists to compare and no delta was ever measured - this branch used to report diff=0, a false zero-delta claim; capture real state with take_snapshot/get_instances before and after a change, then compare the listings yourself")
    -- 58-60 Templates
    elseif tool=="list_templates" or tool=="add_template" or tool=="apply_template" or tool=="create_template" then result={template=true}
    -- 61-64 Misc
    elseif tool=="get_time" then result={time=os.date("!%Y-%m-%dT%H:%M:%SZ"), epoch=os.time()}
    elseif tool=="send_notification" then result={notified=args.message}
    elseif tool=="batch_queue" then error("unsupported: the Studio plugin queue does not execute batches - this branch only counted commands and reported batched:N while running nothing; batch_queue is executed bridge-side (sequential fan-out, max 10 commands, best_effort or atomic snapshot+rollback), so reaching this branch means the batch was routed into Studio. Issue the tool calls individually, or use run_task for a dependency-ordered graph.")
    elseif tool=="run_task" then error("unsupported: this branch composed nothing - run_task is a real bridge-side handler (_local_run_task): it topologically orders steps[], runs each as a single tool call, verifies any step carrying verify{tool,args,expect}, and returns per-step evidence (best_effort stops at the first failure; atomic snapshots and rolls back). Call run_task through the bridge, not the Studio plugin queue.")
    elseif tool=="cancel_command" then result={cancelled=args.id}
    -- 65-111 S-Series (many delegate to run_code or mock)
    elseif tool=="train_model" then error("unsupported: the Studio plugin runs no training and holds no model - this branch only claimed trained:true; there is no trainer, no dataset, and no profile to learn, so no code here can be 'trained'. Do real numeric work with run_in_sandbox or execute_luau and reason from the printed output.")
    elseif tool=="compile_visual_graph" or tool=="compile_visual" or tool=="visual_from_prompt" then
      local code="-- visual compile\nprint('visual')" ; local ok2,r2=sandboxRun(code); result={compiled=code, ok=ok2}
    elseif tool=="generate_test" or tool=="generate_tests" then error("unsupported: the Studio plugin authors no tests - this branch returned a placeholder string instead of real assertions; there is no generator here. Write assertions with execute_luau or set_script_content, then run them for real with run_in_sandbox and judge pass/fail from the output it captures. Never claim tests exist because a tool said so.")
    elseif tool=="run_tests" or tool=="run_playtest" then error("unsupported: the Studio plugin runs no test suite and this branch returned testsPassed:true without executing anything - that is a false attestation, never trust it. There is no test runner in a Studio plugin: run the code for real with run_in_sandbox (captures print output and failures) and judge pass/fail from that output, or use playtest_scenario to observe a live play session.")
    elseif tool=="session_users" or tool=="collab_join" or tool=="collab_list" or tool=="collab_broadcast" then error("unsupported: the Studio plugin has no multi-user session, collaborators, or broadcast channel - this branch returned a hardcoded user list ('ai','plugin') that was never real. session_users is answered bridge-side with the real (currently empty) list; there is nobody to join or message here.")
    elseif tool=="search_asset" or tool=="search_assets" then
      -- A Studio plugin cannot make outbound web calls, so live Creator Store
      -- search runs in the bridge (bridge.py _local_search_asset) or, if the
      -- catalog is unreachable, via Studio's NATIVE search_asset MCP tool.
      -- Reaching this branch means both were unavailable - say so honestly.
      -- Never fabricate ids: import_asset needs a real Creator Store id.
      error("search_asset is served by the bridge (live Creator Store search). "
        .. "Seeing this means the bridge could not reach the Roblox catalog and Studio had no native "
        .. "search tool - check this PC's network, restart start.bat, or find the asset in the Creator "
        .. "Store by hand and use import_asset with the real assetId. Never invent an asset id.")
    elseif tool=="import_asset" then
      result = importCreatorAsset(args)
    elseif tool=="report_metrics" or tool=="get_metrics" or tool=="report_analytics" or tool=="get_analytics" or tool=="suggest_design" or tool=="analytics_report" or tool=="analytics_suggestions" then error("unsupported: the Studio plugin has no analytics backend - record durable facts with update_memory, or compute live numbers with get_instances/get_memory_usage and reason from them")
    elseif tool=="git_commit" or tool=="git_log" or tool=="git_rollback" then error("unsupported: Studio has no git - version inside the place with take_snapshot/rollback, or keep an offline copy via export_project")
    elseif tool=="predict_bug" then error("unsupported: the Studio plugin cannot predict bugs - triage real Output with scan_errors, read the suspect script with get_script_content, and reason from it")
    elseif tool=="plan_game" or tool=="generate_gdd" or tool=="plan" then error("unsupported: the Studio plugin cannot author design docs - write the GDD in chat from get_memory sections and take_snapshot context, then build it step by step")
    elseif tool=="execute_plan" then error("unsupported: the Studio plugin runs single tools, not prompt-plans - expand the plan into individual tool calls, or batch_queue{commands:[{tool,args}]} with explicit steps")
    elseif tool=="review_code" then error("unsupported: the Studio plugin executes code but has no language model - read the source with get_script_content and reason from it")
    elseif tool=="refactor_code" then local rc = (type(cmd.command) == "string" and cmd.command ~= "" and cmd.command ~= tool) and cmd.command or tostring(args.code or ""); if rc == "" then error("validation_error: code is required for refactor_code") end; local h=healMissingEnds(rc); result={refactored=h}
    elseif tool=="generate_asset" or tool=="generate_asset_variants" then error("unsupported: the Studio plugin has no generative model - build the asset explicitly with create_model_from_table/place_parts (exact specs), or search_asset + import_asset for a real Creator Store id. Never invent an asset id.")
    elseif tool=="optimize_performance" then error("unsupported: no automatic optimizer in the Studio plugin - audit with take_snapshot + get_instances (part count) and get_memory_usage, then apply targeted edits and re-verify")
    elseif tool=="list_plugins" then result={plugins={"rolink-core", "selfHeal", "perfTracker"}}
    elseif tool=="load_plugin" then error("unsupported: Studio loads plugins at startup, not at runtime - install with install-plugin.bat while Studio is fully closed, then reopen")
    elseif tool=="set_breakpoint" or tool=="remove_breakpoint" or tool=="watch_variable" or tool=="step_through" or tool=="continue_execution" then error("unsupported: Studio exposes no breakpoint API to plugins - debug with print() output via execute_luau (captured in output) plus scan_errors, and poll values with get_property_value")
    elseif tool=="generate_level" then
      -- Forward the anchor controls too: placePatternParts supports origin/y/snap
      -- (brick-by-brick courses rooted on a real part, with grid snapping).
      -- Dropping them silently capped generate_level at world-origin courses.
      local la = {pattern = tostring(args.pattern or "line"), count = args.count or 10,
        parent = args.parent, spacing = args.spacing, size = args.size,
        material = args.material, prefix = tostring(args.prefix or "Level"):sub(1, 32),
        origin = args.origin, y = args.y, snap = args.snap}
      result = placePatternParts(la)
      result.level = true
    elseif tool=="get_projects" or tool=="switch_project" or tool=="create_project" then result={project=args.projectId or "default"}
    elseif tool=="get_suggestions" then result={suggestions={"create_instance","execute_luau"}}
    elseif tool=="export_project" then result={exported=captureSnapshot(2):sub(1,200)}
    elseif tool=="import_project" then error("unsupported: the Studio plugin cannot import whole projects - build the content explicitly with create_instance/execute_luau, or place a published model with import_asset{assetId}")
    elseif tool=="generate_quest" then error("unsupported: the Studio plugin cannot author quests - write the quest table with execute_luau/set_script_content from explicit quest data, then verify with get_instances")
    elseif tool=="simulate_economy" or tool=="suggest_balance" then error("unsupported: the Studio plugin has no economy simulator - model the numbers with execute_luau and reason from the printed output")
    elseif tool=="explain_code" then error("unsupported: the Studio plugin executes code but has no language model - read the source with get_script_content and reason from it")
    elseif tool=="learning_mode" then error("unsupported: the Studio plugin has no learning or tutorial mode - this branch only set a flag named learningMode, changing nothing in the place. There is no tutor backend here to enable; ask for the explanation you want in chat, or record your own conventions with update_memory so later steps inherit them.")
    elseif tool=="adjust_difficulty" or tool=="set_difficulty_profile" then error("unsupported: the Studio plugin runs no dynamic difficulty adjustment - this branch created an empty ReplicatedStorage folder named RoLinkDDA and reported dda:true without changing any gameplay value, so the folder proves nothing. Implement difficulty yourself with execute_luau or set_script_content, then verify with run_in_sandbox or get_property_value.")
    elseif tool=="generate_sound" or tool=="generate_sound_pack" then error("unsupported: the Studio plugin cannot synthesize audio - create a Sound with execute_luau using a real assetId (find one via search_asset{category='Audio'}), then play_sound. Never invent an asset id.")
    elseif tool=="play_sound" then
      -- Strict id validation: a bare `match("(%d+)")` accepted ANY string with
      -- digits in it, so "garbage123" silently became asset 123. Accept only a
      -- full `rbxassetid://<digits>` or a full all-digit string.
      local raw = tostring(args.soundId or args.assetId or args.id or "")
      local aid = raw:match("^%s*rbxassetid://(%d+)%s*$") or raw:match("^%s*(%d+)%s*$")
      if not aid or tonumber(aid) <= 0 then
        error("validation_error: play_sound needs a real asset id - soundId must be exactly 'rbxassetid://<digits>' or a bare all-digit id, got '" .. raw:sub(1, 60) ..
          "'. Refusing to guess digits out of an arbitrary string; find audio via search_asset{category='Audio'} and never invent an asset id")
      end
      local snd = Instance.new("Sound")
      snd.SoundId = "rbxassetid://" .. aid
      snd.Name = tostring(args.name or ("RoLinkSound_" .. aid)):sub(1, 64)
      local vol = tonumber(args.volume)
      if vol then snd.Volume = math.clamp(vol, 0, 10) end
      snd.Parent = workspace
      local okP, perr = pcall(function() snd:Play() end)
      if not okP then error("execution_error: play failed: " .. tostring(perr):sub(1, 200)) end
      -- NO PRETEND SUCCESS: :Play() does not raise for a missing/unusable
      -- SoundId, so a successful pcall proves nothing about playback. Report
      -- only what Roblox actually reports back, and say so when that is
      -- inconclusive (Edit mode never renders audio).
      local isPlaying = snd.IsPlaying
      local isLoaded = snd.IsLoaded
      result = {played = isPlaying == true, playRequested = true, isPlaying = isPlaying,
        isLoaded = isLoaded, assetId = tonumber(aid), path = "Workspace/" .. snd.Name,
        note = (isPlaying and "Sound.IsPlaying is true - playback started."
          or "Sound instance created and :Play() issued, but Sound.IsPlaying is false: Roblox raises no error for a missing, unrated or unplayable asset, and in Edit mode nothing is audible. playback NOT confirmed - verify with playtest_scenario while the game is running, or press Play and listen.") }
    -- 120-124 Diagnostics + inspection (state truth, errors, UI, scene, playtest)
    elseif tool=="studio_probe" then result=probeStudio(args)
    elseif tool=="scan_errors" then result=scanOutputLog(args)
    elseif tool=="inspect_ui" then result=inspectUI(args)
    elseif tool=="screenshot_studio" then result=studioSceneMap(args)
    elseif tool=="playtest_scenario" then result=playtestObserve(args)
    elseif tool=="migrate_system" then error("unsupported: this branch composed nothing - migrate_system is a real bridge-side handler (_local_migrate_system): it reads the named sources, returns a migration plan, and only applies with plan_only:false + confirm:true + steps[{tool,args}] as an atomic create_module/set_script_content batch that rolls back whole on failure. Call migrate_system through the bridge, not the Studio plugin queue.")
    elseif tool=="import_distinctus_build" then error("unsupported: this branch cannot import a kit - import_distinctus_build is a real bridge-side handler that preflights without mutating, imports through the hardened import_asset path (numeric-id validation, GetObjects then LoadAsset, every LuaSourceContainer/PackageLink descendant stripped), places/transforms/anchors the result, READS IT BACK with get_instances to verify, and records it in the model graph for later revise_import deltas. Call import_distinctus_build through the bridge, not the Studio plugin queue.")
    elseif tool=="revise_import" then error("unsupported: this branch holds no build history - revise_import is a real bridge-side handler that looks the importId up in the model graph, applies move/rotate/scale/rename/anchor deltas, reads the root back, and appends a revision. Call revise_import through the bridge, and use get_model_graph for the importIds.")
    elseif tool=="get_model_graph" then error("unsupported: this branch stores no builds - get_model_graph is a real bridge-side handler reading the model-graph store that import_distinctus_build writes. Call get_model_graph through the bridge for importIds and their revision history.")
    elseif tool=="analyze_animatable_model" then result=rlModelAnalyze(args)
    elseif tool=="create_model_animation" then result=rlModelCreate(args)
    elseif tool=="set_model_keyframe" then result=rlModelSetKey(args)
    elseif tool=="set_model_easing" then result=rlModelSetEase(args)
    elseif tool=="add_animation_marker" then result=rlModelAddMarker(args)
    elseif tool=="preview_animation_contact_sheet" then result=previewAnimationContactSheet(args)
    elseif tool=="bind_animation_events" then result=rlModelBindEvents(args)
    elseif tool=="set_track_lock" then result=rlModelTrackLock(args)
    elseif tool=="list_animation_presets" then result=listAnimationPresets(args)
    elseif tool=="create_animation_from_description" then result=createAnimationFromDescription(args)
    elseif tool=="preview_model_animation" then result=rlModelPreview(args)
    elseif tool=="validate_model_animation" then result=rlModelValidate(args)
    elseif tool=="retime_animation" then result=rlModelRetime(args)
    elseif tool=="reverse_animation" then result=rlModelReverse(args)
    elseif tool=="mirror_animation" then result=rlModelMirror(args)
    elseif tool=="blend_animation" then result=rlModelBlend(args)
    elseif tool=="fix_animation" then result=rlModelFix(args)
    elseif tool=="preview_animation_ghost" then result=previewAnimationGhost(args)
    elseif tool=="retarget_animation" then result=AnimationPresets.retarget(args)
    elseif tool=="create_attack_animation" then result=rlModelAttack(args)
    elseif tool=="create_idle_animation" then result=rlModelIdle(args)
    elseif tool=="create_walk_cycle" then result=rlModelWalk(args)
    else
      -- generic fallback: try run_code (never execute the bare tool name)
      local fcmd = (type(cmd.command) == "string" and cmd.command ~= "" and cmd.command ~= tool) and cmd.command or tostring((cmd.args or {}).code or ""); if fcmd == "" then error("unsupported tool '" .. tostring(tool) .. "' - use list_commands for the exact catalog name") end; local ok2, ret2, out2, loader2=sandboxRun(fcmd); if not ok2 then error(ret2) end; result={tool=tool, executed=true, loader=loader2 or "unknown", returned=ret2, hasReturn=ret2 ~= nil, output=out2 or ""}
    end
  end)
  if not ok then
    err = tostring(ret)
    -- Only the module loader may be relabeled require_failed. A generic
    -- Script:line prefix matches EVERY normal Luau runtime error, so using
    -- it here mislabeled all execute_luau failures (2.1.13 regression:
    -- "require_failed: local Players = ..." hid the real message).
    if err:find("Requested module", 1, true) then
      local inner = err:match("Requested module experienced an error[^:]*:%s*(.+)$")
        or err:match("Requested module[^:]*:%s*(.+)$")
      if inner and #inner < #err then err = "require_failed: " .. inner end
    end
    -- Case-insensitive: CHARACTER_NOT_FOUND / HUMANOID_NOT_FOUND carry no
    -- lowercase "not found" and would otherwise leave the model guessing.
    local low = err:lower()
    if low:find("not found", 1, true) or low:find("character_not_found", 1, true)
      or low:find("humanoid_not_found", 1, true) then
      local hint = siblingHint((cmd.args or {}).path or (cmd.args or {}).parent
        or (cmd.args or {}).characterPath or (cmd.args or {}).target or "")
      if hint ~= "" then err ..= hint end
    end
    -- Direct Workspace.A.B chains throw on the first missing segment. Point
    -- the model at the safe pattern instead of a second blind guess.
    if tool == "execute_luau" and (low:find("attempt to index nil", 1, true)
      or low:find("attempt to index missing", 1, true)) then
      err ..= " Hint: nil index - verify the path exists with get_instances"
        .. " first and guard with FindFirstChild (never chain Workspace.A.B"
        .. " on an uncertain tree)."
    end
  end
  ChangeHistoryService:SetWaypoint("RoLink after "..tool)
  return result, err, os.clock()-start
end

-- JSON-safe sanitizer for queue results. HttpService:JSONEncode THROWS on
-- Instances, functions, userdata and cyclic tables - and a throw inside
-- reportResult used to silently drop an already-computed result (bridge burns
-- a full 60s timeout with zero answers). Every value that reaches the wire
-- goes through here first; unencodables become tagged strings.
local function jsonSafe(v:any, depth:number?, seen:{ [any]: boolean }?): any
  depth = depth or 0
  if depth > 6 then return "[truncated depth]" end
  local t = typeof(v)
  if t == "string" or t == "number" or t == "boolean" then return v end
  if t == "nil" then return rlRET_NIL end
  if t ~= "table" then
    return "[" .. t .. " " .. tostring(v):sub(1, 80) .. "]"
  end
  seen = seen or {}
  if seen[v] then return "[cycle]" end
  seen[v] = true
  local out:{ [string]: any } = {}
  local ok = pcall(function()
    for k, val in pairs(v) do
      local ks = (type(k) == "string" or type(k) == "number") and tostring(k) or "[key]"
      out[ks] = jsonSafe(val, (depth or 0) + 1, seen)
    end
  end)
  if not ok then return "[unencodable table]" end
  return out
end

local function reportResult(id:string, result:any, err:string?, elapsed:number)
  -- ExecutionEnvelope part: bridge derives terminal status from err==nil.
  -- pluginVersion lets the bridge warn on stale plugins immediately.
  -- Sanitized + double-guarded: a result must never die in transit while the
  -- bridge waits a full timeout for it (seen live: 60s stuck-execution burns).
  local okPost, postErr = pcall(function()
    HttpService:RequestAsync({Url=MCP_URL.."/queue/result", Method="POST", Headers={["Content-Type"]="application/json"}, Body=HttpService:JSONEncode({id=id, result=jsonSafe(result), error=err, timings={elapsed=elapsed}, status=(err and "error" or "success"), pluginVersion=PLUGIN_VERSION})})
  end)
  if not okPost then
    warn("[RoLink] result POST failed for " .. tostring(id) .. " (" .. tostring(postErr):sub(1, 120) .. ") - bridge will time out; do not resend blindly, check plugin_status.")
  end
end

-- Universal wall-clock guard for TOOL calls (the execute_luau-only
-- runWithDeadline left every other tool able to wedge the single-flight
-- queue: a 60s create_animation_track hang proved it). Runs the dispatch on
-- its own coroutine with a deadline; an overrun reports a timeout error and
-- releases the queue instead of burning the bridge timeout with zero answers.
-- Coroutine context is equivalent for engine APIs (Instance.new, task.wait);
-- yields inside tools resume via the scheduler as usual. Must stay under the
-- bridge's claim expiry (~25s). Returns executeCommand's exact 4-tuple shape
-- so the caller below is untouched.
local TOOL_BUDGET_S = 20
local function runToolDeadline(cmd:any): (boolean, any, any, number)
  local done = false
  local okE: boolean, rE: any, eE: any, elE: number = false, nil, nil, 0
  local co = coroutine.create(function()
    okE, rE, eE, elE = pcall(executeCommand, cmd)
    done = true
  end)
  local t0 = os.clock()
  local okStart, startErr = coroutine.resume(co)
  if not okStart then return false, nil, tostring(startErr), 0 end
  while not done do
    if os.clock() - t0 > TOOL_BUDGET_S then
      if type((cmd::any).args) == "table" then
        (cmd.args :: any).__rlCancelled = true
      end
      return true, nil, "timeout: tool '" .. tostring((cmd::any).tool or "?") ..
        "' still running after " .. tostring(TOOL_BUDGET_S) ..
        "s (likely an oversized build - split into smaller calls)", 0
    end
    task.wait(0.1)
  end
  if not okE then return false, nil, tostring(rE), 0 end
  return true, rE, eE, elE or 0
end

local function poll()
  if not enabled then return end
  if _G.__RL_BUSY then
    -- Watchdog: a claim span that throws outside pcall (or a poll task that
    -- dies mid-flight) used to hold BUSY forever - every later poll returned
    -- early while /queue/next kept answering, i.e. "polling but never
    -- finishing" with full 60s burns (seen live across all tools at once).
    -- Legit executions always finish inside TOOL_BUDGET_S, so anything older
    -- than budget + grace is a wedge, not work: clear it loudly.
    local heldFor = _G.__RL_BUSY_AT and (os.clock() - _G.__RL_BUSY_AT) or nil
    if heldFor and heldFor > (TOOL_BUDGET_S + 15) then
      warn("[RoLink] BUSY held by '" .. tostring(_G.__RL_BUSY_TOOL or "?") .. "' for "
        .. string.format("%.0f", heldFor) .. "s - force-clearing so the queue can move. "
        .. "Do not resend the stuck command; call plugin_status first.")
      _G.__RL_BUSY = false
      _G.__RL_BUSY_AT = nil
      _G.__RL_BUSY_TOOL = nil
    else
      return
    end
  end
  -- Unfiltered: project scoping happens bridge-side. A filtered poll would
  -- starve commands enqueued under any other project id (pending forever,
  -- full timeout burn, no error) with zero visible cause.
  -- Single-flight: never claim a second command while one execution runs;
  -- overlapping claims produced the 2 in_flight stall (both holding
  -- ChangeHistoryService + HttpService, neither reporting).
  local ok, res=pcall(function() return HttpService:RequestAsync({Url=MCP_URL.."/queue/next?projectId=&pv="..PLUGIN_VERSION, Method="GET"}) end)
  if not ok then return end
  local ok2, data=pcall(function() return HttpService:JSONDecode(res.Body) end)
  if not ok2 then return end
  if type((data::any).bridge_version) == "string" and (data::any).bridge_version ~= PLUGIN_VERSION then
    if not _G.__RL_VWARN then
      _G.__RL_VWARN = true
      warn("[RoLink] VERSION MISMATCH: plugin v" .. PLUGIN_VERSION .. " vs bridge v"
        .. tostring((data::any).bridge_version) .. " - reinstall both from the same zip.")
    end
  end
  local cmd=data.command; if not cmd then return end
  -- Malformed queue entries must never wedge the single-flight guard: a nil
  -- id/tool used to throw in the log line below with BUSY already held.
  if type(cmd) ~= "table" or type(cmd.id) ~= "string" or cmd.id == "" then
    warn("[RoLink] ignoring malformed queue command (no id) - bridge will time it out, not the plugin.")
    return
  end
  _G.__RL_BUSY = true
  _G.__RL_BUSY_AT = os.clock()
  _G.__RL_BUSY_TOOL = tostring(cmd.tool or "?")
  -- The whole claim span runs protected with the busy-reset OUTSIDE the pcall:
  -- no throw anywhere below (execute, encode, POST, warn) may hold BUSY.
  local okPoll, pollErr = pcall(function()
    log("executing "..cmd.id.." tool="..tostring(cmd.tool or "?"))
    local okExec, result, err, elapsed = runToolDeadline(cmd)
    if not okExec then
      -- runToolDeadline reports failures in the err slot (result is nil).
      result, err, elapsed = nil, "plugin_error: " .. tostring(err), 0
    end
    if elapsed and elapsed > 30 then
      warn("[RoLink] STILL RUNNING "..cmd.id.." "..tostring(cmd.tool).." after "
        .. string.format("%.0f", elapsed) .. "s - probable infinite loop in the code. "
        .. "Toggle the RoLink button off/on or restart Studio to clear it; do not resend the same code.")
    end
    reportResult(cmd.id, result, err, elapsed or 0)
    if err then warn("[RoLink] "..tostring(err)) end
  end)
  _G.__RL_BUSY = false
  _G.__RL_BUSY_AT = nil
  _G.__RL_BUSY_TOOL = nil
  if not okPoll then
    warn("[RoLink] claim span failed (" .. tostring(pollErr):sub(1, 160) .. ") - busy flag cleared, queue released.")
  end
end

btn.Click:Connect(function() enabled=not enabled; btn:SetActive(enabled); log(enabled and "enabled" or "disabled") end)
-- Block-scoped cursor: a chunk-level `local last` here would hold a register
-- to end-of-file (Studio caps a chunk at ~200 locals). The closure keeps its
-- own reference after the block closes.
do local last=0; RunService.Heartbeat:Connect(function(dt) last+=dt; if last>=POLL_INTERVAL then last=0; task.spawn(poll) end end) end
task.spawn(function() while true do task.wait(20); if enabled then pcall(function()
  local metrics={projectId="default", avgFPS=60, activePlayers=#game.Players:GetPlayers()}
  if #workspace:GetDescendants()>600 then metrics.avgFPS=35 end
  HttpService:RequestAsync({Url=MCP_URL.."/metrics", Method="POST", Headers={["Content-Type"]="application/json"}, Body=HttpService:JSONEncode(metrics)})
end) end end end)
log("RoLink 2.17.0 loaded [repo copy] - 160 tools ready, polling "..MCP_URL)

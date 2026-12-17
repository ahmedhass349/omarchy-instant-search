-- Regression tests for hypr/instant-search.lua, run outside Hyprland:
--
--   lua tests/instant-search.test.lua
--
-- A fake `hl` stands in for Hyprland, with the behaviour these tests depend
-- on taken from Hyprland 0.57's source:
--
-- - When a bind dispatches a global shortcut on a key press, Hyprland runs
--   that bind again when the key is released, so the shell gets the release
--   half (requestBindRelease in src/config/lua/bindings/LuaBindingsDispatchers.cpp).
-- - Binds belong to a submap and only fire while it is the current one; a
--   bind matches only its exact modifiers unless it ignores them; a catch-all
--   fires only when nothing else matched (src/keybinds/Manager.cpp, Bind.cpp).
-- - A consuming bind keeps the key from the focused surface; a key no bind
--   consumes reaches it.
--
-- A fake menu stands in for the Omarchy menu: it maps when told to, then holds
-- the keyboard and types what reaches it. bin/instant-search-fill runs as a
-- queued job that a test lands when it chooses, the way the real one finishes
-- some time after Hyprland starts it.

local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "./"
local module_path = os.getenv("INSTANT_SEARCH_MODULE") or (here .. "../hypr/instant-search.lua")

local runtime = os.tmpname()
os.remove(runtime)
assert(os.execute("mkdir -p '" .. runtime .. "'"))
local real_getenv = os.getenv
os.getenv = function(name)
  if name == "XDG_RUNTIME_DIR" then return runtime end
  return real_getenv(name)
end
local buffer_path = runtime .. "/instant-search-buffer"

local function read_buffer()
  local file = io.open(buffer_path, "r")
  if not file then return "" end
  local text = file:read("a")
  file:close()
  return text
end

-- The fake compositor and menu ------------------------------------------------

local world

-- Saving the buffer can be made to fail, as a full or broken runtime
-- directory would: world.buffer_fault = "open" refuses to open it, "close"
-- keeps half the text and fails when it is flushed.
local real_open = io.open
io.open = function(path, mode)
  local fault = world and world.buffer_fault
  if fault and mode and mode:find("w") and path:sub(1, #buffer_path) == buffer_path then
    if fault == "open" then return nil, path .. ": Permission denied" end
    local file = assert(real_open(path, mode))
    local proxy = {}
    function proxy:write(text) file:write(text:sub(1, #text // 2)); return proxy end
    function proxy:close() file:close(); return nil, "No space left on device" end
    return proxy
  end
  return real_open(path, mode)
end

local function buffer_exists()
  local file = real_open(buffer_path, "r")
  if file then file:close() end
  return file ~= nil
end


local function reset_world()
  world = {
    binds = {},           -- list of { submap, keys, fn, opts, active }
    defining = "",        -- submap a define_submap body is binding into
    submap = "",
    listeners = {},
    timers = {},
    jobs = {},            -- fill runs not yet finished
    pending_release = {}, -- key -> function to run on release
    in_press = false,
    dispatched_global = false,
    global_presses = 0,
    global_releases = 0,
    active_window = nil,
    menu = { opening = false, mapped = false, filter = "", activated = nil, closed_by_fill = false },
  }
end

hl = { dsp = {} }

function hl.dsp.global(name) return { kind = "global", name = name } end
function hl.dsp.submap(name) return { kind = "submap", name = name } end

function hl.bind(keys, fn, opts)
  local entry = { submap = world.defining, keys = keys, fn = fn, opts = opts or {}, active = true }
  table.insert(world.binds, entry)
  return { unbind = function() entry.active = false end }
end

function hl.define_submap(name, body)
  local previous = world.defining
  world.defining = name
  body()
  world.defining = previous
end

function hl.on(event, fn)
  local entry = { fn = fn, active = true }
  world.listeners[event] = world.listeners[event] or {}
  table.insert(world.listeners[event], entry)
  return {
    is_active = function() return entry.active end,
    remove = function() entry.active = false end,
  }
end

function hl.timer(fn, _)
  local timer = { fn = fn, enabled = true }
  timer.set_enabled = function(self, on) self.enabled = on end
  table.insert(world.timers, timer)
  return timer
end

function hl.dispatch(dispatcher)
  if dispatcher.kind == "submap" then
    world.submap = dispatcher.name == "reset" and "" or dispatcher.name
  elseif dispatcher.kind == "global" then
    if world.in_press then
      world.dispatched_global = true
      world.global_presses = world.global_presses + 1
      -- The Omarchy menu toggles on the press half of its shortcut.
      if world.menu.mapped or world.menu.opening then
        world.menu.opening, world.menu.mapped = false, false
      else
        world.menu.opening = true
      end
    else
      world.global_releases = world.global_releases + 1
    end
  else
    error("unexpected dispatcher " .. tostring(dispatcher.kind))
  end
end

function hl.exec_cmd(command)
  local arg = command:match("^FILL (.+)$")
  assert(arg, "unexpected command: " .. tostring(command))
  table.insert(world.jobs, arg)
end

function hl.get_layers()
  if world.menu.mapped then
    return { { namespace = "omarchy-menu", mapped = true, keyboard_interactivity = 1 } }
  end
  return {}
end

function hl.get_active_window() return world.active_window end
function hl.get_active_special_workspace() return nil end
function hl.get_active_workspace()
  return { name = "2", is_empty = world.active_window == nil }
end

local function emit(event, ...)
  for _, entry in ipairs(world.listeners[event] or {}) do
    if entry.active then entry.fn(...) end
  end
end

-- What the keyboard, the menu and the fill do --------------------------------

-- What a key types when it reaches the menu.
local function typed_char(key, shift)
  if #key == 1 then return shift and key:upper() or key:lower() end
  return ({ SPACE = " ", minus = "-", period = "." })[key]
end

local function find_bind(keys)
  for _, b in ipairs(world.binds) do
    if b.active and b.submap == world.submap and b.keys == keys then return b end
  end
end

local function find_catchall()
  for _, b in ipairs(world.binds) do
    if b.active and b.submap == world.submap and b.keys == "catchall" then return b end
  end
end

-- Press and release one key. key is a bind key name ("A", "SPACE", "RETURN").
local function press(key, shift)
  local keys = (shift and "SHIFT + " or "") .. key
  local b = find_bind(keys) or find_catchall()
  local consumed = false
  if b then
    world.in_press, world.dispatched_global = true, false
    b.fn()
    world.in_press = false
    if world.dispatched_global then world.pending_release[key] = b.fn end
    consumed = not b.opts.non_consuming
  end
  if not consumed and world.menu.mapped then
    if key == "BACKSPACE" then
      world.menu.filter = world.menu.filter:sub(1, -2)
    elseif key == "RETURN" then
      world.menu.activated = world.menu.filter
    elseif key == "ESCAPE" then
      world.menu.mapped = false
      emit("layer.closed", { namespace = "omarchy-menu" })
    else
      local char = typed_char(key, shift)
      if char then world.menu.filter = world.menu.filter .. char end
    end
  end
end

local function release(key)
  local fn = world.pending_release[key]
  world.pending_release[key] = nil
  if fn then fn() end
end

local function tap(key, shift) press(key, shift); release(key) end

local function type_word(word)
  for char in word:gmatch(".") do
    if char == " " then tap("SPACE")
    elseif char:match("%u") then tap(char, true)
    else tap(char:upper()) end
  end
end

local function map_menu()
  assert(world.menu.opening, "the menu was not opening")
  world.menu.opening, world.menu.mapped = false, true
  emit("layer.opened", { namespace = "omarchy-menu" })
end

-- Finish the oldest fill run, as the shell answering it would.
local function land_fill()
  local arg = table.remove(world.jobs, 1)
  assert(arg, "no fill was running")
  if arg == "--enter" then
    world.menu.activated = world.menu.filter
  elseif arg == "--close" then
    world.menu.closed_by_fill = true
    if world.menu.mapped then
      world.menu.mapped = false
      emit("layer.closed", { namespace = "omarchy-menu" })
    end
    world.menu.opening = false
  elseif world.shell_rejects then
    -- The shell could not be reached or refused the text: the helper says so.
    if arg:match("^%d+$") then instant_search.failed(tonumber(arg)) end
  elseif not buffer_exists() then
    -- The helper reads nothing and reports a failure.
    if arg:match("^%d+$") then instant_search.failed(tonumber(arg)) end
  else
    world.menu.filter = read_buffer()
    if arg:match("^%d+$") then instant_search.filled(tonumber(arg)) end
  end
end

local function land_all_fills()
  local guard = 0
  while #world.jobs > 0 do
    land_fill()
    guard = guard + 1
    assert(guard < 50, "fills never settle")
  end
end

local function fire_timers()
  for _, t in ipairs(world.timers) do
    if t.enabled then
      t.enabled = false
      t.fn()
    end
  end
end

local function load_module()
  reset_world()
  os.remove(buffer_path)
  instant_search = nil
  INSTANT_SEARCH_FILL = "FILL"
  dofile(module_path)
end

-- The tests ------------------------------------------------------------------

local failures, passed = 0, 0

local function test(name, body)
  load_module()
  local ok, err = pcall(body)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n     " .. tostring(err))
  end
end

local function expect(actual, expected, what)
  if actual ~= expected then
    error(string.format("%s: expected %q, got %q", what, tostring(expected), tostring(actual)), 2)
  end
end

test("a letter released before the menu maps is typed once", function()
  press("A"); release("A"); map_menu(); land_all_fills()
  expect(world.menu.filter, "a", "search text")
end)

test("a letter released after the menu maps is typed once", function()
  press("F"); map_menu(); land_all_fills(); release("F")
  expect(world.menu.filter, "f", "search text")
end)

test("a word typed before the menu maps arrives whole", function()
  type_word("firefox"); map_menu(); land_all_fills()
  expect(world.menu.filter, "firefox", "search text")
  expect(world.submap, "", "submap after the text landed")
end)

test("letters typed after the menu maps but before the fill lands are kept", function()
  -- The gap that lost letters: the menu is up, the shell has not set the
  -- text yet, and the next keys would reach the menu and be overwritten.
  tap("F"); map_menu()
  tap("I"); tap("R")
  land_fill()
  tap("E")
  land_all_fills()
  tap("F"); tap("O"); tap("X") -- the keyboard is the menu's again
  expect(world.menu.filter, "firefox", "search text")
end)

test("the real-keyboard order from the log types fire", function()
  press("F"); press("I"); release("F"); map_menu()
  release("I"); press("R"); press("E"); release("R"); release("E")
  land_all_fills()
  expect(world.menu.filter, "fire", "search text")
end)

test("capitals, digits, space and punctuation are kept", function()
  type_word("Fire"); tap("SPACE"); tap("2"); tap("minus"); tap("period")
  map_menu(); land_all_fills()
  expect(world.menu.filter, "Fire 2-.", "search text")
end)

test("backspace takes back a held letter", function()
  type_word("fix"); tap("BACKSPACE"); tap("R"); map_menu(); land_all_fills()
  expect(world.menu.filter, "fir", "search text")
end)

test("enter typed before the text lands runs the top match for the whole word", function()
  type_word("fire"); tap("RETURN"); map_menu(); land_all_fills()
  expect(world.menu.activated, "fire", "what Enter ran on")
end)

test("escape while held closes the menu and lets go of the keyboard", function()
  type_word("fi"); tap("ESCAPE"); land_all_fills()
  expect(world.menu.closed_by_fill, true, "menu closed")
  expect(world.submap, "", "submap")
end)

test("other keys while held go nowhere", function()
  tap("F"); tap("TAB"); press("Q", true); release("Q")
  map_menu(); land_all_fills()
  expect(world.menu.filter, "fQ", "search text")
end)

test("the keyboard is let go if the menu never opens", function()
  tap("F")
  expect(world.submap, "instant-search", "submap while waiting")
  fire_timers()
  expect(world.submap, "", "submap after the time limit")
end)

test("the keyboard is let go if the shell never answers", function()
  tap("F"); map_menu() -- the fill is never landed
  fire_timers()
  expect(world.submap, "", "submap after the time limit")
end)

test("a fill the shell refuses lets go of the keyboard and drops Enter", function()
  world.shell_rejects = true
  type_word("fire"); tap("RETURN"); map_menu(); land_all_fills()
  expect(world.submap, "", "submap")
  expect(world.menu.activated, nil, "what Enter ran on")
end)

test("a buffer that cannot be saved ends the capture and drops Enter", function()
  type_word("fi"); tap("RETURN")
  world.buffer_fault = "open"
  tap("L"); map_menu(); land_all_fills()
  expect(world.submap, "", "submap")
  expect(world.menu.activated, nil, "what Enter ran on")
  expect(#world.jobs, 0, "fills left running")
end)

test("a half-written buffer is never sent", function()
  type_word("fi"); tap("RETURN")
  world.buffer_fault = "close"
  tap("L"); tap("E"); map_menu(); land_all_fills()
  expect(world.submap, "", "submap")
  expect(world.menu.activated, nil, "what Enter ran on")
  expect(buffer_exists(), false, "half-written buffer left behind")
end)

test("a first letter that cannot be saved leaves the keyboard free", function()
  world.buffer_fault = "open"
  tap("F")
  expect(world.submap, "", "submap")
  expect(world.global_presses, 0, "menu shortcut presses")
  tap("I")
  expect(world.submap, "", "submap after the next letter")
end)

test("an earlier search left in the buffer is never sent", function()
  local file = real_open(buffer_path, "w"); file:write("shutdown"); file:close()
  world.buffer_fault = "open"
  tap("F")
  world.buffer_fault = nil
  expect(buffer_exists(), false, "earlier buffer left behind")
end)

test("closing the menu while held lets go of the keyboard", function()
  tap("F"); map_menu()
  world.menu.mapped = false
  emit("layer.closed", { namespace = "omarchy-menu" })
  expect(world.submap, "", "submap")
end)

test("the shell gets both halves of the shortcut, as with Super+Space", function()
  tap("A"); map_menu(); land_all_fills()
  expect(world.global_presses, 1, "shortcut presses")
  expect(world.global_releases, 1, "shortcut releases")
end)

test("pressing a letter again after closing reopens the menu", function()
  tap("A"); map_menu(); land_all_fills()
  tap("ESCAPE")
  tap("A"); map_menu(); land_all_fills()
  expect(world.menu.filter, "a", "search text")
  expect(world.global_presses, 2, "shortcut presses")
end)

test("nothing happens while a window has focus", function()
  world.active_window = { class = "foot" }
  type_word("fire")
  expect(world.global_presses, 0, "shortcut presses")
  expect(world.submap, "", "submap")
end)

test("remove() takes every bind and listener away and lets go of the keyboard", function()
  tap("F")
  instant_search.remove()
  expect(world.submap, "", "submap")
  for _, b in ipairs(world.binds) do expect(b.active, false, "bind " .. b.keys) end
  for _, list in pairs(world.listeners) do
    for _, entry in ipairs(list) do expect(entry.active, false, "listener active") end
  end
end)

test("without a private runtime directory nothing is bound", function()
  instant_search.remove()
  reset_world()
  local with_runtime = os.getenv
  os.getenv = function(name)
    if name == "XDG_RUNTIME_DIR" then return nil end
    return real_getenv(name)
  end
  instant_search = nil
  local ok, result = pcall(dofile, module_path)
  os.getenv = with_runtime
  expect(ok, true, "module loads without error")
  expect(#world.binds, 0, "binds made")
  expect(instant_search, nil, "module table")
  expect(type(result), "string", "reason returned")
end)

os.execute("rm -rf '" .. runtime .. "'")
print(string.format("\n%d passed, %d failed", passed, failures))
os.exit(failures == 0 and 0 or 1)

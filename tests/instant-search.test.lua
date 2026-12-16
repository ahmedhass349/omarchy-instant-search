-- Regression tests for hypr/instant-search.lua, run outside Hyprland:
--
--   lua tests/instant-search.test.lua
--
-- A fake `hl` stands in for Hyprland. It reproduces the one behaviour these
-- tests exist for: when a bind dispatches a global shortcut on a key press,
-- Hyprland runs that bind a second time when the key is released, so the
-- shell gets the release half of the shortcut (see requestBindRelease in
-- Hyprland's src/config/lua/bindings/LuaBindingsDispatchers.cpp). A fake menu
-- stands in for the Omarchy menu: it maps when told to, takes the keyboard
-- once mapped, and gets its search text from bin/instant-search-fill.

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

local function reset_world()
  world = {
    binds = {},          -- key -> function
    listeners = {},      -- event -> list of { fn, active }
    timers = {},
    pending_release = {},-- letter -> function to run on release
    in_press = false,
    dispatched_global = false,
    global_presses = 0,
    global_releases = 0,
    active_window = nil,
    menu = { opening = false, mapped = false, filter = "" },
  }
end

local function handle(t)
  t.set_enabled = function(self, on) self.enabled = on end
  return t
end

hl = {
  dsp = {
    global = function(name) return { kind = "global", name = name } end,
  },
}

function hl.bind(keys, fn, _)
  world.binds[keys] = fn
  return handle({
    unbind = function() world.binds[keys] = nil end,
  })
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
  local timer = handle({ fn = fn, enabled = true })
  table.insert(world.timers, timer)
  return timer
end

function hl.dispatch(dispatcher)
  assert(dispatcher.kind == "global", "unexpected dispatcher")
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
end

function hl.exec_cmd(command)
  assert(command == "FILL", "unexpected command: " .. tostring(command))
  world.menu.filter = read_buffer()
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

-- What the keyboard and the menu do ------------------------------------------

local function press(letter)
  -- A mapped menu holds the keyboard: it types the letter itself. The bind
  -- still runs, because it does not consume the key.
  if world.menu.mapped then world.menu.filter = world.menu.filter .. letter end

  local fn = world.binds[letter:upper()]
  world.in_press, world.dispatched_global = true, false
  fn()
  world.in_press = false
  if world.dispatched_global then world.pending_release[letter] = fn end
end

local function release(letter)
  local fn = world.pending_release[letter]
  world.pending_release[letter] = nil
  if fn then fn() end
end

local function map_menu()
  assert(world.menu.opening, "the menu was not opening")
  world.menu.opening, world.menu.mapped = false, true
  emit("layer.opened", { namespace = "omarchy-menu" })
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
  press("a"); release("a"); map_menu()
  expect(world.menu.filter, "a", "search text")
end)

test("a letter released after the menu maps is typed once", function()
  press("f"); map_menu(); release("f")
  expect(world.menu.filter, "f", "search text")
end)

test("fast typing keeps every letter once, in order", function()
  -- The order logged on a real keyboard typing "fire".
  press("f"); press("i"); release("f"); map_menu()
  release("i"); press("r"); press("e"); release("r"); release("e")
  expect(world.menu.filter, "fire", "search text")
end)

test("the shell gets both halves of the shortcut, as with Super+Space", function()
  press("a"); release("a"); map_menu()
  expect(world.global_presses, 1, "shortcut presses")
  expect(world.global_releases, 1, "shortcut releases")
end)

test("pressing the opening letter again after closing reopens the menu", function()
  press("a"); release("a"); map_menu()
  world.menu.mapped = false -- Escape
  press("a"); release("a"); map_menu()
  expect(world.menu.filter, "a", "search text")
  expect(world.global_presses, 2, "shortcut presses")
end)

test("nothing happens while a window has focus", function()
  world.active_window = { class = "foot" }
  press("a"); release("a")
  expect(world.global_presses, 0, "shortcut presses")
  expect(world.menu.opening, false, "menu opening")
end)

test("remove() takes every bind and listener away", function()
  instant_search.remove()
  expect(next(world.binds), nil, "binds left")
  for _, entry in ipairs(world.listeners["layer.opened"] or {}) do
    expect(entry.active, false, "listener active")
  end
end)

os.execute("rm -rf '" .. runtime .. "'")
print(string.format("\n%d passed, %d failed", passed, failures))
os.exit(failures == 0 and 0 or 1)

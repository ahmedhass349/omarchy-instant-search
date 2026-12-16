-- Instant Search: press a letter on an empty workspace and the Omarchy menu
-- opens with that letter already in its search line.
--
-- Service.qml loads this into the running Hyprland with `hyprctl eval`, after
-- setting INSTANT_SEARCH_FILL to the path of bin/instant-search-fill. Nothing
-- is written to the user's Hyprland config: the binds live only in the running
-- compositor, so the service loads them again after every config reload, and
-- instant_search.remove() takes them away when the plugin is disabled. Loading
-- it again first removes what the last load added.
--
-- Each letter is bound without modifiers and non-consuming, so a focused
-- window still gets every key as usual: the bind only acts when nothing is
-- there to receive it. The check runs in Hyprland's own Lua, so typing in a
-- window starts no process.
--
-- Speed: the menu opens through the same in-process global shortcut as
-- Super+Space, with no process started. The search text follows once the
-- menu's layer has mapped. Filling it any earlier competes with the shell
-- building the window and holds the menu back by ~100ms; this way it appears
-- as fast as Super+Space does.

if instant_search and instant_search.remove then
  instant_search.remove()
end

local M = { binds = {}, subscriptions = {} }
instant_search = M

local fill = INSTANT_SEARCH_FILL
local buffer_path = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/instant-search-buffer"
local menu_namespace = "omarchy-menu"
local menu_shortcut = "omarchy:menu.root"

-- Letters typed from the first key until the menu takes the keyboard.
local typed = ""
-- Set while a menu opened by a letter has not mapped yet.
local opening = nil
-- The letter whose press opened the menu, until its key is released.
local opener = nil

-- Any layer that takes the keyboard (the menu itself, a panel, a picker) is
-- already receiving the key, since the bind does not consume it.
local function layer_has_keyboard()
  for _, layer in ipairs(hl.get_layers()) do
    if layer.mapped and layer.keyboard_interactivity ~= 0 then
      return true
    end
  end
  return false
end

local function desktop_is_empty()
  if hl.get_active_window() then return false end
  if hl.get_active_special_workspace() then return false end

  local ws = hl.get_active_workspace()
  return ws ~= nil and ws.is_empty
end

local function write_buffer(text)
  local file = io.open(buffer_path, "w")
  if not file then return false end
  file:write(text)
  file:close()
  return true
end

local function stop_waiting()
  if opening then opening:set_enabled(false) end
  opening = nil
end

local function type_letter(letter)
  -- Dispatching a global shortcut from a bind makes Hyprland run the bind a
  -- second time when the key is released, so the shell gets the release half
  -- of the shortcut as it does for Super+Space. This is that second run: pass
  -- the release on, and type nothing for it.
  if opener == letter then
    opener = nil
    hl.dispatch(hl.dsp.global(menu_shortcut))
    return
  end

  if layer_has_keyboard() or not desktop_is_empty() then
    return
  end

  -- Keys typed before the menu maps are added to what it will search for,
  -- rather than opening a second menu.
  if opening then
    typed = typed .. letter
    write_buffer(typed)
    return
  end

  typed = letter
  if not write_buffer(typed) then return end

  -- If the menu never maps (the shell is restarting, say), give up waiting so
  -- the next letter tries again.
  opening = hl.timer(function()
    opening = nil
  end, { timeout = 2000, type = "oneshot" })

  opener = letter
  hl.dispatch(hl.dsp.global(menu_shortcut))
end

M.subscriptions[#M.subscriptions + 1] = hl.on("layer.opened", function(layer)
  if opening and layer.namespace == menu_namespace then
    stop_waiting()
    if fill then hl.exec_cmd(fill) end
  end
end)

for code = string.byte("a"), string.byte("z") do
  local letter = string.char(code)
  M.binds[#M.binds + 1] = hl.bind(letter:upper(), function() type_letter(letter) end, { non_consuming = true })
end

-- Hyprland ignores virtual keyboards (wtype) for binds, so this is how to try
-- it from a script: hyprctl eval 'instant_search.type("f")'
M.type = type_letter

function M.remove()
  stop_waiting()
  for _, bind in ipairs(M.binds) do
    -- An unbind elsewhere expires the handle, and an expired handle must not
    -- be used for anything but tostring().
    if tostring(bind) ~= "HL.Keybind(expired)" then bind:unbind() end
  end
  for _, subscription in ipairs(M.subscriptions) do
    if subscription:is_active() then subscription:remove() end
  end
  M.binds, M.subscriptions = {}, {}
  if instant_search == M then instant_search = nil end
end

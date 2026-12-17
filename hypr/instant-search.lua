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
--
-- Fast typing: from the first letter until the shell has the search text,
-- Hyprland holds every key in the instant-search submap instead of letting it
-- reach the menu, where the fill would overwrite it. Letters (with Shift for
-- capitals), digits, space, "-" and "." are added to the text and Backspace
-- takes one off; Enter is replayed once the text is in, Escape closes the
-- menu, and anything else is swallowed. When the shell confirms the text,
-- anything typed meanwhile is sent too, and only then are keys let through to
-- the menu itself. A timer leaves the submap regardless, so the keyboard can
-- never be left stuck in it.

if instant_search and instant_search.remove then
  instant_search.remove()
end

-- The typed text is kept in the session's private runtime directory, the one
-- bin/instant-search-fill reads from (both get it from Hyprland's
-- environment). Without one there is nowhere private to keep it, so nothing
-- is bound: no fallback to shared temporary storage.
local runtime = os.getenv("XDG_RUNTIME_DIR")
if not runtime or runtime:sub(1, 1) ~= "/" then
  return "instant-search: XDG_RUNTIME_DIR is not set; nothing loaded"
end

local M = { binds = {}, subscriptions = {} }
instant_search = M

local fill = INSTANT_SEARCH_FILL
local buffer_path = runtime .. "/instant-search-buffer"
local menu_namespace = "omarchy-menu"
local menu_shortcut = "omarchy:menu.root"
local submap = "instant-search"
-- Longest the keyboard is held, from the first letter. The menu shows in
-- about a third of that.
local capture_limit_ms = 2000

-- One capture: the first letter up to the shell having the full text.
local capture = nil
-- The letter whose press opened the menu, until its key is released.
local opener = nil

-- Any layer that takes the keyboard (the menu itself, a panel, a picker) is
-- already receiving the key, since the trigger bind does not consume it.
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

-- Save the text for bin/instant-search-fill. It is written beside the buffer
-- and renamed over it, so the helper reads either the whole new text or the
-- whole old one, never a half-written file. Any failure removes the buffer
-- instead, so the helper finds nothing to send and reports a failure.
local function write_buffer(text)
  local partial = buffer_path .. ".partial"
  local file = io.open(partial, "w")
  local saved = file ~= nil
    and file:write(text) ~= nil
    and file:close() == true
    and os.rename(partial, buffer_path) == true
  if not saved then
    if file then pcall(file.close, file) end
    os.remove(partial)
    os.remove(buffer_path)
  end
  return saved
end

local function run_fill(arg)
  if fill then hl.exec_cmd(fill .. " " .. arg) end
end

-- Leave the submap and forget the capture. Keys go to the menu from here.
local function finish()
  if not capture then return end
  if capture.timer then capture.timer:set_enabled(false) end
  capture = nil
  hl.dispatch(hl.dsp.submap("reset"))
end

-- Send the text as it stands. The fill reads the buffer when it runs and
-- reports back through instant_search.filled() with the version it was asked
-- for, so a newer text is never mistaken for one the shell already has.
local function send()
  if not capture or not capture.mapped or capture.sending then return end
  capture.sending = capture.version
  run_fill(tostring(capture.version))
end

local function set_text(text)
  if not capture then return end
  -- A text that cannot be saved cannot be sent: the helper would read the
  -- last one saved, and a queued Enter would run it. End the capture instead,
  -- which drops the Enter and lets go of the keyboard.
  if not write_buffer(text) then
    finish()
    return
  end
  capture.text = text
  capture.version = capture.version + 1
  send()
end

function M.filled(version)
  if not capture or capture.sending ~= version then return end
  capture.sending = nil
  if capture.version ~= version then
    send()
    return
  end
  local enter = capture.enter
  finish()
  if enter then run_fill("--enter") end
end

-- bin/instant-search-fill could not put the text in the menu: the shell was
-- unreachable or refused it. Let go of the keyboard, and drop a queued Enter,
-- which would otherwise run whatever the menu shows instead of the text.
function M.failed(version)
  if not capture or capture.sending ~= version then return end
  finish()
end

local function start(letter)
  capture = { text = "", version = 0, mapped = false, sending = nil, enter = false }
  capture.timer = hl.timer(function()
    if not capture then return end
    -- The menu never confirmed the text (or never opened). Hand over what
    -- there is and let go of the keyboard.
    local was_mapped = capture.mapped
    capture.timer = nil
    finish()
    if was_mapped then run_fill("--last") end
  end, { timeout = capture_limit_ms, type = "oneshot" })
  -- A search from an earlier capture is never one to send now.
  os.remove(buffer_path)
  -- Hold the keyboard first, so a failed save, which ends the capture, also
  -- lets it go. Report whether the capture is still on.
  hl.dispatch(hl.dsp.submap(submap))
  set_text(letter)
  return capture ~= nil
end

local function trigger(letter)
  -- Dispatching a global shortcut from a bind makes Hyprland run the bind a
  -- second time when the key is released, so the shell gets the release half
  -- of the shortcut as it does for Super+Space. This is that second run: pass
  -- the release on, and type nothing for it.
  if opener == letter then
    opener = nil
    hl.dispatch(hl.dsp.global(menu_shortcut))
    return
  end

  if capture or layer_has_keyboard() or not desktop_is_empty() then
    return
  end

  if not start(letter) then return end
  opener = letter
  hl.dispatch(hl.dsp.global(menu_shortcut))
end

local function append(char)
  if capture then set_text(capture.text .. char) end
end

M.subscriptions[#M.subscriptions + 1] = hl.on("layer.opened", function(layer)
  if capture and layer.namespace == menu_namespace then
    capture.mapped = true
    send()
  end
end)

M.subscriptions[#M.subscriptions + 1] = hl.on("layer.closed", function(layer)
  if capture and layer.namespace == menu_namespace then finish() end
end)

local function bind(keys, fn, options)
  M.binds[#M.binds + 1] = hl.bind(keys, fn, options)
end

-- A word can start with a capital, so Shift+letter opens the menu too.
for code = string.byte("a"), string.byte("z") do
  local letter = string.char(code)
  bind(letter:upper(), function() trigger(letter) end, { non_consuming = true })
  bind("SHIFT + " .. letter:upper(), function() trigger(letter:upper()) end, { non_consuming = true })
end

hl.define_submap(submap, function()
  for code = string.byte("a"), string.byte("z") do
    local letter = string.char(code)
    bind(letter:upper(), function() append(letter) end)
    bind("SHIFT + " .. letter:upper(), function() append(letter:upper()) end)
  end
  for digit = 0, 9 do
    bind(tostring(digit), function() append(tostring(digit)) end)
  end
  bind("SPACE", function() append(" ") end)
  bind("minus", function() append("-") end)
  bind("period", function() append(".") end)
  bind("BACKSPACE", function()
    if capture then
      local text = capture.text
      if #text > 0 then set_text(text:sub(1, -2)) end
    end
  end)
  local function enter() if capture then capture.enter = true end end
  bind("RETURN", enter)
  bind("KP_Enter", enter)
  bind("ESCAPE", function()
    if not capture then return end
    finish()
    run_fill("--close")
  end)
  -- Everything else, with any modifiers, is held back from the menu.
  bind("catchall", function() end, { ignore_mods = true })
end)

-- Hyprland ignores virtual keyboards (wtype) for binds, so this is how to try
-- the trigger from a script: hyprctl eval 'instant_search.type("f")'
M.type = trigger
M.append = append

function M.remove()
  finish()
  opener = nil
  for _, keybind in ipairs(M.binds) do
    -- An unbind elsewhere expires the handle, and an expired handle must not
    -- be used for anything but tostring().
    if tostring(keybind) ~= "HL.Keybind(expired)" then keybind:unbind() end
  end
  for _, subscription in ipairs(M.subscriptions) do
    if subscription:is_active() then subscription:remove() end
  end
  M.binds, M.subscriptions = {}, {}
  if instant_search == M then instant_search = nil end
end

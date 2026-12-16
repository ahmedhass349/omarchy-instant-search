import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland

// Instant Search keeps its letter binds loaded in Hyprland. The binds and the
// empty-workspace check live in hypr/instant-search.lua, which runs inside
// Hyprland's own Lua, so typing in a window costs nothing. This service only
// loads that file with `hyprctl eval`: when the plugin starts, and again after
// every Hyprland config reload, which drops anything not in the config files.
// Disabling the plugin removes the binds. No user config file is touched.
Item {
  id: root

  // Injected by omarchy-shell.
  property var shell: null

  function localPath(relative) {
    return decodeURIComponent(Qt.resolvedUrl(relative).toString().replace(/^file:\/\//, ""))
  }

  readonly property string luaPath: localPath("hypr/instant-search.lua")
  readonly property string fillPath: localPath("bin/instant-search-fill")

  // Lua long strings take any path that does not itself contain the closing
  // bracket, which a path to this plugin never does.
  function luaString(value) {
    return "[==[" + value + "]==]"
  }

  readonly property string loadCode: "INSTANT_SEARCH_FILL = " + luaString(fillPath)
    + "; dofile(" + luaString(luaPath) + ")"
  readonly property string removeCode: "if instant_search then instant_search.remove() end"

  property bool loadAgain: false

  function load() {
    if (loader.running) {
      loadAgain = true
      return
    }
    loader.running = true
  }

  Process {
    id: loader
    command: ["hyprctl", "eval", root.loadCode]
    stdout: StdioCollector {
      onStreamFinished: {
        if (text.trim() !== "ok") console.warn("instant-search: hyprctl eval answered:", text.trim())
      }
    }
    onExited: {
      if (root.loadAgain) {
        root.loadAgain = false
        root.load()
      }
    }
  }

  // A reload sends a burst of events; load once it has settled.
  Timer {
    id: reloadDebounce
    interval: 150
    repeat: false
    onTriggered: root.load()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (event && event.name === "configreloaded") reloadDebounce.restart()
    }
  }

  Component.onCompleted: load()
  Component.onDestruction: Quickshell.execDetached(["hyprctl", "eval", root.removeCode])
}

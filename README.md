# Instant Search

Start typing on an empty workspace and the Omarchy menu opens with what you typed already in its search line, like the instant search of a desktop launcher. Press `f`, `i` and the menu is open on "Files" and "Firefox"; press Enter to run the top match.

![Instant Search](preview.png)

- **Only on an empty desktop.** When a window is focused, or the scratchpad or Quake console is showing, every key goes to your app as usual.
- **As fast as Super+Space.** The menu opens through the same built-in shortcut Super+Space uses, and nothing runs while you type in apps: the empty-desktop check happens inside Hyprland.
- **Type as fast as you like.** From the first letter until the search text is in, Hyprland holds every key instead of letting it reach the half-open menu, then hands the whole word over at once. Capitals, digits, space, `-` and `.` are kept, Backspace works, Enter runs the top match once the text is in, and Escape closes the menu.
- **Letters start it.** A letter, or Shift and a letter, opens the menu. Shortcuts with Super, Ctrl or Alt are untouched.
- **No config files are touched.** The binds are loaded into the running Hyprland and are gone the moment the plugin is disabled.

## Requirements

- Omarchy with Hyprland configured in Lua (tested on Omarchy 4.6.1 with Hyprland 0.57.2)
- `socat`, which Omarchy already uses for `omarchy-shell`

## Install

```bash
omarchy plugin add https://github.com/ahmedhass349/omarchy-instant-search
omarchy plugin enable io.github.ahmedhass349.instant-search
```

Then go to an empty workspace and type.

## Remove

```bash
omarchy plugin disable io.github.ahmedhass349.instant-search
omarchy plugin remove io.github.ahmedhass349.instant-search
```

Disabling takes the letter binds out of Hyprland straight away; nothing is left behind.

## How it works

- `Service.qml` is a headless shell service. When the plugin starts, and again after every Hyprland config reload (which drops anything not in the config files), it loads `hypr/instant-search.lua` into Hyprland with `hyprctl eval`. When the plugin is disabled, it removes what it loaded.
- `hypr/instant-search.lua` binds `a` to `z` without modifiers as non-consuming binds, so a focused window still receives each key. A bind acts only when the workspace has no windows and no layer (such as the menu itself) holds the keyboard. Then it opens the menu with the `omarchy:menu.root` global shortcut and writes the letters typed so far to `$XDG_RUNTIME_DIR/instant-search-buffer`.
- From that first letter, Hyprland switches to the `instant-search` submap, which holds every key back from the menu: letters, digits, space and punctuation are added to the text, Backspace takes one off, Enter is remembered, Escape closes the menu, and anything else is swallowed. Without it, keys typed while the menu was opening reached it before its search text did, and were overwritten.
- Once the menu's layer maps, `bin/instant-search-fill` puts the text in the menu's search line through the Omarchy shell's socket, falling back to `omarchy-shell` if the socket does not answer, and tells Hyprland which version of the text the shell has. Anything typed in the meantime is sent too; then the submap ends and keys go straight to the menu. Filling it any earlier would compete with the shell building the menu and slow it down.
- The keyboard is held for about half a second on each search; a Super shortcut pressed in that moment is ignored. A two-second limit ends the submap whatever happens, so the keyboard can never be left stuck in it.

## Trying it from a script

Hyprland ignores virtual keyboards such as `wtype` for keybindings, so simulate a key press with:

```bash
hyprctl eval 'instant_search.type("f")'
```

## Tests

The key handling is tested outside Hyprland, against a fake compositor that reproduces how Hyprland runs a bind again on key release:

```bash
lua tests/instant-search.test.lua
```

## License

MIT

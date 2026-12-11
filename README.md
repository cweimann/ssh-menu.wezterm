# ssh-menu.wezterm

A PuTTY-style pop-up menu for [WezTerm](https://wezterm.org). Press **Alt+Space**, then one key:

- pick a host from your `~/.ssh/config` (fuzzy search) and open it in a new window or tab
- **duplicate** the current session, including a running `ssh` session, in a new window or tab
- jump to the command palette or the launcher

It uses WezTerm's own `wezterm.enumerate_ssh_hosts()`, so the list is whatever your ssh config (and its `Include`s) defines. Wildcard `Host` patterns are skipped.

> **Tested on Windows** (Windows 11, WezTerm with Windows OpenSSH), where it was built. The Linux/macOS defaults (`ssh` on PATH) are untested.

## Install

In your `wezterm.lua`:

```lua
local wezterm = require 'wezterm'
local config = wezterm.config_builder()

local ssh_menu = wezterm.plugin.require 'https://github.com/cweimann/ssh-menu.wezterm'
ssh_menu.apply_to_config(config)

return config
```

With options:

```lua
ssh_menu.apply_to_config(config, {
  key = 'Space',
  mods = 'ALT',
  ssh_exe = 'C:/Program Files/OpenSSH/ssh.exe',
  ssh_args = { '-A' },
  keys = { launcher = false },
  host_filter = function(name, host)
    return not name:match('^old%-')
  end,
})
```

## Keys

Press the leader (default **Alt+Space**), then:

| Key | Action |
| --- | --- |
| `v` | Pick an SSH host, open in a **new window** |
| `V` | Pick an SSH host, open in a **new tab** |
| `d` | Duplicate the current session in a new window |
| `D` | Duplicate the current session in a new tab |
| `p` | Command palette |
| `l` | Launcher (shows your `launch_menu`) |
| `Esc` | Cancel |

Letter case matters (`v` and `V` are different keys). You can also move with the arrow keys and press Enter.

### How duplicate works

- If the pane was opened by this menu, the exact ssh command line is remembered and reused.
- Otherwise the plugin looks for an `ssh` process in the pane's process tree and re-runs its command line.
- With `ProxyJump` / `-J`, ssh spawns an `ssh -W host:port jump` helper. The plugin climbs to the outermost `ssh` parent so you get the real session, not the helper.
- If the pane isn't running ssh, you get a plain new shell in a new window or tab.

## Options

All optional. Pass them as the second argument to `apply_to_config`.

| Option | Default | Description |
| --- | --- | --- |
| `key` | `'Space'` | Key that opens the menu |
| `mods` | `'ALT'` | Modifiers for `key` |
| `ssh_exe` | auto | Path to the ssh client. Windows: first existing of `C:/Program Files/OpenSSH/ssh.exe`, `C:/Windows/System32/OpenSSH/ssh.exe`, else `ssh.exe`. Other OSes: `ssh` |
| `ssh_args` | `{}` | Extra args placed before the host, e.g. `{ '-A' }` |
| `keys` | see below | Single-character key for each menu entry; `false` removes the entry |
| `title` | `'Alt+Space'` | Menu title |
| `description` | `'v/d = new window, V/D = new tab. ...'` | Menu description line. Update it if you change `keys` |
| `host_filter` | `nil` | `function(name, host) -> boolean`; return `false` to hide a host |
| `set_tab_title` | `true` | Title tabs `ssh <host>` for sessions opened from the host list |

`keys` defaults:

```lua
keys = {
  hosts_window = 'v',
  hosts_tab = 'V',
  duplicate_window = 'd',
  duplicate_tab = 'D',
  palette = 'p',
  launcher = 'l',
}
```

`keys` is merged with the defaults, so you only need to list what you change.

## Notes

- Your ssh client must read the same config WezTerm enumerates hosts from (`~/.ssh/config`). On Windows, point `ssh_exe` at the OpenSSH build you actually use if you rely on a specific agent setup.
- Sessions are opened with plain `ssh <host>` (plus `ssh_args`) in a normal pane, not with WezTerm's built-in SSH domains.
- This plugin only adds one key binding to `config.keys`. It doesn't touch your tab bar, status line, or other settings.

## License

MIT

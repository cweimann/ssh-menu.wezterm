local wezterm = require 'wezterm'
local act = wezterm.action

local M = {}

local DEFAULTS = {
  -- Key that opens the menu.
  key = 'Space',
  mods = 'ALT',

  -- Path to the ssh client used to open hosts. nil = auto-detect.
  --   Windows: first existing of C:/Program Files/OpenSSH/ssh.exe,
  --            C:/Windows/System32/OpenSSH/ssh.exe, else 'ssh.exe'
  --   others:  'ssh' (looked up on PATH)
  ssh_exe = nil,

  -- Extra arguments placed between the ssh executable and the host name,
  -- e.g. { '-A' } or { '-o', 'ServerAliveInterval=30' }.
  ssh_args = {},

  -- Keys pressed inside the menu. Use a single character; case matters.
  -- Set an entry to false to remove it from the menu.
  keys = {
    hosts_window = 'v', -- pick an SSH host, open in a new window
    hosts_tab = 'V', -- pick an SSH host, open in a new tab
    duplicate_window = 'd', -- duplicate the current session in a new window
    duplicate_tab = 'D', -- duplicate the current session in a new tab
    palette = 'p', -- command palette
    w = 'w', -- prompt for an arbitrary ssh destination, open in a new tab
    W = 'W', -- same, then also save a Host block to save_file
    launcher = 'l', -- launcher (uses your launch_menu)
  },

  -- Overlay title and description.
  title = 'Alt+Space',
  description = 'v/d = new window, V/D = new tab. Press a letter or Enter. Esc = cancel',

  -- Optional function(name, host) -> boolean to hide entries from the host
  -- list. name is the Host alias, host is the table from
  -- wezterm.enumerate_ssh_hosts() (hostname, user, ...).
  host_filter = nil,

  -- Name tabs "ssh <host>" for sessions opened from the host list.
  set_tab_title = true,

  -- File that the W entry adds Host blocks to. nil = ~/.ssh/config. The block
  -- goes before the first top-level "Host *" or "Match all" line, else at the end.
  save_file = nil,
}

local function merge(defaults, opts)
  local out = {}
  for k, v in pairs(defaults) do
    out[k] = v
  end
  for k, v in pairs(opts or {}) do
    if k == 'keys' and type(v) == 'table' then
      local keys = {}
      for kk, vv in pairs(defaults.keys) do
        keys[kk] = vv
      end
      for kk, vv in pairs(v) do
        keys[kk] = vv
      end
      out.keys = keys
    else
      out[k] = v
    end
  end
  return out
end

local function first_existing(paths)
  for _, p in ipairs(paths) do
    local f = io.open(p, 'rb')
    if f then
      f:close()
      return p
    end
  end
  return nil
end

local function default_ssh_exe()
  if wezterm.target_triple:find('windows', 1, true) then
    return first_existing {
      'C:/Program Files/OpenSSH/ssh.exe',
      'C:/Windows/System32/OpenSSH/ssh.exe',
    } or 'ssh.exe'
  end
  return 'ssh'
end

local function basename(path)
  return (tostring(path or ''):gsub('^.*[/\\]', '')):lower()
end

local function is_ssh_name(path)
  local b = basename(path)
  return b == 'ssh.exe' or b == 'ssh'
end

local function is_ssh_info(info)
  return info ~= nil
    and (
      is_ssh_name(info.executable)
      or is_ssh_name(info.name)
      or (info.argv ~= nil and is_ssh_name(info.argv[1]))
    )
end

local function is_wildcard(name)
  return name:find('[%*%?!]') ~= nil
end

-- Look for an ssh process in a process tree (children included).
local function find_ssh(info)
  if not info then
    return nil
  end
  if is_ssh_info(info) then
    return info
  end
  for _, child in pairs(info.children or {}) do
    local found = find_ssh(child)
    if found then
      return found
    end
  end
  return nil
end

-- With ProxyJump/-J the foreground process can be the "ssh -W host:port jump"
-- helper, not the real session. Climb to the outermost ssh ancestor.
local function outermost_ssh(ssh)
  local cur = ssh
  for _ = 1, 6 do
    if not (cur and cur.ppid) then
      break
    end
    local ok, parent = pcall(wezterm.procinfo.get_info_for_pid, cur.ppid)
    if ok and is_ssh_info(parent) then
      cur = parent
    else
      break
    end
  end
  return cur
end

-- wezterm.GLOBAL only accepts string keys, so pane ids are stored as strings
-- and argv is JSON-encoded (it is a list, so its keys are numbers).
local function pane_store()
  if not wezterm.GLOBAL.ssh_menu_panes then
    wezterm.GLOBAL.ssh_menu_panes = {}
  end
  return wezterm.GLOBAL.ssh_menu_panes
end

local function remember_ssh(pane_id, argv)
  pane_store()[tostring(pane_id)] = wezterm.json_encode(argv)
end

local function recalled_ssh(pane_id)
  local encoded = pane_store()[tostring(pane_id)]
  if not encoded or encoded == '' then
    return nil
  end
  local ok, argv = pcall(wezterm.json_parse, encoded)
  if ok and type(argv) == 'table' and argv[1] then
    return argv
  end
  return nil
end

-- Split a typed ssh command line on whitespace. Double or single quotes group
-- words (the quotes are removed). Backslashes are kept as-is so Windows paths
-- such as -i C:\Users\cweim\.ssh\id_ed25519 survive.
local function split_args(line)
  local args, cur, quote, started = {}, {}, nil, false
  for i = 1, #line do
    local c = line:sub(i, i)
    if quote then
      if c == quote then
        quote = nil
      else
        table.insert(cur, c)
      end
    elseif c == '"' or c == "'" then
      quote = c
      started = true
    elseif c:match('%s') then
      if started then
        table.insert(args, table.concat(cur))
        cur, started = {}, false
      end
    else
      table.insert(cur, c)
      started = true
    end
  end
  if started then
    table.insert(args, table.concat(cur))
  end
  return args
end

-- Options that take a separate argument (ssh(1)).
local OPTS_WITH_ARG = {}
for c in ('BbcDEeFIiJLlmOoPpQRSWw'):gmatch('.') do
  OPTS_WITH_ARG[c] = true
end

-- Parse typed ssh arguments. Options (and their arguments) before the
-- destination are skipped, except -p, -i, -J and -l which are recorded.
-- ssh://[user@]host[:port] is understood. Returns nil if there is no
-- destination, else a table:
--   index    position of the destination in args
--   display  [user@]host for titles (ssh:// URIs reduced, brackets kept)
--   host, user, port, identity, jump   (strings or nil)
local function parse_ssh(args)
  local i = 1
  local info = {}
  while i <= #args do
    local a = args[i]
    if a == '--' then
      i = i + 1
      break
    elseif a:sub(1, 1) == '-' and #a > 1 then
      -- Walk clustered flags, e.g. -4p or -p2222; a flag that takes an
      -- argument consumes the rest of the token or the next token.
      for j = 2, #a do
        local c = a:sub(j, j)
        if OPTS_WITH_ARG[c] then
          local val = a:sub(j + 1)
          if val == '' then
            i = i + 1
            val = args[i]
          end
          if val then
            if c == 'p' then
              info.opt_port = val
            elseif c == 'i' then
              info.identity = val
            elseif c == 'J' then
              info.jump = val
            elseif c == 'l' then
              info.opt_user = val
            end
          end
          break
        end
      end
    else
      break
    end
    i = i + 1
  end

  local dest = args[i]
  if not dest then
    return nil
  end
  info.index = i

  local user, host, port
  local uri = dest:match('^[sS][sS][hH]://(.+)$')
  if uri then
    uri = uri:gsub('[/?#].*$', '')
    local u, hp = uri:match('^(.*)@(.*)$')
    if u then
      user, uri = u, hp
    end
    local v6, rest = uri:match('^%[(.-)%](.*)$')
    if v6 then
      host = v6
      port = rest:match('^:(%d+)$')
      info.display = (user and user ~= '' and (user .. '@') or '') .. '[' .. v6 .. ']'
    else
      host, port = uri:match('^([^:]*):?(%d*)$')
      if not host then
        host, port = uri, nil
      end
      if port == '' then
        port = nil
      end
      info.display = (user and user ~= '' and (user .. '@') or '') .. host
    end
  else
    local u, h = dest:match('^(.*)@(.+)$')
    if u then
      user, host = u, h
    else
      host = dest
    end
    info.display = dest
  end

  info.host = host
  info.user = (user and user ~= '') and user or info.opt_user
  info.port = port or info.opt_port
  return info
end

-- Destination display name and its index in args (nil if there is none).
local function destination_of(args)
  local info = parse_ssh(args)
  if not info then
    return nil
  end
  return info.display, info.index
end

-- ssh takes its options before the destination; anything after the destination
-- is a remote command. So options typed after the destination
-- ("user@host -p 2222") are moved in front of it. Moving stops at the first
-- word after the destination that is not an option, so
-- "user@host ls -l" is left alone.
local function reorder_args(args)
  local _, idx = destination_of(args)
  if not idx then
    return args
  end
  local moved, rest, i = {}, {}, idx + 1
  while i <= #args do
    local a = args[i]
    if a:sub(1, 1) ~= '-' or #a < 2 or a == '--' then
      break
    end
    table.insert(moved, a)
    local takes_next = false
    for j = 2, #a do
      local c = a:sub(j, j)
      if OPTS_WITH_ARG[c] then
        takes_next = (j == #a)
        break
      end
    end
    if takes_next and args[i + 1] then
      table.insert(moved, args[i + 1])
      i = i + 1
    end
    i = i + 1
  end
  if #moved == 0 then
    return args
  end
  for k = i, #args do
    table.insert(rest, args[k])
  end
  local out = {}
  for k = 1, idx - 1 do
    table.insert(out, args[k])
  end
  for _, a in ipairs(moved) do
    table.insert(out, a)
  end
  table.insert(out, args[idx])
  for _, a in ipairs(rest) do
    table.insert(out, a)
  end
  return out
end

-- ---------------------------------------------------------------------
-- Saving a destination to an ssh config file (Alt+Space W)
-- ---------------------------------------------------------------------

local function ssh_dir()
  return (wezterm.home_dir:gsub('\\', '/')) .. '/.ssh'
end

local function expand_path(p)
  if p == '~' or p:match('^~[/\\]') then
    return (wezterm.home_dir:gsub('\\', '/')) .. p:sub(2)
  end
  return p
end

local function read_file(path)
  local f = io.open(path, 'rb')
  if not f then
    return nil
  end
  local s = f:read('a')
  f:close()
  return s
end

-- Whitespace-separated words of an ssh_config argument; drops a trailing
-- comment and surrounding double quotes.
local function words(s)
  s = s:gsub('%s+#.*$', '')
  local t = {}
  for w in s:gmatch('%S+') do
    table.insert(t, (w:gsub('^"(.*)"$', '%1')))
  end
  return t
end

local function host_line_args(line)
  return line:match('^%s*[Hh][Oo][Ss][Tt][%s=]+(.-)%s*$')
end

local function match_line_args(line)
  return line:match('^%s*[Mm][Aa][Tt][Cc][Hh][%s=]+(.-)%s*$')
end

local function include_line_args(line)
  return line:match('^%s*[Ii][Nn][Cc][Ll][Uu][Dd][Ee][%s=]+(.-)%s*$')
end

-- True if a Host line in path, or in a file it Includes, names alias.
-- Comparison is case-sensitive. Relative Includes resolve against ~/.ssh.
local function alias_defined(path, alias, seen, depth)
  seen = seen or {}
  depth = depth or 0
  if seen[path] or depth > 8 then
    return false
  end
  seen[path] = true
  local content = read_file(path)
  if not content then
    return false
  end
  for raw in (content .. '\n'):gmatch('([^\n]*)\n') do
    local line = raw:gsub('\r$', '')
    local hosts = host_line_args(line)
    if hosts then
      for _, tok in ipairs(words(hosts)) do
        if tok == alias then
          return true
        end
      end
    end
    local inc = include_line_args(line)
    if inc then
      for _, pat in ipairs(words(inc)) do
        pat = expand_path(pat)
        if not (pat:match('^/') or pat:match('^%a:[/\\]')) then
          pat = ssh_dir() .. '/' .. pat
        end
        local ok, files = pcall(wezterm.glob, pat)
        if ok and type(files) == 'table' then
          for _, f in ipairs(files) do
            if alias_defined((f:gsub('\\', '/')), alias, seen, depth + 1) then
              return true
            end
          end
        end
      end
    end
  end
  return false
end

local function valid_alias(a)
  return a ~= '' and not a:find('[%s*?!,#"\'=]') and a:sub(1, 1) ~= '-'
end

local function cfg_value(v)
  v = v:gsub('\\', '/')
  if v:find('%s') then
    return '"' .. v .. '"'
  end
  return v
end

-- Lines of a Host block built from parse_ssh() output. Only the host, user,
-- port, -i and -J are kept.
local function host_block(alias, info)
  local lines = { 'Host ' .. alias, '  HostName ' .. info.host }
  if info.user and info.user ~= '' then
    table.insert(lines, '  User ' .. info.user)
  end
  if info.port and info.port:match('^%d+$') then
    table.insert(lines, '  Port ' .. info.port)
  end
  if info.identity and info.identity ~= '' then
    table.insert(lines, '  IdentityFile ' .. cfg_value(info.identity))
  end
  if info.jump and info.jump ~= '' then
    table.insert(lines, '  ProxyJump ' .. info.jump)
  end
  return lines
end

-- Put block_lines into content before the first top-level "Host *" or
-- "Match all" (ssh uses the first value it finds, so a Host * above would
-- override the new block). Comment lines directly above that line stay with
-- it. With no such line the block is appended. Line endings follow the
-- file (CRLF if it has any, else LF) and a blank line separates blocks.
-- Nothing else in content changes.
local function insert_block(content, block_lines)
  local eol = content:find('\r\n', 1, true) and '\r\n' or '\n'
  local block = table.concat(block_lines, eol) .. eol

  local lines, pos = {}, 1
  while pos <= #content do
    local nl = content:find('\n', pos, true)
    local text = content:sub(pos, (nl or (#content + 1)) - 1):gsub('\r$', '')
    table.insert(lines, { start = pos, text = text })
    pos = (nl or #content) + 1
  end

  local target
  for idx, l in ipairs(lines) do
    local is_catch_all = false
    local h = host_line_args(l.text)
    if h then
      local w = words(h)
      is_catch_all = (#w == 1 and w[1] == '*')
    else
      local m = match_line_args(l.text)
      if m then
        local w = words(m)
        is_catch_all = (#w == 1 and w[1]:lower() == 'all')
      end
    end
    if is_catch_all then
      target = idx
      break
    end
  end

  if target then
    while target > 1 and lines[target - 1].text:match('^%s*#') do
      target = target - 1
    end
    local off = lines[target].start
    local prefix = ''
    if target > 1 and lines[target - 1].text:match('%S') then
      prefix = eol
    end
    return content:sub(1, off - 1) .. prefix .. block .. eol .. content:sub(off)
  end

  local out = content
  if #out > 0 and out:sub(-1) ~= '\n' then
    out = out .. eol
  end
  if #lines > 0 and lines[#lines].text:match('%S') then
    out = out .. eol
  end
  return out .. block
end

-- Write content to a temp file next to path, then rename it into place. The
-- directory is never created. Windows rename() fails when the target exists,
-- so then the old file is moved aside first and put back if the swap fails.
local function write_atomic(path, content)
  local stamp = tostring(os.time())
  local tmp = path .. '.tmp-' .. stamp
  local f, err = io.open(tmp, 'wb')
  if not f then
    return false, 'cannot write ' .. tmp .. ' (' .. tostring(err) .. ')'
  end
  local ok, werr = f:write(content)
  f:close()
  if not ok then
    os.remove(tmp)
    return false, 'write failed (' .. tostring(werr) .. ')'
  end
  if os.rename(tmp, path) then
    return true
  end
  local old = path .. '.old-' .. stamp
  local moved, merr = os.rename(path, old)
  if not moved then
    os.remove(tmp)
    return false, 'cannot replace ' .. path .. ' (' .. tostring(merr) .. ')'
  end
  local swapped, serr = os.rename(tmp, path)
  if not swapped then
    os.rename(old, path)
    os.remove(tmp)
    return false, 'cannot replace ' .. path .. ' (' .. tostring(serr) .. ')'
  end
  os.remove(old)
  return true
end

-- Save a Host block for alias. Returns status, message with status one of
-- 'saved', 'exists' (alias already defined) or 'error'.
local function save_host(path, alias, info)
  if not (info and info.host and info.host ~= '') then
    return 'error', 'no hostname to save'
  end
  if not valid_alias(alias) then
    return 'error', 'invalid alias "' .. alias .. '" (no spaces or *?!,#"\'=, no leading -)'
  end
  if alias_defined(path, alias) then
    return 'exists', 'alias "' .. alias .. '" is already defined in ' .. path .. ' (or its Includes)'
  end
  local content = read_file(path) or ''
  local ok, err = write_atomic(path, insert_block(content, host_block(alias, info)))
  if not ok then
    return 'error', err
  end
  return 'saved', 'saved "' .. alias .. '" to ' .. path
end

--- Add the menu to a WezTerm config.
---@param config table the config table (e.g. from wezterm.config_builder())
---@param opts? table see the README for options
function M.apply_to_config(config, opts)
  local o = merge(DEFAULTS, opts)
  local ssh_exe = o.ssh_exe or default_ssh_exe()

  -- Open argv in a new window or tab and remember it so duplicate works
  -- later, even from a window that was itself opened by this menu.
  local function spawn_ssh(window, argv, new_window, title_host)
    -- Copy to a plain array so no extra fields reach spawn or the pane store.
    local args = {}
    for i, a in ipairs(argv) do
      args[i] = a
    end
    local tab, new_pane
    if new_window then
      tab, new_pane = wezterm.mux.spawn_window { args = args }
    else
      tab, new_pane = window:mux_window():spawn_tab { args = args }
    end
    if new_pane then
      remember_ssh(new_pane:pane_id(), args)
    end
    if o.set_tab_title and tab and args[2] then
      local host = title_host or args[#args]
      pcall(function()
        tab:set_title('ssh ' .. host)
      end)
    end
  end

  local function spawn_shell(window, pane, new_window)
    if new_window then
      wezterm.mux.spawn_window {}
    else
      window:perform_action(act.SpawnTab 'CurrentPaneDomain', pane)
    end
  end

  local function ssh_host_choices()
    local hosts = wezterm.enumerate_ssh_hosts()
    local names = {}
    for name, h in pairs(hosts) do
      if not is_wildcard(name) and not (o.host_filter and not o.host_filter(name, h)) then
        table.insert(names, name)
      end
    end
    table.sort(names, function(a, b)
      return a:lower() < b:lower()
    end)

    local choices = {}
    for _, name in ipairs(names) do
      local h = hosts[name] or {}
      local label = name
      local target = h.hostname
      local user = h.user
      if target and target:lower() ~= name:lower() then
        label = name .. '   ->  ' .. (user and (user .. '@') or '') .. target
      elseif user then
        label = name .. '   (' .. user .. ')'
      end
      table.insert(choices, { id = name, label = label })
    end
    return choices
  end

  local function show_ssh_hosts(window, pane, new_window)
    local dest = new_window and 'new window' or 'new tab'
    local hint = new_window and o.keys.hosts_window or o.keys.hosts_tab
    window:perform_action(
      act.InputSelector {
        title = 'SSH hosts' .. (hint and (' (' .. o.title .. ' ' .. hint .. ')') or ''),
        choices = ssh_host_choices(),
        fuzzy = true,
        fuzzy_description = 'Type to filter, Enter = open in ' .. dest .. ', Esc = cancel: ',
        action = wezterm.action_callback(function(win, _, id, label)
          local host = id or label
          if host then
            local argv = { ssh_exe }
            for _, a in ipairs(o.ssh_args or {}) do
              table.insert(argv, a)
            end
            table.insert(argv, host)
            spawn_ssh(win, argv, new_window)
          end
        end),
      },
      pane
    )
  end

  local function duplicate_session(window, pane, new_window)
    local argv = recalled_ssh(pane:pane_id())

    if not argv then
      local ok, info = pcall(function()
        return pane:get_foreground_process_info()
      end)
      local found = ok and find_ssh(info) or nil
      local ssh = found and outermost_ssh(found) or nil
      if ssh then
        argv = {}
        for _, a in ipairs(ssh.argv or {}) do
          table.insert(argv, a)
        end
        if #argv == 0 and ssh.executable and ssh.executable ~= '' then
          argv = { ssh.executable }
        end
        if #argv < 2 then
          argv = nil -- bare "ssh" with no host: nothing to duplicate
        end
      end
    end

    if argv then
      spawn_ssh(window, argv, new_window)
    else
      spawn_shell(window, pane, new_window)
    end
  end

  local save_path = expand_path(o.save_file or '~/.ssh/config')

  local function notify(win, msg)
    wezterm.log_info('ssh-menu: ' .. msg)
    pcall(function()
      win:toast_notification('ssh-menu', msg, nil, 6000)
    end)
  end

  -- Ask for the alias to save under. done(alias) gets the alias, or nil when
  -- cancelled (connect anyway, don't save). initial_value is nightly-only, so
  -- fall back to a plain prompt; the default is in the description and an
  -- empty answer means the default either way.
  local function prompt_alias(win, pane, default, dest, done)
    local description = 'Save ' .. dest .. ' to ' .. save_path .. ' as Host (Enter = ' .. default
      .. ', Esc = connect without saving): '
    local callback = wezterm.action_callback(function(_, _, line)
      if line == nil then
        done(nil)
        return
      end
      line = line:gsub('^%s+', ''):gsub('%s+$', '')
      done(line == '' and default or line)
    end)
    local ok, action = pcall(act.PromptInputLine, {
      description = description,
      initial_value = default,
      action = callback,
    })
    if not ok then
      action = act.PromptInputLine { description = description, action = callback }
    end
    win:perform_action(action, pane)
  end

  -- Alt+Space w / W: type any destination (user@host, ssh://..., plus extra
  -- ssh options) and open it in a new tab. With save, also ask for an alias
  -- and add a Host block to save_file.
  local function prompt_destination(window, pane, save)
    window:perform_action(
      act.PromptInputLine {
        description = 'ssh to [user@]host, ssh://[user@]host[:port], optional ssh options (Esc = cancel): ',
        action = wezterm.action_callback(function(win, p, line)
          if not line then
            return -- cancelled
          end
          local typed = split_args(line)
          -- Tolerate a leading "ssh" so a pasted command line works.
          if typed[1] and is_ssh_name(typed[1]) then
            table.remove(typed, 1)
          end
          typed = reorder_args(typed)
          local info = parse_ssh(typed)
          if not info then
            return
          end
          local function connect()
            local argv = { ssh_exe }
            for _, a in ipairs(o.ssh_args or {}) do
              table.insert(argv, a)
            end
            for _, a in ipairs(typed) do
              table.insert(argv, a)
            end
            spawn_ssh(win, argv, false, info.display)
          end
          if not save then
            connect()
            return
          end
          prompt_alias(win, p, info.host, info.display, function(alias)
            connect()
            if not alias then
              return
            end
            local known_ok, known = pcall(wezterm.enumerate_ssh_hosts)
            if known_ok and type(known) == 'table' and known[alias] then
              notify(win, 'not saved: "' .. alias .. '" is already an ssh host')
              return
            end
            local status, msg = save_host(save_path, alias, info)
            notify(win, (status == 'saved' and '' or 'not saved: ') .. msg)
          end)
        end),
      },
      pane
    )
  end

  -- Menu entries in display order. id = option name in o.keys.
  local entries = {
    { id = 'hosts_window', text = 'Saved sessions (SSH hosts), new window',
      run = function(w, p) show_ssh_hosts(w, p, true) end },
    { id = 'hosts_tab', text = 'Saved sessions (SSH hosts), new tab',
      run = function(w, p) show_ssh_hosts(w, p, false) end },
    { id = 'w', text = 'ssh to user@host... (new tab)',
      run = function(w, p) prompt_destination(w, p, false) end },
    { id = 'W', text = 'ssh to user@host... and save to ssh config (new tab)',
      run = function(w, p) prompt_destination(w, p, true) end },
    { id = 'duplicate_window', text = 'Duplicate session, new window',
      run = function(w, p) duplicate_session(w, p, true) end },
    { id = 'duplicate_tab', text = 'Duplicate session, new tab',
      run = function(w, p) duplicate_session(w, p, false) end },
    { id = 'palette', text = 'Command palette',
      run = function(w, p) w:perform_action(act.ActivateCommandPalette, p) end },
    { id = 'launcher', text = 'Launcher',
      run = function(w, p) w:perform_action(act.ShowLauncherArgs { flags = 'LAUNCH_MENU_ITEMS' }, p) end },
  }

  local choices, alphabet, by_key = {}, '', {}
  for _, e in ipairs(entries) do
    local k = o.keys[e.id]
    if type(k) == 'string' and #k == 1 and not by_key[k] then
      by_key[k] = e
      alphabet = alphabet .. k
      table.insert(choices, { id = k, label = k .. '  ' .. e.text })
    end
  end

  local function show_menu(window, pane)
    window:perform_action(
      act.InputSelector {
        title = o.title,
        description = o.description,
        fuzzy = false,
        -- Case is significant: InputSelector preserves alphabet case, and
        -- WezTerm reports Shift+V as Char('V') with modifiers NONE.
        alphabet = alphabet,
        choices = choices,
        action = wezterm.action_callback(function(win, p, id, _)
          local e = id and by_key[id]
          if e then
            e.run(win, p)
          end
        end),
      },
      pane
    )
  end

  config.keys = config.keys or {}
  table.insert(config.keys, {
    key = o.key,
    mods = o.mods,
    action = wezterm.action_callback(show_menu),
  })
end

-- Pure helpers, exposed for tests.
M._internal = {
  split_args = split_args,
  reorder_args = reorder_args,
  parse_ssh = parse_ssh,
  host_block = host_block,
  insert_block = insert_block,
  alias_defined = alias_defined,
  save_host = save_host,
}

return M

-- https://www.superlogical.com/rex/docs/customize/config.md

local TERMINAL = "com.superlogical.terminal.shell"

-- pick は選ばれた項目の id だけを返すので、セッション ID と自前の項目が混ざらないよう
-- 名前空間を分ける。リモートの項目は `<prefix><ssh ホスト>:<値>` で、ssh のホスト名に
-- コロンは入らないので最初のコロンで切れる。
local LOCAL_REPO = "ws:repo:"
local REMOTE_SESSION = "ws:rsession:"
local REMOTE_REPO = "ws:rrepo:"
local HOST = "ws:host:"

-- 設定アクションはサーバーのプロセス環境で動き、aqua の PATH も AQUA_GLOBAL_CONFIG も
-- 持っていない。ghq の在処をここで二重管理しないよう、環境変数の定義元である env.sh を
-- 読ませる (副作用を持たない POSIX sh として書かれている)。rex 自身も PATH にいないので、
-- サーバーを動かしているアプリバンドルの中から拾う。
local PRELUDE = [[
. "$HOME/.config/shell/env.sh" 2>/dev/null
rex=$(command -v rex 2>/dev/null)
if [ -z "$rex" ]; then
  rex=$(ls -d "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/"*"/Contents/MacOS/rex" 2>/dev/null | head -1)
fi
]]

-- リモートは ssh 1 往復でまとめて聞く。ラベルの突き合わせに使う whoami も同じ往復で
-- 持ち帰る。cwd は 1 セッションあたり rex を 2 回叩くが、向こうのローカル実行なので
-- 往復は増えない。
local PROBE = PRELUDE .. [[
printf '@@home\n%s\n' "$HOME"
printf '@@whoami\n'
[ -n "$rex" ] && "$rex" whoami --json
printf '@@sessions\n'
[ -n "$rex" ] && "$rex" ls --json
printf '@@cwds\n'
if [ -n "$rex" ] && command -v jq >/dev/null 2>&1; then
  "$rex" ls --json | jq -r '.sessions[].session_id' | while read -r sid; do
    bid=$("$rex" block ls -s "$sid" --json | jq -r '.blocks[0].block_id // empty')
    [ -n "$bid" ] || continue
    cwd=$("$rex" block call -b "$bid" process 2>/dev/null |
      jq -r '.foreground.cwd // .ancestors[0].cwd // empty')
    [ -n "$cwd" ] && printf '%s\t%s\n' "$sid" "$cwd"
  done
fi
printf '@@root\n'
ghq root 2>/dev/null
printf '@@repos\n'
ghq list 2>/dev/null
exit 0
]]

local function tilde(path, home)
  home = home or os.getenv("HOME") or ""
  if home ~= "" and path:sub(1, #home) == home then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

local function quote(s)
  local escaped = tostring(s):gsub("'", "'\\''")
  return "'" .. escaped .. "'"
end

local function sh(script, timeout)
  return rex.exec({ "/bin/sh", "-c", script }, { timeout = timeout or 15 })
end

-- ssh の -o ConnectTimeout は TCP 接続までしか効かず名前解決は対象外で、tailscale が
-- 落ちていると getaddrinfo が粘る。exec 側の timeout で外から打ち切る。
local function ssh_argv(host, script)
  return { "ssh", "-o", "ConnectTimeout=2", "-o", "BatchMode=yes", host, script }
end

local function sections(text)
  local out, name = {}, "_"
  out[name] = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    local header = line:match("^@@(%w+)$")
    if header then
      name = header
      out[name] = {}
    else
      table.insert(out[name], line)
    end
  end
  return out
end

local function section(parsed, name)
  return table.concat(parsed[name] or {}, "\n")
end

local function app_client_id()
  local apps = {}
  for _, c in ipairs(rex.call("client.list", {}).clients or {}) do
    if c.info and c.info.kind == "app" then
      apps[#apps + 1] = c
    end
  end
  if #apps == 1 then
    return apps[1].client_id
  end
  if #apps == 0 then
    error("ws: Rex app が接続されていないのでセッションを切り替えられません")
  end
  -- どの app に実行させるかは推測できない。手元の Mac とリモートの Mac の app が同じ
  -- サーバーに繋がっている状況では、取り違えると別のマシンの画面が動く。
  local labels = {}
  for i, c in ipairs(apps) do
    labels[i] = c.info.label or c.client_id
  end
  error(("ws: app が %d 台繋がっています。REX_CLIENT か -C で選んでください (%s)")
    :format(#apps, table.concat(labels, ", ")))
end

-- client action は action を動かしたクライアント自身が実行する。キー起動なら呼び出し元が
-- app なので Remote Control は要らない。クライアントを持たない接続 (`rex do ws` など) では
-- ctx.client_id が無いので、app を探して client.perform で頼むしかない。そちらは Remote
-- Control が必要。
local function perform(ctx, action, args)
  if ctx.client_id then
    rex.client.queue(action, args)
    return
  end
  rex.call("client.perform", { client_id = app_client_id(), action = action, args = args })
end

local function sessions()
  return rex.call("session.list", {}).sessions or {}
end

local function shell_window(cwd)
  return { { layout = rex.layout.block{ flavor = TERMINAL, options = { cwd = cwd } } } }
end

-- 端末が報告する cwd は shell integration 前提で空になりうるので、プロセスツリーの実際の
-- cwd を読む。取れなくても一覧は出したいので、失敗したら subtitle を諦めて続ける。
local function session_cwd(session_id)
  local ok, dir = pcall(function()
    for _, b in ipairs(rex.session.list_blocks{ session_id = session_id }.blocks or {}) do
      if b.flavor == TERMINAL then
        local p = rex.call("block.method", {
          session_id = session_id,
          block_id = b.block_id,
          method = "process",
        })
        local shell = (p.ancestors or {})[1]
        return (p.foreground and p.foreground.cwd) or (shell and shell.cwd)
      end
    end
  end)
  return ok and dir or nil
end

-- リポジトリ名をそのままセッションのラベルにするが、owner やホストをまたいで同名が並ぶと
-- セッションの同一性が壊れるので、重複するものだけ `owner/repo` に落とす。
local function repo_labels(paths)
  local seen = {}
  for _, path in ipairs(paths) do
    local base = path:match("([^/]+)$")
    seen[base] = (seen[base] or 0) + 1
  end
  local labels = {}
  for _, path in ipairs(paths) do
    local owner, base = path:match("([^/]+)/([^/]+)$")
    labels[path] = (seen[base] or 0) > 1 and (owner .. "/" .. base) or base
  end
  return labels
end

local function split_lines(text)
  local out = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    out[#out + 1] = line
  end
  return out
end

local function remote_host_names()
  local r = sh(PRELUDE .. 'printf %s "${HWS_REMOTE_HOSTS:-${TM_REMOTE_HOSTS:-}}"', 10)
  local out = {}
  if r and r.ok then
    for host in (r.stdout or ""):gmatch("[^,%s]+") do
      out[#out + 1] = host
    end
  end
  return out
end

local function start_probes(hosts)
  local running = {}
  for _, host in ipairs(hosts) do
    local handle, err = rex.exec.start(ssh_argv(host, PROBE), { timeout = 5 })
    if handle then
      running[#running + 1] = { host = host, handle = handle }
    else
      rex.log(("ws: %s を調べられません: %s"):format(host, tostring(err)))
    end
  end
  return running
end

-- ssh の宛先と rex ホストのラベルは別物 (ラベルは rex 内蔵 tailscale のデバイス名) で、
-- host_id も両側で指すものが違う。向こうが名乗る tailscale の名前で突き合わせる。
local function host_label_for(whoami)
  local ts = whoami.tailscale or {}
  local url = ts.https and ts.https.url
  for _, h in ipairs(rex.call("hosts.list", {}).hosts or {}) do
    if ts.dns_name and h.label == ts.dns_name then
      return h.label
    end
    for _, endpoint in ipairs(h.endpoints or {}) do
      if url and endpoint == url then
        return h.label
      end
    end
  end
end

local function collect_probe(probe)
  local r = probe.handle:wait()
  if not r or not r.ok then
    rex.log(("ws: %s を調べられません: %s")
      :format(probe.host, r and (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code))) or "no result"))
    return nil
  end
  local parsed = sections(r.stdout)
  local whoami = rex.json.decode(section(parsed, "whoami")) or {}
  local listed = rex.json.decode(section(parsed, "sessions")) or {}
  local cwds = {}
  for _, line in ipairs(parsed.cwds or {}) do
    local sid, cwd = line:match("^([^\t]+)\t(.+)$")
    if sid then
      cwds[sid] = cwd
    end
  end
  return {
    host = probe.host,
    label = host_label_for(whoami),
    home = section(parsed, "home"),
    sessions = listed.sessions or {},
    cwds = cwds,
    root = section(parsed, "root"),
    repos = split_lines(section(parsed, "repos")),
  }
end

local function focus_or_create(ctx, label, cwd)
  local id
  for _, s in ipairs(sessions()) do
    if s.label == label then
      id = s.session_id
      break
    end
  end
  if not id then
    id = rex.call("session.create", { label = label, initial_windows = shell_window(cwd) }).session_id
  end
  perform(ctx, "session.select", { session_id = id })
end

-- リモートのセッションは向こうのサーバーが持っているので、app をそのホストに繋いでから
-- 選ばせる。host_id がラベルに結びつかないホストは connect を省いて select だけ試す。
local function select_remote(ctx, host_label, session_id)
  if host_label then
    perform(ctx, "client.host.connect", { host = host_label })
  end
  perform(ctx, "session.select", { session_id = session_id })
end

local function create_remote_session(host, dir, label)
  local script = PRELUDE .. ('[ -n "$rex" ] || exit 127\nexec "$rex" new %s -c %s --json\n')
    :format(quote(label), quote(dir))
  local r = rex.exec(ssh_argv(host, script), { timeout = 30 })
  if not r or not r.ok then
    error(("ws: %s にセッションを作れません: %s"):format(host,
      r and (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code))) or "no result"))
  end
  local created = rex.json.decode(r.stdout or "") or {}
  if not created.session_id then
    error(("ws: %s が返した応答を読めません"):format(host))
  end
  return created.session_id
end

rex.action{
  name = "ws",
  title = "Switch Workspace",
  description = "Pick a session or a ghq repository, here or on a remote host",
  category = "Session",
  keywords = "workspace session ghq repository host switch remote",
  args = { name = "string?" },
  run = function(ctx, args)
    local name = args and args.name
    if name and name ~= "" then
      return focus_or_create(ctx, name, nil)
    end

    -- リモートは ssh の往復を待つので、ローカルを組み立てる前に走らせておく。
    local probes = start_probes(remote_host_names())

    local items, taken = {}, {}
    local remote_hosts, remote_dirs = {}, {}

    for _, s in ipairs(sessions()) do
      taken[s.label] = true
      local cwd = session_cwd(s.session_id)
      items[#items + 1] = {
        id = s.session_id,
        title = s.label,
        subtitle = cwd and tilde(cwd) or nil,
        detail = s.session_id == ctx.session_id and "current" or nil,
        icon = "terminal",
      }
    end

    local local_repos = {}
    local r = sh(PRELUDE .. 'printf "@@root\\n"; ghq root 2>/dev/null; printf "@@repos\\n"; ghq list 2>/dev/null')
    if r and r.ok then
      local parsed = sections(r.stdout)
      local root = section(parsed, "root")
      local paths = split_lines(section(parsed, "repos"))
      local labels = repo_labels(paths)
      for _, path in ipairs(paths) do
        if not taken[labels[path]] then
          local dir = root .. "/" .. path
          local_repos[LOCAL_REPO .. dir] = labels[path]
          items[#items + 1] = {
            id = LOCAL_REPO .. dir,
            title = (path:gsub("^github%.com/", "")),
            subtitle = tilde(dir),
            icon = "folder",
          }
        end
      end
    else
      -- リポジトリが出せなくてもセッションの切り替えはできるので、理由だけ残して続ける。
      rex.log("ws: ghq の一覧を取得できません: " ..
        (r and (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code))) or "no result"))
    end

    for _, probe in ipairs(probes) do
      local found = collect_probe(probe)
      if found then
        remote_hosts[found.host] = found.label
        for _, s in ipairs(found.sessions) do
          local cwd = found.cwds[s.session_id]
          items[#items + 1] = {
            id = REMOTE_SESSION .. found.host .. ":" .. s.session_id,
            title = s.label,
            subtitle = cwd and tilde(cwd, found.home) or nil,
            detail = found.host,
            icon = "terminal",
          }
        end
        local labels = repo_labels(found.repos)
        for _, path in ipairs(found.repos) do
          local dir = found.root .. "/" .. path
          local id = REMOTE_REPO .. found.host .. ":" .. dir
          -- 向こうのセッションはラベルがサーバー任せの自動生成なので、ローカルのように
          -- 名前では重複を見つけられない。開いている cwd で突き合わせる。
          local open = false
          for _, cwd in pairs(found.cwds) do
            open = open or cwd == dir
          end
          if not open then
            remote_dirs[id] = { host = found.host, dir = dir, label = labels[path] }
            items[#items + 1] = {
              id = id,
              title = (path:gsub("^github%.com/", "")),
              subtitle = tilde(dir, found.home),
              detail = found.host,
              icon = "folder",
            }
          end
        end
      end
    end

    for _, h in ipairs(rex.call("hosts.list", {}).hosts or {}) do
      items[#items + 1] = {
        id = HOST .. h.label,
        title = h.label,
        detail = "connect",
        icon = "server",
      }
    end

    -- pcall の中では pick が答えを聞けないため、ここから下は保護せずに書く。
    local choice = rex.ui.pick{
      title = "Workspace",
      placeholder = "session, repository, or host",
      items = items,
    }
    if not choice then
      return
    end

    local repo_label = local_repos[choice]
    if repo_label then
      return focus_or_create(ctx, repo_label, choice:sub(#LOCAL_REPO + 1))
    end

    local remote_repo = remote_dirs[choice]
    if remote_repo then
      local session_id = create_remote_session(remote_repo.host, remote_repo.dir, remote_repo.label)
      return select_remote(ctx, remote_hosts[remote_repo.host], session_id)
    end

    local remote_host, remote_session = choice:match("^" .. REMOTE_SESSION .. "([^:]+):(.+)$")
    if remote_session then
      return select_remote(ctx, remote_hosts[remote_host], remote_session)
    end

    local host = choice:match("^" .. HOST .. "(.+)$")
    if host then
      return perform(ctx, "client.host.connect", { host = host })
    end

    perform(ctx, "session.select", { session_id = choice })
  end,
}

-- 組み込みの Change Session… はローカルセッションしか出さない。ws がその上位互換なので
-- cmd+k を奪い、組み込みは shift+cmd+k に逃がす。
rex.bind("cmd+k", "ws")
rex.bind("shift+cmd+k", "session.switch")

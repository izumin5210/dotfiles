-- https://www.superlogical.com/rex/docs/customize/config.md

local TERMINAL = "com.superlogical.terminal.shell"

-- pick は選ばれた項目の id だけを返すので、セッション ID と自前の項目が混ざらないよう
-- 名前空間を分ける。
local REPO_PREFIX = "ws:repo:"
local HOST_PREFIX = "ws:host:"
local NEW_REMOTE = "ws:new"

local function tilde(path)
  local home = os.getenv("HOME") or ""
  if home ~= "" and path:sub(1, #home) == home then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

-- どの app に実行させるかは推測できない。1 台しか繋がっていなければそれで確定するが、
-- 手元の Mac とリモートの Mac の app が同じサーバーに繋がっている状況では取り違えると
-- 別のマシンの画面が動くので、選ばせる。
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
  local labels = {}
  for i, c in ipairs(apps) do
    labels[i] = c.info.label or c.client_id
  end
  error(("ws: app が %d 台繋がっています。REX_CLIENT か -C で選んでください (%s)")
    :format(#apps, table.concat(labels, ", ")))
end

-- client action は action を動かしたクライアント自身が実行する。キー起動なら呼び出し元が
-- app なので Remote Control は要らない。クライアントを持たない接続 (複数 app が繋がって
-- いるときの `rex do ws` など) では ctx.client_id が無いので、app を探して client.perform
-- で頼むしかない。そちらは Remote Control が必要。
local function perform(ctx, action, args)
  if ctx.client_id then
    rex.client.queue(action, args)
    return
  end
  rex.call("client.perform", { client_id = app_client_id(), action = action, args = args })
end

local function sessions(host)
  local api = host and rex.server(host) or rex
  return api.call("session.list", {}).sessions or {}
end

local function find_session(label)
  for _, s in ipairs(sessions()) do
    if s.label == label then
      return s.session_id
    end
  end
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

-- 設定アクションはサーバーのプロセス環境で動き、aqua の PATH も AQUA_GLOBAL_CONFIG も
-- 持っていない。ghq の在処をここで二重管理しないよう、環境変数の定義元である env.sh を
-- 読ませる (副作用を持たない POSIX sh として書かれている)。
local function ghq()
  local r, err = rex.exec(
    { "/bin/sh", "-c", '. "$HOME/.config/shell/env.sh" && ghq root && ghq list' },
    { timeout = 15 })
  if not r then
    return nil, tostring(err)
  end
  if not r.ok then
    return nil, (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code)))
  end
  local root, rest = (r.stdout or ""):match("^([^\n]*)\n(.*)$")
  return root, rest or ""
end

-- まだセッションになっていない ghq リポジトリを項目にする。ラベルはリポジトリ名だけに
-- するが、owner やホストをまたいで同名が並ぶとセッションの同一性が壊れるので
-- `owner/repo` に落とす。
local function repo_items(taken)
  local root, rest = ghq()
  if not root then
    -- リポジトリが出せなくてもセッションの切り替えはできるので、理由だけ残して続ける。
    rex.log("ws: ghq の一覧を取得できません: " .. rest)
    return {}, {}
  end

  local paths, seen = {}, {}
  for line in rest:gmatch("[^\r\n]+") do
    paths[#paths + 1] = line
    local base = line:match("([^/]+)$")
    seen[base] = (seen[base] or 0) + 1
  end

  local items, labels = {}, {}
  for _, path in ipairs(paths) do
    local owner, base = path:match("([^/]+)/([^/]+)$")
    local label = (seen[base] or 0) > 1 and (owner .. "/" .. base) or base
    if not taken[label] then
      local dir = root .. "/" .. path
      labels[dir] = label
      items[#items + 1] = {
        id = REPO_PREFIX .. dir,
        title = (path:gsub("^github%.com/", "")),
        subtitle = tilde(dir),
        icon = "folder",
      }
    end
  end
  return items, labels
end

local function focus_or_create(ctx, label, cwd)
  local id = find_session(label)
  if not id then
    id = rex.call("session.create", { label = label, initial_windows = shell_window(cwd) }).session_id
  end
  perform(ctx, "session.select", { session_id = id })
end

-- rex.servers() はサーバーの hosts 一覧ではなく「action を動かしたクライアントが繋がって
-- いるホスト」を返す。rex.server() もそこに無いラベルでは使えないので、セッションまで
-- 覗けるかはクライアント次第になる。
local function connected_hosts()
  local set = {}
  for _, label in ipairs(rex.servers()) do
    set[label] = true
  end
  return set
end

-- ホストの一覧はネットワークに触らないが、セッションを引くと到達不能なホストで 10 秒
-- 待たされる。1 段目をその待ちに巻き込まないよう、ホストを選んだときだけ繋ぐ。
local function pick_remote(ctx, host)
  local ok, list = pcall(sessions, host)
  if not ok then
    error(("ws: %s に接続できません: %s"):format(host, tostring(list)))
  end

  local items = {}
  for _, s in ipairs(list) do
    items[#items + 1] = { id = s.session_id, title = s.label, icon = "terminal" }
  end
  items[#items + 1] = { id = NEW_REMOTE, title = "New session", icon = "plus" }

  local choice = rex.ui.pick{ title = host, placeholder = "remote session", items = items }
  if not choice then
    return
  end

  local session_id = choice
  if choice == NEW_REMOTE then
    -- リモートのホームで開くだけで名前の手がかりが無いので、ラベルはサーバーに決めさせる。
    session_id = rex.server(host).call("session.create", { initial_windows = shell_window(nil) }).session_id
  end

  perform(ctx, "client.host.connect", { host = host })
  perform(ctx, "session.select", { session_id = session_id })
end

rex.action{
  name = "ws",
  title = "Switch Workspace",
  description = "Pick a session, a ghq repository, or a remote host",
  category = "Session",
  keywords = "workspace session ghq repository host switch",
  args = { name = "string?" },
  run = function(ctx, args)
    local name = args and args.name
    if name and name ~= "" then
      return focus_or_create(ctx, name, nil)
    end

    local items, taken = {}, {}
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

    local repos, repo_labels = repo_items(taken)
    for _, item in ipairs(repos) do
      items[#items + 1] = item
    end

    local connected = connected_hosts()
    for _, host in ipairs(rex.call("hosts.list", {}).hosts or {}) do
      items[#items + 1] = {
        id = HOST_PREFIX .. host.label,
        title = host.label,
        detail = connected[host.label] and "remote" or "connect",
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

    local host = choice:match("^" .. HOST_PREFIX .. "(.+)$")
    if host then
      if connected[host] then
        return pick_remote(ctx, host)
      end
      -- セッションを引けないホストは app に繋がせて、そこから先はアプリの UI に委ねる。
      return perform(ctx, "client.host.connect", { host = host })
    end

    local dir = choice:match("^" .. REPO_PREFIX .. "(.+)$")
    if dir then
      return focus_or_create(ctx, repo_labels[dir], dir)
    end

    perform(ctx, "session.select", { session_id = choice })
  end,
}

-- 組み込みの Change Session… はローカルセッションしか出さない。ws がその上位互換なので
-- cmd+k を奪い、組み込みは shift+cmd+k に逃がす。
rex.bind("cmd+k", "ws")
rex.bind("shift+cmd+k", "session.switch")

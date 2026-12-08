-- Matrix room IDs from room version 12 have no server part: `!` plus the
-- 43-character unpadded URL-safe base64 hash of the create event. The one
-- room ID grammar must accept them, keep the old `!local:server` form as it
-- was, and keep refusing everything else, through config reload and the
-- open-invite deny list.
local V12 = "!Nhcu5BS-UMnFX7hBVfVSoXiD7OgH6iRT-xyIuqDnpYQ"

local function start_butler()
  T.install_mod("butler", assert(os.getenv("REMUDA_LUA_REPO")))
  T.eval('remuda._butler_argv = {"sh", "-c", "sleep 60"}; remuda._butler_skip_relay = true')
  T.eval('return remuda.exec("butler")')
  T.wait_until(function()
    return T.eval('return remuda.butler ~= nil and remuda.butler.matrix ~= nil'
      .. ' and type(remuda.butler.matrix.valid_room_id) == "function"') == "true"
  end, 10, "Butler Matrix words ready")
end

T.test("the room ID grammar accepts both forms and refuses look-alikes", function()
  start_butler()
  T.eq(T.eval([[
    local V12 = ]] .. string.format("%q", V12) .. [[
    local matrix = remuda.butler.matrix
    local base = V12:sub(2)
    local cases = {
      { "!abc:example.org", true },
      { "!abc:example.org:8448", true },
      { V12, true },
      { "!" .. ("A"):rep(43), true },
      { "!" .. ("_-"):rep(21) .. "z", true },
      { "!short", false },
      { "!" .. base:sub(1, 42), false },
      { V12 .. "A", false },
      { "!" .. base:sub(1, 42) .. "/", false },
      { "!" .. base:sub(1, 42) .. " ", false },
      { "!" .. base:sub(1, 42) .. "\t", false },
      { "!" .. base:sub(1, 42) .. "\1", false },
      { "!" .. base:sub(1, 42) .. ".", false },
      { "!" .. base:sub(1, 42) .. "=", false },
      { "!" .. base:sub(1, 42) .. "+", false },
      { "!" .. base:sub(1, 42) .. "'", false },
      { "!" .. base:sub(1, 42) .. "\195", false },
      { "", false },
      { "!", false },
      { "#alias:example.org", false },
      { "$" .. base, false },
    }
    local wrong = {}
    for _, case in ipairs(cases) do
      if matrix.valid_room_id(case[1]) ~= case[2] then wrong[#wrong + 1] = string.format("%q", case[1]) end
    end
    for _, value in ipairs({ 42, true, {}, false }) do
      if matrix.valid_room_id(value) then wrong[#wrong + 1] = type(value) end
    end
    if matrix.valid_room_id(nil) then wrong[#wrong + 1] = "nil" end
    return #wrong == 0 and "ok" or table.concat(wrong, ", ")
  ]]), "ok", "valid_room_id table")
end)

T.test("a domainless room survives config write and reload", function()
  start_butler()
  T.eq(T.eval([[
    local V12 = ]] .. string.format("%q", V12) .. [[
    local OTHER = "!" .. ("B"):rep(43)
    local matrix = remuda.butler.matrix
    local path = os.tmpname()
    local file = assert(io.open(path, "w"))
    file:write("http://matrix.invalid\n!home:example.org\n@bot:example.org\n@alice:example.org\n",
      "false\n30000\nrooms=open\n",
      "notify_room=", V12, " mode=none\n",
      "deny_room=", OTHER, "\n",
      "room=!short how=operator\n",
      "deny_room=!short\n")
    file:close()
    local function check()
      assert(matrix.config_add_room(path, V12, "invite", "#wanggo:example.org", "@carol:example.org"),
        "config_add_room refused the domainless room")
      local conf = assert(matrix.read_config(path))
      assert(conf.rooms[V12] == "joined", "the domainless room line did not reload as joined")
      local text = assert(io.open(path)):read("a")
      local line
      for candidate in text:gmatch("[^\n]+") do
        if candidate:match("^room=(%S+)") == V12 then line = candidate end
      end
      assert(line and line:find("how=invite", 1, true) and line:find("alias=#wanggo:example.org", 1, true)
        and line:find("inviter=@carol:example.org", 1, true), "room line lost how/alias/inviter: " .. tostring(line))
      assert(conf.deny_room_ids[OTHER], "deny_room with a domainless ID was dropped")
      assert(conf.rooms["!short"] == nil and not conf.deny_room_ids["!short"],
        "a malformed room line must stay ignored")
      assert(type(conf.room_notifications) == "table" and conf.room_notifications[V12] == "none",
        "notify_room with a domainless ID was dropped")
      assert(matrix.config_mark_all(path, V12), "config_mark_all refused the domainless room")
      conf = assert(matrix.read_config(path))
      assert(conf.all_room == V12, "all_room did not move to the domainless room")
      local LEAVING = "!" .. ("D"):rep(43)
      assert(matrix.config_add_room(path, LEAVING, "operator"), "config_add_room refused a second domainless room")
      assert(assert(matrix.read_config(path)).rooms[LEAVING] == "joined", "second domainless room did not reload")
      assert(matrix.config_remove_room(path, LEAVING), "config_remove_room failed for a domainless room")
      assert(assert(matrix.read_config(path)).rooms[LEAVING] == nil, "config_remove_room left the domainless room")
    end
    local ok, err = pcall(check)
    os.remove(path)
    return ok and "ok" or tostring(err)
  ]]), "ok", "config round trip")
end)

T.test("open-invite denies apply to domainless rooms", function()
  start_butler()
  T.eq(T.eval([[
    local V12 = ]] .. string.format("%q", V12) .. [[
    local OLD = "!new:example.org"
    local matrix = remuda.butler.matrix
    local conf = {
      deny_room_ids = { [V12] = true },
      deny_room_aliases = {},
      deny_servers = { ["denied.example"] = true },
    }
    local other = "!" .. ("C"):rep(43)
    local wrong = {}
    local function expect(value, why) if not value then wrong[#wrong + 1] = why end end
    expect(matrix.invite_is_denied(conf, V12, nil, "@mallory:example.org"), "deny_room by domainless ID")
    expect(not matrix.invite_is_denied(conf, other, nil, "@mallory:example.org"), "unrelated domainless room")
    expect(matrix.invite_is_denied(conf, other, nil, "@mallory:denied.example"), "inviter server")
    expect(matrix.invite_is_denied(conf, other, "#x:denied.example", "@mallory:example.org"), "alias server")
    expect(matrix.invite_is_denied(conf, other, nil, "@mallory:example.org", "@creator:denied.example"),
      "creator server of a domainless room")
    expect(matrix.invite_is_denied(conf, other, nil, "@mallory:example.org", "@creator:DENIED.EXAMPLE."),
      "creator server comparison normalizes like the others")
    expect(not matrix.invite_is_denied(conf, other, nil, "@mallory:example.org", "@creator:example.org"),
      "allowed creator server")
    expect(not matrix.invite_is_denied(conf, OLD, nil, "@mallory:example.org", "@creator:denied.example"),
      "the old room form keeps judging by its own server, not the creator")
    return #wrong == 0 and "ok" or table.concat(wrong, ", ")
  ]]), "ok", "invite_is_denied")
end)

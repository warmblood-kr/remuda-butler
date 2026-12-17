-- pinned_hostname: the caller's stub for remuda.hostname on a core that has the
-- word (nil on an older core), so these tests see one machine name everywhere.
return function(matrix, pinned_hostname)
  assert(type(matrix.setup_prepare) == "function", "Matrix setup validator is unavailable")
  assert(type(matrix.setup_network) == "function", "Matrix setup network stage is unavailable")
  assert(type(matrix.setup_write) == "function", "Matrix setup file writer is unavailable")
  assert(type(matrix.cli) == "function", "Matrix CLI router is unavailable")
  local no_flag_plan = matrix.setup_prepare({})
  assert(no_flag_plan and no_flag_plan.wizard == true,
    "no setup flags should select the interactive wizard")
  assert(matrix.cli({ "matrix", "setup", "--help" }) == matrix.setup_usage())
  do -- caller kind is not checked; an agent is still refused
    local saved_caller, saved_fail = remuda.caller, remuda.fail
    remuda.caller = function() return { kind = "unknown" } end
    remuda.fail = function(message) return message end
    assert(matrix.cli({ "matrix", "setup", "--help" }) == matrix.setup_usage(),
      "an unknown caller kind must be allowed to run matrix setup")
    local refused = tostring(matrix.cli({ "matrix", "setup", "--help" }, "agent1"))
    remuda.caller, remuda.fail = saved_caller, saved_fail
    assert(refused:find("matrix setup is operator-only", 1, true), "an agent must still be refused setup: " .. refused)
  end
  local setup_help = matrix.setup_usage()
  assert(not setup_help:find("MXID", 1, true)
    and setup_help:find("Your Matrix server address", 1, true)
    and setup_help:find("in Element: click your avatar, top left", 1, true)
    and setup_help:find("the account setup logs in as", 1, true)
    and setup_help:find("--register", 1, true)
    and setup_help:find("prompt for its registration token if no file is given", 1, true)
    and setup_help:find("--registration-token-file PATH  Optional", 1, true)
    and setup_help:find("homeserver registration token", 1, true)
    and setup_help:find("Use this chosen bot password; setup saves no copy of it.", 1, true)
    and setup_help:find("generated and saved in the OS secure store, or in a private file when there is no store.", 1, true)
    and setup_help:find("a generated password is saved there as a file too", 1, true)
    and not setup_help:find("with --register it is saved privately", 1, true)
    and setup_help:find("Example: remuda butler matrix setup", 1, true)
    and setup_help:find("--register --dir /path/to/private/butler", 1, true)
    and not setup_help:find("--register --registration-token-file", 1, true),
    "setup usage should explain each option in plain words and show a full example")
  assert(setup_help:find("--password-cmd PROG [ARG...]", 1, true)
    and setup_help:find("Must be the last option", 1, true)
    and setup_help:find("saves no copy of that password", 1, true)
    and setup_help:find("--password-cmd op read op://Vault/Item/password", 1, true)
    and setup_help:find("--password-cmd security find-generic-password -s butler-bot -w", 1, true)
    and setup_help:find("--password-cmd powershell -NoProfile -Command ", 1, true),
    "setup usage should explain --password-cmd with password manager examples")
  assert(matrix.cli_usage():find("Example:", 1, true)
    and matrix.cli_usage():find("https://<homeserver>", 1, true)
    and matrix.cli_usage():find("--password-file <path>", 1, true)
    and matrix.cli_usage():find("--password-cmd PROG [ARG...]", 1, true),
    "Matrix usage should include one complete placeholder setup example")
  assert(not matrix.cli_usage():match("Example:[^\n]*"):find("--pin", 1, true),
    "the usage example should not require --pin")

  assert(remuda.fs and remuda.fs.mkdir_new and remuda.fs.write_atomic,
    "run setup tests with the Remuda filesystem helpers")
  local root = os.tmpname()
  os.remove(root)
  assert(remuda.fs.mkdir_new(root))
  local saved_paths = remuda._butler_matrix_config
  remuda._butler_matrix_config = { token_path = root .. "/missing-token", config_path = root .. "/missing-config" }
  local default_guidance = matrix.configuration_guidance()
  assert(default_guidance and default_guidance:find("Next: remuda butler matrix setup", 1, true),
    "unconfigured guidance should point to setup")
  remuda._butler_matrix_config = saved_paths
  local password, token = root .. "/password", root .. "/token"
  local output = root .. "/output"
  assert(remuda.fs.mkdir_new(output))
  local real_mkdir_new = remuda.fs.mkdir_new
  local mkdir_calls = 0
  remuda.fs.mkdir_new = function(path)
    mkdir_calls = mkdir_calls + 1
    return real_mkdir_new(path)
  end
  local function write(path, content)
    local ok, err = remuda.fs.write_atomic(path, content or "secret", { private = true })
    assert(ok, err)
  end
  local function read(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local contents = file:read("*a")
    file:close()
    return contents
  end
  write(password, "  password-secret  \nignored")
  local function args(secret_flag, secret_path, extra)
    local values = {
      "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
      secret_flag, secret_path, "--dir", output,
    }
    for _, value in ipairs(extra or {}) do values[#values + 1] = value end
    return values
  end
  do
    local saved_home, saved_getenv = remuda._butler_system.home, os.getenv
    remuda._butler_system.home = function()
      error("HOME and USERPROFILE are not set.\nNext: set HOME or USERPROFILE, then restart Butler", 0)
    end
    os.getenv = function(name)
      if name == "HOME" or name == "USERPROFILE" or name == "XDG_CONFIG_HOME" then return nil end
      return saved_getenv(name)
    end
    local explicit_without_home, explicit_without_home_error = matrix.setup_prepare(
      args("--password-file", password, { "--bot", "@butler-demo:example.org" }))
    assert(explicit_without_home, "--dir setup must not require HOME: " .. tostring(explicit_without_home_error))
    local missing_default, missing_default_error = matrix.setup_prepare({
      "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
      "--password-file", password, "--bot", "@butler-demo:example.org" })
    assert(not missing_default and missing_default_error:find("Next:", 1, true)
      and not missing_default_error:find("\n", 1, true)
      and not missing_default_error:find("stack traceback", 1, true),
      "missing default paths should return one actionable line without a traceback: " .. tostring(missing_default_error))
    remuda._butler_system.home, os.getenv = saved_home, saved_getenv
  end
  write(token, "access-token-secret")
  local function written_room_config(room_mode, destination)
    local values = { "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
      "--token-file", token, "--bot", "@butler-demo:example.org", "--dir", destination }
    if room_mode then
      values[#values + 1] = "--rooms"
      values[#values + 1] = room_mode
    end
    local plan, prepare_error = matrix.setup_prepare(values)
    assert(plan, "room policy setup should validate: " .. tostring(prepare_error))
    assert(plan.rooms_mode == (room_mode or "allowlist"), "room policy should default to allowlist")
    local files, write_error = matrix.setup_write(plan, {
      token = "created-access-token", user_id = "@butler-demo:example.org", home_room = "!home:example.org",
    })
    assert(files, "room policy setup should write its config: " .. tostring(write_error))
    return read(files.config_path)
  end
  local default_rooms_config = written_room_config(nil, root .. "/default-rooms")
  assert(not default_rooms_config:find("rooms=", 1, true),
    "default allowlist policy should preserve the legacy config without a rooms line")
  local open_rooms_config = written_room_config("open", root .. "/open-rooms")
  assert(open_rooms_config:find("\nrooms=open\n", 1, true),
    "open room policy should serialize as rooms=open")
  mkdir_calls = 0
  local function rejected(values, fragment)
    local plan, err = matrix.setup_prepare(values)
    assert(not plan and tostring(err):find(fragment, 1, true),
      "expected setup rejection containing " .. fragment .. ", got " .. tostring(err))
  end
  local function invalid_ids(owner_id, bot_id)
    return matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", owner_id, "--password-file", password, "--bot", bot_id, "--dir", output })
  end
  local _, missing_at = invalid_ids("alice", "@butler-demo:example.org")
  assert(missing_at and missing_at:find("--owner 'alice' is not a Matrix user ID. It looks like @alice:example.org: an @, your name, a colon, your server.", 1, true),
    "missing @ should show the corrected Matrix user ID shape")
  local _, missing_server = invalid_ids("@alice", "@butler-demo:example.org")
  assert(missing_server and missing_server:find("--owner '@alice' is missing :server", 1, true),
    "missing server should show a specific Matrix user ID hint")
  local _, spaces = invalid_ids("@alice smith:example.org", "@butler-demo:example.org")
  assert(spaces and spaces:find("--owner '@alice smith:example.org' contains spaces", 1, true),
    "spaces should show a specific Matrix user ID hint")
  do
    local _, c1_error = invalid_ids("@alice:example.org\194\133", "@butler-demo:example.org")
    assert(c1_error and not c1_error:find("\194\133", 1, true)
      and c1_error:find("@alice:example.org?", 1, true),
      "C1 controls in an MXID server must be rejected and sanitized in the hint")
  end
  local _, invalid_bot = invalid_ids("@alice:example.org", "butler-home:example.org")
  assert(invalid_bot and invalid_bot:find("--bot 'butler-home:example.org' is not a Matrix user ID. It looks like @butler-home:example.org", 1, true),
    "bot ID errors should name --bot and show the corrected shape")
  local _, long_id = invalid_ids(string.rep("a", 80), "@butler-demo:example.org")
  assert(long_id and not long_id:find(string.rep("a", 65), 1, true),
    "invalid public ID echoes must be capped at 64 characters")
  local valid_id_plan = invalid_ids("@alice:example.org", "@butler-demo:example.org")
  assert(valid_id_plan and valid_id_plan.owner_mxid == "@alice:example.org"
    and valid_id_plan.bot_mxid == "@butler-demo:example.org",
    "valid Matrix user IDs should still pass")
  for _, name in ipairs({ "é", "ü", "한", "😀", "€" }) do
    local plan = invalid_ids("@" .. name .. ":example.org", "@" .. name .. "bot:example.org")
    assert(plan and plan.owner_mxid == "@" .. name .. ":example.org",
      "legit multibyte UTF-8 must not be rejected as C1: " .. name)
  end

  local registration_token_file = root .. "/registration-token"
  write(registration_token_file, "  homeserver-registration-token  \nignored")
  local registration_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-demo:example.org", "--dir", output })
  assert(registration_plan and registration_plan.secret_kind == "registration"
    and registration_plan.secret == "homeserver-registration-token"
    and registration_plan.bot_mxid == "@butler-demo:example.org"
    and registration_plan.password_path == output .. "/password",
    "--register should validate the homeserver token and reserve a private password output path")
  local prompted_registration = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--bot", "@butler-demo:example.org",
    "--dir", output })
  assert(prompted_registration and prompted_registration.prompt_registration_token == true,
    "--register without a token file should ask the CLI to prompt for the registration token")
  local chosen_password_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--password-file", password, "--bot", "@butler-demo:example.org",
    "--dir", output })
  assert(chosen_password_plan and chosen_password_plan.secret_kind == "registration"
    and chosen_password_plan.secret == "homeserver-registration-token"
    and chosen_password_plan.password_secret == "password-secret"
    and chosen_password_plan.password_path == output .. "/password",
    "--register should accept a chosen password file while preserving the registration token separately")
  local default_registration = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--dir", output })
  assert(default_registration and default_registration.bot_mxid:match("^@butler%-%w[%w%-]*:example%.org$"),
    "registration should derive a slugged butler username from the hostname when --bot is omitted")
  local existing_password_dir = root .. "/existing-password"
  assert(real_mkdir_new(existing_password_dir))
  write(existing_password_dir .. "/password", "old-generated-password")
  local _, existing_password_error = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-demo:example.org", "--dir", existing_password_dir })
  assert(existing_password_error and existing_password_error:find("output file already exists", 1, true),
    "validation should refuse to register before overwriting an existing password file")
  local forced_registration = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-demo:example.org", "--dir", existing_password_dir,
    "--force" })
  assert(forced_registration, "--force should explicitly permit replacing an existing password file")
  do
    local chosen_beside_old, chosen_beside_old_error = matrix.setup_prepare({ "--homeserver",
      "http://matrix.invalid", "--owner", "@alice:example.org", "--register", "--registration-token-file",
      registration_token_file, "--password-file", password, "--bot", "@butler-demo:example.org",
      "--dir", existing_password_dir })
    assert(chosen_beside_old, "a chosen password is not copied, so an old password file must not block setup: "
      .. tostring(chosen_beside_old_error))
  end
  os.remove(existing_password_dir .. "/password")
  os.remove(existing_password_dir)

  local fake_http = remuda.http
  local fake_pending = remuda.pending
  local calls = 0
  remuda.http = { request = function() calls = calls + 1 end }
  local plan, err = matrix.setup_prepare(args("--password-file", password,
    { "--bot", "@butler-demo:example.org", "--all" }))
  assert(plan, err)
  assert(plan.homeserver == "http://matrix.invalid")
  assert(plan.bot_mxid == "@butler-demo:example.org")
  assert(plan.owner_mxid == "@alice:example.org" and plan.create_all == true)
  assert(plan.token_path == output .. "/token" and plan.config_path == output .. "/config")
  assert(plan.secret_kind == "password" and plan.secret_path == password)
  assert(plan.secret == "password-secret", "only the trimmed first line should be used")
  assert(mkdir_calls == 0, "validation must not create output directories")
  assert(calls == 0, "setup validation must not make network requests")
  assert(io.open(plan.token_path, "rb") == nil and io.open(plan.config_path, "rb") == nil,
    "setup validation must not create the output files")
  remuda.http = fake_http

  -- An HTTP error may expose only its safe Matrix errcode and a matching Next
  -- hint, never any text from the server response body.
  write(token, "access-token")
  local error_config = root .. "/request-config"
  write(error_config, "http://matrix.invalid\n!room:example.org\n@alice:example.org\n")
  remuda._butler_matrix_config = { token_path = token, config_path = error_config }
  local request_http = remuda.http
  local delivered
  remuda.http = { request = function(spec)
    spec.callback({ status = 403, headers = {}, body = '{"errcode":"M_FORBIDDEN","error":"body-secret"}' })
    return { cancel = function() end }
  end }
  matrix.request({ method = "GET", path = "/_matrix/client/v3/account/whoami" }, function(result)
    delivered = result
  end)
  assert(delivered and delivered.error and delivered.error:find("M_FORBIDDEN", 1, true)
    and delivered.error:find("Next: check --password-file", 1, true)
    and not delivered.error:find("body-secret", 1, true) and delivered.body == nil,
    "HTTP errors should show safe errcode guidance without response body text")
  -- Reload to reset the client's rate-limit bucket between independent cases.
  dofile("packages/butler/matrix_request.lua")
  remuda.http = { request = function(spec)
    spec.callback({ status = 429, headers = {}, body = '{"errcode":"M_LIMIT_EXCEEDED","error":"private detail"}' })
    return { cancel = function() end }
  end }
  delivered = nil
  matrix.request({ method = "GET", path = "/_matrix/client/v3/account/whoami" }, function(result)
    delivered = result
  end)
  assert(delivered and delivered.error:find("M_LIMIT_EXCEEDED", 1, true)
    and delivered.error:find("Next: wait before retrying", 1, true)
    and not delivered.error:find("private detail", 1, true),
    "rate limits should include the wait hint without response body text")
  remuda.http = request_http
  remuda._butler_matrix_config = nil

  local empty = root .. "/empty"
  write(empty, "  \nignored")
  rejected(args("--password-file", empty, { "--bot", "@butler-demo:example.org" }), "empty")
  local oversized = root .. "/oversized"
  write(oversized, string.rep("x", 4097))
  rejected(args("--password-file", oversized, { "--bot", "@butler-demo:example.org" }), "4 KiB")
  rejected({ "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
    "--password-file", password }, "--bot is required")
  rejected(args("--password-file", password,
    { "--bot", "@butler-demo:example.org", "--token-file", token }), "choose one")
  rejected(args("--password-file", password,
    { "--bot", "@butler-demo:example.org", "--mystery" }), "unknown option")
  rejected(args("--password-file", password,
    { "--bot", "@butler-demo:example.org", "--rooms", "anyone" }), "rooms must be open or allowlist")
  rejected(args("--password-file", password,
    { "--bot", "not-an-mxid" }), "--bot 'not-an-mxid' is not a Matrix user ID")
  do
  -- Owner decision A: an https homeserver whose certificate the system roots
  -- trust needs no --pin/--ca-file; an untrusted one is refused with a Next:.
  local saved_http = remuda.http
  local function system_trust_setup(trusted)
    local queue, specs, result = {}, {}, nil
    remuda.http = { request = function(spec)
      specs[#specs + 1] = spec
      queue[#queue + 1] = spec
      return { cancel = function() end }
    end }
    local plan, plan_error = matrix.setup_prepare({ "--homeserver", "https://matrix.invalid",
      "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
      "--password-file", password, "--dir", output })
    assert(plan and not plan.pin and not plan.ca_file,
      "https setup without --pin/--ca-file must use system trust roots: " .. tostring(plan_error))
    matrix.setup_network(plan, function(value) result = value end)
    while #queue > 0 do
      local spec = table.remove(queue, 1)
      if spec.pin ~= nil or spec.ca_file ~= nil or spec.pin_only == true then
        spec.callback({ error = "unexpected trust override" })
      elseif not trusted then
        spec.callback({ error = "TLS request failed: server certificate issuer not trusted" })
      elseif spec.url:find("/login", 1, true) then
        spec.callback({ status = 200, body = '{"access_token":"system-trust-token"}' })
      elseif spec.url:find("/whoami", 1, true) then
        spec.callback({ status = 200, body = '{"user_id":"@butler-demo:example.org"}' })
      elseif spec.url:find("/createRoom", 1, true) then
        spec.callback({ status = 200, body = '{"room_id":"!system-trust:example.org"}' })
      else
        spec.callback({ status = 404, body = '{"errcode":"M_UNRECOGNIZED"}' })
      end
    end
    remuda.http = saved_http
    return result, specs
  end
  local trusted, trusted_specs = system_trust_setup(true)
  assert(type(trusted) == "table" and not trusted.error and trusted.home_room == "!system-trust:example.org"
    and #trusted_specs > 0,
    "a system-trusted https homeserver must set up without --pin/--ca-file: "
      .. tostring(type(trusted) == "table" and trusted.error))
  local untrusted = system_trust_setup(false)
  assert(type(untrusted) == "table" and type(untrusted.error) == "string"
    and untrusted.error:find("Next: remuda butler matrix setup --ca-file PATH", 1, true)
    and not untrusted.error:find("system-trust-token", 1, true),
    "an untrusted https certificate must be refused with a --ca-file Next: line: "
      .. tostring(type(untrusted) == "table" and untrusted.error))
  end
  rejected({ "--homeserver", "https://matrix.invalid", "--owner", "@alice:example.org",
    "--bot", "@butler-demo:example.org", "--password-file", password, "--dir", output,
    "--pin", "abcd" }, "64 hexadecimal")
  local pin = string.rep("A", 64)
  local pin_plan = matrix.setup_prepare({ "--homeserver", "https://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--pin", pin })
  assert(pin_plan and pin_plan.pin == pin:lower(), "valid HTTPS pin must be normalized")
  local transport_spec
  remuda.http = { request = function(spec) transport_spec = spec; return {} end }
  matrix.setup_network(pin_plan, function() end)
  assert(transport_spec and transport_spec.pin and transport_spec.pin:match("^sha256/"),
    "HTTPS setup must pass the configured pin to the transport")
  local ca_file = root .. "/ca.pem"
  write(ca_file, "certificate")
  local ca_plan = matrix.setup_prepare({ "--homeserver", "https://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--ca-file", ca_file })
  assert(ca_plan and ca_plan.ca_file == ca_file, "readable HTTPS CA file should validate")
  matrix.setup_network(ca_plan, function() end)
  assert(transport_spec and transport_spec.ca_file == ca_file,
    "HTTPS setup must pass the configured CA file to the transport")
  assert(transport_spec.pin_only ~= true and transport_spec.pin == nil,
    "--ca-file setup keeps chain validation: no pin_only")

  do
  -- A self-signed homeserver as core 0a5f090 sees it: a pin alone is additive
  -- (chain check fails), pin_only = true with the matching SPKI pin replaces it.
  local good_pin_hex, wrong_pin_hex = string.rep("0", 64), string.rep("1", 64)
  local good_transport_pin = "sha256/" .. string.rep("A", 43) .. "="
  local saved_http = remuda.http
  local function self_signed_setup(pin_hex, register)
    local queue, specs, result = {}, {}, nil
    remuda.http = { request = function(spec)
      specs[#specs + 1] = spec
      queue[#queue + 1] = spec
      return { cancel = function() end }
    end }
    local setup_args = { "--homeserver", "https://matrix.invalid",
      "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
      "--password-file", password, "--dir", output, "--pin", pin_hex }
    if register then
      setup_args[#setup_args + 1] = "--register"
      setup_args[#setup_args + 1] = "--registration-token-file"
      setup_args[#setup_args + 1] = registration_token_file
    end
    local plan = assert(matrix.setup_prepare(setup_args))
    matrix.setup_network(plan, function(value) result = value end)
    while #queue > 0 do
      local spec = table.remove(queue, 1)
      if spec.pin_only ~= true then
        spec.callback({ error = "TLS request failed: server certificate issuer not trusted" })
      elseif spec.pin ~= good_transport_pin then
        spec.callback({ error = "TLS request failed: SPKI pin mismatch" })
      elseif spec.url:find("/register", 1, true) and not spec.body:find('"auth"', 1, true) then
        spec.callback({ status = 401,
          body = '{"session":"self-signed-session","flows":[{"stages":["m.login.registration_token"]}]}' })
      elseif spec.url:find("/register", 1, true) then
        spec.callback({ status = 200,
          body = '{"access_token":"self-signed-token","user_id":"@butler-demo:example.org"}' })
      elseif spec.url:find("/login", 1, true) then
        spec.callback({ status = 200, body = '{"access_token":"self-signed-token"}' })
      elseif spec.url:find("/whoami", 1, true) then
        spec.callback({ status = 200, body = '{"user_id":"@butler-demo:example.org"}' })
      elseif spec.url:find("/createRoom", 1, true) then
        spec.callback({ status = 200, body = '{"room_id":"!self-signed:example.org"}' })
      else
        spec.callback({ status = 404, body = '{"errcode":"M_UNRECOGNIZED"}' })
      end
    end
    remuda.http = saved_http
    return result, specs
  end
  local signed, signed_specs = self_signed_setup(good_pin_hex)
  assert(type(signed) == "table" and not signed.error
    and signed.home_room == "!self-signed:example.org",
    "--pin alone must set up a self-signed HTTPS homeserver: "
      .. tostring(type(signed) == "table" and signed.error))
  for _, spec in ipairs(signed_specs) do
    assert(spec.pin_only == true and spec.pin == good_transport_pin and spec.ca_file == nil,
      "every setup request with --pin must use pin_only = true: " .. tostring(spec.url))
  end
  rejected({ "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
    "--bot", "@butler-demo:example.org", "--password-file", password, "--dir", output,
    "--pin", good_pin_hex }, "only valid with an https:// homeserver")
  local saved_setup_http = remuda.http
  local other_error
  remuda.http = { request = function(spec)
    spec.callback({ error = "TLS request failed: server hostname mismatch (pinned)" })
    return { cancel = function() end }
  end }
  matrix.setup_network(assert(matrix.setup_prepare({ "--homeserver", "https://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--pin", good_pin_hex })),
    function(value) other_error = value end)
  remuda.http = saved_setup_http
  assert(other_error and other_error.error and not other_error.error:find("does not match --pin", 1, true),
    "only core's SPKI pin mismatch text gets the --pin Next: line: " .. tostring(other_error and other_error.error))
  local registered, registered_specs = self_signed_setup(good_pin_hex, true)
  assert(type(registered) == "table" and not registered.error
    and registered.home_room == "!self-signed:example.org"
    and registered_specs[1].url:find("/register", 1, true),
    "--register --pin must create the bot on a self-signed HTTPS homeserver: "
      .. tostring(type(registered) == "table" and registered.error))
  for _, spec in ipairs(registered_specs) do
    assert(spec.pin_only == true and spec.pin == good_transport_pin and spec.ca_file == nil,
      "every --register request with --pin must use pin_only = true: " .. tostring(spec.url))
  end
  local mismatched = self_signed_setup(wrong_pin_hex)
  assert(type(mismatched) == "table" and type(mismatched.error) == "string"
    and mismatched.error:find("pin", 1, true) and mismatched.error:find("Next:", 1, true)
    and not mismatched.error:find("self-signed-token", 1, true),
    "a wrong --pin must fail with a Next: line: "
      .. tostring(type(mismatched) == "table" and mismatched.error))
  end
  rejected({ "--homeserver", "https://matrix.invalid", "--owner", "@alice:example.org",
    "--bot", "@butler-demo:example.org", "--password-file", password, "--dir", output,
    "--pin", pin, "--ca-file", ca_file }, "choose one")

  local source = root .. "/existing-source"
  write(source, "keep")
  write(output .. "/token", "existing")
  rejected(args("--password-file", password, { "--bot", "@butler-demo:example.org" }), "--force")
  local forced = matrix.setup_prepare(args("--password-file", password,
    { "--bot", "@butler-demo:example.org", "--force" }))
  assert(forced, "--force should authorize replacing existing output files")
  os.remove(output .. "/token")

  local default_dir = os.getenv("XDG_CONFIG_HOME")
  if not default_dir or default_dir == "" then default_dir = (os.getenv("HOME") or "") .. "/.config" end
  local default_paths = { token_path = default_dir .. "/remuda/butler/token",
    config_path = default_dir .. "/remuda/butler/config" }
  remuda._butler_matrix_paths = default_paths
  local _, default_refusal = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org", "--password-file", password })
  local setup_prefix = "remuda butler matrix setup --homeserver 'http://matrix.invalid'"
    .. " --owner '@alice:example.org' --password-file '" .. password
    .. "' --bot '@butler-demo:example.org'"
  assert(default_refusal and default_refusal:find("Nothing was written.", 1, true)
    and default_refusal:find(setup_prefix .. " --default", 1, true)
    and default_refusal:find(setup_prefix .. " --dir \"$HOME/.config/remuda/matrix-test\"", 1, true)
    and default_refusal:find("--dir \"$HOME/.config/remuda/matrix-test\"", 1, true)
    and default_refusal:find("REMUDA_BUTLER_TOKEN=", 1, true)
    and default_refusal:find("REMUDA_BUTLER_CONFIG=", 1, true)
    and default_refusal:find("remuda -s matrix-test daemon", 1, true)
    and not default_refusal:find("reload", 1, true)
    and not default_refusal:find("remuda stop", 1, true),
    "default refusal should explain both safe choices without restart hints")
  assert(not default_refusal:find("password-secret", 1, true),
    "default refusal must not reveal the secret contents")
  local _, registration_default_refusal = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-demo:example.org" })
  assert(registration_default_refusal and registration_default_refusal:find("Nothing was written.", 1, true)
    and registration_default_refusal:find("--registration-token-file", 1, true)
    and not registration_default_refusal:find("homeserver-registration-token", 1, true),
    "setup_command abort hints must never reveal the registration token contents")
  assert(io.open(default_paths.token_path, "rb") == nil
    and io.open(default_paths.config_path, "rb") == nil,
    "refused default setup must not write token or config files")
  local default_dir_path = default_paths.config_path:match("^(.*)/[^/]+$")
  remuda.mkdir(default_dir_path:match("^(.*)/[^/]+$"))
  local default_made, default_error = remuda.fs.mkdir_new(default_dir_path)
  assert(default_made or default_error == "exists", default_error)
  local after_default_fixture = mkdir_calls
  local default = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--default" })
  assert(default, "--default should accept an existing directory without --force")
  assert(mkdir_calls == after_default_fixture, "validation must not create default output directories")
  remuda._butler_matrix_paths = nil

  local requests = {}
  remuda.http = { request = function(spec)
    requests[#requests + 1] = spec
    return { cancel = function() end }
  end }
  local registration_result
  matrix.setup_register({ homeserver = "http://matrix.invalid", username = "butler-demo",
    password = "generated-password", registration_token = "server-registration-token" },
    function(result) registration_result = result end)
  assert(#requests == 1 and requests[1].method == "POST"
    and requests[1].url == "http://matrix.invalid/_matrix/client/v3/register",
    "registration should begin with the Matrix register endpoint")
  local function request_json(spec)
    return matrix.decode_json(spec.body)
  end
  local initial_register = request_json(requests[1])
  assert(initial_register.username == "butler-demo"
    and initial_register.password == "generated-password"
    and initial_register.inhibit_login == false and initial_register.auth == nil,
    "registration should submit account details without putting secrets in URL or headers")
  requests[1].callback({ status = 401, body = '{"session":"uia-session-1","flows":[{"stages":["m.login.dummy","m.login.registration_token"]}]}' })
  assert(#requests == 2, "registration should send the dummy UIA stage first")
  local dummy_register = request_json(requests[2])
  assert(dummy_register.auth and dummy_register.auth.type == "m.login.dummy"
    and dummy_register.auth.session == "uia-session-1"
    and dummy_register.auth.token == nil,
    "dummy UIA stage should use the challenge session and omit the registration token")
  requests[2].callback({ status = 401, body = '{"session":"uia-session-1","flows":[{"stages":["m.login.dummy","m.login.registration_token"]}]}' })
  assert(#requests == 3, "registration should submit the token stage after dummy")
  local token_register = request_json(requests[3])
  assert(token_register.auth and token_register.auth.type == "m.login.registration_token"
    and token_register.auth.token == "server-registration-token"
    and token_register.auth.session == "uia-session-1",
    "registration token stage should use the same UIA session")
  assert(not requests[3].url:find("server-registration-token", 1, true)
    and not requests[3].headers.Authorization,
    "registration token must never appear in URL or Authorization header")
  requests[3].callback({ status = 200,
    body = '{"access_token":"new-access-token","user_id":"@butler-demo:example.org"}' })
  assert(registration_result and registration_result.access_token == "new-access-token"
    and registration_result.user_id == "@butler-demo:example.org",
    "registration should return only the created account credentials")
  requests = {}
  local registration_error
  matrix.setup_register({ homeserver = "http://matrix.invalid", username = "butler-demo",
    password = "generated-password", registration_token = "server-registration-token" },
    function(result) registration_error = result end)
  requests[1].callback({ status = 401,
    body = '{"session":"uia-session-2","flows":[{"stages":["m.login.registration_token"]}]}' })
  requests[2].callback({ status = 403,
    body = '{"errcode":"M_FORBIDDEN","error":"server-registration-token rejected"}' })
  assert(registration_error and registration_error.error
    == "The server rejected that registration token. Nothing was created or written."
    and not registration_error.error:find("server-registration-token", 1, true),
    "registration token rejection should return fixed safe guidance")
  requests = {}
  local no_registration_flow
  matrix.setup_register({ homeserver = "http://matrix.invalid", username = "butler-demo",
    password = "generated-password", registration_token = "server-registration-token" },
    function(result) no_registration_flow = result end)
  requests[1].callback({ status = 401,
    body = '{"session":"uia-session-3","flows":[{"stages":["m.login.dummy"]}]}' })
  assert(no_registration_flow and no_registration_flow.error
    == "This server does not accept registration tokens. Next: this server needs an admin-created bot; run setup with --token-file PATH (the bot access token)."
    and #requests == 1,
    "registration without a token flow should stop with safe existing-bot guidance")
  requests = {}
  local unsupported_registration_flow
  matrix.setup_register({ homeserver = "http://matrix.invalid", username = "butler-demo",
    password = "generated-password", registration_token = "server-registration-token" },
    function(result) unsupported_registration_flow = result end)
  requests[1].callback({ status = 401,
    body = '{"session":"uia-session-4","flows":[{"stages":["m.login.dummy","m.login.terms","m.login.registration_token"]}]}' })
  assert(unsupported_registration_flow and unsupported_registration_flow.error
    and unsupported_registration_flow.error:find("m.login.terms", 1, true)
    and #requests == 1,
    "registration should name and stop on UIA stages it cannot complete")
  requests = {}
  local user_in_use
  matrix.setup_register({ homeserver = "http://matrix.invalid", username = "butler-demo",
    password = "generated-password", registration_token = "server-registration-token" },
    function(result) user_in_use = result end)
  requests[1].callback({ status = 400,
    body = '{"errcode":"M_USER_IN_USE","error":"private response text"}' })
  assert(user_in_use and user_in_use.errcode == "M_USER_IN_USE"
    and not tostring(user_in_use.error):find("private response text", 1, true),
    "registration should expose only the safe M_USER_IN_USE code for collision retry")
  requests = {}
  local resolved
  local prompt_specs = {}
  local line_specs = {}
  local pending_timeout
  remuda.pending = function(options)
    pending_timeout = options and options.timeout
    local reply = { resolve = function(_, status, stdout, stderr)
      resolved = { status = status, stdout = stdout, stderr = stderr }
    end }
    function reply:prompt_secret(spec)
      assert(not spec.label:find(":%s*$"), "a hidden prompt label must not end with its own colon: " .. spec.label)
      -- prompt_secret has no preface: its label has to fit core's one line.
      assert(#spec.label <= 256 and not spec.label:find("\n", 1, true),
        "a hidden prompt label is one line and at most 256 characters: " .. #spec.label)
      prompt_specs[#prompt_specs + 1] = spec
    end
    function reply:prompt_line(spec)
      -- Core's prompt_line shows a label on one line, cuts it at 256
      -- characters and adds ":" / "[default]:" itself. Longer text goes in
      -- `preface` (one string, at most 32 lines of at most 256 characters; more
      -- is an error from core, #186). Only a core without preface gets the old
      -- summary-in-the-label form.
      local legacy = not matrix.prompt_preface_supported() and spec.label:find("^Matrix setup will:")
      assert(not spec.label:find(":%s*$"), "a wizard prompt label must not end with its own colon: " .. spec.label)
      assert(legacy or (#spec.label <= 256 and not spec.label:find("\n", 1, true)),
        "every wizard prompt label is one line and at most 256 characters: " .. spec.label)
      assert(spec.preface == nil or matrix.prompt_preface_supported(), "a core without preface must not be sent one")
      if spec.preface ~= nil then
        assert(type(spec.preface) == "string" and spec.preface ~= "" and not spec.preface:find("[%z\1-\9\11-\31\127]")
          and not spec.preface:find("Continue?", 1, true),
          "a preface is plain text lines without control characters and without the question")
        local count = 0
        for line in (spec.preface .. "\n"):gmatch("([^\n]*)\n") do
          count = count + 1
          assert(#line <= 200, "a preface line must fit the shared wrapping limit: " .. #line)
        end
        assert(count <= 32, "a preface must stay under core's 32-line cap: " .. count)
      end
      -- What the terminal shows for this prompt: the preface lines, then the
      -- question. The assertions below read it as `label`; `question` and
      -- `preface` are the two parts as sent to core.
      line_specs[#line_specs + 1] = { label = (spec.preface and (spec.preface .. "\n") or "") .. spec.label,
        question = spec.label, preface = spec.preface, default = spec.default, callback = spec.callback }
    end
    return reply
  end
  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  local wizard_reply = matrix.cli({ "matrix", "setup" })
  assert(wizard_reply and pending_timeout == 300 and #line_specs == 1 and not resolved
    and line_specs[1].label == "Matrix homeserver URL",
    "no-flag setup should begin an interactive wizard")
  line_specs[1].callback("http://matrix.invalid", nil)
  assert(#line_specs == 2
    and line_specs[2].label == "Your Matrix user ID (for example @alice:example.org)",
    "the wizard should ask for the owner after the homeserver")
  line_specs[2].callback("@alice:example.org", nil)
  assert(#line_specs == 3 and line_specs[3].label:find("Continue? Type Y", 1, true)
    and line_specs[3].label:find("Bot: @butler%-")
    and line_specs[3].label:gsub("%s*\n%s*", " "):find(" Rooms: open (anyone can invite this Butler). Restrict: set rooms=allowlist or add deny_room/deny_server in "
      .. default_paths.config_path .. ". The sender allowlist still decides whose messages are trusted. ", 1, true)
    and not line_specs[3].label:find("quarantined", 1, true)
    and not line_specs[3].label:find("Room access", 1, true)
    and line_specs[3].label:find("replaces its current Matrix relay config", 1, true),
    "the wizard should set open rooms and summarize the real config path")
  assert(line_specs[3].label:match("\n([^\n]*)$") == "Continue? Type Y to continue, or N to cancel",
    "the summary label should end with the bare question: core adds the [N]: suffix")
  -- #186: the summary is the prompt's preface; the label is only the question.
  assert(line_specs[3].question == "Continue? Type Y to continue, or N to cancel"
    and type(line_specs[3].preface) == "string" and line_specs[3].preface:find("^Matrix setup will:\n  Homeserver: ")
    and line_specs[3].preface:find("\n  Bot: @butler%-"),
    "the wizard summary is a preface and the label is only the question: " .. tostring(line_specs[3].question))
  -- Without --dir the files go next to the default config file: the summary names that directory.
  assert(line_specs[3].preface:find("\n  Save private token and config files in: "
      .. default_paths.config_path:match("^(.*)/[^/]+$") .. "\n", 1, true),
    "the summary names the directory the files are saved in: "
      .. tostring(line_specs[3].preface:match("\n(  Save private[^\n]*)")))
  do
    -- A very long value must not hit core's 256-character line cap (an error
    -- there would end the wizard): the wizard cuts the line itself.
    local long_owner = "@" .. string.rep("a", 400) .. ":example.org"
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    matrix.cli({ "matrix", "setup" })
    line_specs[1].callback("http://matrix.invalid", nil)
    line_specs[2].callback(long_owner, nil)
    assert(#line_specs == 3 and not resolved and line_specs[3].preface:find("\n  Owner: @aaaa", 1, true)
      and not line_specs[3].preface:find(long_owner, 1, true),
      "a very long value is cut to fit a preface line: " .. tostring(resolved and resolved.stderr))
    -- The cut is visible: what the user confirms must not look complete.
    assert(line_specs[3].preface:match("\n(  Owner: @a+%.%.%.)\n") and #line_specs[3].preface:match("\n(  Owner: [^\n]*)") == 159
      and line_specs[1].label == "Matrix homeserver URL" and not line_specs[3].preface:find("Homeserver: [^\n]*%.%.%.\n"),
      "a cut summary line ends with ... inside the limit, and an uncut line has no mark")
    line_specs[3].callback("N", nil)

    -- Long paths need a middle cut so the owner can still identify the file.
    local saved_paths = remuda._butler_matrix_paths
    local long_prefix = "/tmp/" .. string.rep("long-directory/", 12)
    remuda._butler_matrix_paths = { token_path = long_prefix .. "remuda/butler/token",
      config_path = long_prefix .. "remuda/butler/config" }
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    matrix.cli({ "matrix", "setup" })
    line_specs[1].callback("http://matrix.invalid", nil)
    line_specs[2].callback("@alice:example.org", nil)
    local summary = line_specs[3].preface
    local config_cut = summary:find("...", 1, true)
    local config_tail = summary:find("remuda/butler/config", 1, true)
    assert(summary:find(long_prefix:sub(1, 12), 1, true)
      and config_cut and config_tail and config_cut < config_tail and #summary <= 32 * 200,
      "a long path summary keeps a leading directory and the trailing config filename: " .. tostring(summary))
    local output_line = summary:match("\n(  Save private token and config files in: [^\n]*)")
    assert(output_line and output_line:find("...", 1, true)
      and output_line:match("remuda/butler$"),
      "the output directory summary keeps its trailing directory names: " .. tostring(summary))
    line_specs[3].callback("N", nil)
    remuda._butler_matrix_paths = saved_paths

    -- A core without preface (older daemons ignore it silently) keeps the
    -- summary in the label, as before.
    local supported = matrix.prompt_preface_supported
    matrix.prompt_preface_supported = function() return false end
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    local legacy_ok, legacy_error = pcall(function()
      matrix.cli({ "matrix", "setup" })
      line_specs[1].callback("http://matrix.invalid", nil)
      line_specs[2].callback("@alice:example.org", nil)
      assert(#line_specs == 3 and line_specs[3].preface == nil
        and line_specs[3].question:find("^Matrix setup will:\n  Homeserver: ")
        and line_specs[3].question:match("\n([^\n]*)$") == "Continue? Type Y to continue, or N to cancel",
        "a core without preface keeps the summary in the label")
      line_specs[3].callback("N", nil)
    end)
    matrix.prompt_preface_supported = supported
    assert(legacy_ok, legacy_error)
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    matrix.cli({ "matrix", "setup" })
    line_specs[1].callback("http://matrix.invalid", nil)
    line_specs[2].callback("@alice:example.org", nil)
  end
  assert(not line_specs[3].label:find("HTTPS", 1, true),
    "an http wizard summary should show no HTTPS trust line")
  assert(line_specs[3].default == "N", "wizard confirmation should default to no")
  line_specs[3].callback("n", nil)
  assert(resolved and resolved.status == 1 and resolved.stderr:find("Nothing was written.", 1, true)
    and select(2, resolved.stderr:gsub("Next:", "")) == 1
    and #requests == 0 and #prompt_specs == 0,
    "declining the summary should stop before registration or network work")

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("http://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  line_specs[3].callback("Y", nil)
  assert(#prompt_specs == 1 and prompt_specs[1].label
    == "Registration token for http://matrix.invalid, from its admin (hidden). This is not an access token"
    and #requests == 0 and not resolved,
    "confirming the summary should enter the existing hidden registration-token flow")
  local wizard_bot = assert(line_specs[3].label:match("Bot: (@%S+)"), "wizard summary should name the bot")
  -- This case is about the files a wizard writes: it runs with no OS secure store.
  -- wizard_saved holds matrix.status and remuda.system: this function is at Lua's limit of 200 locals.
  local wizard_relay, wizard_config, wizard_saved = matrix.relay, remuda._butler_matrix_config,
    { status = matrix.status, system = remuda.system }
  remuda.system = nil
  matrix.relay = { stop = function() end, start = function() return true end }
  matrix.status = function(_, callback) callback({}) end
  prompt_specs[1].callback("wizard-registration-token", nil)
  requests[1].callback({ status = 401,
    body = '{"session":"wizard-session","flows":[{"stages":["m.login.registration_token"]}]}' })
  requests[2].callback({ status = 200,
    body = '{"access_token":"wizard-access-token","user_id":"' .. wizard_bot .. '"}' })
  requests[3].callback({ status = 200, body = '{"user_id":"' .. wizard_bot .. '"}' })
  requests[4].callback({ status = 200, body = '{"room_id":"!wizard-home:example.org"}' })
  matrix.relay, matrix.status, remuda.system = wizard_relay, wizard_saved.status, wizard_saved.system
  assert(resolved and resolved.status == 0 and read(default_paths.config_path):find("\nrooms=open\n", 1, true),
    "the confirmed wizard should write rooms=open to the config")
  for _, path in ipairs({ default_paths.token_path, default_paths.config_path,
    default_paths.config_path:gsub("/config$", "/password") }) do os.remove(path) end
  remuda._butler_matrix_config = wizard_config

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("https://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  assert(#line_specs == 3
    and line_specs[3].label == "HTTPS trust: press Enter to use this system's trusted certificates, "
      .. "or enter a 64-character SHA-256 certificate pin or an absolute CA file path",
    "HTTPS setup should offer system trust on Enter, or a certificate pin or CA file: "
      .. tostring(line_specs[3] and line_specs[3].label))
  line_specs[3].callback(string.rep("a", 64), nil)
  assert(#line_specs == 4 and line_specs[4].label:find("HTTPS certificate pin: " .. string.rep("a", 64), 1, true)
    and line_specs[4].label:find("Continue? Type Y", 1, true),
    "the HTTPS summary should show the validated trust pin before confirmation")
  line_specs[4].callback("N", nil)
  assert(resolved and resolved.status == 1 and #requests == 0 and #prompt_specs == 0,
    "declining an HTTPS wizard should not start registration")

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("https://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  line_specs[3].callback("", nil)
  assert(#line_specs == 4 and not resolved
    and line_specs[4].label:find("\n  HTTPS trust: this system's trusted certificates\n", 1, true)
    and not line_specs[4].label:find("HTTPS certificate pin", 1, true)
    and not line_specs[4].label:find("HTTPS CA file", 1, true)
    and line_specs[4].label:find("Continue? Type Y", 1, true),
    "Enter at the HTTPS trust prompt should use system trust: no pin, no CA file: "
      .. tostring(resolved and resolved.stderr))
  line_specs[4].callback("Y", nil)
  prompt_specs[1].callback("wizard-registration-token", nil)
  assert(#requests == 1 and requests[1].pin == nil and requests[1].ca_file == nil
    and requests[1].pin_only ~= true,
    "a system-trust wizard should send its first request with no pin and no CA file")

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("https://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  local bad_ca_path = root .. "/missing\nca.pem"
  line_specs[3].callback(bad_ca_path, nil)
  assert(resolved and not resolved.stderr:find(bad_ca_path, 1, true)
    and resolved.stderr:find(bad_ca_path:gsub("\n", " "), 1, true),
    "wizard validation errors should sanitize control characters from entered paths")

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("https://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  line_specs[3].callback(nil, nil)
  assert(resolved and resolved.status == 1 and resolved.stderr:find("Nothing was written.", 1, true)
    and select(2, resolved.stderr:gsub("Next:", "")) == 1 and #requests == 0,
    "a non-string HTTPS trust answer should fail safely instead of throwing")
  assert(resolved.stderr:find("The HTTPS trust answer must be Enter (this system's trusted certificates), "
    .. "a certificate pin or a CA file path.", 1, true),
    "the refused HTTPS trust answer should name Enter as a choice: " .. resolved.stderr)

  write(default_paths.token_path, "existing default token")
  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("http://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  assert(resolved and resolved.stderr:find("output file already exists", 1, true)
    and resolved.stderr:match("([^\n]+)\n$") == "Next: back up or move the existing Matrix setup files, then rerun remuda butler matrix setup.",
    "an existing output refusal should end with an actionable wizard next step")
  os.remove(default_paths.token_path)

  local prompt_output = root .. "/prompted-registration"
  assert(real_mkdir_new(prompt_output))
  local prompt_token = "prompted-registration-token"

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("ftp://matrix.invalid", nil)
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("Matrix setup arguments", 1, true) == nil
    and resolved.stderr:find("must be an absolute http:// or https:// URL", 1, true)
    and #line_specs == 1 and #requests == 0,
    "the wizard should reject an invalid homeserver URL before asking for more values: "
      .. tostring(resolved and resolved.stderr) .. " line prompts=" .. tostring(#line_specs))

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("http://matrix.invalid", nil)
  line_specs[2].callback("alice", nil)
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("is not a Matrix user ID", 1, true)
    and #line_specs == 2 and #requests == 0,
    "the wizard should reject a malformed owner MXID before continuing")

  local old_pending = remuda.pending
  remuda.pending = function()
    return { resolve = function(_, status, stdout, stderr)
      resolved = { status = status, stdout = stdout, stderr = stderr }
    end }
  end
  resolved = nil
  matrix.cli({ "matrix", "setup" })
  remuda.pending = old_pending
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("needs a Remuda core with prompt_line", 1, true)
    and select(2, resolved.stderr:gsub("Next:", "")) == 1,
    "an older core without prompt_line should refuse the wizard with an upgrade hint")

  for _, prompt_error in ipairs({ "not_a_terminal", "too_long", "cancelled" }) do
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    wizard_reply = matrix.cli({ "matrix", "setup" })
    line_specs[1].callback(nil, prompt_error)
    assert(resolved and resolved.status == 1 and resolved.stderr:find("Nothing was written.", 1, true)
      and select(2, resolved.stderr:gsub("Next:", "")) == 1 and #requests == 0,
      "wizard prompt errors should refuse safely: " .. prompt_error)
  end

  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("https://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  line_specs[3].callback(ca_file, nil)
  assert(#line_specs == 4 and line_specs[4].label:find("HTTPS CA file: " .. ca_file, 1, true)
    and line_specs[4].label:find("Continue? Type Y", 1, true),
    "the wizard should validate and summarize an HTTPS CA file path")
  line_specs[4].callback("N", nil)
  assert(resolved and resolved.status == 1 and #requests == 0,
    "declining the CA-file wizard should not start registration")

  -- #182: a stock Mac has no HOSTNAME in the daemon and no hostname file (an
  -- older core: no remuda.hostname word).
  local nameless_getenv, nameless_io_open = os.getenv, io.open
  remuda.hostname = nil
  os.getenv = function(name)
    if name == "HOSTNAME" or name == "COMPUTERNAME" then return nil end
    return nameless_getenv(name)
  end
  io.open = function(path, mode)
    if path == "/etc/hostname" or path == "/var/run/hostname" then return nil, "no such file" end
    return nameless_io_open(path, mode)
  end
  local nameless_ok, nameless_error = pcall(function()
    assert(type(matrix.setup_default_bot) == "function"
      and matrix.setup_default_bot("@alice:example.org") == nil,
      "a machine with no name source has no default bot")
    local _, no_bot_error = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--register", "--dir", output })
    assert(no_bot_error and no_bot_error:find("cannot derive a bot account name from this computer", 1, true)
      and no_bot_error:find("\nNext: add --bot @butler-NAME:example.org", 1, true),
      "the flag form names --bot as the next step when no bot name can be derived: " .. tostring(no_bot_error))
    for _, bot_answer in ipairs({ "butler-mac", "@butler-mac:example.org" }) do
      requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
      wizard_reply = matrix.cli({ "matrix", "setup" })
      line_specs[1].callback("http://matrix.invalid", nil)
      line_specs[2].callback("@alice:example.org", nil)
      assert(#line_specs == 3 and not resolved and line_specs[3].label
        == "Butler bot name (for example butler-mac; it becomes @butler-mac:example.org)"
        and line_specs[3].default == nil,
        "the wizard asks for a bot name when none can be derived: " .. tostring(resolved and resolved.stderr))
      line_specs[3].callback(bot_answer, nil)
      assert(#line_specs == 4 and line_specs[4].label:find("\n  Bot: @butler-mac:example.org\n", 1, true)
        and line_specs[4].label:find("Continue? Type Y", 1, true),
        "the wizard summary shows the entered bot name: " .. bot_answer)
      line_specs[4].callback("N", nil)
    end
    for _, bad_answer in ipairs({ "", "bad name" }) do
      requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
      wizard_reply = matrix.cli({ "matrix", "setup" })
      line_specs[1].callback("http://matrix.invalid", nil)
      line_specs[2].callback("@alice:example.org", nil)
      line_specs[3].callback(bad_answer, nil)
      assert(#line_specs == 3 and resolved and resolved.status == 1
        and resolved.stderr:find("Nothing was written.", 1, true)
        and select(2, resolved.stderr:gsub("Next:", "")) == 1 and #requests == 0,
        "the wizard refuses a malformed or empty bot name: '" .. bad_answer .. "'")
    end
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    wizard_reply = matrix.cli({ "matrix", "setup" })
    line_specs[1].callback("https://matrix.invalid", nil)
    line_specs[2].callback("@alice:example.org", nil)
    assert(#line_specs == 3 and line_specs[3].label:find("Butler bot name", 1, true),
      "with no machine name an https wizard asks for the bot name first")
    line_specs[3].callback("butler-mac", nil)
    assert(#line_specs == 4 and line_specs[4].label:find("HTTPS trust: press Enter", 1, true),
      "the https wizard asks for trust after the bot name")
    line_specs[4].callback("", nil)
    assert(#line_specs == 5 and not resolved
      and line_specs[5].label:find("\n  Bot: @butler-mac:example.org\n", 1, true)
      and line_specs[5].label:find("\n  HTTPS trust: this system's trusted certificates\n", 1, true),
      "the summary shows the entered bot and system trust: " .. tostring(resolved and resolved.stderr))
    line_specs[5].callback("N", nil)
  end)
  os.getenv, io.open, remuda.hostname = nameless_getenv, nameless_io_open, pinned_hostname
  assert(nameless_ok, nameless_error)
  requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
  wizard_reply = matrix.cli({ "matrix", "setup" })
  line_specs[1].callback("http://matrix.invalid", nil)
  line_specs[2].callback("@alice:example.org", nil)
  assert(#line_specs == 3 and line_specs[3].label:find("Continue? Type Y", 1, true),
    "with a name source the wizard shows no bot prompt")
  line_specs[3].callback("N", nil)

  -- #207: on a core with remuda.hostname() that word is the ONLY name source;
  -- the daemon's HOSTNAME/COMPUTERNAME and the hostname files are not read.
  do -- scoped: this test function is at Lua's limit of 200 locals
  local word_getenv, word_hostname = os.getenv, remuda.hostname
  os.getenv = function(name)
    if name == "HOSTNAME" then return "daemon-env-name" end
    return word_getenv(name)
  end
  local word_ok, word_error = pcall(function()
    remuda.hostname = function() return "Jeongsoos-MacBook.local" end
    assert(matrix.setup_default_bot("@alice:example.org") == "@butler-jeongsoos-macbook-local:example.org",
      "the default bot comes from remuda.hostname, not from the daemon env: "
        .. tostring(matrix.setup_default_bot("@alice:example.org")))
    for label, word in pairs({
      refused = function() return nil, "refused" end,
      empty = function() return "" end,
      thrown = function() error("boom", 0) end,
      ["not a string"] = function() return 42 end,
    }) do
      remuda.hostname = word
      assert(matrix.setup_default_bot("@alice:example.org") == nil,
        "a core word that gives no name (" .. label .. ") gives no default bot, even with HOSTNAME set: "
          .. tostring(matrix.setup_default_bot("@alice:example.org")))
    end
    remuda.hostname = function() return nil, "refused" end
    requests, resolved, prompt_specs, line_specs = {}, nil, {}, {}
    wizard_reply = matrix.cli({ "matrix", "setup" })
    line_specs[1].callback("http://matrix.invalid", nil)
    line_specs[2].callback("@alice:example.org", nil)
    assert(#line_specs == 3 and not resolved and line_specs[3].label:find("Butler bot name", 1, true),
      "the wizard asks for a bot name when the core word gives none")
    line_specs[3].callback("butler-mac", nil)
    line_specs[4].callback("N", nil)
    -- An older core has no word: the env and file lookup stays.
    remuda.hostname = nil
    assert(matrix.setup_default_bot("@alice:example.org") == "@butler-daemon-env-name:example.org",
      "an older core (no remuda.hostname) keeps the env and file lookup")
  end)
  os.getenv, remuda.hostname = word_getenv, word_hostname
  assert(word_ok, word_error)
  end

  do
    -- A long homeserver must not push the hidden token prompt over core's
    -- 256-character line, with or without the "rejected" notice in front.
    local long_homeserver = "http://" .. string.rep("a", 60) .. "." .. string.rep("b", 60) .. "."
      .. string.rep("c", 60) .. ".invalid"
    requests, resolved, prompt_specs = {}, nil, {}
    matrix.cli({ "matrix", "setup", "--homeserver", long_homeserver, "--owner", "@alice:example.org",
      "--register", "--bot", "@butler-prompt:example.org", "--dir", prompt_output })
    assert(#prompt_specs == 1 and not resolved
      and prompt_specs[1].label:find("^Registration token for http://aaaa")
      and prompt_specs[1].label:find("from its admin (hidden). This is not an access token", 1, true)
      and #prompt_specs[1].label + #matrix.REJECTED_REGISTRATION_TOKEN + 1 <= 256,
      "a long homeserver is shortened in the hidden token prompt: " .. tostring(resolved and resolved.stderr))
    assert(prompt_specs[1].label:find("^Registration token for http://a+%.b+%.%.%., from its admin"),
      "the shortened homeserver ends with ... : " .. prompt_specs[1].label)
  end

  requests, resolved, prompt_specs = {}, nil, {}
  local prompt_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--bot", "@butler-prompt:example.org",
    "--dir", prompt_output })
  assert(prompt_reply and pending_timeout == 300 and #prompt_specs == 1 and not resolved,
    "registration setup should request its token before starting network work")
  assert(prompt_specs[1].label == "Registration token for http://matrix.invalid, from its admin (hidden). This is not an access token",
    "registration prompt should explain which token is needed")
  for attempt = 1, 3 do
    local attempt_token = prompt_token .. tostring(attempt)
    prompt_specs[attempt].callback("  " .. attempt_token .. "  \nignored", nil)
    local initial_index = (attempt - 1) * 2 + 1
    assert(#requests == initial_index and requests[initial_index].url == "http://matrix.invalid/_matrix/client/v3/register",
      "a prompted token should start the existing registration flow")
    requests[initial_index].callback({ status = 401,
      body = '{"session":"prompt-session-' .. tostring(attempt)
        .. '","flows":[{"stages":["m.login.registration_token"]}]}' })
    local token_index = initial_index + 1
    local token_request = request_json(requests[token_index])
    assert(token_request.auth and token_request.auth.type == "m.login.registration_token"
      and token_request.auth.token == attempt_token
      and token_request.auth.session == "prompt-session-" .. tostring(attempt)
      and not requests[token_index].url:find(attempt_token, 1, true)
      and not requests[token_index].headers.Authorization,
      "the trimmed prompted token should reach only the registration auth request")
    requests[token_index].callback({ status = 403,
      body = '{"errcode":"M_FORBIDDEN","error":"' .. attempt_token .. ' rejected"}' })
    if attempt < 3 then
      assert(not resolved and #prompt_specs == attempt + 1,
        "a rejected registration token should prompt again up to three total attempts")
      assert(prompt_specs[attempt + 1].label
        == "The server rejected that registration token. Nothing was created or written. "
          .. "Registration token for http://matrix.invalid, from its admin (hidden). This is not an access token",
        "the retry notice should be separated from the prompt label with a space")
    end
  end
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("The server rejected that registration token. Nothing was created or written.", 1, true)
    and resolved.stderr:find("Next: rerun with --registration-token-file PATH", 1, true)
    and not resolved.stderr:find(prompt_token, 1, true)
    and #requests == 6 and #prompt_specs == 3,
    "three token rejections should stop safely without exposing a token")

  prompt_specs, requests, resolved = {}, {}, nil
  local disabled_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--bot", "@butler-disabled:example.org",
    "--dir", prompt_output })
  assert(disabled_reply and #prompt_specs == 1)
  local disabled_token = "never-sent-registration-token"
  prompt_specs[1].callback(disabled_token, nil)
  assert(#requests == 1 and not request_json(requests[1]).auth,
    "the first register request must not send the registration token")
  requests[1].callback({ status = 403, body = '{"errcode":"M_FORBIDDEN","error":"Registration has been disabled"}' })
  assert(resolved and resolved.status == 1 and #prompt_specs == 1
    and resolved.stderr:find("Account registration is disabled on this server. Nothing was created or written. Next: ask the server admin for a bot account, then rerun with --token-file PATH (the bot access token).", 1, true)
    and not resolved.stderr:find(disabled_token, 1, true),
    "a 403 before token submission should report disabled registration without prompting again")

  prompt_specs, requests, resolved = {}, {}, nil
  local drift_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--bot", "@butler-drift:example.org",
    "--dir", prompt_output })
  assert(drift_reply and #prompt_specs == 1)
  prompt_specs[1].callback("first-prompt-token", nil)
  requests[1].callback({ status = 400, body = '{"errcode":"M_USER_IN_USE"}' })
  assert(request_json(requests[2]).username == "butler-drift-2")
  requests[2].callback({ status = 401,
    body = '{"session":"drift-session","flows":[{"stages":["m.login.registration_token"]}]}' })
  requests[3].callback({ status = 403, body = '{"errcode":"M_FORBIDDEN"}' })
  assert(#prompt_specs == 2 and not resolved)
  prompt_specs[2].callback("second-prompt-token", nil)
  assert(request_json(requests[4]).username == "butler-drift",
    "a new token attempt should restart account-name selection from the original bot ID")

  prompt_specs, requests, resolved = {}, {}, nil
  local prompt_pending = remuda.pending
  remuda.pending = function(options)
    pending_timeout = options and options.timeout
    return { resolve = function(_, status, stdout, stderr)
      resolved = { status = status, stdout = stdout, stderr = stderr }
    end }
  end
  local old_core_ok, old_core_reply = pcall(matrix.cli, { "matrix", "setup",
    "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
    "--register", "--bot", "@butler-old-core:example.org", "--dir", prompt_output })
  remuda.pending = prompt_pending
  assert(old_core_ok and old_core_reply and resolved and resolved.status == 1
    and resolved.stderr:find("Nothing was written.", 1, true)
    and resolved.stderr:find("Next: rerun with --registration-token-file PATH (this remuda core has no hidden prompt; upgrade with remuda upgrade)", 1, true),
    "an older core without prompt_secret should fail with a clear upgrade hint")

  for _, prompt_error in ipairs({ "not_a_terminal", "refused", "too_long", "cancelled" }) do
    prompt_specs, requests, resolved = {}, {}, nil
    local error_output = root .. "/prompt-error-" .. prompt_error
    local error_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--register", "--bot", "@butler-error:example.org",
      "--dir", error_output })
    assert(error_reply and #prompt_specs == 1 and not resolved,
      "registration setup should be pending while the hidden prompt is active")
    local leaked = "secret-from-" .. prompt_error
    prompt_specs[1].callback(leaked, prompt_error)
    assert(resolved and resolved.status == 1
      and resolved.stderr:find("Nothing was written.", 1, true)
      and (prompt_error == "cancelled" or prompt_error == "refused"
        or resolved.stderr:find("Next: rerun with --registration-token-file PATH", 1, true))
      and not resolved.stderr:find(leaked, 1, true)
      and #requests == 0,
      "prompt errors should abort without writing or exposing the attempted token")
    if prompt_error == "not_a_terminal" then
      assert(resolved.stderr:find("needs a terminal", 1, true),
        "a non-terminal prompt failure should explain that a terminal is required")
    elseif prompt_error == "cancelled" or prompt_error == "refused" then
      assert(resolved.stderr:find("The registration token prompt was cancelled.", 1, true)
        and resolved.stderr:find("Next: remuda butler matrix setup", 1, true)
        and not resolved.stderr:find("--registration-token-file", 1, true),
        "cancelling the registration prompt should point back to Matrix setup")
    end
    assert(read(error_output .. "/token") == nil and read(error_output .. "/config") == nil,
      "prompt errors must leave setup files unwritten")
  end
  prompt_specs, requests, resolved = {}, {}, nil
  local empty_output = root .. "/prompt-empty"
  local empty_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--bot", "@butler-empty:example.org",
    "--dir", empty_output })
  assert(empty_reply and #prompt_specs == 1 and not resolved,
    "registration setup should start with a hidden prompt")
  for attempt = 1, 3 do
    prompt_specs[attempt].callback(" \t\r\n ", nil)
    if attempt < 3 then
      assert(not resolved and #prompt_specs == attempt + 1,
        "an empty token answer should ask again and consume one of the three tries")
      assert(prompt_specs[attempt + 1].label:find("The registration token was empty.", 1, true),
        "the retry prompt should explain that the registration token is empty")
    end
  end
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("The registration token was empty.", 1, true)
    and resolved.stderr:find("Nothing was written.", 1, true)
    and resolved.stderr:find("Next: rerun with --registration-token-file PATH", 1, true)
    and #prompt_specs == 3 and #requests == 0,
    "three empty answers should stop without network work and show safe guidance")
  assert(read(empty_output .. "/token") == nil and read(empty_output .. "/config") == nil,
    "empty prompted answers must leave setup files unwritten")

  local real_write_atomic, atomic_writes = remuda.fs.write_atomic, {}
  local setup_http = remuda.http
  remuda.fs.write_atomic = function(path, contents, opts)
    atomic_writes[#atomic_writes + 1] = { path = path, private = opts and opts.private }
    return real_write_atomic(path, contents, opts)
  end
  local real_status = matrix.status
  matrix.status = function(_, callback)
    assert(read(output .. "/token") == "temporary-access-token\n"
      and read(output .. "/config"), "setup must write credentials before checking status")
    callback({ status = 200, json = { user_id = "@butler-demo:example.org",
      joined_rooms = { "!home:example.org", "!all:example.org" } } })
    return { cancel = function() end }
  end
  local registration_output = root .. "/registered-output"
  assert(remuda.fs.mkdir_new(registration_output))
  local requested_random_length
  local password_status = matrix.status
  matrix.status = function(_, callback)
    local generated_password = read(registration_output .. "/password")
    assert(generated_password and #generated_password == 44
      and generated_password:sub(-1) == "\n"
      and read(registration_output .. "/token") == "registered-access-token\n",
      "registration must persist its generated password and access token before status")
    callback({ status = 200, json = { user_id = "@butler-demo-2:example.org",
      joined_rooms = { "!registered-home:example.org" } } })
    return { cancel = function() end }
  end
  local no_rng_output = root .. "/no-secure-random"
  local real_io_open = io.open
  remuda._test_saved_random_bytes = remuda.random_bytes
  remuda.random_bytes = function(n)
    requested_random_length = n
    return string.rep(string.char(251), n)
  end
  io.open = function(path, mode)
    if path == "/dev/urandom" then return nil, "simulated unavailable random source" end
    return real_io_open(path, mode)
  end
  requests, resolved = {}, nil
  matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-random-api:example.org", "--dir", root .. "/random-api-output" })
  assert(#requests == 1 and requests[1].url:match("/register$"),
    "registration should reach the network when remuda.random_bytes is available")
  assert(type(request_json(requests[1]).password) == "string"
    and #request_json(requests[1]).password == 43
    and request_json(requests[1]).password:match("^[%w_-]+$")
    and requested_random_length == 32,
    "registration should make a base64url password from 32 remuda.random_bytes bytes")
  remuda.random_bytes = nil
  requests, resolved = {}, nil
  local no_rng_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-no-rng:example.org", "--dir", no_rng_output })
  io.open = real_io_open
  assert(no_rng_reply and resolved and resolved.status == 1
    and pending_timeout == 90
    and resolved.stderr:find("This system has no secure random source for a bot password. Next: create a private password file, then rerun with --password-file PATH. PowerShell:", 1, true)
    and resolved.stderr:find("PowerShell: [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24)) | Set-Content -NoNewline FILE. POSIX:", 1, true)
    and resolved.stderr:find("POSIX: umask 077; head -c 24 /dev/urandom | base64 > FILE. Keep the file private.", 1, true)
    and #requests == 0
    and read(no_rng_output .. "/token") == nil
    and read(no_rng_output .. "/password") == nil
    and read(no_rng_output .. "/config") == nil,
    "registration must fail closed without secure randomness before network or file writes: "
      .. tostring(resolved and resolved.stderr))
  local no_rng_dir_created = remuda.fs.mkdir_new(no_rng_output)
  assert(no_rng_dir_created, "secure-random failure must not create the output directory")
  os.remove(no_rng_output)

  for _, bad in ipairs({ function() return string.rep("x", 31) end, function() return 42 end, function() error("boom") end }) do
    remuda.random_bytes = bad
    io.open = function(path, mode)
      if path == "/dev/urandom" then return nil, "simulated unavailable random source" end
      return real_io_open(path, mode)
    end
    requests, resolved = {}, nil
    matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--register", "--registration-token-file",
      registration_token_file, "--bot", "@butler-bad-rng:example.org", "--dir", root .. "/bad-rng-output" })
    io.open = real_io_open
    assert(#requests == 0 and resolved and resolved.status == 1
      and resolved.stderr:find("no secure random source", 1, true),
      "a short, wrong-type or erroring remuda.random_bytes must fail closed when urandom is absent")
  end
  remuda.random_bytes = nil

  local short_rng_output = root .. "/short-secure-random"
  remuda.random_bytes = nil
  io.open = function(path, mode)
    if path == "/dev/urandom" then
      return { read = function() return string.rep("x", 31) end, close = function() end }
    end
    return real_io_open(path, mode)
  end
  requests, resolved = {}, nil
  matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-short-rng:example.org", "--dir", short_rng_output })
  io.open = real_io_open
  assert(resolved and resolved.status == 1
    and resolved.stderr:find("This system has no secure random source for a bot password", 1, true)
    and #requests == 0 and read(short_rng_output .. "/password") == nil,
    "a short secure-random read must also fail closed before network or file writes")
  local short_rng_dir_created = remuda.fs.mkdir_new(short_rng_output)
  assert(short_rng_dir_created, "short secure-random read must not create the output directory")
  os.remove(short_rng_output)

  io.open = function(path, mode)
    if path == "/dev/urandom" then
      return {
        read = function(_, count)
          requested_random_length = count
          return string.rep(string.char(251), count)
        end,
        close = function() end,
      }
    end
    return real_io_open(path, mode)
  end
  requests, resolved = {}, nil
  local registration_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-demo:example.org", "--dir", registration_output })
  assert(registration_reply and #requests == 1)
  local first_registration = request_json(requests[1])
  assert(first_registration.username == "butler-demo"
    and first_registration.inhibit_login == false
    and #first_registration.password == 43
    and first_registration.password:match("^[%w_-]+$")
    and requested_random_length == 32,
    "registration should make a base64url password from 32 random bytes")
  local generated_password = first_registration.password
  requests[1].callback({ status = 400,
    body = '{"errcode":"M_USER_IN_USE","error":"private collision detail"}' })
  assert(#requests == 2, "an occupied bot name should retry registration")
  local retry_registration = request_json(requests[2])
  assert(retry_registration.username == "butler-demo-2"
    and retry_registration.password == generated_password,
    "registration collision retries should append -2 and reuse the generated password")
  requests[2].callback({ status = 401,
    body = '{"session":"retry-session","flows":[{"stages":["m.login.registration_token"]}]}' })
  assert(#requests == 3)
  local token_auth = request_json(requests[3])
  assert(token_auth.username == "butler-demo-2"
    and token_auth.auth.type == "m.login.registration_token"
    and token_auth.auth.session == "retry-session"
    and token_auth.auth.token == "homeserver-registration-token")
  requests[3].callback({ status = 200,
    body = '{"access_token":"registered-access-token","user_id":"@butler-demo-2:example.org"}' })
  assert(#requests == 4 and requests[4].url:match("/account/whoami$"),
    "registration must continue through the normal whoami verification")
  assert(requests[4].headers.Authorization == "Bearer registered-access-token")
  requests[4].callback({ status = 200, body = '{"user_id":"@butler-demo-2:example.org"}' })
  assert(#requests == 5 and requests[5].url:match("/createRoom$"),
    "registration must continue to create the HOME room and invite the owner")
  assert(requests[5].body:find("@alice:example.org", 1, true)
    and not requests[5].body:find("m.room.encryption", 1, true))
  requests[5].callback({ status = 200, body = '{"room_id":"!registered-home:example.org"}' })
  assert(resolved and resolved.status == 0
    and not resolved.stdout:find("homeserver-registration-token", 1, true)
    and not resolved.stdout:find(generated_password, 1, true)
    and not resolved.stdout:find("registered-access-token", 1, true)
    and resolved.stdout:find(registration_output .. "/password", 1, true)
    and not resolved.stdout:find("was not copied", 1, true),
    "registration success should report the private password file path without any secret")
  assert(read(registration_output .. "/password") == generated_password .. "\n"
    and read(registration_output .. "/token") == "registered-access-token\n"
    and read(registration_output .. "/config"):find("@butler-demo-2:example.org", 1, true),
    "registration setup should persist generated credentials and the selected bot ID")
  assert(#atomic_writes == 3 and atomic_writes[1].private
    and atomic_writes[2].private and atomic_writes[3].private,
    "registration token, generated password, and config must use private atomic writes")
  matrix.status = password_status
  io.open = real_io_open
  remuda.random_bytes = remuda._test_saved_random_bytes
  remuda._test_saved_random_bytes = nil
  requests, resolved, atomic_writes = {}, nil, {}
  os.remove(registration_output .. "/token")
  os.remove(registration_output .. "/password")
  os.remove(registration_output .. "/config")
  os.remove(registration_output)

  local chosen_output = root .. "/chosen-password-output"
  assert(remuda.fs.mkdir_new(chosen_output))
  local chosen_status = matrix.status
  matrix.status = function(_, callback)
    assert(read(chosen_output .. "/password") == nil
      and read(chosen_output .. "/token") == "chosen-access-token\n",
      "the access token, and no copy of the chosen password, should be saved before status")
    callback({ status = 200, json = { user_id = "@butler-chosen:example.org",
      joined_rooms = { "!chosen-home:example.org" } } })
    return { cancel = function() end }
  end
  local secure_random_attempts = 0
  io.open = function(path, mode)
    if path == "/dev/urandom" then
      secure_random_attempts = secure_random_attempts + 1
      return nil, "chosen password should not need generated randomness"
    end
    return real_io_open(path, mode)
  end
  requests, resolved = {}, nil
  local chosen_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--password-file", password, "--bot", "@butler-chosen:example.org",
    "--dir", chosen_output })
  assert(chosen_reply and #requests == 1 and requests[1].url:match("/register$"))
  local chosen_initial = request_json(requests[1])
  assert(chosen_initial.password == "password-secret" and chosen_initial.username == "butler-chosen",
    "--register --password-file should submit the caller's chosen password")
  requests[1].callback({ status = 401,
    body = '{"session":"chosen-session","flows":[{"stages":["m.login.registration_token"]}]}' })
  local chosen_auth = request_json(requests[2])
  assert(chosen_auth.password == "password-secret"
    and chosen_auth.auth.token == "homeserver-registration-token"
    and chosen_auth.auth.session == "chosen-session")
  requests[2].callback({ status = 200,
    body = '{"access_token":"chosen-access-token","user_id":"@butler-chosen:example.org"}' })
  requests[3].callback({ status = 200, body = '{"user_id":"@butler-chosen:example.org"}' })
  requests[4].callback({ status = 200, body = '{"room_id":"!chosen-home:example.org"}' })
  local chosen_start_line = "Next: REMUDA_BUTLER_TOKEN='" .. chosen_output .. "/token'"
    .. " REMUDA_BUTLER_CONFIG='" .. chosen_output .. "/config' remuda -s matrix-test daemon"
  assert(resolved and resolved.status == 0
    and resolved.stdout:find("Accept the invite in Element before starting this separate Butler.", 1, true)
    and resolved.stdout:match("([^\n]+)\n$") == chosen_start_line
    and not resolved.stdout:find("password-secret", 1, true)
    and not resolved.stdout:find("homeserver-registration-token", 1, true)
    and not resolved.stdout:find("chosen-access-token", 1, true)
    and not resolved.stdout:find(chosen_output .. "/password", 1, true)
    and resolved.stdout:find("\nThe password you supplied was not copied.\n", 1, true)
    and read(chosen_output .. "/password") == nil
    and secure_random_attempts == 0,
    "chosen-password registration must not save or print a copy of the password, and should print a real next step")
  assert(#atomic_writes == 2 and atomic_writes[1].private and atomic_writes[2].private,
    "only the token and config are written, both privately; the chosen password stays with its owner")
  io.open = real_io_open
  matrix.status = chosen_status
  requests, resolved, atomic_writes = {}, nil, {}
  os.remove(chosen_output .. "/token")
  os.remove(chosen_output .. "/config")
  os.remove(chosen_output)

  do -- --password-cmd: the bot password is a program's stdout and is never saved
    local cmd_output = root .. "/password-cmd-output"
    assert(remuda.fs.mkdir_new(cmd_output))
    local saved_run, saved_fail, saved_status = remuda.process.run, remuda.fail, matrix.status
    local saved_find = remuda._butler_system.find_command
    remuda._butler_system.find_command = function(name)
      return name == "op" and "/resolved/op.cmd" or nil
    end
    local runs, run_result = {}, nil
    remuda.process.run = function(spec)
      runs[#runs + 1] = spec
      if type(run_result) == "string" then error(run_result) end
      return run_result
    end
    remuda.fail = function(message) return message end
    matrix.status = function(_, callback)
      callback({ status = 200, json = { user_id = "@butler-cmd:example.org",
        joined_rooms = { "!cmd-home:example.org" } } })
      return { cancel = function() end }
    end
    local function cmd_args(...)
      local values = { "--homeserver", "http://matrix.invalid", "--owner", "@alice:example.org",
        "--bot", "@butler-cmd:example.org", "--dir", cmd_output }
      for _, value in ipairs({ ... }) do values[#values + 1] = value end
      return values
    end
    local function cmd_cli(...)
      local values = cmd_args(...)
      table.insert(values, 1, "setup")
      table.insert(values, 1, "matrix")
      return matrix.cli(values)
    end
    local op = { "op", "read", "--no-newline", "op://Vault/Item/password" }
    local function nothing_written()
      return read(cmd_output .. "/password") == nil and read(cmd_output .. "/token") == nil
        and read(cmd_output .. "/config") == nil and #atomic_writes == 0
    end
    local function cmd_refused(result, label, ...)
      runs, run_result, requests, resolved, atomic_writes = {}, result, {}, nil, {}
      local message = tostring(cmd_cli("--password-cmd", table.unpack(op)))
      assert(#requests == 0 and nothing_written(),
        label .. " must stop before any network request or file write")
      for _, fragment in ipairs({ ... }) do
        assert(message:find(fragment, 1, true),
          label .. " should say '" .. fragment .. "': " .. message)
      end
      assert(message:find("op", 1, true) and message:find("Next:", 1, true),
        label .. " should name the program and give a next step: " .. message)
      assert(not message:find("leaky", 1, true) and not message:find("op://", 1, true)
        and message:find(" op ", 1, true) and not message:find("/resolved", 1, true),
        label .. " must not echo the command's output or its arguments: " .. message)
      return message
    end

    local failed = cmd_refused({ code = 3, stdout = "leaky-stdout\n", stderr = "leaky-stderr",
      timed_out = false }, "a failing --password-cmd")
    assert(failed:match("exit[^\n]*3"), "a failing --password-cmd should report its exit status: " .. failed)
    cmd_refused({ code = nil, stdout = "leaky-stdout", stderr = "", timed_out = true },
      "a slow --password-cmd", "timed out")
    cmd_refused({ code = 0, stdout = "\n", stderr = "leaky-stderr", timed_out = false },
      "a silent --password-cmd", "empty")
    cmd_refused("leaky os error 2", "an unrunnable --password-cmd")

    for _, other in ipairs({ { "--password-file", password }, { "--token-file", token } }) do
      runs, requests, atomic_writes = {}, {}, {}
      run_result = { code = 0, stdout = "cmd-secret-pw\n", stderr = "", timed_out = false }
      local message = tostring(cmd_cli(other[1], other[2], "--password-cmd", table.unpack(op)))
      assert(message:find(other[1], 1, true) and message:find("--password-cmd", 1, true),
        "--password-cmd and " .. other[1] .. " should be refused together by name: " .. message)
      assert(#runs == 0 and #requests == 0 and nothing_written(),
        "a refused option pair must not run the command, reach the network, or write files")
      assert(not message:find("cmd-secret-pw", 1, true))
    end
    runs = {}
    local _, no_program = matrix.setup_prepare(cmd_args("--password-cmd"))
    assert(tostring(no_program):find("--password-cmd requires a", 1, true) and #runs == 0,
      "--password-cmd needs a program: " .. tostring(no_program))
    local _, cmd_no_bot = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--dir", cmd_output, "--password-cmd", "op" })
    assert(tostring(cmd_no_bot):find("--bot is required when using --password-cmd", 1, true),
      "--password-cmd without --register needs --bot: " .. tostring(cmd_no_bot))

    runs = {}
    local _, cmd_retry = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--bot", "@butler-cmd:example.org", "--password-cmd", "op", "read",
      "op://Vault/It'em/password" })
    for _, destination in ipairs({ "--default", '--dir "$HOME/.config/remuda/matrix-test"' }) do
      assert(tostring(cmd_retry):find(" --bot '@butler-cmd:example.org' " .. destination
        .. " --password-cmd 'op' 'read' 'op://Vault/It'\\''em/password'\n", 1, true),
        "the retry line should keep --password-cmd and its quoted arguments last: " .. tostring(cmd_retry))
    end
    assert(#runs == 0, "a setup that cannot proceed must not run the password command")

    runs = {}
    local taken_dir = root .. "/cmd-taken"
    remuda.fs.mkdir_new(taken_dir)
    local taken = assert(io.open(taken_dir .. "/token", "wb")); taken:write("old"); taken:close()
    local _, cmd_taken = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--bot", "@butler-cmd:example.org", "--dir", taken_dir,
      "--password-cmd", "op", "read", "x" })
    assert(tostring(cmd_taken):find("output file already exists", 1, true) and #runs == 0,
      "an existing-file refusal must not run the password command: " .. tostring(cmd_taken))

    -- Without --register the command's output is the login password.
    runs, requests, resolved, atomic_writes = {}, {}, nil, {}
    run_result = { code = 0, stdout = "cmd-secret-pw\n", stderr = "", timed_out = false }
    local login_plan, login_error = matrix.setup_prepare(cmd_args("--password-cmd", "security",
      "find-generic-password", "-s", "butler-bot", "-w"))
    assert(login_plan, "--password-cmd should work without --register: " .. tostring(login_error))
    assert(#runs == 1 and runs[1].argv[1] == "security" and runs[1].argv[5] == "-w",
      "a program that is not found by name should be run unchanged")
    matrix.setup_network(login_plan, function() end)
    assert(#requests == 1 and requests[1].url:match("/login$")
      and request_json(requests[1]).password == "cmd-secret-pw",
      "--password-cmd should log in with the command's output")

    -- With --register it is the new account's password, and no copy is saved.
    runs, requests, resolved, atomic_writes = {}, {}, nil, {}
    run_result = { code = 0, stdout = "  cmd-secret-pw \r\nignored\n", stderr = "", timed_out = false }
    assert(cmd_cli("--register", "--registration-token-file", registration_token_file,
      "--password-cmd", table.unpack(op)))
    assert(#runs == 1 and type(runs[1].argv) == "table" and #runs[1].argv == #op
      and runs[1].timeout == 10, "--password-cmd should run once, as an argv list, with a 10s limit")
    assert(runs[1].argv[1] == "/resolved/op.cmd", "--password-cmd should run the program found by name")
    for index = 2, #op do
      assert(runs[1].argv[index] == op[index], "--password-cmd should pass every remaining argument unchanged")
    end
    assert(#requests == 1 and requests[1].url:match("/register$")
      and request_json(requests[1]).password == "cmd-secret-pw",
      "--register --password-cmd should submit the trimmed first line of the command's output, like a password file")
    requests[1].callback({ status = 401,
      body = '{"session":"cmd-session","flows":[{"stages":["m.login.registration_token"]}]}' })
    assert(request_json(requests[2]).password == "cmd-secret-pw")
    requests[2].callback({ status = 200,
      body = '{"access_token":"cmd-access-token","user_id":"@butler-cmd:example.org"}' })
    requests[3].callback({ status = 200, body = '{"user_id":"@butler-cmd:example.org"}' })
    requests[4].callback({ status = 200, body = '{"room_id":"!cmd-home:example.org"}' })
    assert(resolved and resolved.status == 0
      and not (resolved.stdout .. (resolved.stderr or "")):find("cmd-secret-pw", 1, true)
      and not resolved.stdout:find(cmd_output .. "/password", 1, true)
      and resolved.stdout:find("\nThe password you supplied was not copied.\n", 1, true),
      "--password-cmd setup must not print the password or a saved password path")
    assert(read(cmd_output .. "/token") == "cmd-access-token\n"
      and read(cmd_output .. "/password") == nil and #atomic_writes == 2,
      "--password-cmd must not save a copy of the password")

    remuda.process.run, remuda.fail, matrix.status = saved_run, saved_fail, saved_status
    remuda._butler_system.find_command = saved_find
    requests, resolved, atomic_writes = {}, nil, {}
    os.remove(cmd_output .. "/token")
    os.remove(cmd_output .. "/config")
    os.remove(cmd_output)
  end

  local collision_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-busy:example.org", "--dir", root .. "/collision-output" })
  assert(collision_plan)
  requests, resolved = {}, nil
  remuda.http = { request = function(spec)
    requests[#requests + 1] = spec
    return { cancel = function() end }
  end }
  matrix.setup_network(collision_plan, function(result) resolved = result end)
  local expected_usernames = { "butler-busy", "butler-busy-2", "butler-busy-3",
    "butler-busy-4", "butler-busy-5" }
  for index, username in ipairs(expected_usernames) do
    assert(#requests == index and request_json(requests[index]).username == username,
      "registration should try bot usernames in order through -5")
    requests[index].callback({ status = 400,
      body = '{"errcode":"M_USER_IN_USE","error":"private collision detail"}' })
  end
  assert(resolved and resolved.error
    == "Bot account names ending in -2 through -5 are also in use. Pass --bot with another name. Nothing was created or written."
    and #requests == 5,
    "registration should stop after five taken names with clear guidance")
  remuda.http = setup_http
  requests, resolved = {}, nil

  local reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--all" })
  assert(reply and not resolved, "setup CLI should complete asynchronously")
  assert(#requests == 1, "password setup should begin with /login")
  local login = requests[1]
  assert(login.method == "POST" and login.url == "http://matrix.invalid/_matrix/client/v3/login")
  assert(login.body:find("password-secret", 1, true), "login request must carry password in its body")
  assert(not login.body:find("Authorization", 1, true), "login must not put credentials in headers")
  login.callback({ status = 200, body = '{"access_token":"temporary-access-token"}' })
  assert(#requests == 2 and requests[2].method == "GET"
    and requests[2].url == "http://matrix.invalid/_matrix/client/v3/account/whoami")
  assert(requests[2].headers.Authorization == "Bearer temporary-access-token")
  requests[2].callback({ status = 200, body = '{"user_id":"@butler-demo:example.org"}' })
  assert(#requests == 3 and requests[3].method == "POST"
    and requests[3].url == "http://matrix.invalid/_matrix/client/v3/createRoom")
  assert(requests[3].body:find('"preset":"private_chat"', 1, true)
    and requests[3].body:find("@alice:example.org", 1, true)
    and not requests[3].body:find("m.room.encryption", 1, true),
    "createRoom must invite owner without enabling encryption")
  requests[3].callback({ status = 200, body = '{"room_id":"!home:example.org"}' })
  assert(#requests == 4 and requests[4].method == "POST"
    and requests[4].url == "http://matrix.invalid/_matrix/client/v3/createRoom")
  assert(requests[4].body:find("@alice:example.org", 1, true)
    and not requests[4].body:find("m.room.encryption", 1, true),
    "ALL-BUTLERS createRoom must invite owner without enabling encryption")
  requests[4].callback({ status = 200, body = '{"room_id":"!all:example.org"}' })
  matrix.status = real_status
  local separate_output_start = "Next: REMUDA_BUTLER_TOKEN='" .. output .. "/token'"
    .. " REMUDA_BUTLER_CONFIG='" .. output .. "/config' remuda -s matrix-test daemon"
  assert(resolved and resolved.status == 0 and resolved.stdout:find("!home:example.org", 1, true)
    and resolved.stdout:find("!all:example.org", 1, true)
    and resolved.stdout:find("Status: User: @butler-demo:example.org; Joined rooms: 2", 1, true)
    and resolved.stdout:find("Accept the invite in Element before starting this separate Butler.", 1, true)
    and resolved.stdout:match("([^\n]+)\n$") == separate_output_start
    and not resolved.stdout:find("Next: delete", 1, true)
    and not resolved.stdout:find("password-secret", 1, true)
    and not resolved.stdout:find("temporary-access-token", 1, true),
    "setup CLI output must report saved rooms without secrets")
  assert(read(output .. "/token") == "temporary-access-token\n")
  assert(read(output .. "/config") == table.concat({ "http://matrix.invalid",
    "!home:example.org", "@butler-demo:example.org", "@alice:example.org", "", "30000",
    "all_room=!all:example.org", "" }, "\n"))
  assert(#atomic_writes == 2 and atomic_writes[1].private and atomic_writes[2].private,
    "token and config must both use private atomic writes")

  -- A successful default setup must update the in-memory config resolved at
  -- boot and replace only the relay, without printing the old reload hint.
  local saved_setup_network, saved_setup_status = matrix.setup_network, matrix.status
  local saved_relay_start, saved_relay_stop = matrix.relay.start, matrix.relay.stop
  local saved_matrix_config = remuda._butler_matrix_config
  local relay_events, started_config = {}, nil
  local relay_running = true
  matrix.setup_network = function(_, callback)
    callback({ token = "default-access-token", user_id = "@butler-demo:example.org",
      home_room = "!default-home:example.org" })
    return { cancel = function() end }
  end
  matrix.status = function(_, callback)
    callback({ status = 200, json = { user_id = "@butler-demo:example.org", joined_rooms = {} } })
    return { cancel = function() end }
  end
  matrix.relay.stop = function()
    relay_events[#relay_events + 1] = "stop"
    relay_running = false
    return true
  end
  matrix.relay.start = function(config)
    assert(not relay_running, "setup must stop the existing relay before starting its replacement")
    relay_events[#relay_events + 1] = "start"
    started_config = config
    relay_running = true
    return true
  end
  remuda._butler_matrix_paths = default_paths
  remuda._butler_matrix_config = { token_path = default_paths.token_path,
    config_path = default_paths.config_path }
  requests, resolved = {}, nil
  local default_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--default" })
  local invite_line = "Next: Accept the invite in Element, then write in the room."
  local expected_last_line = "Next: accept the invite in Element; the relay is running, so write to the Butler there."
  local output_last_line = resolved and resolved.stdout:match("([^\n]+)\n$")
  assert(default_reply and resolved and resolved.status == 0
    and table.concat(relay_events, ",") == "stop,start"
    and started_config and started_config.token_path == default_paths.token_path
    and started_config.config_path == default_paths.config_path
    and remuda._butler_matrix_config == started_config
    and resolved.stdout:match("([^\n]+)\n$") == expected_last_line
    and not resolved.stdout:find("reload", 1, true)
    and not resolved.stdout:find("remuda stop", 1, true)
    and not default_refusal:find("reload", 1, true)
    and not default_refusal:find("remuda stop", 1, true),
    "default setup must replace the relay from boot-resolved paths, end with the running message, and contain no reload or stop hints; events="
      .. table.concat(relay_events, ",") .. "; last=" .. tostring(output_last_line)
      .. "; refusal_reload=" .. tostring(default_refusal and default_refusal:find("reload", 1, true) ~= nil))

  relay_events, started_config, relay_running = {}, nil, true
  matrix.relay.start = function(config)
    assert(not relay_running, "failed-start case must still stop the running relay first")
    relay_events[#relay_events + 1] = "start"
    started_config = config
    return false
  end
  requests, resolved = {}, nil
  local failed_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--default", "--force" })
  local failed_invite_at = resolved and resolved.stdout:find(invite_line, 1, true)
  local relay_failed_at = resolved and resolved.stdout:find("Relay failed to start: relay.start returned false", 1, true)
  local status_next_at = resolved and resolved.stdout:find(
    "Next: fix the config, then rerun remuda butler matrix setup ... --default --force", 1, true)
  assert(failed_reply and resolved and resolved.status == 0
    and table.concat(relay_events, ",") == "stop,start"
    and failed_invite_at and relay_failed_at and status_next_at
    and failed_invite_at < relay_failed_at and relay_failed_at < status_next_at
    and resolved.stdout:match("([^\n]+)\n$")
      == "Next: fix the config, then rerun remuda butler matrix setup ... --default --force",
    "a false relay start must preserve invite guidance, report the reason, and end with a recovery Next step")

  matrix.relay.start = function()
    error("bad\nconfig")
  end
  requests, resolved = {}, nil
  local throwing_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--default", "--force" })
  local throwing_error_line = resolved and resolved.stdout:match("([^\n]*Relay failed to start:[^\n]*)")
  assert(throwing_reply and resolved and resolved.status == 0
    and resolved.stdout:find(invite_line, 1, true)
    and throwing_error_line and throwing_error_line:find("bad config", 1, true)
    and resolved.stdout:match("([^\n]+)\n$")
      == "Next: fix the config, then rerun remuda butler matrix setup ... --default --force",
    "a throwing relay start must print its terminal-safe reason and an actionable setup recovery")

  local live_config = remuda._butler_matrix_config
  relay_events, started_config = {}, nil
  matrix.relay.stop = function()
    error("--dir setup must not stop the live relay")
  end
  matrix.relay.start = function()
    error("--dir setup must not start the live relay")
  end
  local separate_dir = root .. "/separate-butler"
  requests, resolved = {}, nil
  local separate_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", separate_dir })
  local separate_start_line = "Next: REMUDA_BUTLER_TOKEN='" .. separate_dir .. "/token'"
    .. " REMUDA_BUTLER_CONFIG='" .. separate_dir .. "/config' remuda -s matrix-test daemon"
  assert(separate_reply and resolved and resolved.status == 0
    and #relay_events == 0 and remuda._butler_matrix_config == live_config
    and resolved.stdout:find("Accept the invite in Element before starting this separate Butler.", 1, true)
    and resolved.stdout:match("([^\n]+)\n$") == separate_start_line
    and not resolved.stdout:find("reload", 1, true)
    and not resolved.stdout:find("remuda stop", 1, true),
    "--dir setup must leave the live relay config untouched and print no restart hints")
  os.remove(separate_dir .. "/token")
  os.remove(separate_dir .. "/config")
  os.remove(separate_dir)

  -- Exercise the real module start path and deliver one scripted sync event
  -- after setup, with no daemon or module restart between setup and delivery.
  matrix.relay.start, matrix.relay.stop = saved_relay_start, saved_relay_stop
  dofile("packages/butler/matrix_request.lua")
  local saved_emit = remuda.emit_until_success
  local saved_http = remuda.http
  local saved_config = remuda._butler_matrix_config
  local scripted_requests, delivered_mail = {}, {}
  remuda.http = { request = function(spec)
    scripted_requests[#scripted_requests + 1] = spec
    return { cancel = function() end }
  end }
  remuda.emit_until_success = function(hook, message)
    assert(hook == "butler/deliver")
    delivered_mail[#delivered_mail + 1] = message
    return true
  end
  requests, resolved = {}, nil
  local delivered_reply = matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--default", "--force" })
  assert(delivered_reply and resolved and resolved.status == 0
    and resolved.stdout:match("([^\n]+)\n$") == expected_last_line
    and matrix.relay.instance and #scripted_requests == 1,
    "setup must start the real relay against its newly written default config")
  scripted_requests[1].callback({ status = 200, headers = {}, body = '{"next_batch":"setup-s0"}' })
  local rate_timer
  for _, timer in ipairs(remuda._relay_timers) do
    if not timer.cancelled and timer.spec.every == 0.25 then rate_timer = timer; break end
  end
  assert(rate_timer, "scripted relay sync should have a rate-limit timer")
  -- Advance the Matrix request fixture clock to the real first refill due.
  if type(remuda._butler_matrix_request_clock) == "function" then
    remuda._mq_now = (remuda._mq_now or 0) + 250
  end
  rate_timer.spec.run()
  assert(#scripted_requests == 2, "relay should continue syncing after the initial baseline")
  scripted_requests[2].callback({ status = 200, headers = {}, body =
    '{"next_batch":"setup-s1","rooms":{"join":{"!default-home:example.org":{"timeline":{"events":[{"type":"m.room.message","event_id":"$after-setup","sender":"@alice:example.org","content":{"msgtype":"m.text","body":"hello after setup"}}]}}}}}' })
  assert(#delivered_mail == 1 and delivered_mail[1].text == "hello after setup"
    and delivered_mail[1].matrix.event_id == "$after-setup",
    "the newly started relay must deliver mail immediately after setup without a restart")
  matrix.relay.stop()
  remuda.http, remuda.emit_until_success = saved_http, saved_emit
  remuda._butler_matrix_config = saved_config
  os.remove(default_paths.config_path .. ".since")
  os.remove(default_paths.config_path .. ".acks")

  matrix.setup_network, matrix.status = saved_setup_network, saved_setup_status
  matrix.relay.start, matrix.relay.stop = saved_relay_start, saved_relay_stop
  remuda._butler_matrix_config = saved_matrix_config
  remuda._butler_matrix_paths = nil
  os.remove(default_paths.token_path)
  os.remove(default_paths.config_path)

  -- A GENERATED bot password goes to the OS secure store; the private file is the fallback.
  -- A function, not a do block: this chunk is at Lua's limit of 200 locals.
  ;(function()
    local seam = remuda._butler_system
    local saved_core_system = remuda.system
    local store_calls, store_gets = {}, 0
    -- Fake of core's remuda.system.credential; put_reason nil means put succeeds.
    local function fake_store(put_reason)
      store_calls = {}
      remuda.system = { credential = {
        backend = function() return "keychain" end,
        put = function(name, secret)
          store_calls[#store_calls + 1] = { verb = "put", name = name, secret = secret }
          if put_reason then return nil, put_reason end
          return true
        end,
        get = function() store_gets = store_gets + 1; return nil, "not_found" end,
        delete = function(name)
          store_calls[#store_calls + 1] = { verb = "delete", name = name }
          return true
        end,
      } }
    end

    -- The seam: put and delete only. Nothing in Butler reads the store back.
    assert(type(seam.credential_put) == "function" and type(seam.credential_delete) == "function",
      "system seam must offer credential_put and credential_delete")
    for key in pairs(seam) do
      local word = tostring(key):lower()
      assert(not (word:find("cred", 1, true) and (word:find("get", 1, true) or word:find("read", 1, true))),
        "the system seam must not expose a credential read: " .. word)
    end
    -- Every Butler Lua file: no line that touches the store may name a get or a read.
    local function reads_store(line)
      if not (line:find("credential[%._%[]") or line:find("%f[%w_]store[%.%[]")) then return false end
      -- The SQLite inbox store is not the OS secure store. Marking a delivered
      -- message read is an ordinary write; its `mark_read` name is not a
      -- credential read.
      line = line:gsub("simple%.store%.mark_read%s*%(", "inbox_write(")
        :gsub("simple%.store%.mark_peer_read%s*%(", "inbox_write(")
        :gsub("simple%.store%.mark_thread_read%s*%(", "inbox_write(")
      return line:find("[%._]get%f[^%w_]") ~= nil or line:find("[%._]read%f[^%w_]") ~= nil
        or line:find("[\"']get[\"']") ~= nil or line:find("[\"']read[\"']") ~= nil
    end
    for _, line in ipairs({ "remuda.system.credential.get(name)", "system.credential_get(name)",
      'credential["get"](name)', 'credential_call("read", name)', "store.get(name)" }) do
      assert(reads_store(line), "the scan should catch: " .. line)
    end
    assert(not reads_store("system.credential_put(name, secret)") and not reads_store("file:read('*a')"))
    assert(not reads_store('config.simple.store.mark_read(db, "aa", "A", true, "01X")'),
      "the inbox read-marking write must not look like a credential read")
    assert(not reads_store('simple.store.mark_peer_read(db, who, id, receipt_id)'),
      "the peer inbox read-marking write must not look like a credential read")
    assert(not reads_store('simple.store.mark_thread_read(db, who, thread, through_seq)'))
    assert(reads_store('simple.store.mark_read(db, who, id, store.get(name))'))
    -- The file list comes from tests/butler_matrix_relay.sh: Lua here runs no shell,
    -- and this core's remuda.fs has no directory listing.
    local listing = os.getenv("BUTLER_LUA_FILES") or ""
    local scanned = 0
    for source_path in listing:gmatch("[^\n]+") do
      scanned = scanned + 1
      local number = 0
      for line in assert(read(source_path), source_path):gmatch("[^\n]*") do
        number = number + 1
        assert(not reads_store(line), source_path .. ":" .. number .. " must not read the OS secure store")
      end
    end
    assert(scanned >= 30, "the scan should cover every packages/butler Lua file, saw " .. scanned
      .. ". Next: run this through tests/butler_matrix_relay.sh, which sets BUTLER_LUA_FILES")
    local seam_name = "butler/matrix/@seam:example.org/password"
    fake_store()
    local put_ok, put_backend = seam.credential_put(seam_name, "seam-secret")
    assert(put_ok == true and put_backend == "keychain" and #store_calls == 1
      and store_calls[1].name == seam_name and store_calls[1].secret == "seam-secret",
      "credential_put should store the secret and name the backend")
    assert(seam.credential_delete(seam_name) == true and store_calls[2].verb == "delete"
      and store_calls[2].name == seam_name, "credential_delete should delete by name")
    fake_store("unavailable: the keychain is locked")
    local locked, locked_reason = seam.credential_put(seam_name, "seam-secret")
    assert(locked == nil and tostring(locked_reason):find("^unavailable:"),
      "credential_put should pass the store's reason through: " .. tostring(locked_reason))
    remuda.system.credential.put = function() error("store exploded") end
    local raised_ok, raised = pcall(seam.credential_put, seam_name, "seam-secret")
    assert(raised_ok and raised == nil, "a store that raises must read as a failed put, not an error")
    remuda.system.credential.backend = function() return nil end
    remuda.system.credential.put = function() error("no backend: put must not be called") end
    local no_backend, no_backend_reason = seam.credential_put(seam_name, "seam-secret")
    assert(no_backend == nil and no_backend_reason == "no store", "a nil backend means no store")
    remuda.system = nil
    local old_core, old_core_reason = seam.credential_put(seam_name, "seam-secret")
    local old_core_delete, old_core_delete_reason = seam.credential_delete(seam_name)
    assert(old_core == nil and old_core_reason == "no store"
      and old_core_delete == nil and old_core_delete_reason == "no store",
      "a core without remuda.system has no store")

    local store_dir = root .. "/store-default/butler"
    assert(real_mkdir_new(root .. "/store-default") and real_mkdir_new(store_dir))
    local store_password_path = store_dir .. "/password"
    local function clean_store_dir()
      for _, name in ipairs({ "token", "config", "password" }) do os.remove(store_dir .. "/" .. name) end
    end
    local saved_status, saved_relay_start, saved_relay_stop = matrix.status, matrix.relay.start, matrix.relay.stop
    local saved_matrix_config, outer_write_atomic = remuda._butler_matrix_config, remuda.fs.write_atomic
    matrix.status = function(_, callback)
      callback({ status = 200, json = { user_id = "@butler-store:example.org", joined_rooms = {} } })
      return { cancel = function() end }
    end
    matrix.relay.stop = function() return true end
    matrix.relay.start = function() return true end
    remuda.http = { request = function(spec) requests[#requests + 1] = spec; return {} end }
    remuda._butler_matrix_paths = { token_path = store_dir .. "/token", config_path = store_dir .. "/config" }
    -- Runs a whole --register setup through the CLI; returns the password the
    -- register request carried, or nil when setup stopped before the network.
    local function register(bot, destination)
      requests, resolved = {}, nil
      local argv = { "matrix", "setup", "--homeserver", "http://matrix.invalid",
        "--owner", "@alice:example.org", "--register", "--registration-token-file",
        registration_token_file, "--bot", bot }
      for _, word in ipairs(destination) do argv[#argv + 1] = word end
      matrix.cli(argv)
      if #requests == 0 then return nil end
      local sent_password = request_json(requests[1]).password
      requests[1].callback({ status = 401,
        body = '{"session":"store-session","flows":[{"stages":["m.login.registration_token"]}]}' })
      requests[2].callback({ status = 200,
        body = '{"access_token":"store-access-token","user_id":"' .. bot .. '"}' })
      requests[3].callback({ status = 200, body = '{"user_id":"' .. bot .. '"}' })
      requests[4].callback({ status = 200, body = '{"room_id":"!store-home:example.org"}' })
      return sent_password
    end
    local bot = "@butler-store:example.org"
    local store_name = "butler/matrix/" .. bot .. "/password"
    local store_line = "\nBot account password saved in the OS secure store (keychain) as " .. store_name .. "\n"

    fake_store()
    local stored_password = register(bot, { "--default" })
    assert(resolved and resolved.status == 0, "store setup should succeed: " .. tostring(resolved and resolved.stderr))
    assert(#store_calls == 1 and store_calls[1].verb == "put" and store_calls[1].name == store_name
      and store_calls[1].secret == stored_password and #stored_password == 43,
      "the generated password the register request used must be put in the store under the bot's name")
    assert(read(store_password_path) == nil and read(store_dir .. "/token") == "store-access-token\n",
      "a stored password must not also be written to the password file")
    assert(resolved.stdout:find(store_line, 1, true)
      and not resolved.stdout:find("saved privately", 1, true)
      and not resolved.stdout:find("left in place", 1, true)
      and not resolved.stdout:find(stored_password, 1, true),
      "store setup should say where the password went, without the secret: " .. resolved.stdout)
    clean_store_dir()

    -- An old password file does not block the store route; it is left alone and named.
    local old_password_bytes = "old-generated-password\r\n\0tail"
    write(store_password_path, old_password_bytes)
    fake_store()
    assert(register(bot, { "--default" }) and resolved and resolved.status == 0,
      "an existing password file must not block a setup that uses the store: "
        .. tostring(resolved and resolved.stderr))
    assert(read(store_password_path) == old_password_bytes and #store_calls == 1,
      "the store route must leave an existing password file byte-identical")
    assert(resolved.stdout:find(store_line, 1, true)
      and resolved.stdout:find("left in place", 1, true)
      and resolved.stdout:find(store_password_path, 1, true)
      and resolved.stdout:find("delete it if you no longer use it", 1, true),
      "setup should say the old password file was left in place: " .. resolved.stdout)
    clean_store_dir()

    -- Store says no, or there is no store: today's private file, and the output says so.
    for _, reason in ipairs({ "unavailable: no desktop session for alice", "denied: alice refused", "old core", "core system without credential" }) do
      local no_store = reason == "old core" or reason == "core system without credential"
      local class = not no_store and reason:match("^%a+") or nil
      if reason == "old core" then remuda.system, store_calls = nil, {}
      elseif no_store then remuda.system, store_calls = {}, {}
      else fake_store(reason) end
      local file_password = register(bot, { "--default" })
      assert(resolved and resolved.status == 0, reason .. ": setup should fall back to the file: "
        .. tostring(resolved and resolved.stderr))
      assert(read(store_password_path) == file_password .. "\n"
        and #store_calls == (no_store and 0 or 1),
        reason .. ": the generated password should be saved in the private file")
      assert(resolved.stdout:find("\nBot account password saved privately: " .. store_password_path .. "\n", 1, true)
        and not resolved.stdout:find("OS secure store (", 1, true)
        and not resolved.stdout:find(file_password, 1, true),
        reason .. ": setup should say the password went to the file: " .. resolved.stdout)
      -- No store at all (Linux today, an old core) is not worth a line.
      assert((class and resolved.stdout:find("\nThe OS secure store was not used: " .. class .. "\n", 1, true)
          or not class and not resolved.stdout:find("was not used", 1, true))
        and not resolved.stdout:find("alice refused", 1, true)
        and not resolved.stdout:find("desktop session", 1, true),
        reason .. ": setup should name only the reason class: " .. resolved.stdout)
      clean_store_dir()
    end

    -- Core's own "no default keychain" reason is shown (it holds the fix), with the file path.
    local no_keychain = "unavailable: no default keychain. Fix: if macOS asks, Cancel is safe (the password goes to the private file) and Reset to Defaults creates a new login keychain; or pass --dir"
    fake_store(no_keychain)
    local kept_password = register(bot, { "--default" })
    assert(kept_password and resolved and resolved.status == 0 and read(store_password_path) == kept_password .. "\n",
      "no default keychain must still save the password to the private file")
    assert(resolved.stdout:find("\nThe OS secure store was not used: " .. no_keychain .. "\n", 1, true)
      and resolved.stdout:find("\nSaved to the private file instead: " .. store_password_path .. "\n", 1, true)
      and not resolved.stdout:find(kept_password, 1, true),
      "setup should print core's fix line and the file path: " .. resolved.stdout)
    clean_store_dir()
    -- Any other reason keeps the generic class word and never echoes store text.
    fake_store("unavailable: no default keychain (but different), secret-detail")
    register(bot, { "--default" })
    assert(not resolved.stdout:find("secret-detail", 1, true)
      and not resolved.stdout:find("Saved to the private file instead", 1, true)
      and resolved.stdout:find("\nThe OS secure store was not used: unavailable\n", 1, true),
      "a look-alike reason must stay generic: " .. resolved.stdout)
    clean_store_dir()

    -- The store was there at validation but then refused: the account exists, so
    -- the new password replaces the old file even without --force, and setup says so.
    write(store_password_path, old_password_bytes)
    fake_store("unavailable: the keychain is locked")
    local replacing_password = register(bot, { "--default" })
    assert(replacing_password and resolved and resolved.status == 0 and #store_calls == 1
      and read(store_password_path) == replacing_password .. "\n",
      "a refused store must not cost the new account its password: " .. tostring(resolved and resolved.stderr))
    assert(resolved.stdout:find("\nBot account password saved privately: " .. store_password_path .. "\n", 1, true)
      and resolved.stdout:find("\nThe OS secure store was not used: unavailable\n", 1, true)
      and resolved.stdout:find("\nThe old password file there was replaced.\n", 1, true)
      and not resolved.stdout:find("left in place", 1, true),
      "setup should say the old password file was replaced: " .. resolved.stdout)
    clean_store_dir()

    -- The file route still refuses to replace an existing password file without --force.
    write(store_password_path, old_password_bytes)
    remuda.system = nil
    local refused_plan, refused_error = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--register", "--registration-token-file", registration_token_file,
      "--bot", bot, "--default" })
    assert(not refused_plan
      and tostring(refused_error):find("output file already exists; pass --force: " .. store_password_path, 1, true)
      and read(store_password_path) == old_password_bytes,
      "without a store an existing password file must stop setup before the network")
    clean_store_dir()

    -- --dir always means the file in that directory; the real store is never touched.
    local dir_output = root .. "/store-dir-output"
    fake_store()
    local dir_password = register(bot, { "--dir", dir_output })
    assert(resolved and resolved.status == 0 and #store_calls == 0
      and read(dir_output .. "/password") == dir_password .. "\n"
      and resolved.stdout:find("\nBot account password saved privately: " .. dir_output .. "/password\n", 1, true)
      and not resolved.stdout:find("OS secure store", 1, true),
      "--dir must save the generated password in that directory and never call the store")
    for _, name in ipairs({ "token", "config", "password" }) do os.remove(dir_output .. "/" .. name) end
    os.remove(dir_output)

    -- Setup fails after the put: the stored password is deleted again.
    fake_store()
    remuda.fs.write_atomic = function(path, contents, opts)
      if path == store_dir .. "/config" then return nil, "simulated disk failure" end
      return outer_write_atomic(path, contents, opts)
    end
    register(bot, { "--default" })
    remuda.fs.write_atomic = outer_write_atomic
    assert(resolved and resolved.status == 1 and #store_calls == 2
      and store_calls[1].verb == "put" and store_calls[2].verb == "delete"
      and store_calls[2].name == store_name and read(store_dir .. "/token") == nil,
      "a failed setup must delete the password it put in the store")
    clean_store_dir()

    -- The same for a failed token write.
    fake_store()
    remuda.fs.write_atomic = function(path, contents, opts)
      if path == store_dir .. "/token" then return nil, "simulated disk failure" end
      return outer_write_atomic(path, contents, opts)
    end
    register(bot, { "--default" })
    remuda.fs.write_atomic = outer_write_atomic
    assert(resolved and resolved.status == 1 and #store_calls == 2
      and store_calls[1].verb == "put" and store_calls[2].verb == "delete"
      and store_calls[2].name == store_name and read(store_dir .. "/config") == nil,
      "a failed token write must delete the password it put in the store")
    clean_store_dir()

    -- The rollback delete fails: the operator is told which entry to delete by hand.
    fake_store()
    remuda.system.credential.delete = function(name)
      store_calls[#store_calls + 1] = { verb = "delete", name = name }
      return nil, "denied: alice refused"
    end
    remuda.fs.write_atomic = function(path, contents, opts)
      if path == store_dir .. "/config" then return nil, "simulated disk failure" end
      return outer_write_atomic(path, contents, opts)
    end
    register(bot, { "--default" })
    remuda.fs.write_atomic = outer_write_atomic
    assert(resolved and resolved.status == 1 and #store_calls == 2
      and resolved.stderr:find("the password is still in the OS secure store (keychain) as " .. store_name, 1, true)
      and resolved.stderr:find("delete that entry by hand", 1, true)
      and not resolved.stderr:find("alice refused", 1, true),
      "a failed rollback delete must name the entry and the backend: " .. tostring(resolved and resolved.stderr))
    clean_store_dir()

    -- A Lua error after the put goes through the same rollback instead of escaping.
    fake_store()
    local store_real_open = io.open
    io.open = function(path, mode)
      if #store_calls > 0 and path == store_dir .. "/config" then error("simulated Lua error") end
      return store_real_open(path, mode)
    end
    local contained = pcall(register, bot, { "--default" })
    io.open = store_real_open
    assert(contained and resolved and resolved.status == 1 and #store_calls == 2
      and store_calls[2].verb == "delete" and store_calls[2].name == store_name
      and read(store_dir .. "/token") == nil
      and not resolved.stderr:find("simulated Lua error", 1, true),
      "a Lua error after the put must roll back and delete the stored password")
    clean_store_dir()

    -- A chosen password never reaches the store, with no --dir either.
    fake_store()
    local chosen_default = register(bot, { "--password-file", password, "--default" })
    assert(chosen_default == "password-secret" and resolved and resolved.status == 0
      and #store_calls == 0 and read(store_password_path) == nil
      and resolved.stdout:find("\nThe password you supplied was not copied.\n", 1, true)
      and not resolved.stdout:find("OS secure store", 1, true),
      "a chosen password must never be put in the store: " .. tostring(resolved and resolved.stdout))
    clean_store_dir()

    -- A chosen password is never saved, and an old password file stays byte-identical under --force.
    write(store_password_path, old_password_bytes)
    fake_store()
    local chosen_force_plan, chosen_force_error = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--register", "--registration-token-file", registration_token_file,
      "--password-file", password, "--bot", bot, "--dir", store_dir, "--force" })
    assert(chosen_force_plan, chosen_force_error)
    local chosen_force_files, chosen_force_write_error = matrix.setup_write(chosen_force_plan, {
      token = "chosen-force-token", password = "password-secret", user_id = bot,
      home_room = "!chosen-force:example.org" })
    assert(chosen_force_files, chosen_force_write_error)
    assert(read(store_password_path) == old_password_bytes and #store_calls == 0
      and chosen_force_files.password_path == nil
      and chosen_force_files.old_password_path == store_password_path,
      "a chosen-password --force setup must leave an existing password file byte-identical and report it")
    clean_store_dir()

    assert(store_gets == 0, "setup must never read the OS secure store")
    matrix.status, matrix.relay.start, matrix.relay.stop = saved_status, saved_relay_start, saved_relay_stop
    remuda._butler_matrix_config, remuda._butler_matrix_paths = saved_matrix_config, nil
    remuda.system = saved_core_system
    requests, resolved = {}, nil
    os.remove(store_dir)
    os.remove(root .. "/store-default")
  end)()

  remuda.fs.write_atomic = real_write_atomic
  remuda.http = fake_http

  local registration_token = root .. "/registration-token"
  write(registration_token, "server-registration-token")
  local token_guidance = "This is not a valid access token for any account. If it is the server's registration token, use --register (creates the bot account). Nothing was written."
  local function failed_whoami_does_not_write(label, status, body)
    local failed_parent = root .. "/failed-output-" .. label
    local failed_dir = failed_parent .. "/butler"
    requests, resolved = {}, nil
    remuda.http = { request = function(spec) requests[#requests + 1] = spec; return {} end }
    matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
      "--owner", "@alice:example.org", "--token-file", registration_token, "--dir", failed_dir })
    assert(#requests == 1 and requests[1].url == "http://matrix.invalid/_matrix/client/v3/account/whoami",
      "token setup should verify the registration token with whoami")
    requests[1].callback({ status = status, body = body })
    assert(resolved and resolved.status == 1 and resolved.stderr:find(token_guidance, 1, true)
      and not resolved.stderr:find("private response body", 1, true)
      and not resolved.stderr:find("server-registration-token", 1, true),
      "registration-token failure should give safe --register guidance")
    assert(read(failed_dir .. "/token") == nil and read(failed_dir .. "/config") == nil,
      "failed whoami must not write token or config files")
    local parent_created, parent_error = remuda.fs.mkdir_new(failed_parent)
    assert(parent_created, "failed whoami created output directory: " .. tostring(parent_error))
    local child_created, child_error = remuda.fs.mkdir_new(failed_dir)
    assert(child_created, "failed whoami created nested output directory: " .. tostring(child_error))
    assert(os.remove(failed_dir) and os.remove(failed_parent), "failed-output test fixture cleanup failed")
  end
  failed_whoami_does_not_write("401", 401,
    '{"errcode":"M_UNKNOWN_TOKEN","error":"private response body"}')
  failed_whoami_does_not_write("errcode", 403,
    '{"errcode":"M_UNKNOWN_TOKEN","error":"private response body"}')
  remuda.http = fake_http

  write(output .. "/token", "previous-token\n")
  write(output .. "/config", "previous-config\n")
  local forced_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--force" })
  assert(forced_plan, "--force should permit replacing existing files in an existing directory")
  remuda.fs.write_atomic = function(path, contents, opts)
    if path == output .. "/config" then return nil, "simulated disk failure" end
    return real_write_atomic(path, contents, opts)
  end
  local forced_written, forced_error = matrix.setup_write(forced_plan, {
    token = "replacement-token", user_id = "@butler-demo:example.org",
    home_room = "!orphan-home:example.org", all_room = "!orphan-all:example.org",
  })
  assert(not forced_written and forced_error:find("!orphan-home:example.org", 1, true)
    and forced_error:find("!orphan-all:example.org", 1, true))
  assert(read(output .. "/token") == "previous-token\n"
    and read(output .. "/config") == "previous-config\n",
    "failed forced write must restore pre-existing output files")
  remuda.fs.write_atomic = real_write_atomic

  write(output .. "/config", "previous-config\ndeny_room=!blocked:example.org\n"
    .. "deny_room=#spam:example.org\ndeny_server=evil.example.org\nrooms=open\n"
    .. "  deny_room = !indented:example.org\n")
  local kept, kept_error = matrix.setup_write(forced_plan, {
    token = "replacement-token", user_id = "@butler-demo:example.org",
    home_room = "!kept-home:example.org",
  })
  assert(kept, kept_error)
  local kept_config = read(output .. "/config")
  assert(kept_config:find("\ndeny_room=!blocked:example.org\n", 1, true)
    and kept_config:find("\ndeny_room=#spam:example.org\n", 1, true)
    and kept_config:find("\ndeny_server=evil.example.org\n", 1, true)
    and kept_config:find("\n  deny_room = !indented:example.org\n", 1, true)
    and not kept_config:find("previous-config", 1, true),
    "--force must keep hand-added deny_room=/deny_server= lines: " .. kept_config)
  write(output .. "/token", "previous-token\n")
  write(output .. "/config", "previous-config\n")

  local rollback_dir = root .. "/rollback/child"
  local rollback_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", rollback_dir })
  assert(rollback_plan, "validation must accept a not-yet-created output directory")
  remuda.fs.write_atomic = function(path, contents, opts)
    if path == rollback_dir .. "/config" then return nil, "simulated disk failure" end
    return real_write_atomic(path, contents, opts)
  end
  local rollback_written, rollback_error = matrix.setup_write(rollback_plan, {
    token = "temporary-access-token", user_id = "@butler-demo:example.org",
    home_room = "!orphan-room:example.org",
  })
  assert(not rollback_written and rollback_error:find("!orphan-room:example.org", 1, true))
  assert(read(rollback_dir .. "/token") == nil, "failed write must remove files created by this run")
  local made_parent = remuda.fs.mkdir_new(root .. "/rollback")
  local made_child = remuda.fs.mkdir_new(rollback_dir)
  assert(made_parent and made_child, "failed write must remove directories created by this run")
  os.remove(rollback_dir)
  os.remove(root .. "/rollback")
  remuda.fs.write_atomic = real_write_atomic

  local registration_rollback_dir = root .. "/registration-rollback/child"
  local registration_rollback_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--register", "--registration-token-file",
    registration_token_file, "--bot", "@butler-rollback:example.org",
    "--dir", registration_rollback_dir })
  assert(registration_rollback_plan)
  remuda.fs.write_atomic = function(path, contents, opts)
    if path == registration_rollback_dir .. "/config" then return nil, "simulated disk failure" end
    return real_write_atomic(path, contents, opts)
  end
  local registration_rollback_result, registration_rollback_error = matrix.setup_write(
    registration_rollback_plan, { token = "rollback-token", password = "rollback-password",
      user_id = "@butler-rollback:example.org", home_room = "!rollback:example.org" })
  assert(not registration_rollback_result and registration_rollback_error
    and read(registration_rollback_dir .. "/token") == nil
    and read(registration_rollback_dir .. "/password") == nil,
    "failed registration config write must roll back both token and generated password")
  local registration_rollback_parent = remuda.fs.mkdir_new(root .. "/registration-rollback")
  local registration_rollback_child = remuda.fs.mkdir_new(registration_rollback_dir)
  assert(registration_rollback_parent and registration_rollback_child,
    "failed registration write must remove newly created directories")
  os.remove(registration_rollback_dir)
  os.remove(root .. "/registration-rollback")
  remuda.fs.write_atomic = real_write_atomic

  local fresh_dir = root .. "/fresh-parent/child"
  local before_fresh_validation = mkdir_calls
  local fresh_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", fresh_dir })
  assert(fresh_plan, "setup validation must accept a new output directory without creating it")
  assert(mkdir_calls == before_fresh_validation, "validation must leave new output directories untouched")
  local fresh_result, fresh_error = matrix.setup_write(fresh_plan, {
    token = "fresh-token", user_id = "@butler-demo:example.org", home_room = "!fresh:example.org",
  })
  assert(fresh_result, fresh_error)
  assert(read(fresh_dir .. "/token") == "fresh-token\n" and read(fresh_dir .. "/config"))
  local existing_dir, existing_dir_error = remuda.fs.mkdir_new(fresh_dir)
  assert(not existing_dir and existing_dir_error == "exists",
    "successful setup must keep its newly created output directory")
  os.remove(fresh_dir .. "/token")
  os.remove(fresh_dir .. "/config")
  os.remove(fresh_dir)
  os.remove(root .. "/fresh-parent")

  requests = {}
  remuda.http = { request = function(spec) requests[#requests + 1] = spec; return {} end }
  resolved = nil
  matrix.cli({ "matrix", "setup", "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--bot", "@butler-demo:example.org",
    "--password-file", password, "--dir", output, "--force" })
  requests[1].callback({ status = 403, body = 'rejected password-secret' })
  assert(resolved and resolved.status == 1 and not resolved.stderr:find("password-secret", 1, true),
    "login errors must not expose secrets or response bodies")
  remuda.http = fake_http

  write(token, "  access-token  \nignored")
  local token_plan = matrix.setup_prepare({ "--homeserver", "http://matrix.invalid",
    "--owner", "@alice:example.org", "--token-file", token, "--dir", output, "--force" })
  assert(token_plan and token_plan.secret_kind == "token" and token_plan.bot_mxid == nil
    and token_plan.secret == "access-token",
    "token setup should use the first trimmed line and discover the bot with whoami later")
  requests = {}
  remuda.http = { request = function(spec) requests[#requests + 1] = spec; return {} end }
  local token_result
  matrix.setup_network(token_plan, function(result) token_result = result end)
  assert(#requests == 1 and requests[1].method == "GET"
    and requests[1].url == "http://matrix.invalid/_matrix/client/v3/account/whoami"
    and requests[1].headers.Authorization == "Bearer access-token",
    "token setup should use whoami without password login")
  requests[1].callback({ status = 200, body = '{"user_id":"@butler-demo:example.org"}' })
  assert(#requests == 2 and requests[2].url == "http://matrix.invalid/_matrix/client/v3/createRoom"
    and not requests[2].body:find("m.room.encryption", 1, true),
    "token setup should create one unencrypted HOME room")
  requests[2].callback({ status = 200, body = '{"room_id":"!token-home:example.org"}' })
  assert(token_result and token_result.home_room == "!token-home:example.org"
    and token_result.all_room == nil and token_result.token == "access-token")
  remuda.http = fake_http
  remuda.pending = fake_pending
  for _, path in ipairs({ password, token, empty, oversized, ca_file, source,
    output .. "/token", output .. "/config" }) do os.remove(path) end
  os.remove(output)
  os.remove(root)
end

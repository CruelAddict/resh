-- Configuration actions run in Rex Server, whereas `rex do -e` runs in its CLI.
-- Keep the native host in the server's process tree to inherit its folder access.
rex.action{
  name = "resh_serve",
  title = "resh: Start Service",
  description = "Start the native picker through Rex Server.",
  args = { type = "object", additionalProperties = false },
  run = function()
    local handle, err = rex.exec.start({ executable, "serve", "--saved" },
      { detach = true, stdout = false, stderr = false })
    if not handle then error(tostring(err)) end
    return { pid = handle.pid }
  end,
}

local function with_client(arguments, ctx)
  local client = ctx.client_id
  if ctx.origin ~= "key" and ctx.origin ~= "palette" then
    -- A CLI invocation's ctx.client_id identifies the CLI connection, not Rex.app.
    local clients = assert(rex.call("client.list", { kinds = { "app" } })).clients or {}
    local matched = false
    for _, app in ipairs(clients) do
      if app.client_id == client then matched = true; break end
    end
    if not matched then
      assert(#clients == 1, "Run this action from Rex, or select an app with resh --client CLIENT_ID.")
      client = clients[1].client_id
    end
  end
  if client then
    table.insert(arguments, "--client")
    table.insert(arguments, client)
  end
  return arguments
end

-- These are real actions: they can also control an open picker from rex do.
-- Key presses inside the picker execute the same actions locally, without IPC.
for _, definition in ipairs({
  { "resh_next", "Next Result", true },
  { "resh_previous", "Previous Result", true },
  { "resh_open", "Open Result", false, {
    type = "object", additionalProperties = false,
    properties = { number = { type = "integer", minimum = 1, maximum = 9 } },
  } },
  { "resh_source", "Select Source", false, {
    type = "object", additionalProperties = false, required = { "name" },
    properties = { name = { type = "string", minLength = 1 } },
  } },
  { "resh_next_source", "Next Source", true },
  { "resh_previous_source", "Previous Source", true },
  { "resh_create", "Create Session" },
  { "resh_pin", "Pin or Unpin Session" },
  { "resh_delete", "Close Selected Session" },
  { "resh_dismiss", "Close Picker" },
}) do
  local name = definition[1]
  rex.action{
    name = name,
    title = "resh: " .. definition[2],
    category = "resh",
    repeats = definition[3] or false,
    args = definition[4] or { type = "object", additionalProperties = false },
    run = function(ctx, args)
      local arguments = with_client({ executable, "--action", name, "--args", assert(rex.json.encode(args)) }, ctx)
      local result, err = rex.exec(arguments, { timeout = 4 })
      if not result then error(tostring(err)) end
      if not result.ok then error(result.stderr) end
    end,
  }
end

local function launch(ctx, last)
  local arguments = with_client(last and { executable, "--last" } or { executable }, ctx)
  if ctx.session_id then
    table.insert(arguments, "--current-session")
    table.insert(arguments, ctx.session_id)
  end
  -- The invoking app already supplied its connected hosts with the key press.
  if rex.servers and (ctx.origin == "key" or ctx.origin == "palette") then
    for _, server in ipairs(rex.servers()) do
      table.insert(arguments, "--remote-host")
      table.insert(arguments, server)
    end
  end
  if not last then
    local handle, err = rex.exec.start(arguments, { detach = true, stdout = false, stderr = false })
    if not handle then error(tostring(err), 0) end
    return
  end

  local result, err = rex.exec(arguments, { timeout = 3 })
  if not result then error(tostring(err), 0) end
  if result.timed_out then error("resh: Request timed out.", 0) end
  if not result.ok then
    local message = (result.stderr or ""):gsub("%s+$", "")
    error(message ~= "" and message or "resh: Couldn’t switch to the previous session.", 0)
  end
end

rex.action{
  name = "resh",
  title = "Open resh Session Manager",
  description = "Find a folder or switch to a Rex session.",
  category = "Session",
  args = { type = "object", additionalProperties = false },
  run = function(ctx) launch(ctx, false) end,
}

rex.bind("cmd+[KeyS]", "resh")

rex.action{
  name = "resh_last",
  title = "resh: Previous Session",
  description = "Toggle between the last two sessions opened through resh.",
  category = "Session",
  args = { type = "object", additionalProperties = false },
  run = function(ctx) launch(ctx, true) end,
}

rex.bind("cmd+[KeyL]", "resh_last")

rex.exec.start({ executable, "service", "start" }, { detach = true, stdout = false, stderr = false })

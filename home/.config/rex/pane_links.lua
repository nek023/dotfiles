local terminal = "com.superlogical.terminal"
local scrollback_bytes = 32 * 1024

local function terminal_call(block_id, method, args)
  args = args or {}
  args.block_id = block_id
  local result, err = rex.block.call(terminal, method, args)
  if not result then error(err, 0) end
  return result
end

local function recent_output(block_id)
  local output = terminal_call(block_id, "format", {
    format = "text", trim = true, unwrap = true, max_bytes = scrollback_bytes,
  })
  if not output.id or output.eof then return output.content end

  local tail = terminal_call(block_id, "blob_read", {
    id = output.id,
    offset = math.max(0, output.total - scrollback_bytes),
    max_bytes = scrollback_bytes * 6,
  })
  if output.total <= scrollback_bytes then return tail.data end
  return tail.data:gsub("^[^\n]*\n", "", 1)
end

local function trim_url(url)
  url = url:gsub("[.,;:!?]+$", "")
  for _, pair in ipairs({ { "%(", "%)" }, { "%[", "%]" } }) do
    local _, opens = url:gsub(pair[1], "")
    local _, closes = url:gsub(pair[2], "")
    for _ = 1, closes - opens do
      url = url:gsub(pair[2] .. "$", "", 1)
    end
  end
  return url
end

local function find_links(output, cwd, home)
  local items, seen = {}, {}
  local function add(target)
    if not seen[target.id] then
      seen[target.id] = true
      items[#items + 1] = target
    end
  end

  local function add_file(label)
    if #label > 4096 or label:find("%c") then return end
    local path, line, column = label:match("^(.-):([1-9]%d*):([1-9]%d*)$")
    if not path then path, line = label:match("^(.-):([1-9]%d*)$") end
    path = path or label
    if path == "" then return end
    if path:sub(1, 2) == "~/" and home then
      path = home .. path:sub(2)
    elseif path:sub(1, 1) ~= "/" then
      if not cwd then return end
      path = cwd .. "/" .. path:gsub("^%./", "")
    end

    local id = path .. (line and ":" .. line or "") .. (column and ":" .. column or "")
    add({ id = id, title = label, subtitle = "File", path = path, line = line, column = column })
  end

  local lines = {}
  for line in output:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
  for i = #lines, 1, -1 do
    local text = lines[i]:gsub([[https?://[^%s%z<>"'`|]+]], function(candidate)
      local url = trim_url(candidate)
      add({ id = url, title = url, subtitle = "URL", url = url })
      return " "
    end)

    for _, quote in ipairs({ "`([^`]+)`", '"([^"]+)"', "<([^<>]+)>" }) do
      text = text:gsub(quote, function(candidate)
        add_file(candidate)
        return " "
      end)
    end
    for word in text:gmatch([=[[^%s%z{}%[%]()<>,;"'`|]+]=]) do
      add_file((word:gsub("[.:!?]+$", "")))
    end
  end

  local paths = {}
  for _, item in ipairs(items) do
    if item.path then paths[#paths + 1] = item.path end
  end
  local files = {}
  if #paths > 0 then
    local result, err = rex.exec({ "sh", "-c", [[
      while IFS= read -r path; do
        if [ -f "$path" ]; then printf '%s\n' "$path"; fi
      done
    ]] }, { stdin = table.concat(paths, "\n") .. "\n", timeout = 2 })
    if not result or not result.ok then error(err or "Could not check file paths", 0) end
    for path in result.stdout:gmatch("[^\n]+") do files[path] = true end
  end

  local choices, targets = {}, {}
  for _, item in ipairs(items) do
    if item.url or files[item.path] then
      choices[#choices + 1] = { id = item.id, title = item.title, subtitle = item.subtitle }
      targets[item.id] = item
      if #choices == 2000 then break end
    end
  end
  return choices, targets
end

rex.action{
  name = "open_pane_link",
  title = "Open Link from Pane…",
  category = "Pane",
  keywords = "quickselect url file path scrollback",
  run = function(ctx)
    if not ctx.block_id then return end
    local output = recent_output(ctx.block_id)
    local process = terminal_call(ctx.block_id, "process")
    local cwd = process.foreground and process.foreground.cwd
    local choices, targets = find_links(output, cwd, process.home)
    if #choices == 0 then error("No URLs or existing files in recent pane output", 0) end

    local id, reason, detail = rex.ui.pick{ title = "Open Link from Pane", items = choices }
    if not id then
      if reason == "cancelled" or reason == "timeout" then return end
      error(detail or reason, 0)
    end

    local target = targets[id]
    if target.url then
      rex.client.queue("client.url.open", { url = target.url })
      return
    end

    local command = { "nvim" }
    if target.line then
      command[#command + 1] = "+call cursor(" .. target.line .. "," .. (target.column or "1") .. ")"
    end
    command[#command + 1] = "--"
    command[#command + 1] = target.path

    local _, err = rex.call("session.new_split", {
      session_id = ctx.session_id,
      anchor_id = ctx.block_id,
      direction = "horizontal",
      side = "after",
      focus = true,
      layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell",
        options = { cwd = cwd, command = command },
      },
    })
    if err then error(err, 0) end
  end,
}

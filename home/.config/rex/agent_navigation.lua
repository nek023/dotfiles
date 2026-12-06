local agent_executables = { claude = true, codex = true }
local agent_apps = { ["claude-code"] = true, codex = true }

local function is_agent_process(process)
  if not process then return false end

  local path = process.path or ""
  local executable = path:match("[^/]+$") or process.name
  local invoked = (process.invoked_path or ""):match("[^/]+$")
  local script = process.script or ""
  return agent_executables[executable] or agent_executables[invoked]
    or path:match("/claude/versions/[^/]+$")
    or script:match("/@anthropic%-ai/claude%-code/cli%.js$")
    or script:match("/@openai/codex/bin/codex%.js$")
end

local function pane_runs_agent(pane)
  local processes = rex.call("block.method", {
    session_id = pane.session_id,
    block_id = pane.block_id,
    method = "process",
  })
  if not processes then return false end
  if is_agent_process(processes.foreground) or is_agent_process(processes.child) then
    return true
  end
  for _, ancestor in ipairs(processes.ancestors or {}) do
    if is_agent_process(ancestor) then return true end
  end

  local foreground = processes.foreground
  if not foreground or not foreground.pid then return false end

  -- Status can remain after the agent exits, so match it to the current job.
  local status = rex.call("block.method", {
    session_id = pane.session_id,
    block_id = pane.block_id,
    method = "program_status",
  })
  for _, record in ipairs(status and status.records or {}) do
    if agent_apps[record.effective_app or record.app]
      and record.owner and record.owner.pid == foreground.pid then
      return true
    end
  end
  return false
end

local function append_panes(panes, node, session_id, window_id)
  if node.block_id then
    panes[#panes + 1] = {
      session_id = session_id,
      window_id = window_id,
      block_id = node.block_id,
    }
  elseif node.split then
    append_panes(panes, node.split.before, session_id, window_id)
    append_panes(panes, node.split.after, session_id, window_id)
  end
end

rex.action {
  name = "cycle_agent_panes",
  title = "Cycle Agent Panes",
  args = { previous = "boolean?" },
  run = function(ctx, args)
    local listing = rex.call("session.list")
    if not listing then return end

    local panes = {}
    for _, session in ipairs(listing.sessions) do
      local view = rex.session.view { session_id = session.session_id }
      if view then
        for _, window in ipairs(view.windows) do
          for _, layer in ipairs(window.layers) do
            if layer.layout then
              append_panes(panes, layer.layout, session.session_id, window.window_id)
            end
          end
        end
      end
    end

    local step = args.previous and -1 or 1
    local start = args.previous and 1 or #panes
    for index, pane in ipairs(panes) do
      if pane.block_id == ctx.block_id then
        start = index
        break
      end
    end

    for offset = 1, #panes do
      local pane = panes[(start - 1 + step * offset) % #panes + 1]
      if pane.block_id ~= ctx.block_id and pane_runs_agent(pane) then
        local focused = rex.session.focus_block {
          session_id = pane.session_id,
          block_id = pane.block_id,
        }
        if focused then
          -- Server focus alone does not switch the tab shown by the client.
          rex.client.queue("session.select", {
            session_id = pane.session_id,
            window_id = pane.window_id,
          })
          return
        end
      end
    end
  end,
}

-- Shared setup for headless Neovim E2E checks (loaded with dofile).
-- Supports arbitrary LSP servers via LSP_CMD_JSON / LSP_SERVER_NAME and emits
-- structured pass/fail assertions (plus optional JSON to NVIM_REPORT_JSON).
local M = {}
M.root = assert(os.getenv("CLEAR_LS_ROOT"), "run via tools/nvim/run.sh")
M.work = assert(os.getenv("CLEAR_LS_WORK"))
M.work_real = vim.uv.fs_realpath(M.work) or M.work
M.log = os.getenv("CLEAR_LS_LOG") or (M.work .. "/clear-ls.log")
M.server_name = os.getenv("LSP_SERVER_NAME") or "clear-ls"
M.checks = {}
M.failures = 0

local t0 = vim.uv.hrtime()
function M.elapsed() return (vim.uv.hrtime() - t0) / 1e6 end

function M.server_cmd()
  local raw = os.getenv("LSP_CMD_JSON")
  if raw and raw ~= "" then
    local ok, decoded = pcall(vim.json.decode, raw)
    if ok and type(decoded) == "table" and #decoded > 0 then
      local out = {}
      for i, part in ipairs(decoded) do
        out[i] = tostring(part):gsub("__LOG__", M.log)
      end
      return out
    end
  end
  return { M.root .. "/bin/clear-ls", "lsp", "--log-file", M.log, "--log-level", "debug" }
end

function M.start(file, extra_cfg)
  local caps = vim.lsp.protocol.make_client_capabilities()
  local cfg = {
    capabilities = caps,
    cmd = M.server_cmd(),
    filetypes = { "crystal" },
    root_markers = { "shard.yml" },
  }
  if extra_cfg then
    for k, v in pairs(extra_cfg) do cfg[k] = v end
  end
  vim.lsp.config("crystal_lsp", cfg)
  vim.lsp.enable("crystal_lsp")
  vim.cmd("edit " .. M.work .. "/" .. file)
  vim.wait(5000, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end)
  M.client = assert(vim.lsp.get_clients({ bufnr = 0 })[1], M.server_name .. " did not attach")
  return M
end

function M.td() return { uri = vim.uri_from_bufnr(0) } end
function M.at(line, col) return { textDocument = M.td(), position = { line = line, character = col } } end

function M.rel(path)
  if path:sub(1, #M.work_real + 1) == M.work_real .. "/" then
    return path:sub(#M.work_real + 2)
  end
  if path:sub(1, #M.work + 1) == M.work .. "/" then
    return path:sub(#M.work + 2)
  end
  return path:match("[^/]+$") or path
end

-- Synchronous request: result (or error), milliseconds.
function M.req(method, params, timeout)
  local t = vim.uv.hrtime()
  local r = M.client:request_sync(method, params, timeout or 15000, 0)
  return r and (r.result or r.err), (vim.uv.hrtime() - t) / 1e6
end

-- Hover text on one line, and milliseconds.
function M.hover(line, col)
  local r, ms = M.req("textDocument/hover", M.at(line, col))
  return (r and r.contents and r.contents.value or "nil"):gsub("\n", " | "), ms
end

-- Replace one line; waits past Neovim's 150 ms didChange debounce.
function M.set_line(line, text)
  vim.api.nvim_buf_set_lines(0, line, line + 1, false, { text })
  vim.wait(400)
end

-- Record a structured assertion result.
function M.check(name, ok, detail, method, latency_ms)
  local status = ok and "PASS" or "FAIL"
  if not ok then M.failures = M.failures + 1 end
  M.checks[#M.checks + 1] = {
    name = name,
    method = method or "nvim",
    status = status,
    latency_ms = latency_ms or 0,
    detail = tostring(detail or ""),
  }
  print(("[%s] %-34s %s"):format(status, name, tostring(detail or "")))
  return ok
end

function M.check_eq(name, actual, expected, method)
  local ok = actual == expected
  local detail = ok and tostring(actual) or ("expected %q, got %q"):format(tostring(expected), tostring(actual))
  return M.check(name, ok, detail, method)
end

function M.check_contains(name, actual, needle, method)
  local s = tostring(actual or "")
  local ok = s:find(needle, 1, true) ~= nil
  local detail = ok and s:sub(1, 100) or ("missing %q in %q"):format(needle, s:sub(1, 100))
  return M.check(name, ok, detail, method)
end

function M.finish()
  local rep = os.getenv("NVIM_REPORT_JSON")
  if rep and rep ~= "" then
    local f = io.open(rep, "w")
    if f then
      f:write(vim.json.encode({ server = M.server_name, checks = M.checks }))
      f:close()
    end
  end
  if M.client then
    M.client:stop()
    vim.wait(2000, function() return M.client:is_stopped() end)
  end
  if M.failures > 0 then
    io.stderr:write(("FAILED: %d/%d check(s)\n"):format(M.failures, #M.checks))
    vim.cmd("cq!")
  else
    vim.cmd("qa!")
  end
end

return M

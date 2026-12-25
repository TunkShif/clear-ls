-- Multi-root workspace folder lifecycle via vim.lsp.buf.add/remove_workspace_folder:
-- one client over two projects that each have their own `lib/dep`.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua")
local work = H.work

vim.lsp.config("crystal_lsp", {
  capabilities = vim.lsp.protocol.make_client_capabilities(),
  cmd = H.server_cmd(),
  filetypes = { "crystal" },
  root_dir = work .. "/app",
  workspace_folders = { { uri = vim.uri_from_fname(work .. "/app"), name = work .. "/app" } },
  reuse_client = function() return true end,
})
vim.lsp.enable("crystal_lsp")
vim.cmd("edit " .. work .. "/app/src/app.cr")
vim.wait(5000, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end)
local client = assert(vim.lsp.get_clients({ bufnr = 0 })[1], H.server_name .. " did not attach")
H.client = client

local app_buf = vim.api.nvim_get_current_buf()
local function errors(buf)
  local out = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do out[#out + 1] = (d.lnum + 1) .. ": " .. d.message end
  return #out == 0 and "none" or table.concat(out, "; ")
end
local function def_at(buf, line, col)
  local r = client:request_sync("textDocument/definition",
    { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = line, character = col } }, 10000, buf)
  local loc = r and r.result and r.result[1]
  return loc and H.rel(vim.uri_to_fname(loc.uri)) or "nil"
end
local function hover_at(buf, line, col)
  local r = client:request_sync("textDocument/hover",
    { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = line, character = col } }, 10000, buf)
  local v = r and r.result and r.result.contents.value or "nil"
  return (v:gsub("\n", " | "))
end
local function log_has(pat)
  local f = io.open(H.log); if not f then return false end
  local s = f:read("a"); f:close()
  return s:find(pat) ~= nil
end

-- 1. app alone
vim.wait(20000, function() return #vim.diagnostic.get(app_buf) > 0 end)
H.check_contains("app initial diagnostic", errors(app_buf), "app_error", "textDocument/publishDiagnostics")
H.check_eq("app Dep.v1 def", def_at(app_buf, 4, 9), "app/lib/dep/src/dep.cr", "textDocument/definition")

-- 2. tool buffer before its folder is added
vim.cmd("edit " .. work .. "/tool/src/tool.cr")
local tool_buf = vim.api.nvim_get_current_buf()
vim.wait(1000)
H.check_eq("before add: tool Dep.v2 nil", def_at(tool_buf, 4, 9), "nil", "textDocument/definition")

-- 3. add workspace folder
vim.lsp.buf.add_workspace_folder(work .. "/tool")
vim.wait(10000, function() return log_has("index ready: [^\n]*/tool:") end)
H.check_eq("after add: tool Dep.v2 def", def_at(tool_buf, 4, 9), "tool/lib/dep/src/dep.cr", "textDocument/definition")
H.check_contains("after add: tool Dep.v2 hover", hover_at(tool_buf, 4, 9), "String", "textDocument/hover")

vim.wait(20000, function() return #vim.diagnostic.get(tool_buf) > 0 end)
H.check_contains("tool diagnostic", errors(tool_buf), "tool_error", "textDocument/publishDiagnostics")
H.check_eq("app Dep.v1 preserved", def_at(app_buf, 4, 9), "app/lib/dep/src/dep.cr", "textDocument/definition")

local syms = client:request_sync("workspace/symbol", { query = "Widget" }, 10000, 0)
local where = {}
for _, s in ipairs(syms and syms.result or {}) do
  if s.name == "Widget" then where[#where + 1] = H.rel(vim.uri_to_fname(s.location.uri)) end
end
table.sort(where)
H.check_eq("workspace/symbol across both roots", table.concat(where, ", "), "app/src/app.cr, tool/src/tool.cr", "workspace/symbol")

-- 4. remove workspace folder
vim.lsp.buf.remove_workspace_folder(work .. "/tool")
vim.wait(5000, function() return #vim.diagnostic.get(tool_buf) == 0 end)
H.check_eq("after remove: tool diags cleared", errors(tool_buf), "none", "workspace/didChangeWorkspaceFolders")
H.check_eq("after remove: tool Dep.v2 nil", def_at(tool_buf, 4, 9), "nil", "workspace/didChangeWorkspaceFolders")
H.check_contains("after remove: app diags kept", errors(app_buf), "app_error", "workspace/didChangeWorkspaceFolders")

H.finish()

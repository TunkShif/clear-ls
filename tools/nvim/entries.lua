-- Entry target resolution and window/showMessage warnings in Neovim:
-- 1. Library shard `lib_ok` (`name: my-lib`, no `targets`, `src/my-lib.cr`)
--    resolves silently via convention and publishes diagnostics in required files.
-- 2. Adding `no_entry` (`name: orphan`, no `targets`, no `src/orphan.cr`) emits
--    a single `window/showMessage` warning explaining single-file fallback.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua")
local work = H.work
local shown = {}

vim.lsp.handlers["window/showMessage"] = function(_, result)
  if result then
    shown[#shown + 1] = { type = result.type, message = result.message }
  end
end

vim.lsp.config("crystal_lsp", {
  capabilities = vim.lsp.protocol.make_client_capabilities(),
  cmd = H.server_cmd(),
  filetypes = { "crystal" },
  root_dir = work .. "/lib_ok",
  workspace_folders = { { uri = vim.uri_from_fname(work .. "/lib_ok"), name = work .. "/lib_ok" } },
  reuse_client = function() return true end,
})
vim.lsp.enable("crystal_lsp")
vim.cmd("edit " .. work .. "/lib_ok/src/my_lib/util.cr")
vim.wait(5000, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end)
local client = assert(vim.lsp.get_clients({ bufnr = 0 })[1], H.server_name .. " did not attach")
H.client = client

local util_buf = vim.api.nvim_get_current_buf()
vim.wait(15000, function() return #vim.diagnostic.get(util_buf) > 0 end)
local diags = vim.diagnostic.get(util_buf)
H.check_eq("lib_ok emits no warnings", #shown, 0, "window/showMessage")
H.check("lib_ok publishes diagnostic in util.cr", #diags == 1 and diags[1].message:find("nope", 1, true) ~= nil,
  #diags > 0 and diags[1].message or "none", "textDocument/publishDiagnostics")

vim.lsp.buf.add_workspace_folder(work .. "/no_entry")
vim.wait(5000, function() return #shown > 0 end)
H.check_eq("no_entry emits single warning", #shown, 1, "window/showMessage")
H.check_contains("no_entry warning explains fallback", shown[1] and shown[1].message or "", "single-file mode", "window/showMessage")

H.finish()

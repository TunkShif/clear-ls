-- Entry target resolution and warnings:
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

vim.lsp.config("clear_ls", {
  capabilities = vim.lsp.protocol.make_client_capabilities(),
  cmd = { H.root .. "/bin/clear-ls", "lsp", "--log-file", H.log, "--log-level", "debug" },
  filetypes = { "crystal" },
  root_dir = work .. "/lib_ok",
  workspace_folders = { { uri = vim.uri_from_fname(work .. "/lib_ok"), name = work .. "/lib_ok" } },
  reuse_client = function() return true end,
})
vim.lsp.enable("clear_ls")
vim.cmd("edit " .. work .. "/lib_ok/src/my_lib/util.cr")
vim.wait(5000, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end)
local client = assert(vim.lsp.get_clients({ bufnr = 0 })[1], "clear-ls did not attach")
H.client = client

local util_buf = vim.api.nvim_get_current_buf()
vim.wait(15000, function() return #vim.diagnostic.get(util_buf) > 0 end)
local diags = vim.diagnostic.get(util_buf)
print("lib_ok warnings: " .. #shown)
print("lib_ok util.cr diagnostics: " .. #diags .. (diags[1] and (" (" .. diags[1].message .. ")") or ""))

vim.lsp.buf.add_workspace_folder(work .. "/no_entry")
vim.wait(5000, function() return #shown > 0 end)
print("after adding no_entry warnings: " .. #shown)
for _, m in ipairs(shown) do
  print(("showMessage type=%d: %s"):format(m.type, m.message))
end

H.finish()

-- Async compiler diagnostics, inlay hint refresh, :e reload, fix+save clear,
-- compiler facts hover, macro expansion, and unsaved buffer formatting in Neovim.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")
local td, req = H.td(), H.req
local function hover(line, col)
  local r, t = req("textDocument/hover", { textDocument = td, position = { line = line, character = col } })
  return (r and r.contents.value or "nil"):gsub("\n", " | "), t
end

-- 1. hover answers while the first check runs; undeclared ivar typed from assignment
local h1 = hover(11, 0)
H.check_contains("hover w before check", h1, "w", "textDocument/hover")
local su0 = vim.uri_from_fname(H.work .. "/src/shapes.cr")
local sh0 = req("textDocument/hover", { textDocument = { uri = su0 }, position = { line = 18, character = 5 } })
H.check_contains("hover @label before check", sh0 and sh0.contents.value or "nil", "@label : String", "textDocument/hover")

-- 2. diagnostics arrive asynchronously & inlay hints refresh
vim.lsp.inlay_hint.enable(true, { bufnr = 0 })
vim.wait(15000, function() return #vim.diagnostic.get(0) > 0 end)
local diags = vim.diagnostic.get(0)
H.check("async diagnostic received", #diags > 0 and diags[1].lnum + 1 == 15,
  #diags > 0 and (("%d:%d %s"):format(diags[1].lnum + 1, diags[1].col + 1, diags[1].message)) or "none",
  "textDocument/publishDiagnostics")
vim.wait(500)

local shown = {}
for _, ih in ipairs(vim.lsp.inlay_hint.get({ bufnr = 0 })) do
  shown[#shown + 1] = (ih.inlay_hint.position.line + 1) .. ih.inlay_hint.label
end
local shown_str = table.concat(shown, " ")
H.check("inlay hints refreshed after check",
  shown_str:find("12: Int32", 1, true) ~= nil and shown_str:find("13: String", 1, true) ~= nil,
  shown_str, "textDocument/inlayHint")

-- 2c. `:e` (didClose + didOpen) keeps the diagnostic
vim.cmd("edit")
vim.wait(1000)
H.check_eq("diagnostics preserved after :e", #vim.diagnostic.get(0), 1, "textDocument/publishDiagnostics")

-- 3. compiler facts: generated methods and definition
H.check_contains("hover w after check", hover(11, 0), "w : Int32", "textDocument/hover")
H.check_contains("hover p after check", hover(12, 0), "p : String", "textDocument/hover")
local def = req("textDocument/definition", { textDocument = td, position = { line = 11, character = 7 } })
local def_loc = def and def[1] and (vim.uri_to_fname(def[1].uri):match("[^/]+$") .. ":" .. (def[1].range.start.line + 1)) or "nil"
H.check_eq("definition s.width", def_loc, "shapes.cr:9", "textDocument/definition")

-- 4. fix + save clears the diagnostic
vim.api.nvim_buf_set_lines(0, 14, 15, false, { "puts s.area" })
vim.cmd("write")
vim.wait(15000, function() return #vim.diagnostic.get(0) == 0 end)
H.check_eq("diagnostics cleared after fix+save", #vim.diagnostic.get(0), 0, "textDocument/publishDiagnostics")

vim.wait(1000)
vim.cmd("edit " .. H.work .. "/src/shapes.cr")
local sh = req("textDocument/hover", { textDocument = { uri = vim.uri_from_bufnr(0) }, position = { line = 18, character = 5 } })
H.check_contains("hover @label compiler-backed", sh and sh.contents.value or "nil", "@label : String", "textDocument/hover")
vim.cmd("buffer " .. H.work .. "/src/app.cr")

-- 5. macro expansion of `getter` and `define_fsm` in shapes.cr
local su = vim.uri_from_fname(H.work .. "/src/shapes.cr")
local ex = req("clearLs/expandMacro", { textDocument = { uri = su }, position = { line = 11, character = 3 } })
H.check("clearLs/expandMacro getter", ex and ex.status == "ok",
  ex and (ex.status .. " / " .. (ex.expansions and ex.expansions[1] and ex.expansions[1].original or "nil")) or "nil",
  "clearLs/expandMacro")
local ex_fsm = req("clearLs/expandMacro", { textDocument = { uri = su }, position = { line = 39, character = 3 } })
local fsm_code = ex_fsm and ex_fsm.expansions and ex_fsm.expansions[1] and ex_fsm.expansions[1].steps and ex_fsm.expansions[1].steps[1] and ex_fsm.expansions[1].steps[1].source or ""
H.check("clearLs/expandMacro define_fsm",
  ex_fsm and ex_fsm.status == "ok" and fsm_code:find("enum State", 1, true) ~= nil and fsm_code:find("def run!", 1, true) ~= nil,
  ex_fsm and (ex_fsm.status .. " / " .. fsm_code:gsub("\n", " "):sub(1, 100)) or "nil",
  "clearLs/expandMacro")

-- 6. formatting of unsaved buffer text applied via vim.lsp.util.apply_text_edits
vim.api.nvim_buf_set_lines(0, 2, 3, false, { "def twice( x )" })
vim.wait(300)
local edits = req("textDocument/formatting", { textDocument = td, options = { tabSize = 2, insertSpaces = true } })
H.check("unsaved formatting returns edits", edits and #edits > 0, ("n=%d"):format(edits and #edits or 0), "textDocument/formatting")
if edits and #edits > 0 then
  vim.lsp.util.apply_text_edits(edits, vim.api.nvim_get_current_buf(), "utf-16")
  H.check_eq("apply_text_edits formats line 3", vim.api.nvim_buf_get_lines(0, 2, 3, false)[1], "def twice(x)", "textDocument/formatting")
end

H.finish()

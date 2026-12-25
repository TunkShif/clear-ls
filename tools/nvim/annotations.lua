-- Annotation completion, hover, and insert-mode `[` autotrigger in Neovim's
-- built-in completion client.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/demo.cr")
local triggers = (H.client.server_capabilities.completionProvider or {}).triggerCharacters or {}
local trigger_str = table.concat(triggers, " ")
H.check_contains("completion triggerCharacters has [", trigger_str, "[", "initialize")

vim.lsp.completion.enable(true, H.client.id, 0, { autotrigger = true })
local last = vim.api.nvim_buf_line_count(0) -- `x = 1`

local function ask(text)
  vim.api.nvim_buf_set_lines(0, last - 1, last, false, { text })
  vim.wait(400)
  local r = H.req("textDocument/completion", { textDocument = H.td(), position = { line = last - 1, character = #text } })
  local labels = {}
  for i, it in ipairs(r and r.items or {}) do if i <= 8 then labels[#labels + 1] = it.label end end
  table.sort(labels)
  return table.concat(labels, " ")
end

H.check_contains("explicit @[JSON::", ask("@[JSON::"), "Field", "textDocument/completion")
H.check_contains('explicit @[Link("m", pk', ask('@[Link("m", pk'), "pkg_config:", "textDocument/completion")
H.check_contains("explicit @[JSON::Field(ke", ask("@[JSON::Field(ke"), "key:", "textDocument/completion")
H.check_contains("explicit @[YAML::", ask("@[YAML::"), "Field", "textDocument/completion")
H.check_contains("explicit @[YAML::Field(ke", ask("@[YAML::Field(ke"), "key:", "textDocument/completion")
H.check_contains("explicit @[Fl", ask("@[Fl"), "Flags", "textDocument/completion")
H.check_contains("explicit @[FieldT", ask("@[FieldT"), "FieldTag", "textDocument/completion")
vim.api.nvim_buf_set_lines(0, last - 1, last, false, { "x = 1" })
vim.wait(400)

H.check_contains("hover Raises", H.hover(4, 4), "Raises", "textDocument/hover")
H.check_contains('hover "m" positional arg', H.hover(2, 7), "lib : String", "textDocument/hover")
H.check_contains("hover ldflags", H.hover(2, 13), "ldflags", "textDocument/hover")
H.check_contains("hover emit_null", H.hover(11, 30), "emit_null", "textDocument/hover")
H.check_contains("hover Flags", H.hover(20, 3), "Flags", "textDocument/hover")
H.check_contains("hover custom FieldTag", H.hover(30, 5), "FieldTag", "textDocument/hover")

-- Real insert-mode typing tests InsertCharPre + autotrigger.
local cases = {
  { "@[", function(n) return n >= 10 end, "autotrigger @[ opens annotations" },
  { "@[JSON::", function(n, ls) return n >= 2 and ls:find("Field", 1, true) ~= nil end, "autotrigger @[JSON:: opens JSON attrs" },
  { "@[YAML::", function(n, ls) return n >= 2 and ls:find("Field", 1, true) ~= nil end, "autotrigger @[YAML:: opens YAML attrs" },
  { "xs = [", function(n) return n == 0 end, "autotrigger xs = [ opens nothing" },
}

local function step(i)
  if i > #cases then
    vim.api.nvim_buf_set_lines(0, last - 1, last, false, { "x = 1" })
    H.finish()
    return
  end
  local c = cases[i]
  vim.api.nvim_buf_set_lines(0, last - 1, last, false, { "" })
  vim.api.nvim_win_set_cursor(0, { last, 0 })
  vim.api.nvim_input("i" .. c[1])
  vim.defer_fn(function()
    local info = vim.fn.complete_info({ "items" })
    local labels = {}
    for k, it in ipairs(info.items) do if k <= 8 then labels[#labels + 1] = it.word end end
    local ls = table.concat(labels, " ")
    H.check(c[3], c[2](#info.items, ls), ("n=%d: %s"):format(#info.items, ls), "nvim:autotrigger")
    vim.api.nvim_input("<C-e><Esc>")
    vim.defer_fn(function() step(i + 1) end, 300)
  end, 1500)
end
vim.defer_fn(function() step(1) end, 400)

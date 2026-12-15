# Editors

## Neovim

Neovim 0.11 or later, with the built-in LSP client. Neovim already detects
`.cr` files as `crystal`.

Create `~/.config/nvim/lsp/clear_ls.lua`:

```lua
return {
  cmd = { "clear-ls", "lsp" }, -- add "--log-file", "/tmp/clear-ls.log" to debug
  filetypes = { "crystal" },
  root_markers = { "shard.yml", ".git" },
  init_options = {
    completion = { blockStyle = "braces" }, -- or "do"
  },
}
```

Then enable it in your `init.lua`, along with inlay hints, which Neovim turns
off by default:

```lua
vim.lsp.enable("clear_ls")
vim.lsp.inlay_hint.enable(true)
```

**Completion plugins.** clear-ls completes method names without `()`, which
is the usual Crystal style (`puts "hi"`, `user.name`). blink.cmp adds
brackets unless you turn that off for Crystal:

```lua
require("blink.cmp").setup({
  completion = {
    accept = { auto_brackets = { blocked_filetypes = { "crystal" } } },
  },
})
```

If you use nvim-cmp with nvim-autopairs, exclude Crystal there instead:
`cmp_autopairs.on_confirm_done({ filetypes = { crystal = false } })`.

**More than one project.** To add a folder to the running server, run
`:lua vim.lsp.buf.add_workspace_folder("/path/to/other")`. Buffers under that
folder then attach to the same client. References and rename stay within one
project. Workspace symbols cover all of them.

**Macro expansion.** `clearLs/expandMacro` expands the macro call under the
cursor in the saved file. Hook macros such as `inherited` and `included`
can't be expanded this way. This command shows the expansion in a floating
window:

```lua
vim.api.nvim_create_user_command("CrystalExpand", function()
  local params = vim.lsp.util.make_position_params(0, "utf-16")
  vim.lsp.buf_request(0, "clearLs/expandMacro", params, function(err, res)
    if err then return vim.notify(err.message, vim.log.levels.WARN) end
    local lines = { "# " .. res.message }
    for _, e in ipairs(res.expansions) do
      table.insert(lines, "# " .. e.original)
      for _, s in ipairs(e.steps) do vim.list_extend(lines, vim.split(s.source, "\n")) end
    end
    vim.lsp.util.open_floating_preview(lines, "crystal")
  end)
end, {})
```

## Other editors

Any LSP client that can start a stdio server works. Configure it to run
`clear-ls lsp` for Crystal files and to send settings under the `clearLs`
key. The server also handles these custom requests:

| Request | Params | Result |
|---|---|---|
| `clearLs/expandMacro` | `{textDocument, position}` | `{status, message, expansions: [{original, steps: [{source, macros}]}]}` |
| `clearLs/clearCache` | none | Deletes the caches and re-indexes |
| `clearLs/syntaxTree` | `{textDocument}` | The file's syntax tree as an S-expression (for debugging) |
| `clearLs/memoryStats` | none | Process OS/GC/libc memory and internal cache attribution (for debugging / profiling) |
| `clearLs/perfStats` | none | Per-method request counts and latency stats (for debugging / profiling) |


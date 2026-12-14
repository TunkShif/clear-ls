-- Headless recovery check: keeps block hints/tokens across `u.foo =`,
-- declarations inside macro calls (`memoize def`), and `Coll#m`/`#n`
-- across `{}` / `{} of String =>` / `[]`.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

local function line_of(needle)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for i, line in ipairs(lines) do
    local col = line:find(needle, 1, true)
    if col then return i - 1, col - 1 end
  end
  error("missing line for: " .. needle)
end

local function hints_in(start_line, end_line)
  local hints = H.req("textDocument/inlayHint", {
    textDocument = H.td(),
    range = { start = { line = start_line, character = 0 }, ["end"] = { line = end_line, character = 0 } },
  })
  local out = {}
  for _, h in ipairs(hints or {}) do
    out[#out + 1] = (h.position.line + 1) .. h.label
  end
  return table.concat(out, "  ")
end

local function token_count()
  local r = H.req("textDocument/semanticTokens/full", { textDocument = H.td() })
  return r and r.data and (#r.data / 5) or 0
end

local function symbols_summary()
  local syms = H.req("textDocument/documentSymbol", { textDocument = H.td() })
  local out = {}
  for _, s in ipairs(syms or {}) do
    if s.name == "Service" or s.name == "Coll" then
      local kids = {}
      for _, ch in ipairs(s.children or {}) do
        kids[#kids + 1] = ch.name
      end
      out[#out + 1] = s.name .. "[" .. table.concat(kids, ",") .. "]"
    end
  end
  return table.concat(out, " ")
end

local use_line = select(1, line_of("def use_block"))
local foo_line = select(1, line_of('u.foo = "ok"'))
local bar_line, bar_col = line_of("def bar")
local coll_line = select(1, line_of("e = {} of String => Int32"))
local a_line, a_col = line_of("a = 1")
local b_line, b_col = line_of("b = 2")

print("clean hints(use_block): " .. hints_in(use_line, use_line + 6))
print("clean tokens:           " .. token_count())
print("clean symbols:          " .. symbols_summary())
print("clean hover a / b / bar: " .. H.hover(a_line, a_col) .. " // " .. H.hover(b_line, b_col) .. " // " .. H.hover(bar_line, bar_col + 4))

H.set_line(foo_line, "    u.foo =")
print("after u.foo = hints:    " .. hints_in(use_line, use_line + 6))
print("after u.foo = tokens:   " .. token_count())

for _, expr in ipairs({ "{}", "{} of String =>", "[]" }) do
  H.set_line(coll_line, "    e = " .. expr)
  print("coll " .. expr .. ": " .. symbols_summary() .. " | a=" .. H.hover(a_line, a_col) .. " | b=" .. H.hover(b_line, b_col))
end

H.finish()

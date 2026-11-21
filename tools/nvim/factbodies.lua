-- Compiler facts carry the materialised body: a generated def without a
-- return type is typed by its body (`delegate size` is Int32), and the
-- block-forwarding overload types the block argument.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")
local hover, ms = H.hover, H.elapsed

print("hover s before check: " .. hover(16, 0))
vim.wait(60000, function() return hover(16, 0):find("s : Int32", 1, true) ~= nil end, 500)
print(("[%.0fms] hover s after check: %s"):format(ms(), hover(16, 0)))
print("hover w after check: " .. hover(17, 0))
print("hover i (block arg) after check: " .. hover(18, 14))
H.finish()

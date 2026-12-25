# Top comment mentioning AuditItem and compute

class AuditItem
  getter title : String

  def initialize(@title : String)
  end

  def label : String
    "item:#{@title}"
  end
end

def unicode_demo : Int32
  tag = "café 中文 😀"; size_val = tag.size
  # UTF-16 check: 😀 is 2 UTF-16 code units before `size_val` and `tag.size`
  size_val + tag.bytesize
end

def run_audit : String
  item = AuditItem.new("alpha")
  lit = "plain string with AuditItem inside"
  heredoc = <<-TXT
    multiline text
    TXT
  xs = [1, 2, 3]
  # scratch line for broken syntax and rapid edits
  "#{item.label} #{lit.size} #{heredoc.size} #{xs.size} #{unicode_demo}"
end

run_audit

# Extended UTF-16 grapheme cluster check: combining mark + ZWJ emoji + subscripts
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
def grapheme_demo : Int32
  formula = "e\u0301 + 👩‍🔬 + H₂O"; gcount = formula.grapheme_size
  gcount + formula.bytesize
end

grapheme_demo

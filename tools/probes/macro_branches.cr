# Counts `{% if/unless %}` branches (Phase 21): inside method bodies and
# at declaration level, how many are plain Crystal text, parse alone,
# have a `flag?`-only condition, and (declaration level) hold defs.
# `{% if %}` inside `macro` defs is left out.
#
#   bin/probes/macro_branches DIR...
#
# ENV: SHOW=1 lists plain branches that don't parse alone.
require "../../src/clear_ls"
include ClearLS

alias Node = Syntax::Node

FLAG_ONLY = /\A(?:\s|!|&&|\|\||\(|\)|flag\?\(:?"?\w+"?\))*\z/

stats = {"body" => Hash(String, Int32).new(0), "decl" => Hash(String, Int32).new(0)}
parser = Syntax::Parser.new

# Branch bodies of a `{% if %}` chain, with the node holding each branch's
# condition (nil for `{% else %}`).
branches = uninitialized Node -> Array({Node?, Node})
branches = ->(n : Node) do
  out = [] of {Node?, Node}
  n.field(Syntax::Field::Then).try { |b| out << {n.field(Syntax::Field::Cond), b} }
  if alt = n.field(Syntax::Field::Else)
    if alt.kind.macro_elsif?
      out.concat(branches.call(alt))
    else
      alt.field(Syntax::Field::Body).try { |b| out << {nil, b} }
    end
  end
  out
end

# "body", "decl", or nil inside a `macro` def (its text is macro output).
context = ->(n : Node) do
  p = n.parent
  while p
    return nil if p.kind.macro_def?
    return "body" if p.kind.method_def?
    p = p.parent
  end
  "decl"
end

files = ARGV.flat_map { |d| Dir.glob(File.join(d, "**", "*.cr")) }
files.reject! { |f| f.includes?("/compiler/") || f.includes?("/spec/") }
files.each do |path|
  text = File.read(path)
  tree = parser.parse(text)
  tree.root.walk do |n|
    next true unless n.kind.macro_if? || n.kind.macro_unless?
    s = stats[context.call(n) || next false]
    s["ifs"] += 1
    s["flag-only"] += 1 if n.field(Syntax::Field::Cond).try { |c| c.text.matches?(FLAG_ONLY) }
    branches.call(n).each do |(_, body)|
      s["branches"] += 1
      kids = body.named_children.reject(&.kind.comment?)
      next if kids.empty?
      unless kids.all?(&.kind.macro_content?)
        s[kids.any? { |k| k.kind.macro_expression? } ? "with {{ }}" : "with other macro nodes"] += 1
        next
      end
      s["plain"] += 1
      sub = parser.parse_ranges(text, kids.map(&.range), tree.line_index)
      if sub.has_error?
        puts "#{path}:#{tree.line_index.point(body.start_byte).line + 1}" if ENV["SHOW"]?
        next
      end
      s["parse alone"] += 1
      defs = 0
      sub.root.walk { |d| defs += 1 if d.kind.method_def?; true }
      s["defs in plain branches"] += defs
    end
    true
  end
end

keys = ["ifs", "flag-only", "branches", "plain", "parse alone", "with {{ }}", "with other macro nodes", "defs in plain branches"]
puts "#{files.size} files"
puts "%-24s %8s %8s" % {"", "body", "decl"}
keys.each { |k| puts "%-24s %8d %8d" % {k, stats["body"][k], stats["decl"][k]} }

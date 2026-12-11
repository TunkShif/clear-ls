require "../spec_helper"

include ClearLS

# Helpers shared by the macros specs. `macro_src` is any source containing the
# macro definition (inline defs for unit specs, stdlib excerpts for goldens);
# `call_src` is a one-expression program whose first expression is the call.
module MacroSpec
  extend self

  def parse_root(src : String) : Syntax::Node
    Syntax::Parser.new.parse(src).root
  end

  def find_macro_def(src : String, name : String? = nil) : Syntax::Node
    found : Syntax::Node? = nil
    parse_root(src).walk do |n|
      if n.kind.macro_def? && (name.nil? || n.field_text(Syntax::Field::Name) == name)
        found = n
        false
      else
        true
      end
    end
    found.not_nil!
  end

  def expand(macro_src : String, call_src : String,
             host : Macros::Host = Macros::Host.new,
             step_limit = 100_000, max_output = 256 * 1024,
             file = "spec.cr") : Macros::Result
    call = parse_root(call_src).named_child(0).not_nil!
    Macros::Expander.new(host, step_limit: step_limit, max_output: max_output)
      .expand(find_macro_def(macro_src), call, file)
  end

  def expand!(macro_src : String, call_src : String, **opts) : String
    r = expand(macro_src, call_src, **opts)
    unless r.ok?
      raise "expansion failed: #{r.failure.try(&.message)}"
    end
    r.text.not_nil!
  end

  # Collapse whitespace runs and rename `__temp_N` by first appearance so the
  # expansion can be compared to compiler output (which is re-parsed `to_s`).
  def normalize(s : String) : String
    s = s.gsub(/\s+/, " ").strip
    map = {} of String => String
    s.gsub(/__temp_\d+/) do |m|
      map[m] ||= "__t#{map.size}"
    end
  end
end

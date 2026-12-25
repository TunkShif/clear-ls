# Macro survey extractor.
# Reads lines "group<TAB>path" from STDIN, parses each file with the compiler's
# own parser, and prints one JSON record per line to STDOUT:
#   {"k":"file", ...}    one per file (ok / parse error)
#   {"k":"macro", ...}   one per `macro` definition
#   {"k":"inline", ...}  one per top-level macro node ({{ }}, {% %}) in normal code
#   {"k":"call", ...}    one per Call in normal code with no receiver or a Crystal::Path receiver
require "compiler/crystal/syntax"
require "json"

include Crystal

HOOKS         = %w(inherited included extended method_added finished method_missing)
TOPLEVEL_FUNS = %w(debug env flag? host_flag? puts print p p! pp pp! raise warning run skip_file system ` read_file read_file? parse_type compare_versions file_exists? sizeof instance_sizeof)
NAMEISH       = %w(name id stringify class_name)

# Collected features of a piece of macro code / macro body.
class Feat
  property counts = Hash(String, Int32).new(0)
  property methods = [] of Tuple(String, String) # {receiver kind, name}
  property paths = [] of String

  def add(f : String, n = 1)
    counts[f] += n
  end

  def to_json(j : JSON::Builder)
    j.object do
      j.field "feat", counts
      j.field "methods", methods.map { |r, n| [r, n] }
      j.field "paths", paths.uniq.first(10)
    end
  end
end

def recv_kind(obj : ASTNode?, depth = 0) : String
  case obj
  when Nil         then ""
  when InstanceVar then obj.name
  when Crystal::Path        then "Path"
  when Var         then "var"
  when Call
    if obj.obj.nil? && obj.args.empty? && !TOPLEVEL_FUNS.includes?(obj.name)
      "var"
    elsif depth >= 1
      "#{recv_kind(obj.obj, depth + 1)}.#{obj.name}".sub(/^\.\.+/, ".")
    else
      r = recv_kind(obj.obj, depth + 1)
      r.empty? ? obj.name : "#{r}.#{obj.name}"
    end
  when StringLiteral, NumberLiteral, SymbolLiteral, BoolLiteral, NilLiteral, ArrayLiteral, HashLiteral, TupleLiteral, NamedTupleLiteral, StringInterpolation
    "literal"
  else
    obj.class.name.split("::").last
  end
end

# Visits the Crystal code inside {{ }} / {% %}.
class MacroCodeVisitor < Visitor
  def initialize(@f : Feat)
  end

  def visit(node : InstanceVar)
    if node.name.in?("@type", "@def", "@caller", "@top_level")
      @f.add(node.name)
    else
      @f.add("ivar_other")
    end
    true
  end

  def visit(node : Crystal::Path)
    @f.add("path")
    @f.paths << node.names.join("::")
    false
  end

  # `x.is_a?(StringLiteral)` parses as IsA; its argument is an AST class name, not a type lookup.
  def visit(node : IsA)
    @f.methods << {recv_kind(node.obj), node.nil_check? ? "nil?" : "is_a?"}
    node.obj.accept(self)
    false
  end

  # skip the `of T` part (e.g. %w() literals carry `of String`)
  def visit(node : ArrayLiteral)
    node.elements.each &.accept(self)
    false
  end

  def visit(node : HashLiteral)
    node.entries.each { |e| e.key.accept(self); e.value.accept(self) }
    false
  end

  def visit(node : RespondsTo)
    @f.methods << {recv_kind(node.obj), "responds_to?"}
    node.obj.accept(self)
    false
  end

  def visit(node : TypeOf)
    @f.add("typeof")
    true
  end

  def visit(node : Yield)
    @f.add("yield")
    true
  end

  def visit(node : Assign)
    @f.add("assign")
    true
  end

  def visit(node : MultiAssign)
    @f.add("assign")
    true
  end

  def visit(node : If)
    @f.add("if")
    true
  end

  def visit(node : Unless)
    @f.add("unless")
    true
  end

  def visit(node : MacroFor)
    @f.add("for")
    true
  end

  def visit(node : MacroIf)
    @f.add(node.is_unless? ? "unless" : "if")
    true
  end

  def visit(node : Call)
    obj = node.obj
    if obj.nil? && node.args.empty? && node.named_args.nil? && node.block.nil? && !TOPLEVEL_FUNS.includes?(node.name)
      return false # bare identifier: a macro variable / argument
    end
    rk = recv_kind(obj)
    @f.methods << {rk, node.name}
    @f.add("@type_nameish") if obj.is_a?(InstanceVar) && obj.name == "@type" && NAMEISH.includes?(node.name)
    case node.name
    when "raise", "warning", "run", "env", "read_file", "read_file?", "system", "`", "flag?", "skip_file", "debug", "puts", "p", "pp", "parse_type", "file_exists?", "compare_versions"
      @f.add(node.name) if obj.nil?
    when "body"
      @f.add("block.body") if obj.is_a?(Call) && obj.name == "block" || obj.is_a?(Var) && obj.name == "block"
    when "<", "<=", ">", ">=", "=="
      if obj.is_a?(InstanceVar) && obj.name == "@type" || obj.is_a?(Crystal::Path) || obj.is_a?(Call) && obj.name.in?("resolve", "resolve?", "superclass", "type") || node.args.any?(Crystal::Path)
        @f.add("type_cmp")
      end
    end
    if node.name == "is_a?"
      # AST class names such as StringLiteral are not type lookups
      obj.try &.accept(self)
      node.block.try &.accept(self)
      return false
    end
    true
  end

  def visit(node)
    true
  end
end

# Analyzes a macro body (MacroLiteral / MacroExpression / MacroIf / ...).
class BodyAnalyzer
  getter own = Feat.new
  getter deferred = Feat.new
  getter text = String::Builder.new # literal text, interpolations replaced

  def initialize
  end

  def body(node : ASTNode, deferred = false)
    f = deferred ? @deferred : @own
    case node
    when Expressions
      node.expressions.each { |e| body(e, deferred) }
    when MacroLiteral
      @text << node.value unless deferred
    when MacroExpression
      @text << (node.output? ? "__x__" : "") unless deferred
      code(node.exp, f)
      if node.output? && node.exp.is_a?(InstanceVar) && node.exp.as(InstanceVar).name == "@type"
        f.add("@type_nameish")
      end
    when MacroIf
      f.add(node.is_unless? ? "unless" : "if")
      code(node.cond, f)
      body(node.then, deferred)
      body(node.else, deferred)
    when MacroFor
      f.add("for")
      code(node.exp, f)
      body(node.body, deferred)
    when MacroVar
      f.add("freshvar")
      @text << "__v__" unless deferred
      node.exps.try &.each { |e| code(e, f) }
    when MacroVerbatim
      f.add("verbatim")
      body(node.exp, true)
    when Nop
    else
      code(node, f)
    end
  end

  def code(node : ASTNode, f : Feat)
    node.accept(MacroCodeVisitor.new(f))
  end

  # Escaped \{{ }} / \{% %} survive as literal text: re-parse the snippets.
  def scan_escaped(txt : String)
    txt.scan(/\{\{(.*?)\}\}|\{%(.*?)%\}/m) do |m|
      src = (m[1]? || m[2]? || "").strip
      @deferred.add("escaped")
      src = src.sub(/^(if|unless|elsif)\s+/, "")
      if mm = src.match(/^for\s+.*?\s+in\s+(.*)$/m)
        @deferred.add("for")
        src = mm[1]
      end
      next if src.empty? || src.in?("end", "else") || src.starts_with?("begin")
      begin
        code(Parser.parse(src), @deferred)
      rescue
        @deferred.add("escaped_unparsed")
      end
    end
  end
end

DEF_RE = /(?:^|\n|;)\s*(?:private\s+|protected\s+|abstract\s+)*(def|class|struct|module|enum|lib|annotation|alias|macro|getter[?!]?|property[?!]?|setter|class_getter[?!]?|class_property[?!]?|class_setter|include|extend|record|fun|type|[A-Z]\w*\s*=(?!=)|@{1,2}\w+\s*:)/

struct Ctx
  property group : String
  property path : String

  def initialize(@group, @path)
  end
end

def analyze_body(b : BodyAnalyzer, node : ASTNode)
  b.body(node)
  txt = b.text.to_s
  b.scan_escaped(txt)
  kws = txt.scan(DEF_RE).map { |m| m[1].sub(/\s*=$/, "").sub(/^[A-Z]\w*$/, "CONST=").sub(/^@.*/, "ivar_decl") }.uniq
  kws << "nested_macro" if kws.includes?("macro")
  {txt, kws}
end


# Renders a macro body back to plain code: interpolations become placeholder
# identifiers, escaped \{{ }} become real macro code, and for {% if %} either
# both branches or only the "then" branch are kept. Used to re-parse macro
# bodies so that nested `macro` definitions and calls inside them are found.
def pad(node : ASTNode, io : IO::Memory)
  if (l = node.location) && (want = l.line_number) > 0
    have = io.to_slice.count('\n'.ord.to_u8) + 1
    (want - have).times { io << '\n' } if want > have
  end
end

def render(node : ASTNode, io : IO::Memory, then_only : Bool, lower : Bool)
  pad(node, io)
  case node
  when Expressions
    node.expressions.each { |e| render(e, io, then_only, lower) }
  when MacroLiteral
    io << node.value
  when MacroExpression
    if node.output?
      prev = io.to_s[-12..]? || io.to_s
      if lower || prev =~ /(def|\.|@|%|\bfun)\s*$/
        io << "x__"
      else
        io << "X__"
      end
    end
  when MacroVar
    io << "x__"
  when MacroIf
    render(node.then, io, then_only, lower)
    render(node.else, io, then_only, lower) unless then_only
  when MacroFor
    render(node.body, io, then_only, lower)
  when MacroVerbatim
    render(node.exp, io, then_only, lower)
  end
end

def reparse_body(body : ASTNode) : ASTNode?
  {[false, false], [true, false], [false, true], [true, true]}.each do |(then_only, lower)|
    io = IO::Memory.new
    render(body, io, then_only, lower)
    begin
      return Parser.parse(io.to_s)
    rescue
    end
  end
  nil
end

class FileVisitor < Visitor
  @nest = 0
  @@reparse_ok = 0
  @@reparse_fail = 0
  def self.stats; {@@reparse_ok, @@reparse_fail}; end

  @ns = [] of String
  @def_depth = 0
  @stmt = Set(UInt64).new
  @line_off = 0

  def initialize(@ctx : Ctx, @out : IO)
  end

  def ns
    @ns.last? || ""
  end

  property src_lines = [] of String

  def line(node)
    (node.location.try(&.line_number) || 0) + @line_off
  end

  # Nested macro lines come from a re-rendered body and may drift; snap to the
  # nearest source line that contains `macro <name>`.
  def macro_line(node : Macro)
    l = line(node)
    return l if @nest == 0
    (0..6).each do |d|
      {l - d, l + d}.each do |c|
        if c >= 1 && (s = src_lines[c - 1]?) && s =~ /\bmacro\s+#{Regex.escape(node.name)}/
          return c
        end
      end
    end
    l
  end

  def mark(node : ASTNode?)
    @stmt << node.object_id if node
  end

  def stmt?(node)
    @stmt.includes?(node.object_id)
  end

  def run(root : ASTNode, off = 0, root_stmt = true)
    @line_off = off
    mark(root) if root_stmt
    root.accept(self)
  end

  # ---- statement / expression marking (top-down) ----
  def visit(node : Expressions)
    node.expressions.each_with_index do |e, i|
      mark(e) if i < node.expressions.size - 1 || stmt?(node)
    end
    true
  end

  {% for t in [ClassDef, ModuleDef, EnumDef, LibDef, AnnotationDef] %}
    def visit(node : {{t}})
      {% if t == EnumDef %} node.members.each { |m| mark(m) } {% elsif t == AnnotationDef %} {% else %} mark(node.body) {% end %}
      n = node.name
      full = n.global? || @ns.empty? ? n.names.join("::") : "#{@ns.last}::#{n.names.join("::")}"
      sup = nil
      {% if t == ClassDef %}
        sup = node.superclass.try { |sc| sc.is_a?(Generic) ? sc.name.to_s : sc.to_s }
        @out.puts({k: "type", group: @ctx.group, name: full, kind: node.struct? ? "struct" : "class", super: sup, outer: ns}.to_json)
      {% elsif t == ModuleDef %}
        @out.puts({k: "type", group: @ctx.group, name: full, kind: "module", super: nil, outer: ns}.to_json)
      {% end %}
      @ns.push(full)
      true
    end

    def end_visit(node : {{t}})
      @ns.pop
    end
  {% end %}

  def visit(node : Include | Extend)
    n = node.name
    @out.puts({k: node.is_a?(Include) ? "include" : "extend", group: @ctx.group, ns: ns,
               target: n.is_a?(Generic) ? n.name.to_s : n.to_s}.to_json)
    false
  end

  def visit(node : Def)
    @out.puts({k: "def", group: @ctx.group, ns: ns, name: node.name}.to_json) if @nest == 0
    rt = node.return_type
    if node.name == "initialize" || node.name.ends_with?('=') || (rt.is_a?(Crystal::Path) && rt.names == ["Nil"])
      mark(node.body)
    end
    @def_depth += 1
    true
  end

  def end_visit(node : Def)
    @def_depth -= 1
  end

  def visit(node : If | Unless)
    if stmt?(node)
      mark(node.then); mark(node.else)
    end
    true
  end

  def visit(node : While | Until)
    mark(node.body)
    true
  end

  def visit(node : ExceptionHandler)
    if stmt?(node)
      mark(node.body); mark(node.else)
      node.rescues.try &.each { |r| mark(r.body) }
    end
    mark(node.ensure)
    true
  end

  def visit(node : Case)
    if stmt?(node)
      node.whens.each { |w| mark(w.body) }
      mark(node.else)
    end
    true
  end

  def visit(node : VisibilityModifier)
    mark(node.exp) if stmt?(node)
    true
  end

  # ---- macro definitions ----
  def visit(node : Macro)
    b = BodyAnalyzer.new
    _, kws = analyze_body(b, node.body)
    req = node.args.each_with_index.count { |a, i| a.default_value.nil? && i != node.splat_index }
    max = node.splat_index ? -1 : node.args.size
    rec = {
      k: "macro", group: @ctx.group, path: @ctx.path, line: macro_line(node), ns: ns, name: node.name,
      req: req, max: max, dsplat: !node.double_splat.nil?, block_arg: !node.block_arg.nil?,
      argnames: node.args.map(&.external_name),
      hook: HOOKS.includes?(node.name), defkw: kws,
      own: b.own, deferred: b.deferred, nest: @nest,
    }
    @out.puts rec.to_json
    # Re-parse the body to find nested macro definitions and calls made by the macro body.
    if node.body.to_s.includes?("macro") || true
      if sub = reparse_body(node.body)
        @@reparse_ok += 1
        saved = @line_off
        @line_off = 0
        @nest += 1
        sub.accept(self)
        @nest -= 1
        @line_off = saved
      else
        @@reparse_fail += 1
        @out.puts({k: "reparse_fail", path: @ctx.path, line: line(node), name: node.name}.to_json)
      end
    end
    false
  end

  # ---- inline macro code in normal code ----
  def inline(node)
    b = BodyAnalyzer.new
    _, kws = analyze_body(b, node)
    rec = {k: "inline", group: @ctx.group, path: @ctx.path, line: line(node), ns: ns, in_def: @def_depth > 0, nest: @nest,
           kind: node.class.name.split("::").last, defkw: kws, own: b.own, deferred: b.deferred}
    @out.puts rec.to_json
  end

  def visit(node : MacroExpression | MacroFor | MacroVerbatim)
    inline(node)
    false
  end

  def visit(node : MacroIf)
    inline(node)
    reparse_if(node, stmt?(node))
    false
  end

  # Re-parse plain-literal branches (e.g. {% if flag?(:x) %} ... {% end %}) to find calls inside.
  def reparse_if(node : MacroIf, st : Bool)
    {node.then, node.else}.each { |br| reparse_branch(br, st) }
  end

  def reparse_branch(br : ASTNode, st : Bool)
    return if br.is_a?(Nop)
    if sub = reparse_body(br)
      saved = @line_off
      @line_off = 0
      mark(sub) if st
      sub.accept(self)
      @line_off = saved
    else
      @out.puts({k: "reparse_fail", path: @ctx.path, line: line(br), name: "{% if %} branch"}.to_json)
    end
  end

  # ---- call sites ----
  def visit(node : Call)
    obj = node.obj
    if obj.nil? || obj.is_a?(Crystal::Path)
      # col: 1-based column of the method name (of `[` for `Di[...]`);
      # meaningful only for nest 0.
      rec = {k: "call", group: @ctx.group, path: @ctx.path, line: line(node),
             col: (node.name_location || node.location).try(&.column_number) || 0, ns: ns, name: node.name,
             recv: obj.is_a?(Crystal::Path) ? obj.names.join("::") : nil,
             npos: node.args.size, nnamed: node.named_args.try(&.size) || 0,
             block: !node.block.nil? || !node.block_arg.nil?,
             expr: !stmt?(node), in_def: @def_depth > 0, nest: @nest}
      @out.puts rec.to_json
    end
    true
  end

  def visit(node)
    true
  end
end

STDIN.each_line do |l|
  group, path = l.split('\t', 2)
  begin
    src = File.read(path)
    parser = Parser.new(src)
    parser.filename = path
    root = parser.parse
  rescue ex
    STDOUT.puts({k: "file", group: group, path: path, ok: false, err: ex.message.to_s.lines.first? || ""}.to_json)
    next
  end
  STDOUT.puts({k: "file", group: group, path: path, ok: true, lines: src.count('\n')}.to_json)
  begin
    fv = FileVisitor.new(Ctx.new(group, path), STDOUT)
    fv.src_lines = src.lines
    fv.run(root)
  rescue ex
    STDERR.puts "visit error #{path}: #{ex.message}"
  end
end
STDERR.puts "macro body reparse ok/fail: #{FileVisitor.stats}"

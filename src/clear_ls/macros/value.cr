require "../base/stable_hash"

module ClearLS::Macros
  # Nesting limit for `macro_to_s` and `value_equals?`. A cycle or a
  # deeper tree fails closed instead of overflowing the stack.
  MAX_WALK_DEPTH = 64

  # Internal failure; caught by `Expander#expand`.
  class Failed < Exception
    getter range : TextRange?
    getter in_caller : Bool

    def initialize(message : String, @range : TextRange? = nil, @in_caller : Bool = false)
      super(message)
    end
  end

  # Fiber-local enough: macro formatting does not yield, and Crystal
  # switches fibers only at yield points. Reset on the way out.
  @@walk_depth = 0
  @@walk_seen = Set(UInt64).new

  def self.guard_container(value : Value, &) : Nil
    if @@walk_depth >= MAX_WALK_DEPTH
      raise Failed.new("macro value nesting exceeded #{MAX_WALK_DEPTH}")
    end
    id = value.object_id
    if @@walk_seen.includes?(id)
      raise Failed.new("cyclic macro value")
    end
    @@walk_seen.add(id)
    @@walk_depth += 1
    begin
      yield
    ensure
      @@walk_depth -= 1
      @@walk_seen.delete(id)
      @@walk_seen.clear if @@walk_depth <= 0
    end
  end

  # A macro-time value: either a plain literal or a wrapper around an
  # unevaluated syntax node (compiler parlance: an ASTNode). `class_desc`
  # gives the compiler class name used by `is_a?` and error messages.
  abstract class Value
    def truthy? : Bool
      true
    end

    def to_s(io : IO) : Nil
      macro_to_s(io)
    end

    abstract def macro_to_s(io : IO) : Nil
    abstract def class_desc : String

    def to_macro_id : String
      to_s
    end

    def mutable_container? : Bool
      false
    end

    def deep_clone : Value
      self
    end

    # `is_a?` against compiler macro class names (see TYPE_PARENTS).
    def is_a_type?(name : String) : Bool
      desc : String? = class_desc
      while desc
        return true if desc == name
        desc = TYPE_PARENTS[desc]?
      end
      false
    end
  end

  class NopV < Value
    def truthy? : Bool
      false
    end

    def macro_to_s(io : IO) : Nil
    end

    def class_desc : String
      "Nop"
    end

    def to_macro_id : String
      ""
    end
  end

  class NilV < Value
    def truthy? : Bool
      false
    end

    def macro_to_s(io : IO) : Nil
      io << "nil"
    end

    def class_desc : String
      "NilLiteral"
    end

    def to_macro_id : String
      "nil"
    end
  end

  class BoolV < Value
    getter value : Bool

    def initialize(@value : Bool)
    end

    def truthy? : Bool
      @value
    end

    def macro_to_s(io : IO) : Nil
      io << @value
    end

    def class_desc : String
      "BoolLiteral"
    end
  end

  class NumV < Value
    getter num : Int64 | Float64
    getter text : String

    def initialize(@num : Int64 | Float64, @text : String = num.to_s)
    end

    def int? : Bool
      @num.is_a?(Int64)
    end

    def macro_to_s(io : IO) : Nil
      io << @text
    end

    def class_desc : String
      "NumberLiteral"
    end
  end

  class CharV < Value
    getter value : Char

    def initialize(@value : Char)
    end

    def macro_to_s(io : IO) : Nil
      @value.inspect(io)
    end

    def class_desc : String
      "CharLiteral"
    end

    def to_macro_id : String
      @value.to_s
    end
  end

  class StrV < Value
    getter value : String

    def initialize(@value : String)
    end

    def macro_to_s(io : IO) : Nil
      @value.inspect(io)
    end

    def class_desc : String
      "StringLiteral"
    end

    def to_macro_id : String
      @value
    end
  end

  class SymV < Value
    getter name : String

    def initialize(@name : String)
    end

    def macro_to_s(io : IO) : Nil
      io << ':'
      if Symbol.needs_quotes?(@name)
        @name.inspect(io)
      else
        io << @name
      end
    end

    def class_desc : String
      "SymbolLiteral"
    end

    def to_macro_id : String
      @name
    end
  end

  class MacroIdV < Value
    getter text : String
    getter source_range : TextRange?

    def initialize(@text : String, @source_range : TextRange? = nil)
    end

    def macro_to_s(io : IO) : Nil
      io << @text
    end

    def class_desc : String
      "MacroId"
    end
  end

  class RegexV < Value
    getter text : String

    def initialize(@text : String)
    end

    def macro_to_s(io : IO) : Nil
      io << @text
    end

    def class_desc : String
      "RegexLiteral"
    end
  end

  # True when the last line of *text* contains an unquoted `#` comment
  # without a trailing newline (so appending `, ` or `]`/`}` on the same
  # line would comment out the delimiter).
  def self.ends_with_line_comment?(text : String) : Bool
    start = text.rindex('\n').try(&.+ 1) || 0
    return false if start >= text.bytesize
    in_dq = false
    in_sq = false
    escaped = false
    bytes = text.to_slice
    i = start
    while i < bytes.size
      b = bytes[i]
      if escaped
        escaped = false
      elsif in_dq
        if b == '\\'.ord
          escaped = true
        elsif b == '"'.ord
          in_dq = false
        end
      elsif in_sq
        if b == '\\'.ord
          escaped = true
        elsif b == '\''.ord
          in_sq = false
        end
      else
        case b
        when '"'.ord  then in_dq = true
        when '\''.ord then in_sq = true
        when '#'.ord  then return true
        end
      end
      i += 1
    end
    false
  end

  def self.write_delimited_value(io : IO, value : Value) : Nil
    if value.is_a?(NodeV)
      text = value.node.text
      io << text
      io << '\n' if ends_with_line_comment?(text)
    else
      value.macro_to_s(io)
    end
  end

  class ArrV < Value
    getter elems : Array(Value)

    # The `of T` element type, kept as syntax (a converted/evaluated node
    # value, never resolved through the host).
    property of : Value?

    # Optional type prefix for array-like literals such as `Set{1, 2}`.
    property name : Value?

    def initialize(@elems : Array(Value), @of : Value? = nil, @name : Value? = nil)
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        if name = @name
          name.macro_to_s(io)
          io << " {"
        else
          io << '['
        end
        @elems.each_with_index do |e, i|
          io << ", " if i > 0
          Macros.write_delimited_value(io, e)
        end
        io << (@name ? '}' : ']')
        if of = @of
          io << " of "
          of.macro_to_s(io)
        end
      end
    end

    def class_desc : String
      "ArrayLiteral"
    end

    def mutable_container? : Bool
      true
    end

    def deep_clone : Value
      copy : ArrV? = nil
      Macros.guard_container(self) do
        copy = ArrV.new(@elems.map(&.deep_clone), @of.try(&.deep_clone), @name.try(&.deep_clone))
      end
      copy.not_nil!
    end
  end

  class TupV < Value
    getter elems : Array(Value)

    def initialize(@elems : Array(Value))
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        if @elems.empty?
          io << "::Tuple.new"
        else
          first = @elems.first
          space = first.is_a?(TupV) || first.is_a?(NTupV) || first.is_a?(HashV)
          io << '{'
          io << ' ' if space
          @elems.each_with_index do |e, i|
            io << ", " if i > 0
            Macros.write_delimited_value(io, e)
          end
          io << ' ' if space
          io << '}'
        end
      end
    end

    def class_desc : String
      "TupleLiteral"
    end

    def mutable_container? : Bool
      true
    end

    def deep_clone : Value
      copy : TupV? = nil
      Macros.guard_container(self) do
        copy = TupV.new(@elems.map(&.deep_clone))
      end
      copy.not_nil!
    end
  end

  # A key/value pair of a HashV (classes, not tuples: tuples of virtual
  # types trip a Crystal 1.22 codegen bug).
  class PairV
    getter key : Value
    getter value : Value

    def initialize(@key : Value, @value : Value)
    end
  end

  # A named entry of a NTupV.
  class NamedV
    getter name : String
    getter value : Value

    def initialize(@name : String, @value : Value)
    end
  end

  class HashV < Value
    getter entries : Array(PairV)

    # The `of K => V` declared types, kept as syntax like `ArrV#of`.
    property of : PairV?

    def initialize(@entries : Array(PairV), @of : PairV? = nil)
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        first = @entries.first?
        space = !first.nil? && (first.key.is_a?(TupV) || first.key.is_a?(NTupV) || first.key.is_a?(HashV))
        io << '{'
        io << ' ' if space
        @entries.each_with_index do |e, i|
          io << ", " if i > 0
          Macros.write_delimited_value(io, e.key)
          io << " => "
          Macros.write_delimited_value(io, e.value)
        end
        io << ' ' if space
        io << '}'
        if of = @of
          io << " of "
          of.key.macro_to_s(io)
          io << " => "
          of.value.macro_to_s(io)
        end
      end
    end

    def class_desc : String
      "HashLiteral"
    end

    def mutable_container? : Bool
      true
    end

    def deep_clone : Value
      copy : HashV? = nil
      Macros.guard_container(self) do
        copy = HashV.new(
          @entries.map { |e| PairV.new(e.key.deep_clone, e.value.deep_clone) },
          @of.try { |o| PairV.new(o.key.deep_clone, o.value.deep_clone) },
        )
      end
      copy.not_nil!
    end
  end

  class NTupV < Value
    getter entries : Array(NamedV)

    def initialize(@entries : Array(NamedV))
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        io << '{'
        @entries.each_with_index do |e, i|
          io << ", " if i > 0
          io << Symbol.quote_for_named_argument(e.name) << ": "
          Macros.write_delimited_value(io, e.value)
        end
        io << '}'
      end
    end

    def class_desc : String
      "NamedTupleLiteral"
    end

    def mutable_container? : Bool
      true
    end

    def deep_clone : Value
      copy : NTupV? = nil
      Macros.guard_container(self) do
        copy = NTupV.new(@entries.map { |e| NamedV.new(e.name, e.value.deep_clone) })
      end
      copy.not_nil!
    end
  end

  class RangeV < Value
    getter from : Value
    getter to : Value
    getter exclusive : Bool

    def initialize(@from : Value, @to : Value, @exclusive : Bool)
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        @from.macro_to_s(io)
        io << (@exclusive ? "..." : "..")
        @to.macro_to_s(io)
      end
    end

    def class_desc : String
      "RangeLiteral"
    end

    def deep_clone : Value
      copy : RangeV? = nil
      Macros.guard_container(self) do
        copy = RangeV.new(@from.deep_clone, @to.deep_clone, @exclusive)
      end
      copy.not_nil!
    end

    # Expands to the covered elements (Int or Char ranges only), like the
    # compiler's `interpret_to_range`.
    def to_a : Array(Value)?
      f, t = @from, @to
      if f.is_a?(NumV) && t.is_a?(NumV) && f.int? && t.int?
        fi = f.num.as(Int64)
        ti = t.num.as(Int64) - (@exclusive ? 1 : 0)
        return [] of Value if ti < fi
        (fi..ti).map { |i| NumV.new(i).as(Value) }
      elsif f.is_a?(CharV) && t.is_a?(CharV)
        fi = f.value.ord
        ti = t.value.ord - (@exclusive ? 1 : 0)
        return [] of Value if ti < fi
        (fi..ti).map { |i| CharV.new(i.chr).as(Value) }
      else
        nil
      end
    end
  end

  # A synthetic `Path` node (e.g., `::Nil` in `T?`, `::Pointer` in `T*`,
  # `::Tuple` in `{A, B}`, `::Symbol` in `%i(...)`, `::String` in `%w(...)`).
  class PathV < Value
    getter names : Array(String)
    getter global : Bool

    def initialize(@names : Array(String), @global : Bool = false)
    end

    def macro_to_s(io : IO) : Nil
      io << "::" if @global
      @names.each_with_index do |n, i|
        io << "::" if i > 0
        io << n
      end
    end

    def class_desc : String
      "Path"
    end
  end

  # A wrapper for any other CST node (Call, Var, Path, Def, Assign, ...).
  class NodeV < Value
    getter node : Syntax::Node
    getter desc : String

    def initialize(@node : Syntax::Node, @desc : String)
    end

    def source_range : TextRange
      @node.range
    end

    def macro_to_s(io : IO) : Nil
      if @desc == "Arg"
        case @node.kind
        when .double_splat_param?
          io << @node.text.lchop("**")
          return
        when .splat_param?
          io << @node.text.lchop('*')
          return
        when .block_param?
          io << @node.text.lchop('&')
          return
        end
      elsif @desc == "ProcNotation"
        t = @node.text
        if t.starts_with?('(') && t.ends_with?(')')
          io << t
        else
          io << '(' << t << ')'
        end
        return
      end
      io << @node.text
    end

    def class_desc : String
      @desc
    end
  end

  # A `StringInterpolation` value built from an interpolated heredoc
  # (`<<-TEXT ... #{expr} ... TEXT`). Stores alternating dedented literal
  # strings (`String`) and converted interpolation expressions (`Value`) so
  # it prints as a valid double-quoted interpolated string.
  class StringInterpV < Value
    getter pieces : Array(String | Value)

    def initialize(@pieces : Array(String | Value))
    end

    def macro_to_s(io : IO) : Nil
      Macros.guard_container(self) do
        io << '"'
        @pieces.each do |piece|
          case piece
          when String
            piece.inspect_unquoted(io)
          else
            io << "\#{"
            piece.macro_to_s(io)
            io << '}'
          end
        end
        io << '"'
      end
    end

    def class_desc : String
      "StringInterpolation"
    end

    def deep_clone : Value
      copy : StringInterpV? = nil
      Macros.guard_container(self) do
        copy = StringInterpV.new(@pieces.map { |p| p.is_a?(Value) ? p.deep_clone.as(String | Value) : p })
      end
      copy.not_nil!
    end
  end

  # A type known to the host (the compiler's `TypeNode` receiver). The
  # macros layer knows nothing about the type system: the host implements
  # name printing, equality, and the TypeNode method set through `call`,
  # which returns nil for an unsupported method.
  abstract class TypeRef
    abstract def to_s(io : IO) : Nil
    abstract def ==(other : TypeRef) : Bool
    abstract def call(method : String, args : Array(Value), named : Array(NamedV),
                      block : CallBlock?, interp : Interpreter) : Value?
  end

  class TypeNodeV < Value
    getter ref : TypeRef

    def initialize(@ref : TypeRef)
    end

    def macro_to_s(io : IO) : Nil
      @ref.to_s(io)
    end

    def class_desc : String
      "TypeNode"
    end
  end

  # The compiler's macro class hierarchy (`define_macro_types` in
  # `compiler/crystal/macros/types.cr`), used for `is_a?` and inherited
  # method dispatch. Names not present here are not valid `is_a?` arguments.
  TYPE_PARENTS = {
    "ASTNode"             => nil,
    "NoReturn"            => nil,
    "Nop"                 => "ASTNode",
    "NilLiteral"          => "ASTNode",
    "BoolLiteral"         => "ASTNode",
    "NumberLiteral"       => "ASTNode",
    "CharLiteral"         => "ASTNode",
    "StringLiteral"       => "ASTNode",
    "StringInterpolation" => "ASTNode",
    "SymbolLiteral"       => "ASTNode",
    "ArrayLiteral"        => "ASTNode",
    "HashLiteral"         => "ASTNode",
    "NamedTupleLiteral"   => "ASTNode",
    "RangeLiteral"        => "ASTNode",
    "RegexLiteral"        => "ASTNode",
    "TupleLiteral"        => "ASTNode",
    "MetaVar"             => "ASTNode",
    "Annotation"          => "ASTNode",
    "Var"                 => "ASTNode",
    "Block"               => "ASTNode",
    "Expressions"         => "ASTNode",
    "Call"                => "ASTNode",
    "NamedArgument"       => "ASTNode",
    "If"                  => "ASTNode",
    "Assign"              => "ASTNode",
    "MultiAssign"         => "ASTNode",
    "InstanceVar"         => "ASTNode",
    "ReadInstanceVar"     => "ASTNode",
    "ClassVar"            => "ASTNode",
    "Global"              => "ASTNode",
    "BinaryOp"            => "ASTNode",
    "And"                 => "BinaryOp",
    "Or"                  => "BinaryOp",
    "Arg"                 => "ASTNode",
    "ProcNotation"        => "ASTNode",
    "Def"                 => "ASTNode",
    "External"            => "Def",
    "Macro"               => "ASTNode",
    "UnaryExpression"     => "ASTNode",
    "Not"                 => "UnaryExpression",
    "PointerOf"           => "UnaryExpression",
    "SizeOf"              => "UnaryExpression",
    "InstanceSizeOf"      => "UnaryExpression",
    "AlignOf"             => "UnaryExpression",
    "InstanceAlignOf"     => "UnaryExpression",
    "Out"                 => "UnaryExpression",
    "Splat"               => "UnaryExpression",
    "DoubleSplat"         => "UnaryExpression",
    "MacroVerbatim"       => "UnaryExpression",
    "OffsetOf"            => "ASTNode",
    "VisibilityModifier"  => "ASTNode",
    "IsA"                 => "ASTNode",
    "RespondsTo"          => "ASTNode",
    "Require"             => "ASTNode",
    "When"                => "ASTNode",
    "Case"                => "ASTNode",
    "ImplicitObj"         => "ASTNode",
    "Path"                => "ASTNode",
    "ClassDef"            => "ASTNode",
    "While"               => "ASTNode",
    "Generic"             => "ASTNode",
    "TypeDeclaration"     => "ASTNode",
    "UninitializedVar"    => "ASTNode",
    "Rescue"              => "ASTNode",
    "ExceptionHandler"    => "ASTNode",
    "ProcLiteral"         => "ASTNode",
    "ProcPointer"         => "ASTNode",
    "Union"               => "ASTNode",
    "ControlExpression"   => "ASTNode",
    "Return"              => "ControlExpression",
    "Break"               => "ControlExpression",
    "Next"                => "ControlExpression",
    "Yield"               => "ASTNode",
    "Metaclass"           => "ASTNode",
    "Cast"                => "ASTNode",
    "NilableCast"         => "ASTNode",
    "MacroId"             => "ASTNode",
    "TypeNode"            => "ASTNode",
    "MacroExpression"     => "ASTNode",
    "MacroFor"            => "ASTNode",
    "MacroIf"             => "ASTNode",
    "MacroLiteral"        => "ASTNode",
    "MacroVar"            => "ASTNode",
    "Self"                => "ASTNode",
    "Underscore"          => "ASTNode",
    "Select"              => "ASTNode",
    "Asm"                 => "ASTNode",
    "AsmOperand"          => "ASTNode",
    "MagicConstant"       => "ASTNode",
    "Primitive"           => "ASTNode",
    "TypeOf"              => "ASTNode",
    "AnnotationDef"       => "ASTNode",
    "CStructOrUnionDef"   => "ASTNode",
    "EnumDef"             => "ASTNode",
    "FunDef"              => "ASTNode",
    "LibDef"              => "ASTNode",
    "ModuleDef"           => "ASTNode",
    "Alias"               => "ASTNode",
    "Extend"              => "ASTNode",
    "ExternalVar"         => "ASTNode",
    "Include"             => "ASTNode",
    "TypeDef"             => "ASTNode",
    # clear-ls CST wrapper for `a += 1` (Crystal normalizes to `Assign`).
    "OpAssign" => "ASTNode",
  } of String => String?

  KNOWN_TYPES = Set(String).new(TYPE_PARENTS.keys)

  # Structural equality for `==`/`!=`/`includes?`: literals by value, node
  # wrappers by source text.
  def self.value_equals?(a : Value, b : Value, depth : Int32 = 0) : Bool
    if depth > MAX_WALK_DEPTH
      raise Failed.new("cyclic or deeply nested macro value")
    end
    case {a, b}
    when {NopV, NopV}, {NilV, NilV}
      true
    when {BoolV, BoolV}
      a.value == b.value
    when {NumV, NumV}
      a.int? == b.int? && a.num == b.num
    when {CharV, CharV}
      a.value == b.value
    when {StrV, StrV}
      a.value == b.value
    when {SymV, SymV}
      a.name == b.name
    when {MacroIdV, MacroIdV}
      a.text == b.text
    when {RegexV, RegexV}
      a.text == b.text
    when {ArrV, ArrV}
      return false unless a.elems.size == b.elems.size && of_equals?(a.of, b.of, depth) && of_equals?(a.name, b.name, depth)
      a.elems.size.times { |i| return false unless value_equals?(a.elems[i], b.elems[i], depth + 1) }
      true
    when {TupV, TupV}
      return false unless a.elems.size == b.elems.size
      a.elems.size.times { |i| return false unless value_equals?(a.elems[i], b.elems[i], depth + 1) }
      true
    when {HashV, HashV}
      return false unless a.entries.size == b.entries.size &&
                          of_equals?(a.of.try(&.key), b.of.try(&.key), depth) &&
                          of_equals?(a.of.try(&.value), b.of.try(&.value), depth)
      a.entries.size.times do |i|
        e1, e2 = a.entries[i], b.entries[i]
        return false unless value_equals?(e1.key, e2.key, depth + 1) && value_equals?(e1.value, e2.value, depth + 1)
      end
      true
    when {TypeNodeV, TypeNodeV}
      a.ref == b.ref
    when {NTupV, NTupV}
      return false unless a.entries.size == b.entries.size
      a.entries.size.times do |i|
        e1, e2 = a.entries[i], b.entries[i]
        return false unless e1.name == e2.name && value_equals?(e1.value, e2.value, depth + 1)
      end
      true
    when {RangeV, RangeV}
      value_equals?(a.from, b.from, depth + 1) && value_equals?(a.to, b.to, depth + 1) && a.exclusive == b.exclusive
    else
      a.class_desc == b.class_desc && a.to_s == b.to_s
    end
  end

  private def self.of_equals?(a : Value?, b : Value?, depth : Int32) : Bool
    if a.nil? || b.nil?
      a.nil? && b.nil?
    else
      value_equals?(a, b, depth + 1)
    end
  end

  # Deterministic content digest of a macro `Value`. Raises `Failed` on
  # cyclic or excessively deep containers (via `guard_container`).
  def self.value_digest(value : Value) : UInt64
    StableHash.build { |io| write_value_digest(value, io) }
  end

  # Records the `Syntax::Tree#object_id` of every `NodeV` reachable from
  # *value* so transient tree disposal never frees a tree still referenced
  # by a stored constant value.
  def self.collect_node_trees(value : Value, dest : Set(UInt64)) : Nil
    case value
    when NodeV
      dest << value.node.tree.object_id
    when ArrV
      guard_container(value) do
        value.elems.each { |e| collect_node_trees(e, dest) }
        value.of.try { |v| collect_node_trees(v, dest) }
        value.name.try { |v| collect_node_trees(v, dest) }
      end
    when TupV
      guard_container(value) do
        value.elems.each { |e| collect_node_trees(e, dest) }
      end
    when HashV
      guard_container(value) do
        value.entries.each do |e|
          collect_node_trees(e.key, dest)
          collect_node_trees(e.value, dest)
        end
        if of = value.of
          collect_node_trees(of.key, dest)
          collect_node_trees(of.value, dest)
        end
      end
    when NTupV
      guard_container(value) do
        value.entries.each { |e| collect_node_trees(e.value, dest) }
      end
    when RangeV
      guard_container(value) do
        collect_node_trees(value.from, dest)
        collect_node_trees(value.to, dest)
      end
    when StringInterpV
      guard_container(value) do
        value.pieces.each do |p|
          collect_node_trees(p, dest) if p.is_a?(Value)
        end
      end
    end
  end

  private def self.write_value_digest(v : Value, io : IO) : Nil
    case v
    when NopV
      io << "nop"
    when NilV
      io << "nil"
    when BoolV
      io << "bool:" << v.value
    when NumV
      io << "num:" << (v.int? ? 'i' : 'f') << ':' << v.text.bytesize << ':' << v.text
    when CharV
      io << "char:" << v.value.ord
    when StrV
      io << "str:" << v.value.bytesize << ':' << v.value
    when SymV
      io << "sym:" << v.name.bytesize << ':' << v.name
    when MacroIdV
      io << "id:" << v.text.bytesize << ':' << v.text
    when RegexV
      io << "re:" << v.text.bytesize << ':' << v.text
    when NodeV
      text = v.node.text
      io << "node:" << v.desc.bytesize << ':' << v.desc << ':' << text.bytesize << ':' << text
    when PathV
      s = v.to_s
      io << "path:" << s.bytesize << ':' << s
    when TypeNodeV
      s = v.ref.to_s
      io << "type:" << s.bytesize << ':' << s
    when ArrV
      guard_container(v) do
        io << "arr:" << v.elems.size << '['
        v.elems.each_with_index do |e, i|
          io << ',' if i > 0
          write_value_digest(e, io)
        end
        io << ']'
        if of = v.of
          io << ";of:"
          write_value_digest(of, io)
        else
          io << ";noof"
        end
        if name = v.name
          io << ";name:"
          write_value_digest(name, io)
        end
      end
    when TupV
      guard_container(v) do
        io << "tup:" << v.elems.size << '['
        v.elems.each_with_index do |e, i|
          io << ',' if i > 0
          write_value_digest(e, io)
        end
        io << ']'
      end
    when HashV
      guard_container(v) do
        io << "hash:" << v.entries.size << '['
        v.entries.each_with_index do |e, i|
          io << ',' if i > 0
          io << '('
          write_value_digest(e.key, io)
          io << "=>"
          write_value_digest(e.value, io)
          io << ')'
        end
        io << ']'
        if of = v.of
          io << ";of:("
          write_value_digest(of.key, io)
          io << "=>"
          write_value_digest(of.value, io)
          io << ')'
        else
          io << ";noof"
        end
      end
    when NTupV
      guard_container(v) do
        io << "ntup:" << v.entries.size << '['
        v.entries.each_with_index do |e, i|
          io << ',' if i > 0
          io << '(' << e.name.bytesize << ':' << e.name << ':'
          write_value_digest(e.value, io)
          io << ')'
        end
        io << ']'
      end
    when RangeV
      guard_container(v) do
        io << "range:" << v.exclusive << '['
        write_value_digest(v.from, io)
        io << ','
        write_value_digest(v.to, io)
        io << ']'
      end
    when StringInterpV
      guard_container(v) do
        io << "interp:" << v.pieces.size << '['
        v.pieces.each_with_index do |p, i|
          io << ',' if i > 0
          case p
          when String
            io << "s:" << p.bytesize << ':' << p
          else
            io << "v:"
            write_value_digest(p, io)
          end
        end
        io << ']'
      end
    else
      s = v.to_s
      io << "other:" << v.class_desc.bytesize << ':' << v.class_desc << ':' << s.bytesize << ':' << s
    end
  end
end

require "../base/text_range"
require "../base/stable_hash"
require "./cond"

module ClearLS::Items
  # What kind of declaration an `Item` is.
  enum ItemKind
    Module
    Class
    Struct
    Enum
    Lib
    Annotation
    Alias    # `alias A = T`, also `alias` inside `lib`
    TypeDef  # `type T = U` inside `lib`
    CStruct  # `struct` inside `lib`
    CUnion   # `union` inside `lib`
    Constant # `A = 1`, also enum members
    Def      # `def`, also `abstract def`
    Macro    # `macro`
    Fun      # `fun` inside `lib`
    CVar     # `$x : T` inside `lib`
    CField   # field of a `lib` struct/union
    InstanceVar
    ClassVar

    def namespace? : Bool
      module? || class? || struct? || enum? || lib? || c_struct? || c_union? || annotation?
    end

    def type? : Bool
      namespace? || alias? || type_def?
    end
  end

  enum Visibility
    Public
    Protected
    Private
  end

  # How we learned about an item.
  enum Origin
    Source   # written in source
    Macro    # synthesised from a known macro call (getter, record, ...)
    Compiler # reported by the compiler (hooks, `{% for %}`, inferred ivars)
    # `@x = value` inside a def (type_inference.md rules): `detail` is the
    # value text, or for `@x = param` the param's restriction (`: T`) or
    # default (`= v`) text; `signature` is nil. `doc` holds the enclosing
    # def's name.
    Assigned
    # `@x ||= value` / `@x &&= value` inside a def: like `Assigned`, but
    # reads `@x` before writing so inside `initialize` it does not suppress
    # `Nil` in `all_init`.
    OpAssigned
    # `def f(@x : T = v)`: a param that assigns the ivar; otherwise like
    # Assigned (`detail` is `: T`, `= v`, or `?`).
    Param

    # Assigned in a def (by statement or param), typed by the rules.
    def assigned_or_param? : Bool
      assigned? || op_assigned? || param?
    end
  end

  # How a parameter binds arguments.
  enum ParamKind
    Positional
    Splat       # *args, or bare `*` (named-only marker)
    DoubleSplat # **opts
    Block       # &block
  end

  # One parameter as written. Defaults are a property, not extra overloads.
  record Param,
    kind : ParamKind,
    name : String?,          # internal name; `nil` for bare `*` / `&`
    external_name : String?, # differs from name when written `ext int`
    restriction : String?,   # type restriction text as written
    default : String?,       # default value text as written
    range : TextRange do
    # Name used for named arguments at call sites: `flag` for `@flag`
    # and `@@flag` params, as in the compiler.
    def call_name : String?
      external_name || name.try(&.lchop("@@").lchop('@'))
    end

    def to_s(io : IO) : Nil
      case kind
      in .splat?        then io << '*'
      in .double_splat? then io << "**"
      in .block?        then io << '&'
      in .positional?
      end
      if (ext = external_name) && ext != name
        io << ext << ' '
      end
      if name
        io << name
        io << " : " << restriction if restriction
      elsif restriction
        io << restriction # unnamed `fun` parameter
      end
      io << " = " << default if default
    end
  end

  # Signature data for `def`, `macro`, and `fun` items.
  record Signature,
    params : Array(Param),
    return_type : String?,
    free_vars : Array(String), # `forall T, U`
    receiver : String?,        # `self` / `Foo` in `def self.foo` / `def Foo.foo`
    is_abstract : Bool,
    variadic : Bool,       # `fun f(...)`
    real_name : String? do # `fun foo = c_foo`
    def to_s(io : IO) : Nil
      io << '('
      params.join(io, ", ") { |p, o| p.to_s(o) }
      io << ", ..." if variadic
      io << ')'
      io << " : " << return_type if return_type
      unless free_vars.empty?
        io << " forall "
        free_vars.join(io, ", ")
      end
    end
  end

  # Header data for namespace items.
  record TypeHeader,
    # Path as written, without the `::` prefix: `Outer::Inner` → ["Outer", "Inner"].
    path : Array(String),
    global : Bool, # written as `::Foo`
    type_params : Array(String),
    splat_index : Int32?, # index of `*T` in type_params
    superclass : String?, # text as written
    is_abstract : Bool,
    base_type : String? # enum base type (`enum E : UInt8`)

  # A declaration-level call (top level or directly inside a namespace body)
  # that may invoke a macro.
  record MacroCall,
    receiver : String?,       # nil, "Foo", "::Bar::Baz"
    name : String,            # method name or "[]"
    range : TextRange,        # whole call including block
    name_range : TextRange,   # method name range (or identifier range)
    block_range : TextRange?, # byte range of block (`do ... end` / `{ ... }`) if present
    has_block : Bool,
    pos_count : Int32,
    named_keys : Array(String),
    has_splat : Bool,
    has_double_splat : Bool,
    visibility : Visibility,
    doc : String?,
    annotations : Array(String),
    conditions : Array(Cond),
    text_hash : UInt64,
    order : UInt32 = 0_u32,
    builtin : Bool = false do # true when built-in hardcoded fast-path also emitted items for this call
    def fingerprint(io : IO, *, include_text_hash : Bool = true) : Nil
      io << receiver << '\0' << name << '\0' << has_block << '\0' << pos_count << '\0'
      named_keys.join(io, ',')
      io << '\0' << has_splat << '\0' << has_double_splat << '\0'
      io << visibility << '\0' << doc << '\0'
      annotations.join(io, ',')
      io << '\0'
      conditions.join(io, ',')
      io << '\0' << order << '\0' << builtin << '\0'
      io << text_hash << '\0' if include_text_hash
    end
  end

  # A declaration-position macro construct whose output is not known from
  # flags alone (`{% for %}`, `{{ }}`, `{% %}`, an `{% if %}` with an unknown
  # condition, or a `{% begin %}` that contains one of those).
  enum InlineKind : UInt8
    For        # {% for ... %} ... {% end %}
    Expression # {{ ... }}
    Statement  # {% ... %} (e.g. {% x = 1 %}, {% skip_file if ... %})
    CondIf     # {% if/unless ... %} where condition (or any elsif condition) has Unknown
    Begin      # {% begin %} ... {% end %} containing dynamic macro constructs
  end

  record InlineMacro,
    kind : InlineKind,
    range : TextRange,
    visibility : Visibility,
    doc : String?,
    annotations : Array(String),
    conditions : Array(Cond),
    text_hash : UInt64,
    order : UInt32 = 0_u32 do
    def fingerprint(io : IO, *, include_text_hash : Bool = true, include_order : Bool = true) : Nil
      io << kind << '\0' << visibility << '\0' << doc << '\0'
      annotations.join(io, ',')
      io << '\0'
      conditions.join(io, ',')
      io << '\0'
      io << order << '\0' if include_order
      io << text_hash << '\0' if include_text_hash
    end
  end

  # One declaration in one file.
  #
  # Items form a tree mirroring lexical nesting. Identity is the item's index
  # within its file's `ItemTree`; cross-file identity is built in `DefMap`.
  class Item
    # A fallback in an expansion's raw tree that was not installed.
    property? suppressed = false

    getter kind : ItemKind
    # Simple name: `Inner` for `module Outer::Inner`, `foo` for `def self.foo`.
    getter name : String
    # Whole declaration range, and the range to highlight / jump to.
    getter range : TextRange
    getter name_range : TextRange
    getter visibility : Visibility
    getter origin : Origin
    getter doc : String?
    getter annotations : Array(String)
    getter conditions : Array(Cond)
    getter header : TypeHeader?
    getter signature : Signature?
    # For constants, aliases, typedefs, ivars, fields: value or type text.
    getter detail : String?
    # An ivar/cvar from `@x = v` in a type body: `detail` is the value
    # text, not a type (`@x : T` declares the type).
    getter? initializer : Bool
    # Compiler fact only: the body the compiler materialised for a
    # generated def (`delegate size` → `headers.size(*args, **options)`),
    # nil when it has none to parse. It is the source a summary reads,
    # like the body of a def written in a file.
    getter fact_body : String?
    # Compiler fact only: the header the exporter parsed (`size(*args,
    # **options)`), without `self.`. Typing rebuilds the synthetic def from
    # it, so the original text is kept instead of `name + signature.to_s`.
    getter fact_header : String?
    # Compiler fact only: its position among the facts of one export. Facts
    # generated at one location (`{% for %}`, the two `delegate` overloads)
    # share a range, so caches keyed by a site use this to tell them apart.
    getter fact_index : UInt32
    # Statement order within the enclosing scope.
    getter order : UInt32
    # Digest of a `macro` body's source. `0` for every other kind, so an
    # edit that touches only the macro (or hook) body changes the fingerprint.
    getter body_hash : UInt64
    getter children = [] of Item
    # `include` / `extend` directives directly in this namespace.
    getter mixins = [] of Mixin
    # Declaration-level macro calls directly inside this namespace body.
    getter macro_calls = [] of MacroCall
    # `{% for %}` / `{{ }}` / `{% %}` / unknown `{% if %}` / dynamic `{% begin %}`
    # directly inside this namespace body.
    getter inline_macros = [] of InlineMacro
    # Runtime-only: expansion ID + raw byte range inside expansion text for
    # synthesized macro items (not persisted, not fingerprinted).
    property expansion : {UInt32, TextRange}? = nil
    # Runtime-only: true when a macro-expanded item mapped 1-to-1 from an
    # `Exact` SpanMap segment in a real file (not persisted, not fingerprinted).
    property? exact_source : Bool = false
    # Runtime-only: true when this item was synthesized by a built-in fast-path
    # macro (`getter`, `property`, `record`, etc.) inside a macro expansion
    # before `map_item_spans` stamped `expansion` on it (not persisted).
    property? builtin_macro : Bool = false

    # True for items synthesized by built-in fast-path macros (whether written
    # directly in source or emitted inside a user macro expansion).
    def builtin_macro_item? : Bool
      @builtin_macro || (@origin.macro? && !@exact_source && @expansion.nil?)
    end

    def initialize(@kind, @name, @range, @name_range, *, @visibility = Visibility::Public,
                   @origin = Origin::Source, @doc = nil, @annotations = [] of String,
                   @conditions = [] of Cond, @header = nil, @signature = nil, @detail = nil,
                   @initializer = false, @fact_body = nil, @fact_header = nil, @fact_index = 0_u32,
                   @order = 0_u32, @body_hash = 0_u64)
    end

    # Paths of `include` directives, in source order. Readers that do not
    # care about guards (`dump`, specs) keep using these.
    def includes : Array(String)
      @mixins.compact_map { |m| m.path unless m.extend }
    end

    def extends : Array(String)
      @mixins.compact_map { |m| m.path if m.extend }
    end

    def include_orders : Array(UInt32)
      @mixins.compact_map { |m| m.order unless m.extend }
    end

    def extend_orders : Array(UInt32)
      @mixins.compact_map { |m| m.order if m.extend }
    end

    # Updates spans and runtime expansion metadata after mapping a macro
    # expansion back to source ranges.
    def apply_mapped_spans(@range : TextRange, @name_range : TextRange, *,
                           @origin : Origin = Origin::Macro,
                           @expansion : {UInt32, TextRange}? = nil,
                           @exact_source : Bool = false,
                           @builtin_macro : Bool = false,
                           param_ranges : Array(TextRange)? = nil) : Nil
      if param_ranges && (s = @signature)
        @signature = s.copy_with(params: s.params.map_with_index { |p, i|
          param_ranges[i]?.try { |r| p.copy_with(range: r) } || p
        })
      end
    end

    # Narrows a public item and adds any still-pending call-site metadata.
    # Annotations are prepended; a call doc fills a missing doc.
    def apply_call_metadata(call_visibility : Visibility, call_doc : String?, call_annotations : Array(String)) : Nil
      if !call_visibility.public? && @visibility.public?
        @visibility = call_visibility
      end
      if (d = call_doc) && @doc.nil?
        @doc = d
      end
      return if call_annotations.empty?
      fresh = call_annotations.reject { |a| @annotations.includes?(a) }
      @annotations = fresh + @annotations unless fresh.empty?
    end

    # Discriminator for caches keyed by a site. Facts are numbered,
    # macro-expanded items use their expansion id and raw range, and
    # other items (source, built-in macro) use 0.
    def fact_key : UInt32
      return fact_index + 1 if origin.compiler?
      if exp = @expansion
        h = StableHash.hash("#{exp[0]}:#{exp[1].start}:#{exp[1].end}").to_u32!
        h | 0x8000_0000_u32
      else
        0_u32
      end
    end

    # A fresh item tree. `map_item_spans` and `apply_call_metadata` mutate
    # ranges, origin, annotations, and children, so a cached raw tree must
    # not share `Item` instances with the tree that gets installed.
    def deep_clone : Item
      copy = Item.new(
        @kind, @name, @range, @name_range,
        visibility: @visibility,
        origin: @origin,
        doc: @doc,
        annotations: @annotations.dup,
        conditions: @conditions.dup,
        header: @header,
        signature: @signature,
        detail: @detail,
        initializer: @initializer,
        fact_body: @fact_body,
        fact_header: @fact_header,
        fact_index: @fact_index,
        order: @order,
        body_hash: @body_hash,
      )
      copy.expansion = @expansion
      copy.exact_source = @exact_source
      copy.builtin_macro = @builtin_macro
      copy.suppressed = @suppressed
      @children.each { |child| copy.children << child.deep_clone }
      copy.mixins.concat(@mixins)
      copy.macro_calls.concat(@macro_calls)
      copy.inline_macros.concat(@inline_macros)
      copy
    end

    # Pre-order traversal of all nested items (iterative: yielding blocks
    # cannot recurse in Crystal).
    def each_descendant(& : Item ->) : Nil
      stack = @children.reverse
      while item = stack.pop?
        yield item
        item.children.reverse_each { |c| stack << c }
      end
    end

    # Takes the positions and non-child declarations of *other* without
    # descending into `#children`. Used when splicing children in place.
    def move_shallow_to(other : Item) : Nil
      @range = other.range
      @name_range = other.name_range
      @order = other.order
      if (s = @signature) && (o = other.signature)
        @signature = s.copy_with(params: s.params.map_with_index { |p, i| o.params[i]?.try { |op| p.copy_with(range: op.range) } || p })
      end
      @macro_calls.replace(other.macro_calls)
      @inline_macros.replace(other.inline_macros)
      @mixins.replace(other.mixins)
    end

    # Takes the positions of *other*, a re-lowering of this item after an
    # edit with an equal fingerprint (same declarations, moved). Items are
    # shared with the DefMap, so updating them in place keeps its sites
    # current without a rebuild.
    def move_to(other : Item) : Nil
      move_shallow_to(other)
      @children.each_with_index { |c, i| other.children[i]?.try { |oc| c.move_to(oc) } }
    end

    # Stable digest of everything except source positions, used to detect
    # whether an edit changed declarations.
    def fingerprint(io : IO, *, include_text_hash : Bool = true) : Nil
      io << kind << '\0' << name << '\0' << visibility << '\0' << origin << '\0' << order << '\0'
      io << body_hash << '\0'
      io << doc << '\0'
      annotations.join(io, ',')
      io << '\0'
      conditions.join(io, ',')
      io << '\0'
      if h = header
        h.path.join(io, "::")
        io << h.global
        h.type_params.join(io, ',')
        io << h.splat_index << h.superclass << h.is_abstract << h.base_type
      end
      signature.to_s(io)
      if s = signature
        io << s.receiver << s.is_abstract << s.real_name
      end
      io << '\0' << detail << '\0' << initializer? << '\0'
      @mixins.each do |m|
        io << (m.extend ? "extend " : "include ") << m.path << '\0' << m.order << '\0'
        m.conditions.join(io, ',')
        io << '\0'
      end
      io << '{'
      macro_calls.each(&.fingerprint(io, include_text_hash: include_text_hash))
      io << '}'
      io << '<'
      inline_macros.each(&.fingerprint(io, include_text_hash: include_text_hash))
      io << '>'
      io << '['
      children.each(&.fingerprint(io, include_text_hash: include_text_hash))
      io << ']'
    end

    # Stable digest of non-macro-call declarations and inline macros, ignoring
    # statement order and `MacroCall`s so non-macro call edits can be checked
    # selectively without rebuilding.
    def declaration_fingerprint(io : IO, *, include_children : Bool = true) : Nil
      io << kind << '\0' << name << '\0' << visibility << '\0' << origin << '\0'
      io << body_hash << '\0'
      io << doc << '\0'
      annotations.join(io, ',')
      io << '\0'
      conditions.join(io, ',')
      io << '\0'
      if h = header
        h.path.join(io, "::")
        io << h.global
        h.type_params.join(io, ',')
        io << h.splat_index << h.superclass << h.is_abstract << h.base_type
      end
      signature.to_s(io)
      if s = signature
        io << s.receiver << s.is_abstract << s.real_name
      end
      io << '\0' << detail << '\0' << initializer? << '\0'
      @mixins.each do |m|
        io << (m.extend ? "extend " : "include ") << m.path << '\0'
        m.conditions.join(io, ',')
        io << '\0'
      end
      io << '<'
      inline_macros.each(&.fingerprint(io, include_text_hash: true, include_order: false))
      io << '>'
      if include_children
        io << '['
        children.each(&.declaration_fingerprint(io))
        io << ']'
      end
    end
  end

  # A `require` statement.
  record Require, path : String, range : TextRange, conditions : Array(Cond), order : UInt32 = 0_u32

  # `include M` / `extend M` at the top level: the program includes `M`
  # (its types, constants and instance methods are visible everywhere).
  record TopLevelMixin, path : String, extend : Bool, range : TextRange, conditions : Array(Cond), order : UInt32 = 0_u32

  # `include` / `extend` directly inside a namespace body. `conditions`
  # are the `{% if %}` guards in force at the directive; `range` is the
  # directive itself (hooks and inline suppression key off it).
  record Mixin, path : String, extend : Bool, range : TextRange, conditions : Array(Cond), order : UInt32 = 0_u32

  # All declarations of one file. Bodies of defs are not represented.
  class ItemTree
    getter items : Array(Item)
    getter requires : Array(Require)
    # True when declarations were recovered from parse errors.
    getter recovered : Bool
    getter mixins : Array(TopLevelMixin)
    getter macro_calls : Array(MacroCall)
    getter inline_macros : Array(InlineMacro)

    def initialize(@items, @requires, @recovered, @mixins = [] of TopLevelMixin, @macro_calls = [] of MacroCall, @inline_macros = [] of InlineMacro)
    end

    def deep_clone : ItemTree
      ItemTree.new(
        @items.map(&.deep_clone),
        @requires.dup,
        @recovered,
        @mixins.dup,
        @macro_calls.dup,
        @inline_macros.dup,
      )
    end

    def each_item(& : Item ->) : Nil
      stack = @items.reverse
      while item = stack.pop?
        yield item
        item.children.reverse_each { |c| stack << c }
      end
    end

    # Takes the positions of *other* (equal fingerprint): see
    # `Item#move_to`.
    def move_to(other : ItemTree) : Nil
      @items.each_with_index { |item, i| other.items[i]?.try { |o| item.move_to(o) } }
      @requires = other.requires
      @mixins = other.mixins
      @macro_calls = other.macro_calls
      @inline_macros = other.inline_macros
    end

    # Changes only when declarations change, not when def bodies or
    # whitespace do. Stable across processes (persisted in the cache).
    def fingerprint : UInt64
      compute_fingerprint(include_text_hash: true)
    end

    # Identical to `#fingerprint`, except ignores `MacroCall#text_hash` so
    # edits inside a DSL macro block keep the structural fingerprint equal
    # while changing `#fingerprint`.
    def structural_fingerprint : UInt64
      compute_fingerprint(include_text_hash: false)
    end

    private def compute_fingerprint(*, include_text_hash : Bool) : UInt64
      StableHash.build do |io|
        @items.each(&.fingerprint(io, include_text_hash: include_text_hash))
        @requires.each do |r|
          io << "require " << r.path << '\0' << r.order << '\0'
          r.conditions.join(io, ',')
          io << '\n'
        end
        @mixins.each do |m|
          io << (m.extend ? "extend " : "include ") << m.path << '\0' << m.order << '\0'
          m.conditions.join(io, ',')
          io << '\n'
        end
        @macro_calls.each do |mc|
          io << "macro_call "
          mc.fingerprint(io, include_text_hash: include_text_hash)
          io << '\n'
        end
        @inline_macros.each do |im|
          io << "inline_macro "
          im.fingerprint(io, include_text_hash: include_text_hash)
          io << '\n'
        end
      end
    end
  end
end

require "../spec_helper"

include ClearLS

require "../support/prelude"

def def_node_in(trees : Hash(Int32, Syntax::Tree), site : Semantics::Site) : Syntax::Node?
  t = trees[site.file.value]? || return nil
  n = t.root.descendant(site.item.range.start, site.item.range.end)
  while x = n
    return x if (x.kind.method_def? || x.kind.const_assign?) && x.range == site.item.range
    n = x.parent
  end
  nil
end

private def infer(src : String, line_of_def = 0, flags = Set(String).new) : {Types::Infer, HIR::Body, String, Types::TypeTable}
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new(flags)
  map.add_file(FileId.new(0), Items::Lower.lower(parser.parse(PRELUDE)))
  tree = parser.parse(src)
  map.add_file(FileId.new(1), Items::Lower.lower(tree))
  table = Types::TypeTable.new(map)
  defs = [] of Syntax::Node
  tree.root.walk { |n| defs << n if n.kind.method_def?; true }
  node = defs[line_of_def]
  ns = map.namespace_at(FileId.new(1), node.start_byte)
  self_t = ns == Semantics::DefMap::PROGRAM ? table.unknown : table.named(ns, map[ns].type_params.map { |p| table.type_param(p) })
  body = HIR::LowerBody.lower(node)
  ctx = Types::DefContext.new(ns, self_t, map[ns].type_params)
  inf = Types::Infer.new(body, ctx, table)
  src_tree = tree
  # Def sources for summaries: the prelude (file 0) and this file (1).
  prelude = parser.parse(PRELUDE)
  trees = {0 => prelude, 1 => src_tree}
  inf.source_loader = ->(site : Semantics::Site) { def_node_in(trees, site) }
  inf.summaries = Types::Summaries.new(table)
  {inf.with_source(src).run, body, src, table}
end

# Type of the binding named *name* at its last reference.
private def type_of_local(r, name : String) : String
  inf, body, _, table = r
  b = body.bindings.select(&.name.== name).last
  table.to_s(inf.binding_type(b.id))
end

# Type of the expression whose source text is *text*.
private def type_of_expr(r, text : String) : String
  inf, body, src, table = r
  e = body.exprs.select { |x| src.byte_slice(x.range.start, x.range.size) == text }.last? || raise "no expr #{text}"
  table.to_s(inf.type_of(e.id))
end

describe Types::TypeExprParser do
  it "parses restrictions" do
    map = Semantics::DefMap.new
    map.add_file(FileId.new(0), Items::Lower.lower(Syntax::Parser.new.parse(PRELUDE)))
    t = Types::TypeTable.new(map)
    p = ->(s : String) { t.to_s(Types::TypeExprParser.parse(s, t, Semantics::DefMap::PROGRAM, ["T"])) }
    p.call("Int32").should eq "Int32"
    p.call("Array(String)?").should eq "Array(String)?"
    p.call("Int32 | String | Nil").should eq "Int32 | String | Nil"
    p.call("{Int32, String}").should eq "Tuple(Int32, String)"
    p.call("{a: Int32, b: String}").should eq "NamedTuple(a: Int32, b: String)"
    p.call("Tuple()").should eq "Tuple()"
    p.call("NamedTuple(a: Int32, \"b c\": String)").should eq "NamedTuple(a: Int32, \"b c\": String)"
    p.call("Proc(Nil)").should eq "Proc(Nil)"
    p.call("Int32, String -> Bool").should eq "Proc(Int32, String, Bool)"
    p.call("-> Nil").should eq "Proc(Nil)"
    p.call("Hash(String, Array(T))").should eq "Hash(String, Array(T))"
    p.call("Int32.class").should eq "Int32.class"
    # Keys the parser does not read give unknown, not an exception.
    p.call("NamedTuple(a: Int32, %[k]: String)").should eq "?"
    p.call("NamedTuple(a: Int32, String)").should eq "?"
    p.call("{a: Int32, String}").should eq "?"
    p.call("UInt8*").should eq "Pointer(UInt8)"
    p.call("Missing::Type").should eq "?"
    p.call("(Int32 -> Nil)?").should eq "Proc(Int32, Nil)?"
    # Displayed types parse back to the same type.
    int, str = t.named!("Int32"), t.named!("String")
    [t.tuple([] of Types::TyId),
     t.tuple([int, t.tuple([int, t.union([str, t.named!("Symbol")])])]),
     t.named_tuple(["a", "b c"], [int, str]),
     t.proc([t.union([int, str])], t.named!("Nil"))].each do |ty|
      Types::TypeExprParser.parse(t.to_s(ty), t, Semantics::DefMap::PROGRAM, ["T"]).should eq ty
    end
  end

  it "resolves typeof slices through the typeofs map" do
    map = Semantics::DefMap.new
    map.add_file(FileId.new(0), Items::Lower.lower(Syntax::Parser.new.parse(PRELUDE)))
    t = Types::TypeTable.new(map)
    i32 = t.named!("Int32")
    parse = ->(s : String, m : Hash(String, Types::TyId)?) { t.to_s(Types::TypeExprParser.parse(s, t, Semantics::DefMap::PROGRAM, typeofs: m)) }
    parse.call("Array(typeof(foo(1)))", {"typeof(foo(1))" => i32}).should eq "Array(Int32)"
    # Without a map `typeof` is unknown, but the balanced close is found.
    parse.call("Hash(typeof(a(1)), Int32)", nil).should eq "Hash(?, Int32)"
  end

  it "parses a type prefix and returns the trailing offset" do
    map = Semantics::DefMap.new
    map.add_file(FileId.new(0), Items::Lower.lower(Syntax::Parser.new.parse(PRELUDE)))
    t = Types::TypeTable.new(map)
    prefix = ->(s : String, path_only : Bool) do
      ty, pos = Types::TypeExprParser.parse_prefix(s, t, Semantics::DefMap::PROGRAM, ["T"], path_only: path_only)
      {t.to_s(ty), s[pos..]}
    end
    prefix.call("Hash(String, Array(Tuple(Int32, String))).new", true).should eq({"Hash(String, Array(Tuple(Int32, String)))", ".new"})
    prefix.call("Hash(String, Int32 | Nil).create(1)", true).should eq({"Hash(String, Int32?)", ".create(1)"})
    prefix.call("String | Int32 => Array(Bool)", false).should eq({"String | Int32", "=> Array(Bool)"})
    prefix.call("Int32 | String.new", true).should eq({"Int32", " | String.new"})
    prefix.call("not_a_type.new", true).should eq({"?", "not_a_type.new"})
  end
end

describe Types::Infer do
  it "types literals and collections" do
    r = infer(<<-CR)
      def m
        a = 1
        b = 1_i64
        c = 2.5
        d = "s"
        e = :sym
        f = [1, 2]
        g = [] of String
        h = {"a" => 1}
        i = {} of String => Array(Int32)
        j = {1, "x"}
        k = {name: "n", age: 1}
        l = 1..2
        n = nil
        o = 'c'
        q = [1, "s"]
        s = Set{1}
      end
      CR
    {"a" => "Int32", "b" => "Int64", "c" => "Float64", "d" => "String", "e" => "Symbol",
     "f" => "Array(Int32)", "g" => "Array(String)", "h" => "Hash(String, Int32)",
     "i" => "Hash(String, Array(Int32))", "j" => "Tuple(Int32, String)", "k" => "NamedTuple(name: String, age: Int32)",
     "l" => "Range(Int32, Int32)", "n" => "Nil", "o" => "Char", "q" => "Array(Int32 | String)",
     "s" => "Set(Int32)"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "types integer literals by value, open ranges, and pseudo-constants" do
    r = infer(<<-CR)
      def m
        a = 2147483647
        b = 2147483648
        c = -2147483648
        d = -2147483649
        e = 0xFFFFFFFF
        f = 0x8000_0000_0000_0000
        g = ..2
        h = 1..
        i = __LINE__
        j = __FILE__
      end
      CR
    {"a" => "Int32", "b" => "Int64", "c" => "Int32", "d" => "Int64", "e" => "Int64",
     "f" => "UInt64", "g" => "Range(Nil, Int32)", "h" => "Range(Int32, Nil)",
     "i" => "Int32", "j" => "String"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "types enum members as the enum and value as its base type" do
    r = infer(<<-CR)
      enum Color
        Red
        Green = 5
      end
      @[Flags]
      enum Perm : UInt8
        Read
      end
      def m
        a = Color::Red
        b = Color::Green
        c = a.value
        d = Perm::Read.value
        e = Perm::None
        f = Perm::All
        g = Color::None
      end
      CR
    {"a" => "Color", "b" => "Color", "c" => "Int32", "d" => "UInt8",
     "e" => "Perm", "f" => "Perm", "g" => "?"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "uses parameter restrictions, defaults, and declared returns" do
    r = infer(<<-CR)
      def m(s : String, io : IO, u, n = 1)
        len = s.size
        up = s.upcase.size
        line = io.gets
        sum = n + 1
        unk = u + 1
      end
      CR
    type_of_local(r, "len").should eq "Int32"
    type_of_local(r, "up").should eq "Int32"
    type_of_local(r, "line").should eq "String?"
    type_of_local(r, "n").should eq "Int32"
    type_of_local(r, "sum").should eq "Int32"
    type_of_local(r, "u").should eq "?"
    type_of_local(r, "unk").should eq "?"
  end

  it "gives a call the body's type when it is narrower than the annotation" do
    r = infer(<<-CR, 4)
      abstract class Animal
      end
      class Dog < Animal
      end
      class Kennel
        @dog : Dog?
        def dog : Animal
          @dog ||= Dog.new
        end
        def count : Number
          1
        end
        def mixed(flag : Bool) : Number
          flag ? 1 : 1.0
        end
        def forced : Animal
          @dog.not_nil!
        end
      end
      class Use
        def m(k : Kennel, flag : Bool)
          d = k.dog
          n = k.count
          u = k.mixed(flag)
          x = k.forced
        end
      end
      CR
    type_of_local(r, "d").should eq "Dog"
    type_of_local(r, "n").should eq "Int32"
    type_of_local(r, "u").should eq "Int32 | Float64"
    type_of_local(r, "x").should eq "Dog"
  end

  it "gives a top-level call the body's type when it is narrower than the annotation" do
    r = infer(<<-CR, 2)
      abstract class Base
      end
      class Foo < Base
      end
      def ab : Base
        Foo.new
      end
      def num : Number
        1
      end
      def main
        s1 = ab
        n1 = num
      end
      CR
    type_of_local(r, "s1").should eq "Foo"
    type_of_local(r, "n1").should eq "Int32"
  end

  it "narrows a union return annotation to the body's type" do
    r = infer(<<-CR, 4)
      abstract class Base
      end
      class Foo < Base
      end
      def u : Int32 | String
        1
      end
      def u3 : Int32 | String | Nil
        "s"
      end
      def n2 : Base?
        Foo.new
      end
      def n : Foo?
        Foo.new
      end
      def main
        a = u
        b = u3
        c = n2
        d = n
      end
      CR
    type_of_local(r, "a").should eq "Int32"
    type_of_local(r, "b").should eq "String"
    type_of_local(r, "c").should eq "Foo"
    # `Foo` is a leaf: `Foo?` keeps the annotation (accepted deviation).
    type_of_local(r, "d").should eq "Foo?"
  end

  it "keeps the annotation when the body names a bare generic" do
    r = infer(<<-CR, 1)
      class Holder
        @raw : Hash(String, Int32) | String
        def h : Hash(String, Int32) | String
          @raw.as(Hash)
        end
      end
      def main(hd : Holder)
        x = hd.h
      end
      CR
    type_of_local(r, "x").should eq "String | Hash(String, Int32)"
  end

  it "gives an abstract annotated def call the join of its implementations' returns" do
    r = infer(<<-CR, 2)
      abstract class Shape
        abstract def area : Number
      end
      class Sq < Shape
        def area : Number
          1.5
        end
      end
      class Ci < Shape
        def area : Number
          2.5
        end
      end
      def main(s : Shape)
        a = s.area
      end
      CR
    type_of_local(r, "a").should eq "Float64"
  end

  it "keeps an abstract def's annotation when an impl returns its annotation" do
    r = infer(<<-CR, 2)
      abstract class Shape
        abstract def area : Number
      end
      class Sq < Shape
        @v : Number = 1.5
        def area : Number
          @v
        end
      end
      class Ci < Shape
        def area : Number
          2.5
        end
      end
      def main(s : Shape)
        a = s.area
      end
      CR
    type_of_local(r, "a").should eq "Number"
  end

  it "substitutes generics in a narrowed body type" do
    r = infer(<<-CR, 2)
      module Coll(T)
      end
      class Box(T)
        include Coll(T)
        def initialize(@x : T)
        end
        def items : Coll(T)
          Box(T).new(@x)
        end
      end
      class Use
        def m(b : Box(Int32))
          i = b.items
        end
      end
      CR
    type_of_local(r, "i").should eq "Box(Int32)"
  end

  it "keeps the annotation when a subclass overrides the def" do
    r = infer(<<-CR, 2)
      abstract class Storage
      end
      class Disk < Storage
      end
      class Ssd < Storage
      end
      class Holder
        def storage : Storage
          Disk.new
        end
      end
      class SubHolder < Holder
        def storage : Storage
          Ssd.new
        end
      end
      class Plain < Holder
      end
      class Use
        def m(h : Holder, s : SubHolder, p : Plain)
          a = h.storage
          b = s.storage
          c = p.storage
        end
      end
      CR
    type_of_local(r, "a").should eq "Storage"
    type_of_local(r, "b").should eq "Ssd"
    type_of_local(r, "c").should eq "Disk"
  end

  it "keeps the annotation when an included module overrides the def" do
    r = infer(<<-CR, 2)
      abstract class Storage
      end
      class Disk < Storage
      end
      class Ssd < Storage
      end
      class Holder
        def storage : Storage
          Disk.new
        end
      end
      module Fast
        def storage : Storage
          Ssd.new
        end
      end
      class SubHolder < Holder
        include Fast
      end
      class Use
        def m(h : Holder)
          a = h.storage
        end
      end
      CR
    type_of_local(r, "a").should eq "Storage"
  end

  it "substitutes generics from the receiver, includes, and forall" do
    r = infer(<<-CR)
      def m(xs : Array(String), h : Hash(String, Int32))
        first = xs.first
        maybe = xs.first?
        lens = xs.map { |x| x.size }
        idx = xs[0]
        keys = h.keys
        v = h["a"]
      end
      CR
    type_of_local(r, "first").should eq "String"
    type_of_local(r, "maybe").should eq "String?"
    type_of_local(r, "x").should eq "String"
    type_of_local(r, "lens").should eq "Array(Int32)"
    type_of_local(r, "idx").should eq "String"
    type_of_local(r, "keys").should eq "Array(String)"
    type_of_local(r, "v").should eq "Int32"
  end

  it "types block args, including tuple splatting" do
    r = infer(<<-CR)
      def m(h : Hash(String, Int32), xs : Array(String))
        h.each { |k, v| k }
        xs.each_with_index { |s, i| s }
        3.times { |t| t }
      end
      CR
    type_of_local(r, "k").should eq "String"
    type_of_local(r, "v").should eq "Int32"
    type_of_local(r, "s").should eq "String"
    type_of_local(r, "i").should eq "Int32"
    type_of_local(r, "t").should eq "Int32"
  end

  it "constructs instances with .new and generic args" do
    r = infer(<<-CR, 1)
      class Point
        def initialize(@x : Int32)
        end
      end
      def m
        p = Point.new(1)
        a = Array(String).new
        s = String.new
      end
      CR
    type_of_local(r, "p").should eq "Point"
    type_of_local(r, "a").should eq "Array(String)"
    type_of_local(r, "s").should eq "String"
  end

  it "joins branches and narrows nil and is_a?" do
    r = infer(<<-CR)
      def m(io : IO, x : Int32 | String)
        v = if io
              1
            else
              "s"
            end
        line = io.gets
        if line
          inside = line
        end
        if x.is_a?(Int32)
          num = x
        else
          str = x
        end
        only_then = 1 if io
        c = line.not_nil!
      end
      CR
    type_of_local(r, "v").should eq "Int32 | String"
    type_of_local(r, "inside").should eq "String"
    type_of_local(r, "num").should eq "Int32"
    type_of_local(r, "str").should eq "String"
    type_of_local(r, "c").should eq "String"
  end

  it "types ivars from declarations, accessors, and initialize params" do
    r = infer(<<-CR, 1)
      class User
        @age : Int32
        getter name : String
        def initialize(@email : String, @name)
          @age = 0
        end
        def show
          a = @age
          n = @name
          e = @email
          u = self
        end
      end
      CR
    type_of_local(r, "a").should eq "Int32"
    type_of_local(r, "n").should eq "String"
    type_of_local(r, "e").should eq "String"
    type_of_local(r, "u").should eq "User"
  end

  it "types constants, casts, op-assign, and procs" do
    r = infer(<<-CR)
      LIMIT = 10
      NAME = "x"
      def m(x)
        l = LIMIT
        n = NAME
        c = x.as(String)
        d = x.as?(Int32)
        total = 0
        total += 1
        f = ->(a : Int32) { a + 1 }
        cls = String
      end
      CR
    type_of_local(r, "l").should eq "Int32"
    type_of_local(r, "n").should eq "String"
    type_of_local(r, "c").should eq "String"
    type_of_local(r, "d").should eq "Int32?"
    type_of_local(r, "total").should eq "Int32"
    type_of_local(r, "f").should eq "Proc(Int32, Int32)"
    type_of_local(r, "cls").should eq "String.class"
  end

  it "leaves unknowns unknown instead of guessing" do
    r = infer("def m(x)\n  y = x.whatever\n  z = undefined_call\nend")
    type_of_local(r, "y").should eq "?"
    type_of_local(r, "z").should eq "?"
  end

  it "types expressions in a call chain" do
    r = infer("def m(s : String)\n  s.split(\",\").map { |p| p.upcase }.first\nend")
    type_of_expr(r, %(s.split(","))).should eq "Array(String)"
    type_of_local(r, "p").should eq "String"
  end
end

describe "Types::Infer primitives" do
  it "types primitives, size forms, pointerof, ivar reads, and comparisons" do
    r = infer(<<-CR, 1)
      class Dog
        @x : Int32 = 1
        def ==(other)
          false
        end
      end
      def m(d : Dog, u : Int32 | String)
        a = d.class
        b = u.class
        c = Dog.class
        e = Dog.name
        f = Pointer(Int32).malloc(1)
        g = 1
        h = pointerof(g)
        i = sizeof(Int32)
        j = offsetof(Dog, @x)
        k = d.@x
        l = d == d
        n = 1 / 2
        o = 1.5 // 2
      end
      CR
    {"a" => "Dog.class", "b" => "Int32.class | String.class", "c" => "Class", "e" => "String",
     "f" => "Pointer(Int32)", "h" => "Pointer(Int32)", "i" => "Int32", "j" => "Int32",
     "k" => "Int32", "l" => "Bool", "n" => "Float64", "o" => "Float64"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "types special match variables, try per member, and select" do
    r = infer(<<-CR)
      class Regex
        class MatchData; end
      end
      def m(n : Int32?)
        if "abc" =~ /b/
          a = $~
          b = $1
          c = $1?
        end
        d = 1.try { |v| "s" }
        e = nil.try { |v| 1 }
        f = n.try { |v| "s" }
        g = select
            when x = zork
              1
            end
      end
      CR
    {"a" => "Regex::MatchData", "b" => "String", "c" => "String?", "d" => "String",
     "e" => "Nil", "f" => "String?", "g" => "Int32?"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end
end

describe "Types::Infer procs and blocks" do
  it "types proc returns, method procs, proc block args, and captured blocks" do
    r = infer(<<-CR, 3)
      def typed(x : Int32) : String
      end
      def cap2(&block : Int32 -> _)
        block
      end
      def capture(&block)
        block
      end
      def m(xs : Array(Int32), s : String)
        a = -> : Int32 | String { 1 }
        b = ->(x : Int32) : Nil { x }
        c = ->typed(Int32)
        d = ->s.upcase
        pr = ->(x : Int32) { "s" }
        e = xs.map(&pr)
        f = xs.map(&->typed(Int32))
        g = cap2 { |i| "s" }
        h = capture { 1 }
        i = c.call(1)
        j = Proc(Int32, String).new { |x| "s" }
      end
      CR
    {"a" => "Proc((Int32 | String))", "b" => "Proc(Int32, Nil)", "c" => "Proc(Int32, String)", "d" => "Proc(String)",
     "e" => "Array(String)", "f" => "Array(String)", "g" => "Proc(Int32, String)", "h" => "Proc(Nil)",
     "i" => "String", "j" => "Proc(Int32, String)"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "uses the `with x yield` receiver as self inside the block" do
    r = infer(<<-CR, 2)
      class B
        def add(x : Int32) : Char
        end
      end
      def build(&)
        with B.new yield
      end
      def m
        build do
          v = add(1)
          w = upcase
        end
      end
      CR
    type_of_local(r, "v").should eq "Char"
    type_of_local(r, "w").should eq "?"
  end
end

describe "Types::Infer splats" do
  it "types splat params, splatted arguments, and splats in literals and targets" do
    r = infer(<<-CR, 4)
      def sum(*xs)
        xs
      end
      def ints(*xs : Int32)
        xs
      end
      def opts(x, **kw)
        kw
      end
      def add2(x : Int32, y : String) : Char
      end
      def m(t : {Int32, String}, n : {x: Int32, y: String}, arr : Array(Float64))
        a = sum(1, "s")
        b = ints(1, 2)
        c = opts(1, y: 'c')
        d = add2(*t)
        e = add2(**n)
        f = [1, *arr]
        g = {*t, 'c'}
        h, *i = 1, "s", 'c'
        *j, k = t
        l, *o = arr
      end
      CR
    {"a" => "Tuple(Int32, String)", "b" => "Tuple(Int32, Int32)", "c" => "NamedTuple(y: Char)", "d" => "Char",
     "e" => "Char", "f" => "Array(Int32 | Float64)", "g" => "Tuple(Int32, String, Char)",
     "h" => "Int32", "i" => "Tuple(String, Char)", "j" => "Tuple(Int32)", "k" => "String",
     "l" => "Float64", "o" => "Array(Float64)"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "types a splat block param as a tuple and forwards it through yield" do
    # `each` yields one Int32, so `*ys` is `{Int32}` and `yield *ys` yields
    # an Int32: `x` is typed from the relay's summary.
    r = infer(<<-CR, 1)
      def relay(&)
        [1].each do |*ys|
          yield *ys
        end
      end

      def m
        relay { |x| x }
      end
      CR
    type_of_local(r, "x").should eq "Int32"
  end

  it "binds a block param after a splat from the end" do
    # `|*a, b|`: the splat keeps the arguments before the trailing names
    # and `b` takes the last one, as in the compiler.
    r = infer(<<-CR, 1)
      class C
        def each3(& : Int32, String, Symbol ->)
        end
      end

      def m(c : C)
        c.each3 do |*a, b|
          b
        end
      end
      CR
    type_of_local(r, "a").should eq "Tuple(Int32, String)"
    type_of_local(r, "b").should eq "Symbol"
  end
end

describe "Types::Infer closures and redefinitions" do
  it "joins every assignment of a captured local and does not narrow it" do
    r = infer(<<-CR)
      def m(c : Bool)
        x = 1
        pr = -> { x = "s" }
        x = 'c'
        y = x # here
        z = c ? 1 : nil
        -> { z }
        if z
          w = z # narrowed?
        end
        v = 1
        [1].each { v = "s" }
        v = 'c'
        u = v
      end
      CR
    type_of_local(r, "y").should eq "Int32 | String | Char"
    type_of_local(r, "w").should eq "Int32?"
    type_of_local(r, "u").should eq "Char"
  end

  it "resolves previous_def, super, and generic args from initialize" do
    r = infer(<<-CR, 6)
      class R
        def m : Int32
        end
        def m
          previous_def
        end
      end
      class P
        def f : Char
        end
      end
      class C < P
        def f
          super
        end
      end
      class Box(T)
        def initialize(@v : T)
        end
        def v : T
        end
      end
      def m
        a = R.new.m
        b = C.new.f
        c = Box.new(1)
        d = c.v
      end
      CR
    {"a" => "Int32", "b" => "Char", "c" => "Box(Int32)", "d" => "Int32"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end
end

describe "Types::Infer ivar rules and narrowing" do
  it "types undeclared ivars from assignments in defs (type_inference.md)" do
    r = infer(<<-CR, 3)
      class Addr
        def self.make : Addr
        end
      end
      class P
        def initialize(name : String, nick = "n")
          @name = name
          @nick = nick
          @age = 0
          @addr = Addr.new
          @made = Addr.make
          @vals = [1]
        end
        def lucky
          @lucky = 42
        end
        def m
          a = @name
          b = @nick
          c = @age
          d = @addr
          e = @made
          f = @vals
          g = @lucky
        end
      end
      CR
    {"a" => "String", "b" => "String", "c" => "Int32", "d" => "Addr", "e" => "Addr",
     "f" => "Array(Int32)", "g" => "Int32?"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "narrows by responds_to?, tuple case conditions, and case assignments" do
    r = infer(<<-CR)
      def m(y : Int32 | String, z : Char?)
        if y.responds_to?(:upcase)
          a = y
        end
        case {y, z}
        when {String, Char}
          b = y
          c = z
        end
        case n = z
        when Char
          d = n
        end
      end
      CR
    {"a" => "String", "b" => "String", "c" => "Char", "d" => "Char"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end
end

describe "Types::Infer union shape" do
  it "dispatches abstract defs, indexes tuple unions, keeps declared locals in range" do
    r = infer(<<-CR, 2)
      abstract class A
        abstract def talk
      end
      class D < A
        def talk : String
        end
      end
      class C < A
        def talk : Char
        end
      end
      def m(a : A, c : Bool)
        x = a.talk
        t = c ? {1, "s"} : {true, nil}
        y = t[0]
        p, q = t
        n : Int32 | Float64 = 1
        z = n
        u = Int32 | String
        v = Int32?
      end
      CR
    {"x" => ["String | Char", "Char | String"], "y" => ["Int32 | Bool", "Bool | Int32"],
     "q" => ["String?"], "z" => ["Int32"], "u" => ["(Int32 | String).class", "(String | Int32).class"],
     "v" => ["(Int32?).class"]}.each do |name, tys|
      # Union member order follows interning order.
      tys.should contain(type_of_local(r, name))
    end
  end

  it "merges same-shape tuples in unions like the compiler" do
    r = infer(<<-CR)
      def m(c : Bool, u)
        same = c ? {1, "x"} : {2, true}
        three = c ? {1, "x"} : (c ? {2, true} : {3, 'c'})
        nested = c ? {1, {2, "x"}} : {1, {2, :y}}
        sizes = c ? {1} : {1, 2}
        with_nil = c ? {1, "a"} : nil
        with_arr = c ? {1, 2} : [1]
        elems = [{1, "a"}, {1, true}]
        nt = c ? {a: 1, b: "x"} : {a: 2, b: true}
        nt_rev = c ? {b: "x", a: 1} : {a: 2, b: true}
        nt_rev2 = c ? {a: 2, b: true} : {b: "x", a: 1}
        nt_keys = c ? {a: 1} : {b: 2}
        nt_sub = c ? {a: 1, b: 2} : {a: 3}
        open = c ? {1, "a"} : {2, u}
      end
      CR
    type_of_local(r, "same").should eq "Tuple(Int32, Bool | String)"
    type_of_local(r, "three").should eq "Tuple(Int32, Bool | String | Char)"
    type_of_local(r, "nested").should eq "Tuple(Int32, Tuple(Int32, String | Symbol))"
    # Tuples of different sizes do not merge.
    type_of_local(r, "sizes").should eq "Tuple(Int32, Int32) | Tuple(Int32)"
    # Nor do Tuple | Nil or Tuple | Array.
    type_of_local(r, "with_nil").should eq "Tuple(Int32, String)?"
    type_of_local(r, "with_arr").should eq "Tuple(Int32, Int32) | Array(Int32)"
    # Merging also applies to array literal elements.
    type_of_local(r, "elems").should eq "Array(Tuple(Int32, Bool | String))"
    type_of_local(r, "nt").should eq "NamedTuple(a: Int32, b: Bool | String)"
    # Key order comes from one member, whichever branch is written first.
    [type_of_local(r, "nt_rev"), type_of_local(r, "nt_rev2")].each do |t|
      ["NamedTuple(a: Int32, b: Bool | String)", "NamedTuple(b: Bool | String, a: Int32)"].should contain t
    end
    # Different key sets, including subsets, do not merge.
    type_of_local(r, "nt_keys").should eq "NamedTuple(b: Int32) | NamedTuple(a: Int32)"
    type_of_local(r, "nt_sub").should eq "NamedTuple(a: Int32) | NamedTuple(a: Int32, b: Int32)"
    # An unknown element makes that element unknown, not the tuple.
    type_of_local(r, "open").should eq "Tuple(Int32, ?)"
  end

  it "merges class types to their least common ancestor like the compiler" do
    r = infer(<<-CR)
      abstract class Base
      end
      class Foo < Base
      end
      class Bar < Base
      end
      class Deep < Foo
      end
      module M
      end
      class I1
        include M
      end
      class I2
        include M
      end
      abstract struct S
      end
      struct S1 < S
      end
      struct S2 < S
      end
      class E1 < Exception
      end
      class E2 < Exception
      end
      class G(T)
      end
      class G1(T) < G(T)
      end
      class G2(T) < G(T)
      end
      class Plain
      end
      class P1 < Plain
      end
      enum Color1
        A
      end
      enum Color2
        B
      end
      def m(c : Bool, w : Foo | Bar, i1 : I1, i2 : I2, mod : M)
        same = c ? Foo.new : Bar.new
        deep = c ? Deep.new : Bar.new
        parent = c ? Plain.new : P1.new
        arr = [Foo.new, Bar.new]
        metas = [Foo, Bar]
        strcts = c ? S1.new : S2.new
        mods = c ? I1.new : I2.new
        modl = c ? mod : I1.new
        ints = c ? 1 : 1_i64
        nums = c ? 1 : 1.0
        ch = c ? 1 : 'a'
        ss = c ? "s" : :sym
        exs = c ? E1.new : E2.new
        cols = c ? Color1::A : Color2::B
        gen_same = c ? G1(Int32).new : G2(Int32).new
        gen_diff = c ? G1(Int32).new : G2(String).new
        with_nil = c ? Foo.new : (c ? Bar.new : nil)
        casted = w.as(Foo | Bar)
        of_arr = [] of Foo | Bar
        if w.is_a?(Foo)
          then_t = w
        else
          else_t = w
        end
      end
      CR
    {"same" => "Base", "deep" => "Base", "parent" => "Plain",
     "arr" => "Array(Base)", "metas" => "Array(Base.class)",
     "strcts" => "S", "modl" => "M", "exs" => "Exception",
     "gen_same" => "G(Int32)", "with_nil" => "Base?", "casted" => "Base",
     "of_arr" => "Array(Base)", "w" => "Base", "then_t" => "Foo", "else_t" => "Base"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
    # Union member order follows interning order.
    {"mods" => ["I1 | I2", "I2 | I1"], "ints" => ["Int32 | Int64", "Int64 | Int32"],
     "nums" => ["Int32 | Float64", "Float64 | Int32"], "ch" => ["Int32 | Char", "Char | Int32"],
     "ss" => ["String | Symbol", "Symbol | String"], "cols" => ["Color1 | Color2", "Color2 | Color1"],
     "gen_diff" => ["G1(Int32) | G2(String)", "G2(String) | G1(Int32)"]}.each do |name, tys|
      tys.should contain(type_of_local(r, name))
    end
  end
end

describe "Types::Infer C bindings" do
  it "types lib funs, variables, struct fields, and out arguments" do
    r = infer(<<-CR)
      lib L
        alias Size = UInt64
        struct Pt
          x : Int32
          nxt : Pt*
        end
        $err : Int32
        fun len(s : UInt8*) : Size
        fun fill(p : Pt*) : Void
        fun pf(fmt : UInt8*, ...) : Int32
      end
      def m
        a = L.len("s")
        b = L.err
        c = L.fill(out pt)
        d = pt.x
        e = pt.nxt
        f = L.pf("%d", 1, 2)
      end
      CR
    {"a" => "UInt64", "b" => "Int32", "c" => "Nil", "pt" => "L::Pt", "d" => "Int32",
     "e" => "Pointer(L::Pt)", "f" => "Int32"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end
end

describe "Types::Infer nil handling" do
  it "handles `|| return`, `|| default`, `try`, `not_nil!`" do
    r = infer(<<-CR)
      def m(x : String?, y : Int32?)
        a = x || return
        b = y || 0
        t = x.try { |s| s.size }
        u = y.try { |v| v.abs }
        d = x.not_nil!.size
      end
      CR
    type_of_local(r, "a").should eq "String"
    type_of_local(r, "b").should eq "Int32"
    type_of_local(r, "s").should eq "String"
    # `x || return` narrowed x to String: `try` always runs (compiler: Int32).
    type_of_local(r, "t").should eq "Int32"
    type_of_local(r, "u").should eq "Int32?"
    type_of_local(r, "d").should eq "Int32"
  end
end

describe "Types::Infer overload selection" do
  it "prefers the blockless overload when no block is given" do
    r = infer(<<-CR, 2)
      module Picky(T)
        def pick(&)
          yield
        end
        def pick : T
        end
      end
      class Box(T)
        include Picky(T)
      end
      def m(b : Box(String))
        v = b.pick
      end
      CR
    type_of_local(r, "v").should eq "String"
  end
end

describe "Types::Infer modifiers" do
  it "narrows in modifier if/unless bodies" do
    r = infer(<<-CR)
      def m(x : String?)
        a = x if x
        b = x unless x.nil?
        c = x ? x : "d"
      end
      CR
    type_of_local(r, "a").should eq "String"
    type_of_local(r, "b").should eq "String"
    type_of_local(r, "c").should eq "String"
  end
end

# Type of the local *name* where it is read on the line containing *marker*
# (`# here` comments mark the probe).
private def type_at(r, name : String, marker : String) : String
  inf, body, src, table = r
  line_start = src.index!(marker)
  line_start = (src.rindex('\n', line_start) || -1) + 1
  line_end = src.index('\n', line_start) || src.size
  # Last read on the line (`a && a.size` probes the right-hand `a`).
  e = body.exprs.select do |x|
    x.kind.local_ref? && x.name == name && x.range.start >= line_start && x.range.end <= line_end
  end.max_by?(&.range.start) || raise "no read of #{name} on #{marker} line"
  table.to_s(inf.type_of(e.id))
end

describe "Types::Infer control flow" do
  it "is flow-sensitive across reassignments" do
    r = infer(<<-CR)
      def m
        x = 1
        x # a
        x = "s"
        x # b
      end
      CR
    type_at(r, "x", "# a").should eq "Int32"
    type_at(r, "x", "# b").should eq "String"
    type_of_local(r, "x").should eq "Int32 | String"
  end

  it "joins branches, adding Nil for one-sided assignments" do
    r = infer(<<-CR)
      def m(c : Bool)
        if c
          a = 1
          b = 1
        else
          b = "s"
        end
        a # p
        b # p
      end
      CR
    type_at(r, "a", "a # p").should eq "Int32?"
    type_at(r, "b", "b # p").should eq "String | Int32"
  end

  it "drops paths that exit early, also mid-branch" do
    r = infer(<<-CR)
      def m(x : String?, c : Bool)
        if x.nil?
          puts 1
          return
        end
        x # a
        y = nil
        if c
          y = 1
        else
          raise "no"
          y = "dead"
        end
        y # b
      end
      CR
    type_at(r, "x", "x # a").should eq "String"
    type_at(r, "y", "y # b").should eq "Int32"
  end

  it "narrows with &&, ||, !, and falsy edges" do
    r = infer(<<-CR)
      def m(a : String?, b : Int32?)
        if a && b
          a # t1
          b # t1
        end
        if !a || !b
          a # e1
        else
          a # t2
          b # t2
        end
        a && a.size # rhs
        return unless a
        a # t3
      end
      CR
    type_at(r, "a", "a # t1").should eq "String"
    type_at(r, "b", "b # t1").should eq "Int32"
    type_at(r, "a", "a # e1").should eq "String?"
    type_at(r, "a", "a # t2").should eq "String"
    type_at(r, "b", "b # t2").should eq "Int32"
    type_at(r, "a", "a.size # rhs").should eq "String"
    type_at(r, "a", "a # t3").should eq "String"
  end

  it "reaches a fixed point in loops" do
    r = infer(<<-CR)
      def m(c : Bool)
        x = 1
        while c
          x # in
          y = x
          x = "s" if c
          x = nil if c
        end
        x # out
      end
      CR
    type_at(r, "x", "x # in").should eq "Int32 | String | Nil"
    type_at(r, "x", "x # out").should eq "Int32 | String | Nil"
  end

  it "models break and next in loops" do
    r = infer(<<-CR)
      def m(c : Bool)
        x = nil
        while c
          x = 1
          break if c
          x = "s"
          next
          x = :dead
        end
        x # out
      end
      CR
    type_at(r, "x", "x # out").should eq "Int32 | String | Nil"
  end

  it "types loops and block calls from their break values" do
    r = infer(<<-CR)
      def m(c : Bool, xs : Array(Int32))
        a = while c
              break "s" if c
              break 1
            end
        b = while true
              break 1
            end
        d = while c
              break 1, "s"
            end
        e = xs.each { |x| break "s" if c }
        f = xs.map { |x| break "s" if c; x }
      end
      CR
    {"a" => "Int32 | String | Nil", "b" => "Int32", "d" => "Tuple(Int32, String)?",
     "e" => "String?", "f" => "Array(Int32) | String"}.each do |name, ty|
      type_of_local(r, name).should eq ty
    end
  end

  it "flows outer reassignments through call blocks" do
    r = infer(<<-CR)
      def m(xs : Array(String))
        acc = nil
        xs.each do |s|
          acc # in
          acc = s
        end
        acc # out
      end
      CR
    type_at(r, "acc", "acc # in").should eq "String?"
    type_at(r, "acc", "acc # out").should eq "String?"
  end

  it "keeps analysing code after an exit" do
    r = infer("def m(s : String)\n  return\n  t = s.size\n  t # dead\nend")
    type_at(r, "t", "t # dead").should eq "Int32"
  end
end

describe "Types::Infer case and rescue" do
  it "narrows the case subject by when/in clauses" do
    r = infer(<<-CR)
      def m(x : Int32 | String | Nil)
        case x
        when String
          x # s
        when nil
          x # n
        else
          x # e
        end
        case x
        when .nil? then x # dn
        when Int32, String then x # many
        end
        case x
        in Int32 then 1
        in String then x # in
        in Nil then 2
        end
        case x
        when 1 then x # lit
        end
      end
      CR
    type_at(r, "x", "x # s").should eq "String"
    type_at(r, "x", "x # n").should eq "Nil"
    type_at(r, "x", "x # e").should eq "Int32"
    type_at(r, "x", "x # dn").should eq "Nil"
    type_at(r, "x", "x # many").should eq "Int32 | String"
    type_at(r, "x", "x # in").should eq "String"
    type_at(r, "x", "x # lit").should eq "Int32"
  end

  it "joins case results and types case without else as nilable" do
    r = infer(<<-CR)
      def m(x : Int32 | String)
        a = case x
            when Int32 then 1
            when String then "s"
            end
        b = case x
            in Int32 then 1
            in String then "s"
            end
      end
      CR
    type_of_local(r, "a").should eq "Int32 | String | Nil"
    type_of_local(r, "b").should eq "Int32 | String"
  end

  it "types rescue variables and rescue/ensure paths" do
    r = infer(<<-CR)
      def m(c : Bool)
        x = 1
        begin
          x = "s"
          raise "no" if c
          y = 1
        rescue e : IO::Error
          e # io
          x # r
        rescue any
          any # any
        ensure
          x # ens
        end
        v = (1 rescue "s")
      end
      CR
    type_at(r, "e", "e # io").should eq "IO::Error"
    type_at(r, "any", "any # any").should eq "Exception"
    type_at(r, "x", "x # r").should eq "Int32 | String"
    type_at(r, "x", "x # ens").should eq "Int32 | String"
    type_of_local(r, "v").should eq "Int32 | String"
  end
end

describe "Types::Infer accessor defaults" do
  it "types getters declared with only a default value" do
    r = infer(<<-CR, 0)
      class Box
        getter items = [] of String
        class_getter count = 0
        getter! cfg : Int32
      end
      def m(b : Box)
        x = b.items
        n = Box.count
        c = b.cfg
        d = b.cfg?
      end
      CR
    type_of_local(r, "x").should eq "Array(String)"
    type_of_local(r, "n").should eq "Int32"
    type_of_local(r, "c").should eq "Int32"
    type_of_local(r, "d").should eq "Int32?"
  end
end

describe "Types::Infer return summaries" do
  it "infers returns of unannotated defs, with argument types" do
    r = infer(<<-CR, 3)
      class Item
        getter name : String
        def initialize(@name)
        end
        def label
          name + "!"
        end
        def twice(x)
          x
        end
      end
      def m(i : Item)
        a = i.label
        b = i.twice(1)
        c = i.twice("s")
        d = helper(i)
      end
      def helper(i)
        return nil if i.name.size > 3
        i.name.size
      end
      CR
    type_of_local(r, "a").should eq "String"
    type_of_local(r, "b").should eq "Int32"
    type_of_local(r, "c").should eq "String"
    type_of_local(r, "d").should eq "Int32?"
  end

  it "terminates on recursion and keeps non-recursive paths" do
    r = infer(<<-CR, 0)
      def m
        f = fact(3)
        g = ping(1)
      end
      def fact(n)
        return 1 if n == 0
        n * fact(n - 1)
      end
      def ping(n)
        n > 0 ? pong(n) : "done"
      end
      def pong(n)
        ping(n - 1)
      end
      CR
    type_of_local(r, "f").should eq "Int32"
    type_of_local(r, "g").should eq "String"
  end
end

describe "Types::Infer typeof and constants" do
  it "types typeof in collection literals and constant expressions" do
    r = infer(<<-CR, 0)
      XS = [1, 2]
      NAMES = %w(a b)
      def m(s : String)
        a = [] of typeof(s.size)
        h = {} of String => typeof(s)
        t = typeof(s)
        x = XS
        n = NAMES
      end
      CR
    type_of_local(r, "a").should eq "Array(Int32)"
    type_of_local(r, "h").should eq "Hash(String, String)"
    type_of_local(r, "t").should eq "String.class"
    type_of_local(r, "x").should eq "Array(Int32)"
    type_of_local(r, "n").should eq "Array(String)"
  end

  it "types typeof inside type expressions" do
    r = infer(<<-CR, 0)
      def m
        x = [1]
        s = "a"
        a = Array(typeof(x.first)).new
        b = Array(typeof(x.first, s)).new
        h = Hash(String, typeof(x)).new
        p = ::Pointer(typeof(1, 2)).malloc(2)
        n = Array(typeof([s].first)).new
        w = x.as(typeof(x))
        c = [] of Array(typeof(s))
        v : typeof(s) = s
      end
      CR
    type_of_local(r, "a").should eq "Array(Int32)"
    type_of_local(r, "b").should eq "Array(Int32 | String)"
    type_of_local(r, "h").should eq "Hash(String, Array(Int32))"
    type_of_local(r, "p").should eq "Pointer(Int32)"
    type_of_local(r, "n").should eq "Array(String)"
    type_of_local(r, "w").should eq "Array(Int32)"
    type_of_local(r, "c").should eq "Array(Array(String))"
    type_of_local(r, "v").should eq "String"
  end
end

describe "Types::Infer collection contracts" do
  it "types tuple indexing by literal and keeps user overrides" do
    r = infer(<<-CR, 1)
      class Bag
        def sum : String
          ""
        end
      end
      def m(t : {Int32, String}, b : Bag)
        x = t[0]
        y = t[1]
        z = t[-1]
        s = b.sum
      end
      CR
    type_of_local(r, "x").should eq "Int32"
    type_of_local(r, "y").should eq "String"
    type_of_local(r, "z").should eq "String"
    type_of_local(r, "s").should eq "String"
  end
end

describe "Types::Infer over {% if %} branches" do
  linux = Set{"linux", "unix"}

  it "flows through the branch the compiler expands; the others start from the state at the {% if %}" do
    r = infer(<<-CR, flags: linux)
      def f
        x = nil
        {% if flag?(:linux) %}
          x = 1
        {% else %}
          inside = x
          x = "a"
        {% end %}
        after = x
      end
      CR
    type_of_local(r, "after").should eq "Int32"
    type_of_local(r, "inside").should eq "Nil"
    type_of_expr(r, %(x = "a")).should eq "String"
    # The local's type over the def leaves the inactive branch out.
    type_of_local(r, "x").should eq "Int32?"
  end

  it "types a local of an inactive branch inside it only" do
    r = infer(<<-CR, flags: linux)
      def f
        {% if flag?(:win32) %}
          h = 1
          hh = h
        {% end %}
        after = h
      end
      CR
    type_of_local(r, "hh").should eq "Int32"
    # The compiler sees no local `h` here (a call); clear-ls has one
    # binding for every branch, with no type on this path.
    type_of_local(r, "after").should eq "?"
  end

  it "lets no branch flow on with a condition other than flag?" do
    r = infer(<<-CR, flags: linux)
      def f
        x = 1
        {% if @type == Bool %}
          x = "a"
        {% end %}
        after = x
      end
      CR
    type_of_local(r, "after").should eq "Int32"
    type_of_expr(r, %(x = "a")).should eq "String"
  end

  it "has the active branch's value" do
    r = infer(<<-CR, flags: linux)
      def f
        v = {% if flag?(:linux) %} 1 {% else %} "a" {% end %}
        w = {% if @type == Bool %} 1 {% end %}
      end
      CR
    type_of_local(r, "v").should eq "Int32"
    type_of_local(r, "w").should eq "?"
  end

  it "returns from the active branch only" do
    r = infer(<<-CR, flags: linux)
      def f
        {% if flag?(:linux) %}
          return 1
        {% elsif flag?(:darwin) %}
          return "a"
        {% end %}
        {% unless flag?(:win32) %}
          return 2
        {% end %}
        :never
      end
      CR
    r[3].to_s(r[0].return_type).should eq "Int32"
  end

  it "resolves generic type parameters transitively across superclasses and includes" do
    r = infer(<<-CR, line_of_def: -1)
      module Enumerable(T)
        def each(& : T ->) : Nil
        end

        def any?(&) : Bool
          each { |e| return true if yield e }
          false
        end
      end

      module Queryable(T)
        include Enumerable(T)
      end

      class User
      end

      class UserBaseQuery
        include Queryable(User)
      end

      class UserQuery < UserBaseQuery
      end

      module BaseBox(A)
        def take(&block : A ->) : Nil
        end
      end

      class MidBox(B)
        include BaseBox(B)
      end

      class IntBox < MidBox(Int32)
      end

      module ShadowParent(T)
        def get : T
          uninitialized T
        end
      end

      class Outer(T)
        include ShadowParent(Array(T))

        def own : T
          uninitialized T
        end
      end

      def f
        u = UserQuery.new.first
        UserQuery.new.any? { |e| x = e; true }
        IntBox.new.take { |v| y = v }
        g = Outer(Int32).new.get
        o = Outer(Int32).new.own
      end
      CR
    type_of_local(r, "u").should eq "User"
    type_of_local(r, "x").should eq "User"
    type_of_local(r, "y").should eq "Int32"
    type_of_local(r, "g").should eq "Array(Int32)"
    type_of_local(r, "o").should eq "Int32"
  end
end

describe "Types::Infer parameter defaults" do
  it "types and resolves calls inside parameter defaults" do
    r = infer(<<-CR, line_of_def: 1)
      class Client
      end

      module Dian
        def self.steam_client : Client
          Client.new
        end
      end

      def build(s : String, len = s.size, client = Dian.steam_client)
        s
      end
      CR
    inf, body, _, table = r
    type_of_expr(r, "Dian.steam_client").should eq "Client"
    type_of_expr(r, "s.size").should eq "Int32"
    call = body.exprs.find! { |e| e.kind.call? && e.name == "steam_client" }
    res = inf.resolutions[call.id]
    res.kind.should eq Types::ResolutionKind::Unique
    res.candidates.map(&.item.name).should eq ["steam_client"]
    # Default values do not pollute the method's return type.
    table.to_s(inf.return_type).should eq "String"
  end

  it "keeps later defaults and the body reachable when a default raises" do
    r = infer(<<-CR, line_of_def: 1)
      module Dian
        def self.value : Int32
          42
        end
      end

      def f(a = raise("missing"), b = Dian.value)
        x = 1
        x
      end
      CR
    inf, _, _, table = r
    type_of_expr(r, "Dian.value").should eq "Int32"
    type_of_local(r, "x").should eq "Int32"
    table.to_s(inf.return_type).should eq "Int32"
  end

  # Regression coverage for #52.
  it "binds unrestricted literal, constructor, helper-call, and chained defaults in standalone bodies" do
    r = infer(<<-CR, line_of_def: -1)
      struct Options
        property size : Int32 = 1
      end

      def make_options
        Options.new
      end

      def chained_defaults(a = 1, b = a + 1, opts = make_options, opt_nil = nil)
        x = a
        y = b
        z = opts
        s = opts.size
        kept = if opt_nil
                 1
               else
                 "no"
               end
        {x, y, z, s, kept}
      end
      CR
    inf, _, _, table = r
    type_of_local(r, "x").should eq "Int32"
    type_of_local(r, "y").should eq "Int32"
    type_of_local(r, "z").should eq "Options"
    type_of_local(r, "s").should eq "Int32"
    # Standalone `opt_nil = nil` does not kill the truthy branch of `if opt_nil`.
    type_of_local(r, "kept").should eq "Int32 | String"
    table.to_s(inf.return_type).should eq "Tuple(Int32, Int32, Options, Int32, Int32 | String)"
  end

  it "flows omitted non-literal and chained defaults in summaries without falsely narrowing Unknown args" do
    r = infer(<<-CR, line_of_def: -1)
      struct Options
        property size : Int32 = 1
      end

      def make_options
        Options.new
      end

      def chained_defaults(a = 1, b = a + 1, opts = make_options)
        {a, b, opts}
      end

      def nil_default(x = nil)
        x ? 1 : "none"
      end

      def named_only(a, *, b = make_options)
        {a, b}
      end

      def caller_test(unk)
        omitted_all = chained_defaults
        supplied_i64 = chained_defaults(1_i64)
        passed_unk = chained_defaults(unk)
        nil_omitted = nil_default
        nil_unk = nil_default(unk)
        named_res = named_only(1)
        {omitted_all, supplied_i64, passed_unk, nil_omitted, nil_unk, named_res}
      end
      CR
    type_of_local(r, "omitted_all").should eq "Tuple(Int32, Int32, Options)"
    type_of_local(r, "supplied_i64").should eq "Tuple(Int64, Int64, Options)"
    # Passing an Unknown arg for `a` must keep `a` (and `b = a + 1`) Unknown, not Int32.
    type_of_local(r, "passed_unk").should eq "Tuple(?, ?, Options)"
    type_of_local(r, "nil_omitted").should eq "String"
    type_of_local(r, "nil_unk").should eq "Int32 | String"
    type_of_local(r, "named_res").should eq "Tuple(Int32, Options)"
  end
end

describe "Types::Infer op_assign and multi-target ivar/cvar assignments" do
  # Regression coverage for #53.
  it "infers lazy ||= / &&= ivars/cvars (preserving Nil inside initialize) and multi-target assignments" do
    r = infer(<<-CR, line_of_def: -1)
      class Service
        def run : String
          "ok"
        end
      end

      class LazyHolder
        def initialize
          @svc = nil
          @in_init ||= Service.new
        end

        def ensure_svc
          @svc ||= Service.new
          @no_init ||= Service.new
          @@inst ||= Service.new
        end

        def check
          a = @svc
          b = @no_init
          c = @in_init
          d = @@inst
          {a, b, c, d}
        end
      end

      class MultiIvar
        def initialize(host : String, port = 8080)
          @a, @b = 1, "hello"
          @host, @port = host, port
          _, @flag = 0, true
        end

        def read
          {a: @a, b: @b, host: @host, port: @port, flag: @flag}
        end
      end

      def run_all
        lh = LazyHolder.new.check
        mi = MultiIvar.new("localhost").read
        {lh, mi}
      end
      CR
    type_of_local(r, "lh").should eq "Tuple(Service?, Service?, Service?, Service?)"
    type_of_local(r, "mi").should eq "NamedTuple(a: Int32, b: String, host: String, port: Int32, flag: Bool)"
  end
end

describe "Types::Infer unified def-body assigned ivar/cvar inference" do
  # Regression coverage for #54 (and composition with #52, #53, #59).
  it "infers constants, bare generic constructors, fallback expressions, unannotated helpers, lazy/multi assigns, and param expressions" do
    r = infer(<<-CR, line_of_def: -1)
      DEFAULT_PORT = 3000

      struct Config
        property size : Int32 = 1
      end

      module App
        def self.config
          Config.new
        end

        def self.env_or_nil : String?
          nil
        end
      end

      module ModelMethods
        def create(name : String)
          new(name)
        end
      end

      class User
        extend ModelMethods
        def initialize(@name : String)
        end
      end

      class Box(T)
        def initialize(@val : T)
        end
      end

      def make_options
        Config.new
      end

      def make_pair
        {42, "pair"}
      end

      class Server
        def initialize(a = 1, b = a + 1, @opts = make_options)
          @port = DEFAULT_PORT
          @box = Box.new(1)
          @env = App.env_or_nil || "development"
          @cfg = App.config
          @user = User.create("alice")
          @sum = a + b
          @p1, @p2 = make_pair
        end

        def ensure_lazy
          @lazy_cfg ||= App.config
        end

        def inspect_all
          {
            port: @port,
            box:  @box,
            env:  @env,
            cfg:  @cfg,
            opts: @opts,
            user: @user,
            sum:  @sum,
            p1:   @p1,
            p2:   @p2,
            lazy: @lazy_cfg,
          }
        end
      end

      def run_server
        res = Server.new.inspect_all
        res
      end
      CR
    type_of_local(r, "res").should eq "NamedTuple(port: Int32, box: Box(Int32), env: String, cfg: Config, opts: Config, user: User, sum: Int32, p1: Int32, p2: String, lazy: Config?)"
  end

  it "cuts recursive assigned-ivar cycles cleanly and avoids local-variable shadowing false positives" do
    r = infer(<<-CR, line_of_def: -1)
      class Cyclic
        def initialize
          @x = self.foo
        end

        def foo
          @x
        end

        def read
          v = @x
          v
        end
      end

      class Shadowed
        def port : String
          "8080"
        end

        def initialize
          port = 3000
          @port = port
        end

        def read
          p = @port
          p
        end
      end

      def run_edge
        c = Cyclic.new.read
        s = Shadowed.new.read
        {c, s}
      end
      CR
    type_of_local(r, "c").should eq "?"
    type_of_local(r, "s").should eq "?"
  end
end

describe "Types::Infer inherited extend modules" do
  it "resolves extended module methods inherited through superclasses with true owner namespace" do
    r = infer(<<-CR, line_of_def: -1)
      module Orm
        class QuerySet(M)
        end

        module QueryHelpers
          def count_rows : Int32
            0
          end
        end

        module Querying
          module ClassMethods
            include QueryHelpers

            def all : QuerySet(self)
              QuerySet(self).new
            end
          end
        end

        class BaseModel
          extend Querying::ClassMethods
        end
      end

      class PlaySession < Orm::BaseModel
      end

      class Consumer
        def initialize
          @sessions = PlaySession.all
        end

        def run
          qs = PlaySession.all
          cnt = PlaySession.count_rows
          iv = @sessions
        end
      end
      CR
    type_of_local(r, "qs").should eq "Orm::QuerySet(PlaySession)"
    type_of_local(r, "cnt").should eq "Int32"
    type_of_local(r, "iv").should eq "Orm::QuerySet(PlaySession)"
  end

  # Regression coverage for #59.
  it "summarises extended module class methods with metaclass self and separates include/extend cache keys" do
    r = infer(<<-CR, line_of_def: -1)
      module BaseClassMethods
        def make(name : String)
          new(name)
        end
      end

      module ClassMethods
        include BaseClassMethods

        def create(name : String)
          obj = new(name)
          obj
        end

        def create_via_super(name : String)
          make(name)
        end

        def default_name : String
          "default"
        end

        def fetch_name
          default_name
        end
      end

      module Dual
        def identity
          self
        end

        def build
          new("dual")
        end
      end

      module ClassFinder(T)
        def first : T
          raise "unimplemented"
        end
      end

      class User
        include Dual
        extend Dual
        extend ClassMethods
        extend ClassFinder(User)

        getter name : String

        def initialize(@name : String)
        end

        def self.direct_create(name : String)
          obj = new(name)
          obj
        end
      end

      class Admin < User
        def self.make(name : String)
          super
        end
      end

      def run
        a = User.create("alice")
        b = User.direct_create("bob")
        c = User.fetch_name
        d = User.create_via_super("carol")
        e = Admin.make("dan")
        inst_id = User.new("u").identity
        cls_id = User.identity
        cls_built = User.build
        found = User.first
        {a, b, c, d, e, inst_id, cls_id, cls_built, found}
      end
      CR
    type_of_local(r, "a").should eq "User"
    type_of_local(r, "b").should eq "User"
    type_of_local(r, "c").should eq "String"
    type_of_local(r, "d").should eq "User"
    type_of_local(r, "e").should eq "Admin"
    type_of_local(r, "inst_id").should eq "User"
    type_of_local(r, "cls_id").should eq "User.class"
    type_of_local(r, "cls_built").should eq "User"
    type_of_local(r, "found").should eq "User"
  end
end

describe "Types::Infer heredocs" do
  # Regression coverage for #44.
  it "infers collections, calls, control flow, and def returns containing heredocs" do
    r = infer(<<-'SRC', line_of_def: -1)
      def greet(x : Int32)
        <<-TEXT
          hello #{x.abs}
          TEXT
      end

      def pick(a : String, b : Int32) : Int32
        b
      end

      def m(x : Int32, cond : Bool)
        single_hash = {
          "a" => <<-A,
            one
            A
        }
        multi_hash = {
          "a" => <<-A,
            one
            A
          "b" => <<-B,
            two
            B
        }
        key_hash = {
          <<-K =>
            key
            K
            1
        }
        arr = [
          <<-A,
            one
            A
        ]
        tup = {
          <<-A,
            one
            A
        }
        nt = {
          a: <<-A,
            one
            A
        }
        ret = greet(x)
        called = pick(
          <<-A,
            one
            A
          42
        )
        indexed = single_hash[
          <<-K
            a
            K
        ]
        both = <<-A &&
          one
          A
          42
        branch = if cond
                   <<-A
                     yes
                     A
                 else
                   <<-B
                     no
                     B
                 end
      end
      SRC
    type_of_local(r, "single_hash").should eq "Hash(String, String)"
    type_of_local(r, "multi_hash").should eq "Hash(String, String)"
    type_of_local(r, "key_hash").should eq "Hash(String, Int32)"
    type_of_local(r, "arr").should eq "Array(String)"
    type_of_local(r, "tup").should eq "Tuple(String)"
    type_of_local(r, "nt").should eq "NamedTuple(a: String)"
    type_of_local(r, "ret").should eq "String"
    type_of_local(r, "called").should eq "Int32"
    type_of_local(r, "indexed").should eq "String"
    type_of_local(r, "both").should eq "Int32"
    type_of_local(r, "branch").should eq "String"
  end

  it "infers chained heredocs in call args, multi-heredoc calls, nested heredoc text, and block receivers" do
    r = infer(<<-'SRC', line_of_def: -1)
      class String
        def gsub(pat : Regex, rep : String) : String
          self
        end

        def strip : String
          self
        end
      end

      def send_query(sql : String, *, timeout : Int32)
        {sql, timeout}
      end

      def diff_texts(a, b)
        {a, b}
      end

      def m(user_id : Int32)
        nested_raw = <<-'OUTER'
          y = <<-INNER
            hello
            INNER
          OUTER
        nested_interp = <<-OUTER
          y = <<-INNER
            hello #{user_id}
            INNER
          OUTER
        queried = send_query(<<-SQL.gsub(/\s+/, " ").strip, timeout: 30)
          SELECT id, name
          FROM users
          WHERE id = #{user_id}
        SQL
        diffed = diff_texts(<<-LEFT, <<-RIGHT)
          First block
        LEFT
          Second block
        RIGHT
        chained_diff = diff_texts(<<-LEFT.strip, <<-RIGHT.upcase)
          first #{user_id}
        LEFT
          second #{user_id.abs}
        RIGHT
        brace_sizes = <<-TEXT.split("\n").map { |l| l.size }
          alpha
          beta
        TEXT
        do_sizes = <<-TEXT.split("\n").map do |l|
          alpha #{user_id}
          beta
        TEXT
          l.size
        end
      end
      SRC
    type_of_local(r, "nested_raw").should eq "String"
    type_of_local(r, "nested_interp").should eq "String"
    type_of_local(r, "queried").should eq "Tuple(String, Int32)"
    type_of_local(r, "diffed").should eq "Tuple(String, String)"
    type_of_local(r, "chained_diff").should eq "Tuple(String, String)"
    type_of_local(r, "brace_sizes").should eq "Array(Int32)"
    type_of_local(r, "do_sizes").should eq "Array(Int32)"
  end

  it "types nested generic .new/class-method ivars and compound literal expressions" do
    # Issue #51: nested generic `.new` / class-method calls and compound
    # string/char/regex/symbol expressions in constants and ivars.
    r = infer(<<-'SRC', line_of_def: -1)
      class Object
        def ==(other) : Bool
          true
        end
      end

      class Inner(T)
        def self.create : self
          new
        end

        def self.wrap : Inner(T)
          new
        end

        def label : String
          "inner"
        end
      end

      EQ_STR = "a" == "b"
      EQ_CHR = 'a' == 'b'
      EQ_RE = /a/ == /b/
      EQ_SYM = :"a" == :"b"
      EQ_PCT = %q(a) == %q(b)
      ARR_SIZE = ([] of Int32).size
      ARR_EQ = [] of Int32 == [] of Int32
      CHAINED_NEW = Inner(Array(Int32)).new.label
      NESTED_CONST = Hash(String, Inner(Int32)).new
      INTERP_STR = "a #{"b"} c"
      ESC_CHAR = '\''
      SLASH_RE = /[a/b]/i

      class Holder
        def initialize
          @eq_str = "a" == "b"
          @eq_chr = 'a' == 'b'
          @nested = Hash(String, Inner(Int32)).new
          @deep = Hash(String, Array(Tuple(Int32, String))).new
          @created = Inner(Array(Int32)).create
          @wrapped = Inner(Array(Int32)).wrap
          @empty_hash = {} of String => Array(Int32)
        end

        def check
          a = @eq_str
          b = @eq_chr
          c = @nested
          d = @deep
          e = @created
          f = @wrapped
          g = @empty_hash
          h = EQ_STR
          i = EQ_CHR
          j = EQ_RE
          k = EQ_SYM
          l = EQ_PCT
          m = ARR_SIZE
          n = ARR_EQ
          o = CHAINED_NEW
          p = NESTED_CONST
          q = INTERP_STR
          s = ESC_CHAR
          u = SLASH_RE
        end
      end
      SRC
    {
      "a" => "Bool",
      "b" => "Bool",
      "c" => "Hash(String, Inner(Int32))",
      "d" => "Hash(String, Array(Tuple(Int32, String)))",
      "e" => "Inner(Array(Int32))",
      "f" => "Inner(Array(Int32))",
      "g" => "Hash(String, Array(Int32))",
      "h" => "Bool",
      "i" => "Bool",
      "j" => "Bool",
      "k" => "Bool",
      "l" => "Bool",
      "m" => "Int32",
      "n" => "Bool",
      "o" => "String",
      "p" => "Hash(String, Inner(Int32))",
      "q" => "String",
      "s" => "Char",
      "u" => "Regex",
    }.each do |name, ty|
      type_of_local(r, name).should eq(ty), "expected #{name} : #{ty}"
    end
  end

  # #57: >4 KB constant with escaped quotes, brackets in strings, char
  # literals, and comments in the first 1 KB must still infer its element type.
  it "infers large (>4 KB) constants containing escaped quotes and brackets in strings" do
    entries = [%q|"a\"b, [not_bracket]"|, %q|"c\"(d"|, %q|"e{f"|] + (0...400).map { |i| %("item_#{i.to_s.rjust(4, '0')}") }
    src = <<-CR
      BIG_STRINGS = [
        # [comment_bracket
        #{entries.join(",\n  ")}
      ]

      BIG_HASH = {
        "k\\"1[x]" => 1,
        # {comment}
        #{(0...250).map { |i| %("key_#{i.to_s.rjust(4, '0')}" => #{i}) }.join(",\n  ")}
      }

      def check
        a = BIG_STRINGS
        b = BIG_HASH
        {a, b}
      end
      CR
    r = infer(src, 0)
    type_of_local(r, "a").should eq "Array(String)"
    type_of_local(r, "b").should eq "Hash(String, Int32)"
  end

  it "ignores return inside comments or strings when checking opaque macros" do
    r = infer(<<-CR, 1)
      def helper
        {% for i in [1] %}
          # does not return early
          _ = "return"
        {% end %}
        42
      end

      def check
        x = helper
      end
      CR
    type_of_local(r, "x").should eq "Int32"
  end

  it "preserves block splats with whitespace, annotated def splats, and cooked symbol/string keys" do
    r = infer(<<-CR, 1)
      def two(&)
        yield 1, "hi"
      end

      def check
        two do |* args|
          a = args
        end
        nt = {"a\\"b": 1, x: "ok"}
        b = nt[:"a\\"b"]
        c = nt[%(x)]
        {b, c}
      end
      CR
    type_of_local(r, "a").should eq "Tuple(Int32, String)"
    type_of_local(r, "b").should eq "Int32"
    type_of_local(r, "c").should eq "String"

    r2 = infer(<<-CR, 0)
      annotation Ann; end

      def variadic(@[Ann] *args, @[Ann] **opts)
        a = args
        b = opts
      end
      CR
    type_of_local(r2, "a").should eq "Tuple"
    type_of_local(r2, "b").should eq "NamedTuple"
  end

  it "recognises constructor-like class methods via per-instance source_loader without global state" do
    # #56: two independent workspaces must not pollute each other's class_method_news? lookup.
    src_a = <<-CR
      class Widget
        def self.build
          new
        end
      end

      class Holder
        def initialize
          @w = Widget.build
        end

        def read
          x = @w
          x
        end
      end
      CR
    src_b = <<-CR
      class Widget
        def self.build
          42
        end
      end

      class Holder
        def initialize
          @w = Widget.build
        end

        def read
          x = @w
          x
        end
      end
      CR

    build_typing = ->(src : String, uri : String) do
      vfs = ClearLS::VFS.new
      pre = vfs.open("file:///prelude.cr", PRELUDE, 1_i64)
      state = vfs.open(uri, src, 1_i64)
      def_map = ClearLS::Semantics::DefMap.new
      def_map.add_file(pre.id, ClearLS::Items::Lower.lower(pre.tree))
      def_map.add_file(state.id, ClearLS::Items::Lower.lower(state.tree))
      {state, ClearLS::IDE::Typing.new(def_map, vfs)}
    end

    state_a, typing_a = build_typing.call(src_a, "file:///ws_a/main.cr")
    state_b, typing_b = build_typing.call(src_b, "file:///ws_b/main.cr")

    holder_a = typing_a.def_map.lookup_path("Holder").not_nil!
    holder_b = typing_b.def_map.lookup_path("Holder").not_nil!
    ctx_a = ClearLS::Types::DefContext.new(holder_a, typing_a.self_type(holder_a), [] of String)
    ctx_b = ClearLS::Types::DefContext.new(holder_b, typing_b.self_type(holder_b), [] of String)

    # Query A *after* constructing B: previously B overwrote Infer.news_check globally.
    typing_a.table.to_s(typing_a.ivar_type(holder_a, "@w", false, ctx_a)).should eq "Widget"
    typing_b.table.to_s(typing_b.ivar_type(holder_b, "@w", false, ctx_b)).should eq "Int32"
    _ = state_a
    _ = state_b
  end

  it "separates cached InferResult from transient Infer solver and types constants without body inference" do
    # #56: IDE::Typing#@results stores immutable Types::InferResult (no compact!).
    src = <<-CR
      BIG = [1, 2, 3]

      class Base; end
      class Sub < Base; end

      def narrowed : Base
        Sub.new
      end

      def caller_def
        p = -> { 1 }
        x = p.call
        y = narrowed
        {x, y}
      end
      CR
    vfs = ClearLS::VFS.new
    pre = vfs.open("file:///prelude.cr", PRELUDE, 1_i64)
    state = vfs.open("file:///main.cr", src, 1_i64)
    def_map = ClearLS::Semantics::DefMap.new
    def_map.add_file(pre.id, ClearLS::Items::Lower.lower(pre.tree))
    def_map.add_file(state.id, ClearLS::Items::Lower.lower(state.tree))
    typing = ClearLS::IDE::Typing.new(def_map, vfs)

    # Constant typing works directly without inferring any body.
    const_site = def_map[ClearLS::Semantics::DefMap::PROGRAM].members["BIG"].first
    typing.table.to_s(typing.constant_type(const_site, ClearLS::Semantics::DefMap::PROGRAM)).should eq "Array(Int32)"

    # Cached body returns InferResult with queryable types, resolutions, builtins, and narrowed_return.
    bodies = ClearLS::IDE::Bodies.new(state)
    narrow_offset = src.index!("Sub.new").to_u32
    _, narrow_res = typing.infer_at(state, bodies, narrow_offset).not_nil!
    narrow_res.should be_a(ClearLS::Types::InferResult)
    narrow_site = def_map[ClearLS::Semantics::DefMap::PROGRAM].members["narrowed"].first
    narrowed_t = narrow_res.narrowed_return(narrow_site, ClearLS::Semantics::DefMap::PROGRAM).not_nil!
    typing.table.to_s(narrowed_t).should eq "Sub"

    caller_offset = src.index!("p.call").to_u32
    body, res = typing.infer_at(state, bodies, caller_offset).not_nil!
    res.should be_a(ClearLS::Types::InferResult)
    x_binding = body.bindings.find(&.name.== "x").not_nil!
    typing.table.to_s(res.binding_type(x_binding.id)).should eq "Int32"
    proc_call = body.exprs.find { |e| e.kind.call? && e.name == "call" }.not_nil!
    res.builtin_typed?(proc_call.id).should be_true
    narrow_call = body.exprs.find { |e| e.kind.call? && e.name == "narrowed" }.not_nil!
    res.resolutions[narrow_call.id]?.should_not be_nil
  end

  # #70: `forall` type vars must shadow inherited owner bindings and unify through
  # generic ancestors on instance methods (and in CallResolver#restriction).
  it "clears inherited owner bindings for forall vars and unifies through generic ancestors" do
    r = infer(<<-CR, 5)
      module AuthHelpers(T)
        def current_user : T?
          nil
        end
      end

      module Queryable(T)
        def results : Array(T)
          [] of T
        end
      end

      class User; end
      class UserFollow
        def followed_user : User
          User.new
        end
      end

      class UserFollowQuery
        include Queryable(UserFollow)
      end

      module PaginatorHelpers
        def paginate(query : Queryable(T)) : Tuple(Int32, Queryable(T)) forall T
          {1, query}
        end

        def unwrap_class(cls : Queryable(T).class) : T forall T
          raise "unimplemented"
        end
      end

      class ShowAction
        include AuthHelpers(User)
        include PaginatorHelpers

        def run(unknown_arg)
          query = UserFollowQuery.new
          page, follows = paginate(query)
          users = follows.results.map(&.followed_user)
          from_cls = unwrap_class(UserFollowQuery)
          # When argument is unknown, `forall T` must stay unknown rather than leaking `User`.
          _, leaked = paginate(unknown_arg)
        end
      end
      CR
    type_of_local(r, "follows").should eq "Queryable(UserFollow)"
    type_of_local(r, "users").should eq "Array(User)"
    type_of_local(r, "from_cls").should eq "UserFollow"
    type_of_local(r, "leaked").should eq "?"
  end

  # #80: hash-like and array-like literals on type aliases and explicit generic types
  # must preserve generic arguments, and bare 2-param hash-like literals infer K, V.
  it "preserves alias and generic type arguments on hash-like and array-like literals" do
    r = infer(<<-CR, 2)
      alias StringMap = Hash(String, Int32)
      alias IntSet = Set(Int32)

      class Set(T)
        def first : T
          raise ""
        end
      end

      class CustomMap(K, V)
        def [](key : K) : V
          raise ""
        end
      end

      def run
        map = StringMap{"a" => 1}
        empty_map = StringMap{}
        entry = map["a"]
        s = IntSet{1, 2}
        empty_s = IntSet{}
        explicit = Hash(String, Int32){"b" => 2}
        custom = CustomMap{"k" => 3}
        custom_val = custom["k"]
      end
      CR
    type_of_local(r, "map").should eq "Hash(String, Int32)"
    type_of_local(r, "empty_map").should eq "Hash(String, Int32)"
    type_of_local(r, "entry").should eq "Int32"
    type_of_local(r, "s").should eq "Set(Int32)"
    type_of_local(r, "empty_s").should eq "Set(Int32)"
    type_of_local(r, "explicit").should eq "Hash(String, Int32)"
    type_of_local(r, "custom").should eq "CustomMap(String, Int32)"
    type_of_local(r, "custom_val").should eq "Int32"
  end

  # #75: `Union(*T)` parsing + `Tuple` element-union binding fixes `Tuple#to_a`,
  # `Tuple#each`, and splat-to-Array forwarding (`*fields -> order(fields.to_a)`).
  it "types Tuple#to_a, Enumerable methods on tuples, and splat-to-Array forwarding" do
    r = infer(<<-CR, 8)
      struct Union(*T)
      end

      module Enumerable(T)
        def to_a : Array(T)
          [] of T
        end

        def select(& : T ->) : Array(T)
          [] of T
        end
      end

      struct Tuple(*T)
        include Enumerable(Union(*T))

        def to_a : Array(Union(*T))
          raise ""
        end

        def each(& : Union(*T) ->) : Nil
        end
      end

      class QuerySet(M)
        include Enumerable(M)

        def each(&)
          yield M.new
        end

        def order(*fields : String | Symbol)
          order(fields.to_a)
        end

        def order(fields : Array(String | Symbol))
          self
        end
      end

      class Player
        def name : String
          "p"
        end
      end

      def run
        qs = QuerySet(Player).new.order(:id)
        players = qs.to_a.select do |player|
          player.name == "p"
        end
        first_player = players.first
        mixed = {1, "a"}.to_a
        {1, "a"}.each do |el|
          elem = el
        end
      end
      CR
    type_of_local(r, "qs").should eq "QuerySet(Player)"
    type_of_local(r, "players").should eq "Array(Player)"
    type_of_local(r, "first_player").should eq "Player"
    type_of_local(r, "mixed").should eq "Array(String | Int32)"
    type_of_local(r, "elem").should eq "String | Int32"
  end
end

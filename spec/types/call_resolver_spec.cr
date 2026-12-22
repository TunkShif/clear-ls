require "../spec_helper"
require "../support/prelude"

include ClearLS

# Resolves every call `io.gets(...)` / `o.m(...)` in def `m` and reports
# the viable overloads as signatures.
private def resolutions(src : String, method = "gets") : Array({String, Types::ResolutionKind, Array(String)})
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new
  map.add_file(FileId.new(0), Items::Lower.lower(parser.parse(PRELUDE)))
  tree = parser.parse(src)
  map.add_file(FileId.new(1), Items::Lower.lower(tree))
  table = Types::TypeTable.new(map)
  node = nil
  tree.root.walk { |n| node = n if n.kind.method_def? && n.field_text(Syntax::Field::Name) == "m"; true }
  body = HIR::LowerBody.lower(node.not_nil!)
  ctx = Types::DefContext.new(Semantics::DefMap::PROGRAM, table.unknown, [] of String)
  inf = Types::Infer.new(body, ctx, table).with_source(src).run
  body.exprs.select { |e| e.kind.call? && e.name == method }.map do |call|
    res = inf.resolve_call(call)
    text = src.byte_slice(call.range.start, call.range.size)
    {text, res.kind, res.candidates.map { |c| c.signature.to_s }}
  end
end

GETS_CHOMP    = "(chomp : Bool = true) : String?"
GETS_LIMIT    = "(limit : Int, chomp : Bool = false) : String?"
GETS_CHAR     = "(delimiter : Char, chomp : Bool = false) : String?"
GETS_CHAR_LIM = "(delimiter : Char, limit : Int, chomp = false) : String?"
GETS_STR      = "(delimiter : String, chomp = false) : String?"
GETS_ONE_ARG  = [GETS_CHOMP, GETS_LIMIT, GETS_CHAR, GETS_STR]

describe Types::CallResolver do
  it "narrows the IO#gets family by literal argument types" do
    r = resolutions(<<-CR)
      def m(io : IO, value, n : Int32, s : String | Char)
        io.gets
        io.gets(false)
        io.gets(10)
        io.gets('x')
        io.gets("END")
        io.gets('x', 100)
        io.gets(100, true)
        io.gets('x', true)
        io.gets("END", true)
        io.gets('x', 100, true)
        io.gets(value)
        io.gets(n)
        io.gets(s)
        io.gets(chomp: false)
        io.gets(limit: 3)
        io.gets(value, value)
      end
      CR
    got = r.to_h { |(t, _, c)| {t, c} }
    got["io.gets"].should eq [GETS_CHOMP]
    got["io.gets(false)"].should eq [GETS_CHOMP]
    got["io.gets(10)"].should eq [GETS_LIMIT]
    got["io.gets('x')"].should eq [GETS_CHAR]
    got[%(io.gets("END"))].should eq [GETS_STR]
    got["io.gets('x', 100)"].should eq [GETS_CHAR_LIM]
    got["io.gets(100, true)"].should eq [GETS_LIMIT]
    got["io.gets('x', true)"].should eq [GETS_CHAR] # `true` cannot be a limit
    got[%(io.gets("END", true))].should eq [GETS_STR]
    got["io.gets('x', 100, true)"].should eq [GETS_CHAR_LIM]
    got["io.gets(value)"].should eq GETS_ONE_ARG
    got["io.gets(n)"].should eq [GETS_LIMIT]
    got["io.gets(s)"].should eq [GETS_CHAR, GETS_STR]
    got["io.gets(chomp: false)"].should eq [GETS_CHOMP]
    got["io.gets(limit: 3)"].should eq [GETS_LIMIT]
    got["io.gets(value, value)"].should eq [GETS_LIMIT, GETS_CHAR, GETS_CHAR_LIM, GETS_STR]
    kinds = r.to_h { |(t, k, _)| {t, k} }
    kinds["io.gets(10)"].should eq Types::ResolutionKind::Unique
    kinds["io.gets(value)"].should eq Types::ResolutionKind::Ambiguous
    kinds["io.gets(s)"].should eq Types::ResolutionKind::MultipleRuntimeTargets
  end

  it "binds defaults, named, external names, splats, double splats, and blocks" do
    r = resolutions(<<-CR, "f")
      class O
        def f(a : Int32, b = 1, *rest, key k : String = "", **opts)
        end
        def f(&)
        end
      end
      def m(o : O, xs : Array(Int32), h)
        o.f(1)
        o.f(1, 2, 3, 4)
        o.f(1, key: "x", other: 1)
        o.f(*xs)
        o.f(**h)
        o.f { }
        o.f
        o.f("s")
      end
      CR
    got = r.to_h { |(t, k, c)| {t, {k, c.size}} }
    got["o.f(1)"].should eq({Types::ResolutionKind::Unique, 1})
    got["o.f(1, 2, 3, 4)"].should eq({Types::ResolutionKind::Unique, 1})
    got[%(o.f(1, key: "x", other: 1))].should eq({Types::ResolutionKind::Unique, 1})
    got["o.f(*xs)"][1].should eq 1
    got["o.f(**h)"][1].should eq 1
    got["o.f { }"].should eq({Types::ResolutionKind::Unique, 1})
    got["o.f"].should eq({Types::ResolutionKind::NameOnly, 0})
    got[%(o.f("s"))].should eq({Types::ResolutionKind::NameOnly, 0})
  end

  it "prefers overrides and more specific restrictions" do
    r = resolutions(<<-CR, "g")
      class Base
        def g(x) : Int32
        end
      end
      class Sub < Base
        def g(x) : String
        end
        def g(x : Int32) : Char
        end
      end
      def m(s : Sub, v)
        s.g(1)
        s.g("a")
        s.g(v)
      end
      CR
    got = r.to_h { |(t, _, c)| {t, c} }
    got["s.g(1)"].should eq ["(x : Int32) : Char"]
    got[%(s.g("a"))].should eq ["(x) : String"]
    got["s.g(v)"].should eq ["(x) : String", "(x : Int32) : Char"]
  end

  it "autocasts number literals and values only where the compiler does" do
    r = resolutions(<<-CR, "f")
      class O
        def f(x : Int64) : Int64
        end
        def f(x) : String
        end
      end
      class P
        def f(x : Int32) : Int32
        end
        def f(x : Float64) : Float64
        end
      end
      class Q
        def f(x : Int64) : Int64
        end
      end
      class F
        def f(x : Float32) : Float32
        end
      end
      def m(o : O, p : P, q : Q, fl : F, i : Int32, i16 : Int16, u : UInt64, f64 : Float64)
        o.f(1)
        p.f(1)
        p.f(1.5)
        q.f(1)
        q.f(1.5)
        q.f(i)
        q.f(u)
        fl.f(1)
        fl.f(i16)
        fl.f(i)
        fl.f(f64)
      end
      CR
    got = r.to_h { |(t, _, c)| {t, c} }
    got["o.f(1)"].should eq ["(x) : String"] # exact beats a cast
    got["p.f(1)"].should eq ["(x : Int32) : Int32"]
    got["p.f(1.5)"].should eq ["(x : Float64) : Float64"] # floats never cast to ints
    got["q.f(1)"].should eq ["(x : Int64) : Int64"]
    got["q.f(1.5)"].should be_empty
    got["q.f(i)"].should eq ["(x : Int64) : Int64"] # wider integer
    got["q.f(u)"].should be_empty                   # UInt64 does not fit Int64
    got["fl.f(1)"].should eq ["(x : Float32) : Float32"]
    got["fl.f(i16)"].should eq ["(x : Float32) : Float32"]
    got["fl.f(i)"].should be_empty # Int32 loses precision in Float32
    got["fl.f(f64)"].should be_empty
  end

  # `delegate`'s two overloads share a header; only the forwarding one has
  # a `yield` in the body the compiler exported. A call without a block
  # cannot reach that overload (the compiler rejects it), so binding must
  # not depend on the order the export lists them in.
  it "binds a block to a compiler fact only when it yields" do
    map = Semantics::DefMap.new
    map.add_file(FileId.new(0), Items::Lower.lower(Syntax::Parser.new.parse(PRELUDE)))
    table = Types::TypeTable.new(map)
    resolver = Types::CallResolver.new(table)
    owner = map.lookup_path("Object").not_nil!
    range = TextRange.new(0_u32, 1_u32)
    params = [
      Items::Param.new(Items::ParamKind::Splat, "args", nil, nil, nil, range),
      Items::Param.new(Items::ParamKind::DoubleSplat, "options", nil, nil, nil, range),
    ]
    sig = Items::Signature.new(params, nil, [] of String, nil, false, false, nil)
    fact = ->(body : String) do
      Items::Item.new(Items::ItemKind::Def, "size", range, range,
        origin: Items::Origin::Compiler, signature: sig, fact_body: body)
    end
    plain = fact.call("@items.size(*args, **options)")
    comment_yield = fact.call("# does not yield\n@items.size(*args, **options)")
    string_yield = fact.call(%("yield"\n@items.size(*args, **options)))
    forwarded = fact.call("@items.size(*args, **options) do |*yield_args|\n  yield *yield_args\nend")
    no_block = Types::CallSite.new([] of Types::CallArg, [] of {String, Types::CallArg}, false, false)
    with_block = Types::CallSite.new([] of Types::CallArg, [] of {String, Types::CallArg}, false, true)
    bind = ->(item : Items::Item, site : Types::CallSite) do
      match = Types::MethodMatch.new(Semantics::Site.new(FileId.new(0), item), owner, {} of String => Types::TyId)
      resolver.bind(match, table.unknown, site)
    end
    bind.call(plain, no_block).should_not be_nil
    bind.call(plain, with_block).should be_nil
    bind.call(comment_yield, no_block).should_not be_nil
    bind.call(comment_yield, with_block).should be_nil
    bind.call(string_yield, no_block).should_not be_nil
    bind.call(string_yield, with_block).should be_nil
    bind.call(forwarded, no_block).should be_nil
    bind.call(forwarded, with_block).should_not be_nil
  end

  it "treats &block as optional on macros while requiring it on defs" do
    r = resolutions(<<-CR, "m6")
      module Q
        macro m6(*deps, &block)
          {{deps.size}}
        end
      end
      def m
        Q.m6(1, 2)
        Q.m6(1, 2) { }
        Q.m6
      end
      CR
    got = r.to_h { |(t, k, c)| {t, {k, c.size}} }
    got["Q.m6(1, 2)"].should eq({Types::ResolutionKind::Unique, 1})
    got["Q.m6(1, 2) { }"].should eq({Types::ResolutionKind::Unique, 1})
    got["Q.m6"].should eq({Types::ResolutionKind::Unique, 1})

    r_plain = resolutions(<<-CR, "m_plain")
      module Q
        macro m_plain(x)
          {{x}}
        end
      end
      def m
        Q.m_plain(1)
        Q.m_plain(1) { }
      end
      CR
    got_plain = r_plain.to_h { |(t, k, c)| {t, {k, c.size}} }
    got_plain["Q.m_plain(1)"].should eq({Types::ResolutionKind::Unique, 1})
    got_plain["Q.m_plain(1) { }"].should eq({Types::ResolutionKind::Unique, 1})

    r_def = resolutions(<<-CR, "f")
      class R
        def f(*deps, &block)
        end
      end
      def m(r : R)
        r.f(1, 2)
        r.f(1, 2) { }
      end
      CR
    got_def = r_def.to_h { |(t, k, c)| {t, {k, c.size}} }
    got_def["r.f(1, 2)"].should eq({Types::ResolutionKind::NameOnly, 0})
    got_def["r.f(1, 2) { }"].should eq({Types::ResolutionKind::Unique, 1})
  end
end

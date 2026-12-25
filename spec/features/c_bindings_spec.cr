require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

private LIB_C_APP = {
  "src/app.cr" => <<-CR,
    require "c/string"

    lib LibX
      fun count(x : Int32) : LibC::UInt32T
    end

    def run
      n = LibX.count(1)
      len = LibC.strlen("a")
      n
    end
    CR
}

private def def_paths(c : FeatureClient, needle : String, shift = 0) : Array({String, Int32})
  # The last four path segments: `lib_c/<target>/c/x.cr` stays telling.
  c.locations("textDocument/definition", "src/app.cr", needle, shift).map { |l| {l.path.split('/').last(4).join('/'), l.line} }
end

private FFI = {
  "src/app.cr" => <<-CR,
    lib LibM
      # Cosine.
      fun cos(x : Float64) : Float64
      fun printf(fmt : UInt8*, ...) : Int32
      fun my_open = "open"(path : UInt8*, flags : Int32) : Int32
      $errno : Int32

      struct Point
        x : Int32
        y : Int32
      end
    end

    lib LibM
      fun sin(x : Float64) : Float64
    end

    def run
      a = LibM.cos(1.0)
      LibM.printf("%d", 1, 2)
      LibM.my_open("p", 0)
      e = LibM.errno
      pt = LibM::Point.new
      pt.x
      pt.y = 3
      LibM.sin(a)
    end
    CR
}

private def ffi_lines(c : FeatureClient, method : String, needle : String, shift = 0) : Array(Int32)
  c.locations(method, "src/app.cr", needle, shift, include_declaration: true).map(&.line).sort
end

private def ffi_complete(text_line : String) : Array({String, Int64, String?})
  src = FFI["src/app.cr"].sub("  LibM.sin(a)\n", "  LibM.sin(a)\n#{text_line}\n")
  with_client({"src/app.cr" => src}, C_STD) do |c|
    pos = {line: src.lines.index!(text_line), character: text_line.size}
    c.completion_items("src/app.cr", pos).map { |i| {i["label"].as_s, i["kind"].as_i64, i["detail"]?.try(&.as_s)} }
  end
end

describe "lib_c target path" do
  it "resolves `c/...` requires and LibC target types" do
    with_client(LIB_C_APP, C_STD) do |c|
      c.open("src/app.cr")
      def_paths(c, "c/string", 1).should eq [{"lib_c/x86_64-linux-gnu/c/string.cr", 1}]
      c.hover("src/app.cr", "UInt32T").not_nil!.should start_with("```crystal\nalias LibC::UInt32T = UInt\n```")
      def_paths(c, "UInt32T").should eq [{"lib_c/x86_64-linux-gnu/c/stdint.cr", 2}]
    end
  end

  it "types C calls whose return types are target types" do
    with_client(LIB_C_APP, C_STD) do |c|
      c.open("src/app.cr")
      # Written as the alias in the fun's declaration; the target type below.
      c.hover("src/app.cr", "n = ").not_nil!.should eq "```crystal\nn : LibC::UInt32T\n```\n\nlocal variable\n\n= `UInt32`"
      c.hover("src/app.cr", "len = ").not_nil!.should contain("= `UInt32`")
    end
  end
end

describe "C calls navigate like methods" do
  it "hovers funs, globals and fields at their uses" do
    with_client(FFI, C_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "cos(1.0)").not_nil!.should eq "```crystal\nfun LibM.cos(x : Float64) : Float64\n```\n\n→ `Float64`\n\nCosine."
      c.hover("src/app.cr", "printf(\"").not_nil!.should start_with("```crystal\nfun LibM.printf(fmt : UInt8*, ...) : Int32\n```")
      c.hover("src/app.cr", "my_open(\"").not_nil!.should contain("C name: `open`")
      c.hover("src/app.cr", "errno\n").not_nil!.should eq "```crystal\nLibM.errno : Int32\n```\n\nC global variable `$errno`"
      c.hover("src/app.cr", "x\n  pt.y").not_nil!.should eq "```crystal\nLibM::Point#x : Int32\n```\n\nstruct field"
    end
  end

  it "goes to the declaration, including another `lib` reopening" do
    with_client(FFI, C_STD) do |c|
      c.open("src/app.cr")
      ffi_lines(c, "textDocument/definition", "cos(1.0)").should eq [3]
      ffi_lines(c, "textDocument/definition", "errno\n").should eq [6]
      ffi_lines(c, "textDocument/definition", "y = 3").should eq [10]
      ffi_lines(c, "textDocument/definition", "sin(a)").should eq [15]
    end
  end

  it "finds references from a use or the declaration, setters included" do
    with_client(FFI, C_STD) do |c|
      c.open("src/app.cr")
      ffi_lines(c, "textDocument/references", "cos(x").should eq [3, 19]
      ffi_lines(c, "textDocument/references", "cos(1.0)").should eq [3, 19]
      ffi_lines(c, "textDocument/references", "y : Int32").should eq [10, 25]
      ffi_lines(c, "textDocument/references", "errno : Int32").should eq [6, 22]
    end
  end

  it "renames a fun at every use" do
    with_client(FFI, C_STD) do |c|
      u = c.open("src/app.cr")
      r = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "cos(1.0)"), newName: "cosine"})
      r["changes"][u].as_a.map { |e| e["range"]["start"]["line"].as_i + 1 }.sort.should eq [3, 19]
    end
  end

  it "gives signature help, `...` for variadic funs" do
    with_client({"src/app.cr" => FFI["src/app.cr"].sub("  LibM.sin(a)\n", "  LibM.sin(a)\n  LibM.printf(\"x\", \n")}, C_STD) do |c|
      u = c.open("src/app.cr")
      line = c.pos("src/app.cr", "LibM.printf(\"x\", ")[:line]
      r = c.request("textDocument/signatureHelp", {textDocument: {uri: u}, position: {line: line, character: 19}})
      r["signatures"][0]["label"].should eq "printf(fmt : UInt8*, ...) : Int32"
    end
  end

  it "completes funs and globals after `LibM.`, fields after a struct value" do
    got = ffi_complete("  LibM.")
    got.map(&.[0]).should eq %w(cos errno my_open printf sin)
    got.find! { |i| i[0] == "cos" }.should eq({"cos", 3_i64, "cos(x : Float64) : Float64"})
    got.find! { |i| i[0] == "errno" }.should eq({"errno", 6_i64, "errno : Int32"})
    ffi_complete("  pt.").should eq [{"x", 5_i64, "x : Int32"}, {"y", 5_i64, "y : Int32"}]
  end
end

describe "C declaration hover" do
  it "hovers fun, global and field names where they are declared" do
    src = FFI["src/app.cr"].sub("    x : Int32\n", "    x, z : Int32\n")
    with_client({"src/app.cr" => src}, C_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "cos(x").not_nil!.should eq "```crystal\nfun LibM.cos(x : Float64) : Float64\n```\n\nCosine."
      c.hover("src/app.cr", "my_open =").not_nil!.should contain("C name: `open`")
      # On the C name itself (a string here, an identifier in `= __x(...)`).
      c.hover("src/app.cr", "\"open\"", 1).not_nil!.should start_with("```crystal\nfun LibM.my_open(")
      c.hover("src/app.cr", "errno : Int32").not_nil!.should eq "```crystal\nLibM.errno : Int32\n```\n\nC global variable `$errno`"
      c.hover("src/app.cr", "z : Int32").not_nil!.should eq "```crystal\nLibM::Point#z : Int32\n```\n\nstruct field"
      c.hover("src/app.cr", "x, z").not_nil!.should eq "```crystal\nLibM::Point#x : Int32\n```\n\nstruct field"
    end
  end

  it "hovers fun parameters" do
    with_client(FFI, C_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "x : Float64) : Float64\n  fun printf").not_nil!.should eq "```crystal\nx : Float64\n```\n\nparameter"
      c.hover("src/app.cr", "flags").not_nil!.should eq "```crystal\nflags : Int32\n```\n\nparameter"
    end
  end

  # Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
  it "hovers C union fields, @[Extern] struct fields, and fun return values" do
    files = {
      "src/app.cr" => <<-CR,
        lib LibDemo
          union FloatBits
            flt : Float32
            raw : UInt64
          end

          @[Extern]
          struct Pair
            key : Int32
            weight : Float64
          end

          fun hypot(x : Float64, y : Float64) : Float64
        end

        def use_c
          bits = LibDemo::FloatBits.new
          u = bits.raw
          pair = LibDemo::Pair.new
          w = pair.weight
          h = LibDemo.hypot(3.0, 4.0)
          {u, w, h}
        end
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "u = bits.raw").should contain("u : UInt64")
      c.hover!("src/app.cr", "w = pair.weight").should contain("w : Float64")
      c.hover!("src/app.cr", "h = LibDemo.hypot").should contain("h : Float64")
    end
  end
end

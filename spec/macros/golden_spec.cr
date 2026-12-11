require "./support"

include ClearLS

# Golden expansions for real stdlib T0 macros, generated once with
# `crystal tool expand` (Crystal 1.22.2) and compared after collapsing
# whitespace and renaming `__temp_N` by first appearance. These exercise
# the macro *language* only: accessor/record/delegate expand declaration
# side via `Items::Lower`, not value-position expansion (#25 §6); `pp!`
# and `p!` are the value-position ones. The compiler
# re-parses its expansion and prints normalized `to_s`; we emit source text.
# Deliberate differences (goldens below are already edited to our form):
#  * `def x=(@x : T)` stays as written; the compiler prints
#    `def x=(x : T)` with `@x = x` in the body.
#  * Bare calls keep their source form: `::print __t` not `::print(__t)`,
#    `getter x : Int32` not `getter(x : Int32)`.
#  * `{{yield}}` wraps the block body in `begin/end`; the compiler prints
#    a single-expression body parenthesized.
#  * `{ "a", "b" }` keeps the source spacing inside `{ ... }`.
#  * `{% for %}` output keeps a trailing `,` the compiler drops on re-parse.
#  * We expand one level only; `crystal tool expand` shows nested expansions
#    too (only the first `~>` block was kept).
#  * `delegate`'s block-yielding overload gains `&` in compiler `to_s`.

private PROPS = <<-CR
  macro getter(*names, &block)
    {% for name in names %}
      {% if name.is_a?(TypeDeclaration) %}
        {% var_name = name.var.id %}
        {% type = name.type %}
        {% if block %}
          @{{var_name}} : {{type}}? {% if name.value %} = {{name.value}} {% end %}
        {% else %}
          @{{name}}
        {% end %}
      {% elsif name.is_a?(Assign) %}
        {% var_name = name.target %}
        {% type = nil %}
        @{{name}}
      {% else %}
        {% var_name = name.id %}
        {% type = nil %}
      {% end %}

      def {{var_name}} {% if type %} : {{type}} {% end %}
        {% if block %}
          if (%value = @{{var_name}}).nil?
            @{{var_name}} = {{yield}}
          else
            %value
          end
        {% else %}
          @{{var_name}}
        {% end %}
      end

    {% end %}
  end
  macro setter(*names)
    {% for name in names %}
      {% if name.is_a?(TypeDeclaration) %}
        {% var_name = name.var.id %}
        {% type = name.type %}
        @{{name}}
      {% elsif name.is_a?(Assign) %}
        {% var_name = name.target %}
        {% type = nil %}
        @{{name}}
      {% else %}
        {% var_name = name.id %}
        {% type = nil %}
      {% end %}

      def {{var_name}}=(@{{var_name}}{% if type %} : {{type}} {% end %})
      end

    {% end %}
  end
  macro property?(*names, &block)
    {% for name in names %}
      {% if name.is_a?(TypeDeclaration) %}
        {% var_name = name.var.id %}
        {% type = name.type %}
        {% if block %}
          @{{var_name}} : {{type}}? {% if name.value %} = {{name.value}} {% end %}
        {% else %}
          @{{name}}
        {% end %}
      {% elsif name.is_a?(Assign) %}
        {% var_name = name.target %}
        {% type = nil %}
        @{{name}}
      {% else %}
        {% var_name = name.id %}
        {% type = nil %}
      {% end %}

      def {{var_name}}? {% if type %} : {{type}} {% end %}
        {% if block %}
          if (%value = @{{var_name}}).nil?
            @{{var_name}} = {{yield}}
          else
            %value
          end
        {% else %}
          @{{var_name}}
        {% end %}
      end

      def {{var_name}}=(@{{var_name}}{% if type %} : {{type}} {% end %})
      end

    {% end %}
  end
  CR

private DELEGATE = <<-CR
  macro delegate(*methods, to object)
    {% if compare_versions(::Crystal::VERSION, "1.12.0-dev") >= 0 %}
      {% eq_operators = %w(<= >= == != []= ===) %}
      {% for method in methods %}
        {% if method.id.ends_with?('=') && !eq_operators.includes?(method.id.stringify) %}
          def {{method.id}}(arg)
            {{object.id}}.{{method.id}} arg
          end
        {% else %}
          def {{method.id}}(*args, **options)
            {{object.id}}.{{method.id}}(*args, **options)
          end

          def {{method.id}}(*args, **options)
            {{object.id}}.{{method.id}}(*args, **options) do |*yield_args|
              yield *yield_args
            end
          end
        {% end %}
      {% end %}
    {% end %}
  end
  CR

private RECORD = <<-CR
  macro record(__name name, *properties, **kwargs)
    {% raise <<-TXT unless kwargs.empty?
      macro `record` does not accept named arguments
        Did you mean:

        record \#{name}, \#{(properties + kwargs.map { |name, value| "\#{name} : \#{value}" }).join(", ").id}
      TXT
    %}

    struct {{name.id}}
      {% for property in properties %}
        {% if property.is_a?(Assign) %}
          {% if compare_versions(::Crystal::VERSION, "1.11.0") >= 0 && property.doc != "" %}# {{property.doc.gsub(/\\n/, "\\n# ").id}}{% end %}
          getter {{property.target.id}}
        {% elsif property.is_a?(TypeDeclaration) %}
          {% if compare_versions(::Crystal::VERSION, "1.11.0") >= 0 %}
            {% unless property.doc == "" %}# {{property.doc.gsub(/\\n/, "\\n# ").id}}{% end %}
            getter {{property.var.id}} : {{property.type}}{% if !property.value.nil? || property.value.stringify == "nil" %} = {{property.value}}{% end %}
          {% else %}
            getter {{property}}
          {% end %}
        {% else %}
          {% if compare_versions(::Crystal::VERSION, "1.11.0") >= 0 && property.doc != "" %}# {{property.doc.gsub(/\\n/, "\\n# ").id}}{% end %}
          getter :{{property.id}}
        {% end %}
      {% end %}

      def initialize({{
                       properties.map do |field|
                         "@\#{field.id}".id
                       end.splat
                     }})
      end

      {{yield}}

      def copy_with({{
                      properties.map do |property|
                        if property.is_a?(Assign)
                          "\#{property.target.id} _\#{property.target.id} = @\#{property.target.id}".id
                        elsif property.is_a?(TypeDeclaration)
                          "\#{property.var.id} _\#{property.var.id} = @\#{property.var.id}".id
                        else
                          "\#{property.id} _\#{property.id} = @\#{property.id}".id
                        end
                      end.splat
                    }})
        self.class.new({{
                         properties.map do |property|
                           if property.is_a?(Assign)
                             "_\#{property.target.id}".id
                           elsif property.is_a?(TypeDeclaration)
                             "_\#{property.var.id}".id
                           else
                             "_\#{property.id}".id
                           end
                         end.splat
                       }})
      end

      def clone
        self.class.new({{
                         properties.map do |property|
                           if property.is_a?(Assign)
                             "@\#{property.target.id}.clone".id
                           elsif property.is_a?(TypeDeclaration)
                             "@\#{property.var.id}.clone".id
                           else
                             "@\#{property.id}.clone".id
                           end
                         end.splat
                       }})
      end
    end
  end
  CR

private PP = <<-CR
  macro pp!(*exps)
    {% if exps.size == 0 %}
      # Nothing
    {% elsif exps.size == 1 %}
      {% exp = exps.first %}
      %prefix = "\#{{{ exp.stringify }}} # => "
      ::print %prefix
      ::pp({{exp}})
    {% else %}
      %names = { {{exps.map(&.stringify).splat}} }
      %max_size = %names.max_of &.size
      {
        {% for exp, i in exps %}
          begin
            %prefix = "\#{%names[{{i}}].ljust(%max_size)} # => "
            ::print %prefix
            ::pp({{exp}})
          end,
        {% end %}
      }
    {% end %}
  end
  macro p!(*exps)
    {% if exps.size == 0 %}
      # Nothing
    {% elsif exps.size == 1 %}
      {% exp = exps.first %}
      %prefix = "\#{{{ exp.stringify }}} # => "
      ::print %prefix
      ::p({{exp}})
    {% else %}
      %names = { {{exps.map(&.stringify).splat}} }
      %max_size = %names.max_of &.size
      {
        {% for exp, i in exps %}
          begin
            %prefix = "\#{%names[{{i}}].ljust(%max_size)} # => "
            ::print %prefix
            ::p({{exp}})
          end,
        {% end %}
      }
    {% end %}
  end
  CR

# Goldens were generated on Crystal 1.22.2; `record`/`delegate` gate on
# `Crystal::VERSION` so the host must report it.
private class GoldenHost < Macros::Host
  def crystal_version : String?
    "1.22.2"
  end
end

private def expect_golden(macro_src : String, name : String, call : String, expected : String)
  md = MacroSpec.find_macro_def(macro_src, name)
  call_node = MacroSpec.parse_root(call).named_child(0).not_nil!
  r = Macros::Expander.new(GoldenHost.new).expand(md, call_node, "golden.cr")
  unless r.ok?
    fail "expansion failed for #{call}: #{r.failure.try(&.message)}"
  end
  got = MacroSpec.normalize(r.text.not_nil!)
  want = MacroSpec.normalize(expected)
  got.should eq want
end

describe "macro language coverage (stdlib T0 bodies, declaration side is not expanded)" do
  it "expands getter x" do
    expect_golden PROPS, "getter", "getter x", "def x\n @x\nend"
  end

  it "expands getter x : Int32" do
    expect_golden PROPS, "getter", "getter y : Int32", "@y : Int32\ndef y : Int32\n @y\nend"
  end

  it "expands getter x : Int32 = 1" do
    expect_golden PROPS, "getter", "getter z : Int32 = 1", "@z : Int32 = 1\ndef z : Int32\n @z\nend"
  end

  it "expands getter with block" do
    # `{{yield}}` emits `begin v * 2 end`; compiler prints `(v * 2)`.
    expect_golden PROPS, "getter", "getter(v) { v * 2 }", <<-CR
      def v
        if (__temp_1 = @v).nil?
          @v = begin v * 2 end
        else
          __temp_1
        end
      end
      CR
  end

  it "expands property?" do
    # `def flag=(@flag : Bool)` kept verbatim (see header comment).
    expect_golden PROPS, "property?", "property? flag : Bool", <<-CR
      @flag : Bool
      def flag? : Bool
        @flag
      end
      def flag=(@flag : Bool )
      end
      CR
  end

  it "expands setter" do
    expect_golden PROPS, "setter", "setter name : String", <<-CR
      @name : String
      def name=(@name : String )
      end
      CR
  end

  it "expands delegate" do
    # second overload keeps `(*args, **options)` (compiler adds `&`).
    expect_golden DELEGATE, "delegate", "delegate size, to: @items", <<-CR
      def size(*args, **options)
        @items.size(*args, **options)
      end
      def size(*args, **options)
        @items.size(*args, **options) do |*yield_args|
          yield *yield_args
        end
      end
      CR
  end

  it "expands record" do
    # `getter x : Int32` stays unexpanded (one level); `initialize(@x : Int32)`
    # keeps ivar params; see header comment.
    expect_golden RECORD, "record", "record Point, x : Int32, y : Int32", <<-CR
      struct Point
        getter x : Int32
        getter y : Int32
        def initialize(@x : Int32, @y : Int32)
        end
        def copy_with(x _x = @x, y _y = @y)
          self.class.new(_x, _y)
        end
        def clone
          self.class.new(@x.clone, @y.clone)
        end
      end
      CR
  end

  it "expands pp! with one arg (value position)" do
    # `::print __t` keeps source form.
    expect_golden PP, "pp!", "pp!(a)", %(__temp_1 = "a # => "\n::print __temp_1\n::pp(a))
  end

  it "expands pp! with two args (value position)" do
    # `{ "a", "b" }` spacing and the trailing `,` are source-faithful.
    expect_golden PP, "pp!", "pp!(a, b)", <<-CR
      __temp_1 = { "a", "b" }
      __temp_2 = __temp_1.max_of &.size
      {
        begin
          __temp_3 = "\#{__temp_1[0].ljust(__temp_2)} # => "
          ::print __temp_3
          ::pp(a)
        end,
        begin
          __temp_3 = "\#{__temp_1[1].ljust(__temp_2)} # => "
          ::print __temp_3
          ::pp(b)
        end,
      }
      CR
  end

  it "expands p! (value position)" do
    expect_golden PP, "p!", "p!(a)", %(__temp_1 = "a # => "\n::print __temp_1\n::p(a))
  end
end

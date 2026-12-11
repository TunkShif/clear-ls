module ClearLS::Items
  # Macro condition guarding declarations or requires, e.g. the
  # `flag?(:linux) && !flag?(:musl)` in `{% if ... %}`.
  #
  # Evaluation is three-valued: `nil` means "unknown" (anything other than
  # `flag?` and boolean operators, e.g. `compare_versions(...)`).
  abstract class Cond
    abstract def eval(flags : Set(String)) : Bool?
    # True when this condition (or any sub-condition) is not a pure `flag?`
    # combination. Structural: `flag?(:x) && compare_versions(...)` is unknown
    # even though eval is false when `x` is unset.
    abstract def has_unknown? : Bool
    abstract def to_s(io : IO) : Nil

    class Flag < Cond
      getter name : String

      def initialize(@name)
      end

      def eval(flags : Set(String)) : Bool?
        flags.includes?(@name)
      end

      def has_unknown? : Bool
        false
      end

      def to_s(io : IO) : Nil
        io << "flag?(:" << @name << ')'
      end
    end

    class Not < Cond
      getter inner : Cond

      def initialize(@inner)
      end

      def eval(flags : Set(String)) : Bool?
        v = @inner.eval(flags)
        v.nil? ? nil : !v
      end

      def has_unknown? : Bool
        @inner.has_unknown?
      end

      def to_s(io : IO) : Nil
        io << '!' << @inner
      end
    end

    class And < Cond
      getter left : Cond
      getter right : Cond

      def initialize(@left : Cond, @right : Cond)
      end

      def eval(flags : Set(String)) : Bool?
        l, r = @left.eval(flags), @right.eval(flags)
        return false if l == false || r == false
        return nil if l.nil? || r.nil?
        true
      end

      def has_unknown? : Bool
        @left.has_unknown? || @right.has_unknown?
      end

      def to_s(io : IO) : Nil
        io << '(' << @left << " && " << @right << ')'
      end
    end

    class Or < Cond
      getter left : Cond
      getter right : Cond

      def initialize(@left : Cond, @right : Cond)
      end

      def eval(flags : Set(String)) : Bool?
        l, r = @left.eval(flags), @right.eval(flags)
        return true if l == true || r == true
        return nil if l.nil? || r.nil?
        false
      end

      def has_unknown? : Bool
        @left.has_unknown? || @right.has_unknown?
      end

      def to_s(io : IO) : Nil
        io << '(' << @left << " || " << @right << ')'
      end
    end

    class Unknown < Cond
      getter text : String

      def initialize(@text)
      end

      def eval(flags : Set(String)) : Bool?
        nil
      end

      def has_unknown? : Bool
        true
      end

      def to_s(io : IO) : Nil
        io << '{' << @text << '}'
      end
    end

    # Conjunction of a condition list: false if any is false, nil if any
    # unknown, else true.
    # The condition of a `{% if %}` (its `cond` node).
    def self.parse(node : Syntax::Node) : Cond
      case node.kind
      when .and?
        l, r = node.named_children.reject(&.kind.operator?)
        And.new(parse(l), parse(r))
      when .or?
        l, r = node.named_children.reject(&.kind.operator?)
        Or.new(parse(l), parse(r))
      when .not?
        inner = node.named_children.reject(&.kind.operator?).first?
        inner ? Not.new(parse(inner)) : Unknown.new(node.text)
      when .expressions?
        node.named_child_count == 1 ? parse(node.named_child(0).not_nil!) : Unknown.new(node.text)
      when .call?
        if node.field_text(Syntax::Field::Method) == "flag?" && node.field(Syntax::Field::Receiver).nil? &&
           (arg = node.field(Syntax::Field::Arguments).try(&.named_child(0)))
          Flag.new(arg.text.lchop(':').strip('"'))
        else
          Unknown.new(node.text)
        end
      else
        Unknown.new(node.text)
      end
    end

    def self.all(conds : Enumerable(Cond), flags : Set(String)) : Bool?
      result = true
      conds.each do |c|
        case c.eval(flags)
        when false then return false
        when nil   then result = nil
        end
      end
      result
    end
  end

  # Target flags as the compiler computes them (semantic/flags.cr), derived
  # from a target triple such as `x86_64-unknown-linux-gnu`.
  def self.flags_for_triple(triple : String) : Set(String)
    arch, vendor, rest = triple.split('-', 3) + [""] * 2
    flags = Set{arch, vendor}
    rest.split('-').each { |part| flags << part unless part.empty? }
    flags << (arch.in?("x86_64", "aarch64") ? "bits64" : "bits32")
    os = rest
    flags << "unix" unless os.includes?("windows") || os.includes?("wasi")
    flags << "win32" if os.includes?("windows")
    flags << "darwin" if os.includes?("darwin") || os.includes?("macos")
    flags << "linux" if os.includes?("linux")
    bsd = %w(freebsd netbsd openbsd dragonfly).find { |b| os.includes?(b) }
    if bsd
      flags << bsd << "bsd"
    end
    flags << "android" if os.includes?("android")
    flags.delete("")
    flags
  end
end

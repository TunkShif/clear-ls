require "./typing"
require "./docs"
require "./call_context"
require "./patched_parse"

module ClearLS::IDE
  record ParameterInfo, label : {Int32, Int32}, documentation : String?

  record SignatureInfo,
    label : String,
    documentation : String?,
    parameters : Array(ParameterInfo),
    active_parameter : Int32?

  record SignatureHelpResult, signatures : Array(SignatureInfo), active_signature : Int32

  # Signature help for the call around the cursor.
  #
  # The call is found textually (`CallContext`), then a patched copy of the
  # buffer is analysed: an empty active argument gets a placeholder and an
  # unclosed call a `)`, so `io.gets(1, |` parses as `io.gets(1, __cl__)`.
  # Signatures are the call's viable overloads first (the placeholder has
  # an unknown type and eliminates nothing), then the rest of the family.
  class SignatureHelp
    PLACEHOLDER    = "__cl__"
    MAX_SIGNATURES = 12

    def initialize(@state : FileState, @typing : Typing)
    end

    def help(offset : UInt32) : SignatureHelpResult?
      text = @state.text
      ctx = CallContext.find(text, offset) || return nil
      with_analysed(text, offset, ctx) do |call, inf|
        res = inf.resolutions[call.id]? || inf.resolve_call(call)
        viable = res.matches
        rest = res.family.reject { |m| viable.any? { |v| same_site?(v, m) } }
        ordered = (viable + rest).uniq { |m| signature_key(m) }.first(MAX_SIGNATURES)
        sigs = ordered.map { |m| signature_info(m, ctx, call.name == "new") }
        # `E.new(` of a type without any `initialize`: the generated `new()`.
        if call.name == "new" && (r = call.receiver) && (rt = @typing.table[inf.type_of(r)]).kind.metaclass? &&
           (id = @typing.table[rt.args[0]].def_id) && Types::Constructors.of(@typing.def_map, id).any?(&.site.nil?)
          sigs << SignatureInfo.new("new()", "generated (no `initialize`)", [] of ParameterInfo, nil)
        end
        return nil if sigs.empty?
        SignatureHelpResult.new(sigs, 0)
      end
    end

    # Viable overloads of the call around *offset*, or the whole family when
    # none fits; nil outside calls.
    def viable_matches(offset : UInt32) : Array(Types::MethodMatch)?
      ctx = CallContext.find(@state.text, offset) || return nil
      with_analysed(@state.text, offset, ctx) do |call, inf|
        res = inf.resolutions[call.id]? || inf.resolve_call(call)
        res.candidates.empty? ? res.family : res.matches
      end
    end

    # Same declaration. Not by location: overloads from one `{% for %}`
    # share it.
    private def same_site?(a : Types::MethodMatch, b : Types::MethodMatch) : Bool
      a.site.file == b.site.file && a.site.item.same?(b.site.item)
    end

    # Entries that would render the same. Two compiler facts at one
    # generating location can: `delegate`'s plain and block-forwarding
    # overloads have the same header. Other items stay distinct by
    # identity (a source def is never merged with a macro item).
    private def signature_key(m : Types::MethodMatch) : {Bool, UInt64, UInt32, UInt32, String, String?}
      item = m.site.item
      compiler = item.origin.compiler?
      {compiler, compiler ? 0_u64 : item.object_id, m.site.file.value, compiler ? item.range.start : 0_u32,
       item.name, item.signature.try(&.to_s)}
    end

    # Parses the patched buffer and finds the call whose `(` is ctx's,
    # disposing the transient tree and parser when the block finishes.
    private def with_analysed(text : String, offset : UInt32, ctx : CallContext, &)
      arg_start = text.byte_slice(ctx.open_paren + 1, offset - ctx.open_paren - 1)
      current = arg_start.split(',').last? || ""
      insert = ""
      # A partial word (`li|`) would become a positional argument and change
      # the binding: replace it by the placeholder too.
      word = current[/[a-z_]\w*\z/]?
      if word && current.strip == word
        offset -= word.bytesize
        current = current.rchop(word)
      end
      insert += PLACEHOLDER if current.strip.empty? || current.rstrip.ends_with?(':')
      insert += ")" unless closed_on_line?(text, offset)
      tail_from = offset + (word && current.strip.empty? ? word.bytesize : 0)
      patched = text.byte_slice(0, offset) + insert + text.byte_slice(tail_from, text.bytesize - tail_from)
      edit_start = Math.min(ctx.name_start, offset)
      edit_end = Math.max(ctx.open_paren, tail_from)
      PatchedParse.with_tree(@state, patched, ctx.open_paren, edit_start, edit_end) do |tree, _|
        state = FileState.new(@state.id, @state.uri, @state.revision ^ 0x4000_0000_0000_0000_u64, @state.version, tree)
        bodies = Bodies.new(state)
        body, inf = @typing.infer_at(state, bodies, ctx.open_paren, cache: false) || return nil
        call = body.exprs.find { |e| e.kind.call? && e.name_range.try(&.start) == ctx.name_start } || return nil
        yield call, inf
      end
    end

    # Does the rest of the line close the call's `(`?
    private def closed_on_line?(text : String, offset : UInt32) : Bool
      depth = 1
      i = offset
      while i < text.bytesize
        c = text.byte_at(i).unsafe_chr
        break if c == '\n'
        depth += 1 if c == '('
        depth -= 1 if c == ')'
        return true if depth == 0
        i += 1
      end
      false
    end

    # *new_call*: the call is `new` (an `initialize` match is the `new`
    # generated from it).
    private def signature_info(m : Types::MethodMatch, ctx : CallContext, new_call : Bool) : SignatureInfo
      item = m.site.item
      sig = item.signature
      doc = Docs.for(@typing.def_map, m.site)
      # The `new` generated from an `initialize` (`new(x : Int32)`).
      generated = new_call && Types::Constructors.generated?(m)
      if generated
        sig = sig.try { |s| Types::Constructors.as_new(s) }
        note = "generated from `#{@typing.def_map[m.owner].full_name}#initialize`"
        doc = doc ? "#{note}\n\n#{doc}" : note
      elsif (g = @typing.generator(m.site)) || item.origin.compiler?
        note = g ? "generated by `#{g}`" : "generated by a macro"
        doc = doc ? "#{note}\n\n#{doc}" : note
      end
      params = [] of ParameterInfo
      label = String.build do |io|
        io << (generated ? "new" : item.name) << '('
        sig.try &.params.each_with_index do |p, i|
          io << ", " if i > 0
          # Offsets in UTF-16 code units (the default LSP encoding for
          # parameter label offsets); labels are ASCII in practice.
          start = io.bytesize
          p.to_s(io)
          params << ParameterInfo.new({start, io.bytesize}, nil)
        end
        # `fun printf(fmt : Char*, ...)`: C variadic arguments.
        if sig.try(&.variadic)
          io << ", " unless sig.try(&.params.empty?)
          io << "..."
        end
        io << ')'
        if (rt = sig.try(&.return_type))
          io << " : " << rt
        end
      end
      SignatureInfo.new(label, doc, params, sig.try { |s| active_param(s, ctx) })
    end

    # Parameter the active argument binds to: by name, else by position
    # (extra positionals go to the splat).
    private def active_param(sig : Items::Signature, ctx : CallContext) : Int32?
      ps = sig.params
      if n = ctx.named
        return ps.index { |p| p.kind.positional? && p.call_name == n } || ps.index(&.kind.double_splat?)
      end
      splat = ps.index(&.kind.splat?)
      positional = ps.each_index.select { |i| ps[i].kind.positional? && (splat.nil? || i < splat) }.to_a
      # Positional params already given by name are skipped.
      positional.reject! { |i| ctx.given_names.includes?(ps[i].call_name) }
      positional[ctx.arg_index]? || splat
    end
  end
end

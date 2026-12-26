require "./typing"
require "./analysis"
require "./signature_help"
require "./references"
require "./statement_site"
require "./require_completion"
require "./annotation_context"
require "./annotations"
require "./annotation_args"
require "./patched_parse"

module ClearLS::IDE
  enum CompletionKind
    Method
    Function
    Variable
    Field # ivar / cvar
    Class
    Struct
    Module
    Enum
    EnumMember
    Constant
    Keyword
    Snippet
    Macro
    File
    Annotation
  end

  record CompletionItem,
    label : String,
    kind : CompletionKind,
    detail : String? = nil,
    documentation : String? = nil,
    sort_text : String? = nil,
    insert_text : String? = nil,
    overloads : Int32 = 1,
    # Some overload takes no argument (`a.-` is unary minus).
    nullary : Bool = false,
    # Site of the overload a block snippet is built from: the first one
    # when every overload takes a block, else the first block overload
    # with no required positional parameter.
    block_site : Semantics::Site? = nil,
    # Every overload takes a block: the item itself inserts the block.
    # False means *block_site* is one overload of a mixed method, offered
    # as a separate `name { … }` item next to the plain one.
    block_only : Bool = false,
    # Detail of the `name { … }` item of a mixed method (the block
    # overloads' signatures).
    block_detail : String? = nil,
    # Detail of the plain item of a mixed method when a companion
    # `name { … }` item is emitted (the non-block overloads' signatures).
    plain_detail : String? = nil,
    # Replaces *edit_range* (instead of the word before the cursor) with
    # *insert_text*; for setters and operators, which rewrite `.`.
    edit_range : TextRange? = nil,
    filter_text : String? = nil,
    # *insert_text* is an LSP snippet (`$1`, `$0`).
    snippet : Bool = false,
    # Multi-line *insert_text* written with `\t` and newlines: the client
    # re-indents it to the line (`insertTextMode: adjustIndentation`).
    adjust_indent : Bool = false

  # What the client can take (`textDocument.completion.completionItem`)
  # and the settings that shape items.
  record CompletionOptions, snippets : Bool = false, setter_snippets : Bool = true,
    block_snippets : Bool = true, block_style : String = "braces",
    do_snippet : Bool = true, case_snippets : Bool = true,
    definition_snippets : Bool = false, control_flow_snippets : Bool = false

  # Completion at a cursor.
  #
  # Incomplete code (`s.`, `IO::`) parses badly: Tree-sitter often pulls the
  # next line's word in as the method name. We therefore analyse a copy of
  # the text with a placeholder identifier inserted at the cursor, which
  # turns `s.|` into `s.__cl__`, `IO::|` into `IO::CL__`, and keeps the
  # surrounding statements intact. Nothing from that copy is cached.
  class Completion
    PLACEHOLDER       = "__cl__"
    CONST_PLACEHOLDER = "CL__"
    MAX_ITEMS         = 400

    def initialize(@state : FileState, @index : Workspace::Index, @typing : Typing, @options = CompletionOptions.new)
    end

    # *trigger*: the client's `triggerCharacter`, when typing one asked
    # for completion. `[` is one only for `@[`: elsewhere (`a[`) the
    # automatic request gets nothing; an explicit request still works.
    def complete(offset : UInt32, trigger : String? = nil) : Array(CompletionItem)
      text = @state.text
      if ctx = RequireCompletion.context(text, offset)
        return require_items(ctx)
      end
      actx = AnnotationContext.at(text, offset)
      if actx && !in_comment_or_string?(actx.start)
        case actx
        in AnnotationContext::Name then return annotation_names(actx)
        in AnnotationContext::Args
          if items = annotation_args(actx)
            return items
          end
        end
      end
      return [] of CompletionItem if trigger == "["
      # Inside any other string or a comment nothing is offered for `"`
      # and `/` (trigger characters of require completion).
      if offset > 0 && text.byte_at(offset - 1).chr.in?('"', '/')
        return [] of CompletionItem
      end
      prefix_start = word_start(text, offset)
      prefix = text.byte_slice(prefix_start, offset - prefix_start)
      before = prefix_start > 0 ? text.byte_slice(0, prefix_start) : ""

      if before.ends_with?("::")
        const_members(text, prefix_start, offset, prefix)
      elsif before.ends_with?('.') && !before.ends_with?("..")
        members(text, prefix_start, offset, prefix)
      elsif prefix.starts_with?('@')
        ivars(prefix_start, prefix)
      elsif prefix[0]?.try(&.uppercase?)
        scope_constants(prefix_start, prefix)
      else
        identifiers(text, prefix_start, offset, prefix)
      end
    end

    # -- `require "|"` ----------------------------------------------------------------

    private def require_items(ctx : RequireCompletion::Context) : Array(CompletionItem)
      from = VFS.path_for(@state.uri)
      rc = RequireCompletion.new(@index.project, from)
      already = RequireCompletion.top_level_requires(@state.tree, exclude_offset: ctx.segment_start).to_set
      cut = ctx.typed.rindex('/')
      dir_part = cut ? ctx.typed[0..cut] : ""
      range = TextRange.new(ctx.segment_start, ctx.segment_end)
      rc.items(ctx).compact_map do |i|
        next if !i.directory && already.includes?("#{dir_part}#{i.label}")
        kind = i.directory ? CompletionKind::Module : CompletionKind::File
        detail, doc = i.detail, i.documentation
        if (target = i.target) && (summary = file_summary(target))
          names, file_doc = summary
          detail = "#{names} — #{detail}" unless names.empty?
          doc ||= file_doc
        end
        CompletionItem.new(i.label, kind, detail: detail, documentation: doc, sort_text: "#{i.directory ? 1 : 0}#{i.label}",
          insert_text: i.insert, edit_range: range, filter_text: i.label.rchop('/'))
      end.first(MAX_ITEMS)
    end

    # Most declarations named in a require item's detail.
    MAX_DECLARED = 4

    # Top-level declarations of an indexed file (`HTTP::Client`, `JSON`)
    # and the first one's doc. Nil for files the index doesn't have:
    # completion never parses files to describe them.
    private def file_summary(path : String) : {String, String?}?
      entry = @index.entry_for_path?(path) || return nil
      names = [] of String
      doc = nil
      entry.items.items.each do |item|
        next unless item.kind.type? || item.kind.def? || item.kind.macro?
        next if item.visibility.private?
        doc ||= item.doc
        name = if item.kind.type?
                 item.header.try { |h| h.path.join("::") } || item.name
               else
                 "#{item.name}#{item.kind.macro? ? " (macro)" : ""}"
               end
        names << name unless names.includes?(name)
      end
      shown = names.first(MAX_DECLARED).join(", ")
      shown += ", …" if names.size > MAX_DECLARED
      {shown, doc.try { |d| first_paragraph(d) }}
    end

    # Up to the first blank line, so a long module doc stays short.
    private def first_paragraph(doc : String) : String
      doc.split(/\n\s*\n/, 2).first.strip
    end

    # -- `@[|` ----------------------------------------------------------------------

    # Annotation types, and namespaces that hold one, visible from the
    # cursor (`@[Li`) or inside the written path (`@[JSON::`); the
    # compiler's undeclared annotations at the top level. Nothing else:
    # the compiler rejects anything but an annotation type there.
    private def annotation_names(ctx : AnnotationContext::Name) : Array(CompletionItem)
      map = @typing.def_map
      items = [] of CompletionItem
      seen = Set(String).new
      range = TextRange.new(ctx.start, ctx.start + ctx.prefix.bytesize)
      if ctx.qualifier.empty?
        cur = map.namespace_at(@state.id, ctx.start).as(Semantics::TypeId?)
        while c = cur
          map.ancestors(c).each do |anc|
            map[anc].types.each { |name, id| add_annotation_name(items, seen, range, name, id) if name.starts_with?(ctx.prefix) }
          end
          cur = map[c].namespace
        end
      end
      if !ctx.qualifier.empty?
        target = ctx.qualifier == "::" ? Semantics::DefMap::PROGRAM : (map.lookup_path(ctx.qualifier, map.namespace_at(@state.id, ctx.start)) || return items)
        map[target].types.each { |name, id| add_annotation_name(items, seen, range, name, id) if name.starts_with?(ctx.prefix) }
      end
      if ctx.qualifier.empty? || ctx.qualifier == "::"
        Annotations::BUILTINS.each do |b|
          next unless b.name.starts_with?(ctx.prefix) && seen.add?(b.name)
          items << CompletionItem.new(b.name, CompletionKind::Annotation, detail: "#{b.name} (built-in)", documentation: Annotations.markdown(b), sort_text: "0#{b.name}", edit_range: range)
        end
      end
      items.first(MAX_ITEMS)
    end

    private def add_annotation_name(items : Array(CompletionItem), seen : Set(String), range : TextRange, name : String, id : Semantics::TypeId) : Nil
      map = @typing.def_map
      t = map[id]
      return if t.private_type? || seen.includes?(name)
      if t.kind.annotation?
        doc = t.doc
        if b = Annotations.builtin?(t.full_name)
          doc = Annotations.markdown(b, doc)
        end
        seen << name
        items << CompletionItem.new(name, CompletionKind::Annotation, detail: t.full_name, documentation: doc, sort_text: "0#{name}", edit_range: range)
      elsif holds_annotation?(id)
        seen << name
        kind = t.kind.alias? ? type_kind(map[map.resolve_alias(id)].kind) : type_kind(t.kind)
        items << CompletionItem.new(name, kind, detail: t.kind.alias? ? map[map.resolve_alias(id)].full_name : t.full_name, documentation: t.doc, sort_text: "1#{name}", edit_range: range)
      end
    end

    # Whether *offset* is inside a comment or a string literal (`"@["`,
    # `# @[Link]` in a doc).
    private def in_comment_or_string?(offset : UInt32) : Bool
      return false if offset == 0
      node = @state.tree.node_at(offset - 1, offset - 1)
      while n = node
        return true if n.kind.comment? || n.kind.string_node? || n.kind.char_node? || n.kind.heredoc_body?
        return false if n.kind.annotation_node?
        node = n.parent
      end
      false
    end

    # Named arguments of the annotation at an argument start
    # (`@[Link(`, `@[JSON::Field(ke`), minus those written by name or
    # by position. Nil when the annotation's arguments are unknown: the
    # ordinary items stay.
    private def annotation_args(ctx : AnnotationContext::Args) : Array(CompletionItem)?
      map = @typing.def_map
      ns = map.namespace_at(@state.id, ctx.start)
      std = ->(f : FileId) { @index.stdlib_file?(f) }
      full, args = AnnotationArgs.for_path(map, ns, ctx.name, std) || return nil
      return nil if args.empty?
      range = TextRange.new(ctx.start, ctx.start + ctx.prefix.bytesize)
      args.compact_map do |a|
        next unless a.named && a.name.starts_with?(ctx.prefix)
        next if ctx.written.includes?(a.name)
        next if (pos = a.position) && pos < ctx.positional
        detail = a.type.empty? ? "#{full} argument" : "#{a.type} — #{full} argument"
        CompletionItem.new("#{a.name}:", CompletionKind::Field, detail: detail, documentation: a.doc,
          sort_text: "0#{a.name}", insert_text: "#{a.name}: ", edit_range: range, filter_text: a.name)
      end
    end

    @holds_annotation = {} of Semantics::TypeId => Bool

    # Whether an annotation is declared in *id* or below it.
    private def holds_annotation?(id : Semantics::TypeId, depth = 0) : Bool
      return false if depth > 8
      if (known = @holds_annotation[id]?) != nil
        return known.not_nil!
      end
      @holds_annotation[id] = false # cycle guard
      map = @typing.def_map
      # `alias ADI = Athena::DependencyInjection`: the target's.
      if map[id].kind.alias?
        target = map.resolve_alias(id)
        return @holds_annotation[id] = (target != id && holds_annotation?(target, depth + 1))
      end
      t = map[id]
      found = t.types.any? do |name, sub|
        sub != id && !map[sub].private_type? && (map[sub].kind.annotation? || holds_annotation?(sub, depth + 1))
      end
      @holds_annotation[id] = found
    end

    # -- receiver members (`x.|`) ---------------------------------------------------

    private def members(text : String, start : UInt32, offset : UInt32, prefix : String) : Array(CompletionItem)
      patched, at = patch(text, start, offset, PLACEHOLDER)
      call_node, state, _ = patched_node(patched, at, offset)
      begin
        return [] of CompletionItem unless call_node && state
        recv = if recv_node = call_node.field(Syntax::Field::Receiver)
                 receiver_type(state, recv_node)
               elsif call_node.kind.implicit_object_call?
                 # `&.|` / `when .|`: the block argument or case subject.
                 implicit_receiver_type(state, call_node)
               end
        return [] of CompletionItem unless recv
        recv_t, inf = recv
        items = method_items(recv_t, prefix)
        # `forward_missing_to`: the target's methods, after the type's own.
        if fwd = inf.forward_target(recv_t)
          own = items.map(&.label).to_set
          method_items(fwd, prefix).each { |i| items << i.copy_with(sort_text: "3#{i.sort_text}") unless own.includes?(i.label) }
        end
        # The `.` before the word, and whether this is `&.` (short block).
        dot = start - 1
        short_block = dot > 0 && text.byte_at(dot - 1) == '&'.ord
        items = items.map { |i| shape_member(i, dot, offset, short_block) } if @options.setter_snippets
        # A block is never written after `&.x` (it is the block), nor when
        # the call already continues (`xs.map(` / `xs.map {` / `xs.map do` on the same line).
        if @options.snippets && @options.block_snippets && !short_block && !call_continues_after?(text, offset)
          items = items.flat_map { |i| with_block(i, start, offset) }
        end
        items
      ensure
        state.try(&.tree.dispose)
      end
    end

    # `map` → `map { |${1:x}| $0 }` for methods whose every overload
    # takes a block. A method with both kinds of overloads (`each`,
    # `select`) keeps its plain item and gets a second `name { … }` item
    # right after it, built like the block-only one. Parameter names from
    # the def (`yield elem, i`), else placeholders `x`, `y`, ...
    private def with_block(i : CompletionItem, start : UInt32, offset : UInt32) : Array(CompletionItem)
      site = i.block_site || return [i]
      return [i] unless i.edit_range.nil? && i.label[0].letter?
      names = @typing.block_param_names(site) || return [i]
      fallback = %w(x y z w)
      params = names.map_with_index do |n, k|
        "${#{k + 1}:#{n || fallback[k]? || "x#{k}"}}"
      end
      bar = params.empty? ? "" : "|#{params.join(", ")}| "
      do_style = @options.block_style == "do"
      text = if do_style
               bar.empty? ? "#{i.label} do\n\t$0\nend" : "#{i.label} do #{bar.rstrip}\n\t$0\nend"
             else
               "#{i.label} { #{bar}$0 }"
             end
      edit = TextRange.new(start, offset)
      if i.block_only
        [i.copy_with(insert_text: text, edit_range: edit, filter_text: i.label, snippet: true, adjust_indent: do_style)]
      else
        # `!` sorts the variant right after the plain item (before "_"
        # and letters: `each { … }` before `each_slice`).
        plain = i.plain_detail ? i.copy_with(detail: i.plain_detail) : i
        [plain, i.copy_with(label: "#{i.label} { … }", detail: i.block_detail, documentation: Docs.for(@typing.def_map, site),
          sort_text: "#{i.sort_text}!", insert_text: text, edit_range: edit,
          filter_text: i.label, snippet: true, adjust_indent: do_style)]
      end
    end

    UNARY = %w(- + ! ~)

    # Setter and operator items as they are written: `x.name = `,
    # `x + `, `x[]`. *dot* is the `.` before the word; edits replace from
    # there (operators) or from the word (setters) up to *offset*.
    private def shape_member(i : CompletionItem, dot : UInt32, offset : UInt32, short_block : Bool) : CompletionItem
      name = i.label
      if References.setter?(name)
        base = name.rchop('=')
        # `filterText` keeps the item visible while typing the base name.
        return i.copy_with(insert_text: "#{base} = ", edit_range: TextRange.new(dot + 1, offset), filter_text: base)
      end
      return i if name[0].letter? || name[0] == '_'
      # Operators. `&.+ 1` is a valid short block: keep `.`.
      return i if short_block
      case name
      when "[]", "[]?"
        text = @options.snippets ? "[$1]#{name == "[]?" ? "?" : ""}" : "[]#{name == "[]?" ? "?" : ""}"
        i.copy_with(insert_text: text, edit_range: TextRange.new(dot, offset), filter_text: name, snippet: @options.snippets)
      when "[]="
        text = @options.snippets ? "[$1] = " : "[] = "
        i.copy_with(insert_text: text, edit_range: TextRange.new(dot, offset), filter_text: name, snippet: @options.snippets)
      else
        # Binary operators: `a.` + `+` → `a + `. An operator that is only
        # unary (`!`, `~`) keeps the call form; `-`/`+` with a binary
        # overload become binary.
        return i if UNARY.includes?(name) && i.nullary && i.overloads == 1
        i.copy_with(insert_text: " #{name} ", edit_range: TextRange.new(dot, offset), filter_text: name)
      end
    end

    private def implicit_receiver_type(state : FileState, call : Syntax::Node) : {Types::TyId, Types::Infer}?
      bodies = Bodies.new(state)
      _, inf = @typing.infer_at_live(state, bodies, call.start_byte) || return nil
      body = bodies.at(call.start_byte) || return nil
      expr = body.find_expr(call.range, &.kind.call?) || return nil
      t = inf.implicit_receiver_type(expr.id) || return nil
      @typing.table.unknown?(t) ? nil : {t, inf}
    end

    # Type of the receiver expression in the patched copy.
    private def receiver_type(state : FileState, recv : Syntax::Node) : {Types::TyId, Types::Infer}?
      bodies = Bodies.new(state)
      _, inf = @typing.infer_at_live(state, bodies, recv.start_byte) || return nil
      body = bodies.at(recv.start_byte) || return nil
      expr = body.find_expr(recv.range) { |e| !e.kind.seq? } || return nil
      t = inf.type_of(expr.id)
      @typing.table.unknown?(t) ? nil : {t, inf}
    end

    def method_items(recv_t : Types::TyId, prefix : String, *, include_private : Bool = false) : Array(CompletionItem)
      table = @typing.table
      map = @typing.def_map
      if lib_id = lib_receiver(recv_t)
        return c_member_items(lib_id, prefix, true)
      end
      if cs = c_struct_receiver(recv_t)
        return c_member_items(cs, prefix, false)
      end
      by_name = {} of String => {Array(Semantics::Site), Int32}
      depth_of = {} of String => Int32
      ctors = nil.as(Array(Types::Constructor)?)
      table.members(recv_t).each do |member|
        t = table[member]
        owner, class_side = case t.kind
                            when .named?     then {t.def_id.not_nil!, false}
                            when .metaclass? then table[t.args[0]].def_id.try { |d| {d, true} } || next
                            when .tuple?, .named_tuple?, .proc?
                              {Types.structural_def(map, t) || next, false}
                            else next
                            end
        ancestors = map.ancestors(owner)
        levels = ancestors
        if class_side && map[owner].kind.module? && (obj = map.lookup_path("::Object"))
          levels += map.ancestors(obj)
        end
        levels.each_with_index do |anc, depth|
          map[anc].members.each do |key, sites|
            name = key.lchop("self.")
            type_macro = class_side && name == key
            next if !class_side && name != key
            next if depth >= ancestors.size && !type_macro
            next unless name.starts_with?(prefix)
            next if type_macro && HOOK_MACROS.includes?(name)
            defs = sites.select { |s| type_macro ? s.item.kind.macro? : s.item.kind.def? }
            next if defs.empty?
            defs = defs.reject { |s| s.item.visibility.private? } unless include_private
            next if defs.empty?
            next if name == "initialize" || (class_side && name == "new")
            prev = by_name[name]?
            by_name[name] = {(prev.try(&.[0]) || [] of Semantics::Site) + defs, Math.min(prev.try(&.[1]) || depth, depth)}
          end
        end
        if class_side
          # Every class responds to `.new`: its constructors.
          if "new".starts_with?(prefix) && ctors.nil?
            all_ctors = Types::Constructors.of(map, owner)
            ctors = include_private ? all_ctors : all_ctors.reject(&.private?)
          end
          map.superclass_chain(owner).each do |tid|
            ext_depth = ancestors.index(tid) || ancestors.size
            map.extends(tid).reverse_each do |ext|
              map.ancestors(ext).each do |anc|
                map[anc].members.each do |key, sites|
                  next if key.starts_with?("self.") || !key.starts_with?(prefix)
                  next if key == "initialize" || key == "new"
                  defs = sites.select do |s|
                    (s.item.kind.def? || (s.item.kind.macro? && !HOOK_MACROS.includes?(key))) &&
                      (include_private || !s.item.visibility.private?)
                  end
                  by_name[key] = {defs, ext_depth} unless defs.empty? || by_name.has_key?(key)
                end
              end
            end
          end
        end
      end
      # A union (`Bar | Baz`) offers what every member responds to, like
      # the compiler's virtual type of the common ancestor: a method only
      # one member has would not compile.
      members = table.members(recv_t).reject { |m| table.nil_type?(m) && table.members(recv_t).size > 1 }
      if members.size > 1
        by_name.select! { |name, _| members.all? { |m| member_has?(m, name, include_private: include_private) } }
      end
      items = by_name.map do |name, (sites, depth)|
        blocks, plains = sites.partition { |s| s.item.signature.try(&.params.any?(&.kind.block?)) || false }
        block_only = plains.empty?
        # A mixed method's plain item lists the non-block signature first.
        # Its default `detail` counts every overload; `with_block` narrows
        # it to `plain_detail` only when a companion `name { … }` item is
        # actually emitted for the block overloads.
        shown = block_only ? sites : plains
        first = shown.first?
        sig = first.try(&.item.signature)
        base_detail = sig ? "#{name}#{sig}" : name
        detail = sites.size > 1 ? "#{base_detail}  (+#{sites.size - 1} overloads)" : base_detail
        tier = member_tier(name, sites)
        block_site = if block_only
                       sites.first?
                     else
                       # No variant when the block needs an argument
                       # (`each_slice(n, &)`): the snippet could not be
                       # written. A splat or a defaulted param is never
                       # required.
                       blocks.find do |s|
                         s.item.signature.try(&.params.none? { |p| p.kind.positional? && p.default.nil? }) || false
                       end
                     end
        plain_detail = if !block_only && block_site
                         plains.size > 1 ? "#{base_detail}  (+#{plains.size - 1} overloads)" : base_detail
                       end
        block_detail = if !block_only && (s = block_site)
                         d = s.item.signature ? "#{name}#{s.item.signature}" : name
                         d += "  (+#{blocks.size - 1} overloads)" if blocks.size > 1
                         d
                       end
        CompletionItem.new(name, first.try(&.item.kind.macro?) ? CompletionKind::Macro : CompletionKind::Method,
          detail: detail, documentation: first.try { |s| Docs.for(map, s) },
          sort_text: "#{tier}#{depth.to_s.rjust(2, '0')}#{name}", overloads: sites.size,
          nullary: sites.any? { |s| s.item.signature.try(&.params.none? { |p| p.kind.positional? || p.kind.splat? }) || false },
          block_site: block_site, block_only: block_only, block_detail: block_detail, plain_detail: plain_detail)
      end
      if (list = ctors) && !list.empty? && members.all? { |m| table[m].kind.metaclass? }
        items << constructor_item(list)
      end
      items.sort_by!(&.sort_text.not_nil!).first(MAX_ITEMS)
    end

    # `new` with each constructor of the type (generated ones as called:
    # `new(x : Int32)` for `initialize(@x : Int32)`).
    private def constructor_item(ctors : Array(Types::Constructor)) : CompletionItem
      first = ctors.first
      detail = first.call_signature
      detail += "  (+#{ctors.size - 1} overloads)" if ctors.size > 1
      blocks = ctors.all? { |c| c.params.any?(&.kind.block?) }
      CompletionItem.new("new", CompletionKind::Method, detail: detail,
        documentation: first.site.try { |s| Docs.for(@typing.def_map, s) },
        sort_text: "#{member_tier("new", ctors.compact_map(&.site))}00new", overloads: ctors.size,
        nullary: ctors.any? { |c| c.params.none? { |p| p.kind.positional? || p.kind.splat? } },
        block_site: blocks ? first.site : nil, block_only: blocks)
    end

    # `LibX` (metaclass of a lib) as a receiver.
    private def lib_receiver(recv_t : Types::TyId) : Semantics::TypeId?
      t = @typing.table[recv_t]
      return nil unless t.kind.metaclass?
      inst = @typing.table[t.args[0]]
      id = inst.def_id || return nil
      inst.kind.named? && @typing.def_map[id].kind.lib? ? id : nil
    end

    # A lib struct/union value as a receiver.
    private def c_struct_receiver(recv_t : Types::TyId) : Semantics::TypeId?
      t = @typing.table[recv_t]
      id = t.def_id || return nil
      k = @typing.def_map[id].kind
      t.kind.named? && (k.c_struct? || k.c_union?) ? id : nil
    end

    # Funs and `$var`s of a lib, or fields of a lib struct/union. No
    # `new` and no Object methods: a lib has none, and a C struct's
    # fields are what is reached through `.`.
    private def c_member_items(owner : Semantics::TypeId, prefix : String, of_lib : Bool) : Array(CompletionItem)
      map = @typing.def_map
      ti = TypeInfo.new(@state, Bodies.new(@state), @typing)
      items = [] of CompletionItem
      map[owner].members.each do |name, sites|
        next unless name.starts_with?(prefix)
        site = sites.find { |s| of_lib ? (s.item.kind.fun? || s.item.kind.c_var?) : s.item.kind.c_field? } || next
        item = site.item
        kind, detail = case item.kind
                       when .fun?   then {CompletionKind::Function, "#{name}#{item.signature}"}
                       when .c_var? then {CompletionKind::Variable, "#{name} : #{item.detail}"}
                       else              {CompletionKind::Field, "#{name} : #{item.detail}"}
                       end
        doc = ti.c_decl_markdown(site, owner)
        items << CompletionItem.new(name, kind, detail: detail, documentation: doc, sort_text: "0#{name}")
      end
      items.sort_by!(&.label).first(MAX_ITEMS)
    end

    # Base types whose methods every value has; listed after the receiver's
    # own methods.
    GENERIC_OWNERS = %w(Object Reference Value Struct Class Comparable Kernel)

    # Macros the compiler calls on its own; never written as `Foo.x`.
    HOOK_MACROS = %w(inherited included extended method_added method_missing finished)

    # Sort tier: 0 the receiver's methods, 1 methods from universal base
    # types, 2 operators (`==`, `+`, `[]`, ...); 3 is added in front for
    # the methods of a `forward_missing_to` target.
    # Does a value of type *member* respond to *name* (own or inherited
    # def/macro, or a class-side one for metaclasses)?
    private def member_has?(member : Types::TyId, name : String, *, include_private : Bool = false) : Bool
      table = @typing.table
      map = @typing.def_map
      t = table[member]
      owner = case t.kind
              when .named?                        then t.def_id
              when .metaclass?                    then table[t.args[0]].def_id
              when .tuple?, .named_tuple?, .proc? then Types.structural_def(map, t)
              end
      return true unless owner
      unless t.kind.metaclass?
        return map.lookup_member(owner, name).any? { |s| s.item.kind.def? && (include_private || !s.item.visibility.private?) }
      end
      macro_owners = [owner]
      if map[owner].kind.module? && (obj = map.lookup_path("::Object"))
        macro_owners << obj
      end
      map.lookup_class_member(owner, name).any? { |(s, _)| (s.item.kind.def? || s.item.kind.macro?) && (include_private || !s.item.visibility.private?) } ||
        macro_owners.any? { |o| map.lookup_member(o, name).any? { |s| s.item.kind.macro? && (include_private || !s.item.visibility.private?) } } ||
        name == "new"
    end

    private def member_tier(name : String, sites : Array(Semantics::Site)) : Int32
      return 2 unless name[0].letter? || name[0] == '_'
      map = @typing.def_map
      generic = sites.all? do |s|
        owner = map.owner_of(s)
        # `:nodoc:` methods are internal API.
        GENERIC_OWNERS.includes?(map[owner].full_name) || s.item.doc.try(&.starts_with?(":nodoc:")) || false
      end
      generic ? 1 : 0
    end

    # -- `Foo::|` -------------------------------------------------------------------

    private def const_members(text : String, start : UInt32, offset : UInt32, prefix : String) : Array(CompletionItem)
      # Path before `::`.
      path_end = start - 2
      path_start = path_end
      while path_start > 0
        c = text.byte_at(path_start - 1).chr
        break unless c.alphanumeric? || c == '_' || c == ':'
        path_start -= 1
      end
      path = text.byte_slice(path_start, path_end - path_start)
      map = @typing.def_map
      ns = map.namespace_at(@state.id, start)
      target = path.empty? ? Semantics::DefMap::PROGRAM : (map.lookup_path(path, ns) || return [] of CompletionItem)
      type_items(target, prefix, own_only: true)
    end

    private def type_items(target : Semantics::TypeId, prefix : String, own_only : Bool) : Array(CompletionItem)
      map = @typing.def_map
      info = map[target]
      items = [] of CompletionItem
      info.types.each do |name, id|
        next unless name.starts_with?(prefix)
        t = map[id]
        next if t.private_type?
        items << CompletionItem.new(name, type_kind(t.kind), detail: t.full_name, documentation: t.doc, sort_text: "0#{name}")
      end
      info.members.each do |name, sites|
        next unless name.starts_with?(prefix)
        if c = sites.find(&.item.kind.constant?)
          kind = info.kind.enum? ? CompletionKind::EnumMember : CompletionKind::Constant
          items << CompletionItem.new(name, kind, detail: c.item.detail.try { |d| "= #{d}" }, documentation: Docs.for(map, c), sort_text: "1#{name}")
        end
      end
      # Defined by the compiler (`Crystal::VERSION`); a source one wins.
      Types::CompilerConstants.of(info.full_name).each do |e|
        next unless e.name.starts_with?(prefix) && !info.members.has_key?(e.name)
        items << CompletionItem.new(e.name, CompletionKind::Constant, detail: e.type, documentation: e.doc, sort_text: "1#{e.name}")
      end
      items.first(MAX_ITEMS)
    end

    private def type_kind(k : Semantics::TypeKind) : CompletionKind
      case k
      when .class?, .annotation?           then CompletionKind::Class
      when .struct?, .c_struct?, .c_union? then CompletionKind::Struct
      when .enum?                          then CompletionKind::Enum
      when .module?, .lib?                 then CompletionKind::Module
      else                                      CompletionKind::Class
      end
    end

    # Constants visible from the cursor: enclosing namespaces, their
    # ancestors, and the top level.
    private def scope_constants(start : UInt32, prefix : String) : Array(CompletionItem)
      map = @typing.def_map
      seen = Set(String).new
      items = [] of CompletionItem
      cur = map.namespace_at(@state.id, start).as(Semantics::TypeId?)
      while c = cur
        map.ancestors(c).each do |anc|
          type_items(anc, prefix, own_only: true).each { |i| items << i if seen.add?(i.label) }
        end
        cur = map[c].namespace
      end
      items.first(MAX_ITEMS)
    end

    # -- `@|` -----------------------------------------------------------------------

    # Instance / class variables of the enclosing type and its ancestors:
    # declared (`@x : T`), from accessor macros, `initialize(@x)` params
    # and `@x = v` assignments (all ivar items).
    private def ivars(start : UInt32, prefix : String) : Array(CompletionItem)
      map = @typing.def_map
      ns = map.namespace_at(@state.id, start)
      class_var = prefix.starts_with?("@@")
      kind = class_var ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      found = {} of String => String?
      map.ancestors(ns).each do |anc|
        map[anc].members.each do |name, sites|
          next unless name.starts_with?(prefix) && sites.any? { |s| s.item.kind == kind }
          found[name] ||= sites.compact_map { |s| s.item.detail.try { |d| d.lchop(": ") } }.first?
        end
      end
      found.map { |name, detail| CompletionItem.new(name, CompletionKind::Field, detail: detail) }
    end

    # -- bare identifiers -------------------------------------------------------------

    private def identifiers(text : String, start : UInt32, offset : UInt32, prefix : String) : Array(CompletionItem)
      items = [] of CompletionItem
      seen = Set(String).new
      named_args(start, prefix).each { |i| items << i if seen.add?(i.label) }
      # Locals visible at the cursor (from the patched copy so that half
      # typed code still lowers).
      patched, at = patch(text, start, offset, PLACEHOLDER)
      _, state, scoped = patched_node(patched, at, offset)
      with_self = nil.as(Types::TyId?)
      inf = nil.as(Types::Infer?)
      stmt_items = [] of CompletionItem
      begin
        if state
          bodies = Bodies.new(state)
          if body = bodies.at(at)
            _, inf = @typing.infer_at_live(state, bodies, at) || {nil, nil}
            with_self = inf.try(&.with_self_at(at))
            body.visible_bindings(at).each do |b|
              next unless b.name.starts_with?(prefix) && b.name != PLACEHOLDER && seen.add?(b.name)
              # Type at the cursor (flow-sensitive), else the join of writes.
              detail = inf.try do |i|
                t = i.binding_type_at(b.id, at) || i.binding_type(b.id)
                @typing.table.unknown?(t) ? nil : @typing.table.to_s(t)
              end
              items << CompletionItem.new(b.name, CompletionKind::Variable, detail: detail, sort_text: "0#{b.name}")
            end
          end
          stmt_items = structure_snippets(text, start, offset, prefix, state.tree, scoped)
        end
        # Methods callable on self (instance or class side) and top-level defs.
        map = @typing.def_map
        ns = map.namespace_at(@state.id, start)
        # Inside `with x yield` blocks, calls without a receiver go to x.
        # Otherwise self is what inference sees here: the metaclass in
        # type bodies and `def self.x`, the instance in instance defs.
        self_t = with_self || inf.try(&.self_type_at(at)) || @typing.self_type(ns)
      ensure
        state.try(&.tree.dispose)
      end
      unless @typing.table.unknown?(self_t)
        allow_blocks = @options.snippets && @options.block_snippets && !call_continues_after?(text, offset)
        include_private = with_self.nil?
        method_items(self_t, prefix, include_private: include_private).each do |i|
          next unless seen.add?(i.label)
          item = i.copy_with(sort_text: "1#{i.sort_text}")
          if allow_blocks
            with_block(item, start, offset).each { |b| items << b }
          else
            items << item
          end
        end
        # Instance self: bare macro calls still reach the class's
        # macros (the compiler's `Call#lookup_macro`).
        if @typing.table[self_t].kind.named?
          method_items(@typing.table.metaclass(self_t), prefix, include_private: include_private).each do |i|
            next unless i.kind.macro?
            items << i.copy_with(sort_text: "1#{i.sort_text}") if seen.add?(i.label)
          end
        end
      end
      # Top-level defs and macros, then those of modules included at the
      # top level (`include Spec::Expectations`: `eq`, `be_nil`, ...).
      map.ancestors(Semantics::DefMap::PROGRAM).each do |anc|
        map[anc].members.each do |name, sites|
          next unless name.starts_with?(prefix) && !name.starts_with?("self.") && !seen.includes?(name)
          # `private def` at top level is file-private.
          site = sites.find { |s| (s.item.kind.def? || s.item.kind.macro?) && (!s.item.visibility.private? || s.file == @state.id) } || next
          seen << name
          sig = site.item.signature
          kind = site.item.kind.macro? ? CompletionKind::Macro : CompletionKind::Function
          items << CompletionItem.new(name, kind, detail: sig ? "#{name}#{sig}" : nil, documentation: Docs.for(map, site), sort_text: "2#{name}")
        end
      end
      KEYWORDS.each do |kw|
        items << CompletionItem.new(kw, CompletionKind::Keyword, sort_text: "3#{kw}") if kw.starts_with?(prefix) && seen.add?(kw)
      end
      stmt_items.reverse_each { |i| items.unshift(i) }
      do_snippet(text, start, offset, prefix).try { |i| items.unshift(i) }
      case_snippet(text, start, offset, prefix).try { |i| items.unshift(i) }
      items.first(MAX_ITEMS)
    end

    # -- `class|`, `if|` ------------------------------------------------------------

    alias Scope = StatementSite::Scope

    # Definition skeletons and where the compiler accepts them (checked
    # with Crystal 1.22: inside a def "can't define class inside def",
    # inside `if`/blocks "can't declare ... dynamically", an enum body
    # takes only `def`/`macro`).
    DEFINITION_SNIPPETS = {
      "class"      => {"class ${1:Name}\n\t$0\nend", [Scope::TopLevel, Scope::Type]},
      "module"     => {"module ${1:Name}\n\t$0\nend", [Scope::TopLevel, Scope::Type]},
      "struct"     => {"struct ${1:Name}\n\t$0\nend", [Scope::TopLevel, Scope::Type]},
      "enum"       => {"enum ${1:Name}\n\t$0\nend", [Scope::TopLevel, Scope::Type]},
      "lib"        => {"lib ${1:LibName}\n\t$0\nend", [Scope::TopLevel, Scope::Type]},
      "annotation" => {"annotation ${1:Name}\nend", [Scope::TopLevel, Scope::Type]},
      "def"        => {"def ${1:name}\n\t$0\nend", [Scope::TopLevel, Scope::Type, Scope::Enum]},
      "macro"      => {"macro ${1:name}\n\t$0\nend", [Scope::TopLevel, Scope::Type, Scope::Enum]},
    }

    # Control flow: anywhere a statement goes except enum and lib bodies.
    CONTROL_FLOW_SNIPPETS = {
      "if"     => "if ${1:condition}\n\t$0\nend",
      "unless" => "unless ${1:condition}\n\t$0\nend",
      "while"  => "while ${1:condition}\n\t$0\nend",
      "until"  => "until ${1:condition}\n\t$0\nend",
      "case"   => "case ${1:value}\nwhen ${2:pattern}\n\t$0\nend",
      "begin"  => "begin\n\t$1\nrescue ${2:ex}\n\t$0\nend",
    }

    # Snippets for keywords starting with the word, at a statement start
    # (`StatementSite`), each next to the plain keyword item. Reuses the
    # already-parsed patched tree from `identifiers` instead of reparsing.
    private def structure_snippets(
      text : String,
      start : UInt32,
      offset : UInt32,
      prefix : String,
      patched_tree : Syntax::Tree,
      scoped : TextRange?,
    ) : Array(CompletionItem)
      items = [] of CompletionItem
      return items unless @options.snippets && (@options.definition_snippets || @options.control_flow_snippets)
      return items if prefix.empty? || !prefix[0].lowercase?
      defs = @options.definition_snippets ? DEFINITION_SNIPPETS.select { |k, _| k.starts_with?(prefix) } : {} of String => {String, Array(Scope)}
      flow = @options.control_flow_snippets ? CONTROL_FLOW_SNIPPETS.select { |k, _| k.starts_with?(prefix) } : {} of String => String
      return items if defs.empty? && flow.empty?
      # If `patched_tree` was scoped to an enclosing def and the unpatched
      # file has an error before the def (either a real earlier error or an
      # enclosing class degraded by an unclosed keyword like `if`), fall back
      # to a full patched parse to match `StatementSite.at` exactly.
      scope = if scoped && StatementSite.error_before?(@state.tree.root, scoped.start, nil)
                StatementSite.at(text, start, offset)
              else
                StatementSite.scope(patched_tree, start, text, start, offset, PLACEHOLDER)
              end
      return items unless scope
      defs.each do |kw, (body, scopes)|
        items << structure_item(kw, body, start, offset) if scopes.includes?(scope)
      end
      unless scope.enum?
        flow.each { |kw, body| items << structure_item(kw, body, start, offset) }
      end
      items
    end

    private def structure_item(keyword : String, body : String, start : UInt32, offset : UInt32) : CompletionItem
      detail = body.gsub(/\$\{\d+:([^}]*)\}/, "\\1").gsub(/\$\d/, "").gsub("\n\t", " … ").gsub('\n', ' ').squeeze(' ')
      CompletionItem.new(keyword, CompletionKind::Snippet, detail: detail, sort_text: "3#{keyword}",
        insert_text: body, edit_range: TextRange.new(start, offset), filter_text: keyword,
        snippet: true, adjust_indent: true)
    end

    # -- `case x` / `in|` --------------------------------------------------------------

    # Most branches a case snippet writes.
    MAX_BRANCHES = 30

    # Every branch missing from the `case` around the word `i`/`in` or
    # `w`/`when` at the start of a line, from the subject's type. The word
    # is replaced by `in <placeholder>` in a copy, so the clause parses
    # whatever was typed; the subject is inferred there.
    private def case_snippet(text : String, start : UInt32, offset : UInt32, prefix : String) : CompletionItem?
      return nil unless @options.snippets && @options.case_snippets
      keyword = if !prefix.empty? && "in".starts_with?(prefix)
                  "in"
                elsif !prefix.empty? && "when".starts_with?(prefix)
                  "when"
                else
                  return nil
                end
      return nil unless StatementSite.rest_blank?(text, offset)
      line_start = Syntax::Scan.line_start(text, start)
      return nil unless text.byte_slice(line_start, start - line_start).strip.empty?
      patched = Syntax::TextEdit.new(TextRange.new(start, offset), "#{keyword} #{PLACEHOLDER}").apply(text)
      PatchedParse.with_tree(@state, patched, start, start, offset) do |tree, _|
        at = start + keyword.bytesize + 1
        leaf = tree.node_at(at, at + PLACEHOLDER.bytesize)
        clause = leaf.try(&.parent)
        case_node = clause.try(&.parent)
        return nil unless clause && case_node && case_node.kind.case? && (clause.kind.in? || clause.kind.when?)
        subject = case_node.field(Syntax::Field::Cond) || return nil
        # `in` needs every clause to be `in` (the compiler: "expected
        # 'when', not 'in'"), and the same for `when`.
        others = case_node.named_children.select { |c| (c.kind.in? || c.kind.when?) && c.range != clause.range }
        return nil if keyword == "in" && others.any?(&.kind.when?)
        return nil if keyword == "when" && others.any?(&.kind.in?)
        written = others.flat_map { |c| c.fields(Syntax::Field::Cond).select(&.named?).map(&.text) }.to_set
        state = FileState.new(@state.id, @state.uri, @state.revision ^ 0x1000_0000_0000_0000_u64, @state.version, tree)
        bodies = Bodies.new(state)
        _, inf = @typing.infer_at_live(state, bodies, subject.start_byte) || return nil
        body = bodies.at(subject.start_byte) || return nil
        expr = body.find_expr(subject.range) { |e| !e.kind.seq? } || return nil
        t = inf.type_of(expr.id)
        return nil if @typing.table.unknown?(t)
        branches = case_branches(t) || return nil
        missing = branches.reject { |b| written.includes?(b) }
        return nil if missing.empty? || missing.size > MAX_BRANCHES
        # Relative to the line: the client adds its indent to every line
        # (`insertTextMode: adjustIndentation`, Neovim's `vim.snippet` does
        # the same) and turns `\t` into its indent unit.
        snippet = String.build do |io|
          missing.each_with_index do |b, k|
            io << '\n' if k > 0
            io << keyword << ' ' << b.gsub('$', "\\$") << "\n\t$" << (k + 1 == missing.size ? 0 : k + 1)
          end
        end
        CompletionItem.new("#{keyword} … (#{missing.size} missing)", CompletionKind::Snippet,
          detail: missing.join(", "), sort_text: "00#{keyword}", insert_text: snippet,
          edit_range: TextRange.new(start, offset), filter_text: keyword, snippet: true, adjust_indent: true)
      end
    end

    # Branch patterns covering *t*, or nil when the type can't be covered
    # exhaustively: `.member?` for a plain enum alone; for unions each
    # member: `nil`, `true`/`false`, enum members as paths (`.red?` fails
    # on the other members), every concrete subtype of an abstract class,
    # else the type itself. `@[Flags]` enums can't be covered.
    private def case_branches(t : Types::TyId) : Array(String)?
      table = @typing.table
      members = table.members(t)
      if members.size == 1
        m = table[members[0]]
        if m.kind.named? && (id = m.def_id) && @typing.def_map[id].kind.enum?
          return enum_members(id).try &.map { |n| ".#{n.underscore}?" }
        end
      end
      branches = [] of String
      members.each do |m|
        if table.nil_type?(m)
          branches << "nil"
          next
        end
        mt = table[m]
        return nil unless mt.kind.named? || mt.kind.metaclass?
        if mt.kind.named? && (id = mt.def_id)
          info = @typing.def_map[id]
          case
          when info.full_name == "Bool"
            branches << "true" << "false"
            next
          when info.kind.enum?
            names = enum_members(id) || return nil
            names.each { |n| branches << "#{info.full_name}::#{n}" }
            next
          when abstract_type?(id) && mt.args.empty?
            subs = concrete_descendants(id)
            return nil if subs.empty?
            subs.each { |s| branches << @typing.def_map[s].full_name }
            next
          end
        end
        branches << table.to_s(m)
      end
      branches.uniq
    end

    # Members of enum *id*, nil for `@[Flags]` enums.
    private def enum_members(id : Semantics::TypeId) : Array(String)?
      info = @typing.def_map[id]
      return nil if info.sites.any? { |s| s.item.annotations.any? { |a| a == "Flags" || a == "::Flags" } }
      names = [] of String
      info.sites.each do |s|
        s.item.children.each { |c| names << c.name if c.kind.constant? }
      end
      names.uniq!
      names.empty? ? nil : names
    end

    private def abstract_type?(id : Semantics::TypeId) : Bool
      @typing.def_map.abstract?(id)
    end

    # Classes below abstract *id* that cover it: each concrete class whose
    # superclasses up to *id* are all abstract (a concrete class covers
    # its own subclasses), in declaration order. Generic ones are left
    # out (no pattern without type arguments).
    private def concrete_descendants(id : Semantics::TypeId) : Array(Semantics::TypeId)
      map = @typing.def_map
      map.descendants(id).select do |d|
        info = map[d]
        next false unless (info.kind.class? || info.kind.struct?) && !abstract_type?(d) && info.type_params.empty?
        sup = map.superclass(d)
        while sup && sup != id
          break unless abstract_type?(sup)
          sup = map.superclass(sup)
        end
        sup == id
      end
    end

    # -- `xs.each do|` ----------------------------------------------------------------

    # `do |${1:x}|\n\t$0\nend` for the word `d`/`do` after a call on the
    # same line that takes a block. The block parameters come from the
    # called def (as block snippets); a call that resolves to defs none of
    # which takes a block gets nothing, an unknown call a plain
    # `do ... end`. The word is replaced by `do\nend` in a copy, so the
    # parser attaches the block to the call it would bind to (`foo bar do`
    # binds to `foo`).
    private def do_snippet(text : String, start : UInt32, offset : UInt32, prefix : String) : CompletionItem?
      return nil unless @options.snippets && @options.do_snippet
      return nil if prefix.empty? || !"do".starts_with?(prefix)
      return nil unless StatementSite.rest_blank?(text, offset)
      # Something before the word on its line, separated by a space.
      return nil unless start > 0 && text.byte_at(start - 1).chr.in?(' ', '\t')
      line_start = Syntax::Scan.line_start(text, start)
      return nil if text.byte_slice(line_start, start - line_start).strip.empty?
      patched = Syntax::TextEdit.new(TextRange.new(start, offset), "do\nend").apply(text)
      PatchedParse.with_tree(@state, patched, start, start, offset) do |tree, _|
        state = FileState.new(@state.id, @state.uri, @state.revision ^ 0x2000_0000_0000_0000_u64, @state.version, tree)
        block = tree.node_at(start, start + 2)
        while (b = block) && !(b.kind.block? && b.start_byte == start)
          block = b.parent
        end
        call_node = block.try(&.parent)
        return nil unless call_node && (call_node.kind.call? || call_node.kind.implicit_object_call?)
        return nil unless call_node.field(Syntax::Field::Block).try(&.start_byte) == start
        names = do_block_params(state, call_node)
        return nil if names.nil?
        fallback = %w(x y z w)
        params = names.map_with_index { |n, k| "${#{k + 1}:#{n || fallback[k]? || "x#{k}"}}" }
        bar = params.empty? ? "" : " |#{params.join(", ")}|"
        CompletionItem.new("do", CompletionKind::Snippet, detail: "do#{bar.gsub(/\$\{\d+:([^}]*)\}/, "\\1")} ... end",
          sort_text: "00do", insert_text: "do#{bar}\n\t$0\nend", edit_range: TextRange.new(start, offset),
          filter_text: "do", snippet: true, adjust_indent: true)
      end
    end

    # Block parameter names for the call's resolved defs: those of the
    # first def that takes a block (`[] of String?` when it takes one of
    # unknown arity); `[]` (plain `do`) when the call is unknown; nil when
    # every resolved def has no block.
    private def do_block_params(state : FileState, call_node : Syntax::Node) : Array(String?)?
      bodies = Bodies.new(state)
      _, inf = @typing.infer_at_live(state, bodies, call_node.start_byte) || return [] of String?
      body = bodies.at(call_node.start_byte) || return [] of String?
      call = body.find_expr(call_node.range, &.kind.call?) || return [] of String?
      res = inf.resolutions[call.id]? || inf.resolve_call(call)
      sites = res.candidates.empty? ? res.family.map(&.site) : res.matches.map(&.site)
      return [] of String? if sites.empty?
      # Macros may take `&block`: not knowable from the signature alone.
      return [] of String? if sites.any?(&.item.kind.macro?)
      sites.each do |s|
        names = @typing.block_param_names(s, implicit: true)
        return names if names
      end
      # The body yields a splat, so its text has no arity; the summary
      # that types the yield does (`delegate each_with_index` → two).
      arity = inf.block_arity(res)
      arity ? Array(String?).new(arity, nil) : nil
    end

    # `name:` for parameters of the enclosing call's viable overloads that
    # are not given yet. Only at the start of an argument.
    private def named_args(start : UInt32, prefix : String) : Array(CompletionItem)
      ctx = CallContext.find(@state.text, start) || return [] of CompletionItem
      arg_text = @state.text.byte_slice(ctx.arg_start, start - ctx.arg_start)
      return [] of CompletionItem unless arg_text.strip.empty?
      matches = SignatureHelp.new(@state, @typing).viable_matches(start) || return [] of CompletionItem
      items = [] of CompletionItem
      seen = Set(String).new
      matches.each do |m|
        m.site.item.signature.try &.params.each do |p|
          next unless p.kind.positional?
          name = p.call_name || next
          next unless name.starts_with?(prefix) && !ctx.given_names.includes?(name)
          next unless seen.add?(name)
          items << CompletionItem.new("#{name}:", CompletionKind::Variable, detail: p.to_s,
            sort_text: "00#{name}", insert_text: "#{name}: ")
        end
      end
      items
    end

    KEYWORDS = %w(def end if elsif else unless while until case when in then do begin rescue ensure
      return next break yield self nil true false class module struct enum lib macro require
      include extend private protected abstract alias annotation as typeof uninitialized)

    # -- helpers ------------------------------------------------------------------------

    private def call_continues_after?(text : String, offset : UInt32) : Bool
      bytes = text.to_slice
      i = offset.to_i32
      while i < bytes.size && (bytes[i] == ' '.ord || bytes[i] == '\t'.ord)
        i += 1
      end
      return false if i >= bytes.size
      b = bytes[i]
      return true if b == '{'.ord || b == '('.ord
      if b == 'd'.ord && i + 1 < bytes.size && bytes[i + 1] == 'o'.ord
        after = i + 2 < bytes.size ? bytes[i + 2].unsafe_chr : nil
        return after.nil? || !(after.alphanumeric? || after == '_' || after == '?' || after == '!')
      end
      false
    end

    private def word_start(text : String, offset : UInt32) : UInt32
      i = offset
      while i > 0
        c = text.byte_at(i - 1).chr
        break unless c.alphanumeric? || c == '_' || c == '@' || c == '?' || c == '!'
        i -= 1
      end
      i
    end

    # Replaces the partial word `[start, offset)` with *placeholder*.
    private def patch(text : String, start : UInt32, offset : UInt32, placeholder : String) : {String, UInt32}
      patched = Syntax::TextEdit.new(TextRange.new(start, offset), placeholder).apply(text)
      {patched, start}
    end

    # Parses the patched text and finds the node holding the placeholder.
    private def patched_node(patched : String, at : UInt32, edit_end : UInt32 = at) : {Syntax::Node?, FileState?, TextRange?}
      tree, scoped = PatchedParse.parse(@state, patched, at, at, edit_end)
      state = FileState.new(@state.id, @state.uri, @state.revision ^ 0x8000_0000_0000_0000_u64, @state.version, tree)
      leaf = tree.node_at(at, at + 1)
      # The placeholder is the method name of the nearest call above it
      # (`implicit_object_call` for `&.|` and `when .|`).
      call = leaf
      depth = 0
      while (c = call) && depth < 4
        break if placeholder_call?(c, at)
        call = c.parent
        depth += 1
      end
      # No match: don't fall back to an unrelated enclosing call (for
      # `xs.map(&.|)` that was `xs.map`, offering Array's methods).
      call = nil if call && !placeholder_call?(call, at)
      {call, state, scoped}
    end

    # Is *n* a call whose method name is the placeholder at *at*? The
    # method token of an `implicit_object_call` includes its dot.
    private def placeholder_call?(n : Syntax::Node, at : UInt32) : Bool
      start = n.field(Syntax::Field::Method).try(&.start_byte) || return false
      if n.kind.implicit_object_call?
        start == at - 1
      else
        (n.kind.call? || n.kind.assign_call?) && start == at
      end
    end
  end
end

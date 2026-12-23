require "../types"
require "../macros"
require "./locals"
require "./macro_types"

module ClearLS::IDE
  # Type inference results for the bodies of one file revision, plus a
  # loader that parses other files' defs on demand (for yield summaries).
  #
  # One `Typing` per (DefMap generation): the TypeTable and caches are
  # rebuilt when declarations change.
  class Typing
    # Process-wide bounded LRU cache of parsed def-range CSTs, full trees,
    # and closed-file source texts. View-independent, so every live `Typing`
    # shares one bounded pool instead of duplicating stdlib/shard parses.
    class SourceCache
      MAX_TREES      = 256
      MAX_FULL_TREES =   8
      MAX_TEXTS      = 128

      @trees = {} of {FileId, UInt64, TextRange} => Syntax::Tree
      @full_trees = {} of FileId => Syntax::Tree
      @texts = {} of FileId => String
      @parser = Syntax::Parser.new
      @max_trees : Int32
      @max_full_trees : Int32
      @max_texts : Int32

      def initialize(@max_trees : Int32 = MAX_TREES, @max_full_trees : Int32 = MAX_FULL_TREES, @max_texts : Int32 = MAX_TEXTS)
      end

      def parse(src : String) : Syntax::Tree
        @parser.parse(src)
      end

      def full_tree(file : FileId, vfs : VFS) : Syntax::Tree?
        if state = vfs.file?(vfs.uri(file))
          return state.tree
        end
        if cached = @full_trees.delete(file)
          @full_trees[file] = cached
          return cached
        end
        text = file_text(file, vfs) || return nil
        tree = @parser.parse(text)
        if @max_full_trees > 0
          @full_trees.shift if @full_trees.size >= @max_full_trees
          @full_trees[file] = tree
        end
        tree
      end

      def parsed_range(key : {FileId, UInt64, TextRange}, text : String) : Syntax::Tree
        if cached = @trees.delete(key)
          @trees[key] = cached
          return cached
        end
        r = key[2]
        tree = @parser.parse_ranges(text, [r])
        if tree.has_error?
          gaps = macro_blocks(tree.root)
          (1..gaps.size).each do |n|
            ranges = [] of TextRange
            start = r.start
            gaps.first(n).each do |g|
              ranges << TextRange.new(start, g.start) if g.start > start
              start = g.end
            end
            ranges << TextRange.new(start, r.end) if r.end > start
            gapped = @parser.parse_ranges(text, ranges)
            if gapped.has_error?
              gapped.dispose
              next
            end
            tree.dispose
            tree = gapped
            break
          end
        end
        if @max_trees > 0
          @trees.shift if @trees.size >= @max_trees
          @trees[key] = tree
        end
        tree
      end

      def file_text(file : FileId, vfs : VFS) : String?
        if cached = @texts.delete(file)
          @texts[file] = cached
          return cached
        end
        path = VFS.path_for(vfs.uri(file)) || return nil
        return nil unless File.file?(path)
        text = File.read(path)
        if @max_texts > 0
          @texts.shift if @texts.size >= @max_texts
          @texts[file] = text
        end
        text
      rescue IO::Error
        nil
      end

      def evict_file(file : FileId) : Nil
        @trees.reject! { |(fid, _, _), _| fid == file }
        @full_trees.delete(file)
        @texts.delete(file)
      end

      def memory_stats
        texts_bytes = 0_i64
        @texts.each_value { |t| texts_bytes += t.bytesize }
        {
          trees:       @trees.size,
          full_trees:  @full_trees.size,
          texts_count: @texts.size,
          texts_bytes: texts_bytes,
        }
      end

      # Outermost macro blocks and statements under *node*, in order.
      # `{{ }}` stays: `Items::Lower` parses it as part of the text.
      private def macro_blocks(node : Syntax::Node) : Array(TextRange)
        found = [] of TextRange
        node.walk do |n|
          k = n.kind
          if k.macro_if? || k.macro_unless? || k.macro_begin? || k.macro_for? || k.macro_statement? || k.macro_verbatim?
            found << n.range
            false
          else
            true
          end
        end
        found
      end
    end

    getter table : Types::TypeTable
    getter def_map : Semantics::DefMap
    getter sources : SourceCache

    MAX_TREES   = 256
    MAX_RESULTS = 256
    # By file, revision and body range (bounded LRU). Not the start alone:
    # a file body starts where its first item does, so a file opening with
    # `def` would share the def's entry.
    @results = {} of {FileId, UInt64, TextRange} => Types::InferResult
    @max_results : Int32

    getter summaries : Types::Summaries

    getter crystal_version : String?

    def initialize(
      @def_map : Semantics::DefMap,
      @vfs : VFS,
      @crystal_version : String? = nil,
      @max_results : Int32 = MAX_RESULTS,
      @sources : SourceCache = SourceCache.new,
    )
      @table = Types::TypeTable.new(@def_map)
      @summaries = Types::Summaries.new(@table)
      vfs = @vfs
      @summaries.revision_of = ->(id : FileId) { vfs.revision_of(id) }
      @summaries.fingerprint_of = ->(id : FileId, rev : UInt64, r : TextRange) { range_fingerprint(id, rev, r) }
    end

    # What a references search needs from one call: where its name is,
    # how it resolved, and the targets (`{file, name start}` of each
    # matched def). `resolved` is false when inference never evaluated
    # the call.
    record CallFact, name_range : TextRange, resolved : Bool, kind : Types::ResolutionKind,
      targets : Array({Int32, UInt32}), has_receiver : Bool,
      named_args : Array({String, TextRange}) = [] of {String, TextRange},
      init_targets : Array({Int32, UInt32}) = [] of {Int32, UInt32}

    alias BodyCalls = Hash(String, Array(CallFact))

    # Call facts per file (latest revision only) and body range. A few
    # bytes per call (Marten's 89k calls: ~13 MB), against ~100 KB per
    # body for a kept `Infer`: the background warm-up fills these, not
    # `@results`.
    @call_facts = {} of FileId => {UInt64, Hash(TextRange, BodyCalls)}
    # Files whose every body has been populated in `@call_facts` at the
    # recorded revision (e.g. by background warm-up), allowing `References`
    # to scan call facts directly without re-parsing the file from disk.
    @call_facts_complete = {} of FileId => UInt64

    def mark_call_facts_complete(file : FileId, revision : UInt64) : Nil
      @call_facts_complete[file] = revision
    end

    # When *file* has complete `@call_facts` for its current VFS revision,
    # yields every `CallFact` matching any name in *names* and returns true.
    # Returns false when the file is not completely cached at the current rev.
    def each_complete_call_fact(file : FileId, names : Array(String), & : CallFact ->) : Bool
      rev = @vfs.current_revision_of(file)
      return false if rev == 0_u64 || @call_facts_complete[file]? != rev
      entry = @call_facts[file]?
      return true unless entry && entry[0] == rev
      entry[1].each_value do |calls|
        names.each do |n|
          calls[n]?.try &.each { |c| yield c }
        end
      end
      true
    end

    # Calls of the body containing *offset*, by name; computed once per
    # file revision (from a cached `Infer` when there is one).
    def call_facts(state : FileState, bodies : Bodies, offset : UInt32) : {HIR::Body, BodyCalls}?
      body = bodies.at(offset) || return nil
      {body, body_call_facts(state, body)}
    end

    # Calls of *body* (one of *state*'s `Bodies`), by name.
    def body_call_facts(state : FileState, body : HIR::Body) : BodyCalls
      rev, per_body = @call_facts[state.id]?.try { |e| e[0] == state.revision ? e : nil } ||
                      (@call_facts[state.id] = {state.revision, {} of TextRange => BodyCalls})
      if calls = per_body[body.range]?
        return calls
      end
      inf = @results[{state.id, state.revision, body.range}]? || run(state, body).to_result
      calls = BodyCalls.new
      body.exprs.each do |e|
        next unless e.kind.call?
        name = e.name || next
        nr = e.name_range || next
        res = inf.resolutions[e.id]?
        targets = res ? res.matches.map { |m| {m.site.file.value.to_i32, m.site.item.name_range.start} } : [] of {Int32, UInt32}
        # `Foo.new(...)` reaching `initialize`: its named arguments name
        # initialize's params (record fields).
        inits = inf.initialize_resolution(e).try &.matches.map { |m| {m.site.file.value.to_i32, m.site.item.name_range.start} }
        kind = res.try(&.kind) || Types::ResolutionKind::Unresolved
        named = e.named_args.compact_map { |(n, v)| named_key_range(state, body.expr(v), n) }
        (calls[name] ||= [] of CallFact) << CallFact.new(nr, !res.nil?, kind, targets, !e.receiver.nil?, named, inits || [] of {Int32, UInt32})
      end
      per_body[body.range] = calls
    end

    # The `k` of `k: v` written before the value *v* (named argument).
    private def named_key_range(state : FileState, v : HIR::Expr, name : String) : {String, TextRange}?
      text = state.text
      i = v.range.start.to_i
      while i > 0 && text.byte_at(i - 1).unsafe_chr.whitespace?
        i -= 1
      end
      return nil unless i > 0 && text.byte_at(i - 1) == ':'.ord
      stop = i - 1
      start = stop - name.bytesize
      return nil unless start >= 0 && text.byte_slice(start, name.bytesize) == name
      {name, TextRange.new(start.to_u32, stop.to_u32)}
    end

    # Cached inference result for the body containing *offset* in *state*.
    def infer_at(state : FileState, bodies : Bodies, offset : UInt32) : {HIR::Body, Types::InferResult}?
      body = bodies.at(offset) || return nil
      {body, infer_body(state, body)}
    end

    # Live, uncached `Types::Infer` solver for the body containing *offset*
    # (patched copies in completion/signature help, or callers that replay
    # `env_before`/`binding_type_at`/`resolve_call`).
    def infer_at_live(state : FileState, bodies : Bodies, offset : UInt32) : {HIR::Body, Types::Infer}?
      body = bodies.at(offset) || return nil
      {body, run(state, body)}
    end

    # Cached inference of *body* (one of *state*'s `Bodies`), stored as an
    # immutable `Types::InferResult` (dropping transient solver state) and
    # bounded by an LRU. The summaries it read are kept with it: an edit
    # that drops one of them drops the result (`#invalidate_summaries`),
    # even in a file this one only calls into.
    def infer_body(state : FileState, body : HIR::Body) : Types::InferResult
      key = {state.id, state.revision, body.range}
      if cached = @results.delete(key)
        @results[key] = cached
        return cached
      end
      inf, reads = @summaries.open_scope { run(state, body) }
      res = inf.to_result
      if @max_results > 0
        if @results.size >= @max_results
          if evicted = @results.shift?
            @result_reads.delete(evicted[0])
          end
        end
        @results[key] = res
        @result_reads[key] = reads
      end
      res
    end

    # Summaries each cached `@results` entry read (`set` is empty after
    # `#evict_file` drops its entry).
    @result_reads = {} of {FileId, UInt64, TextRange} => Set(Types::Summaries::Read)

    # Drops cached inference results for *file* (e.g. after `didChange` or
    # `didClose`) so stale revisions do not linger in `@results`.
    def evict_file(file : FileId, keep_revision : UInt64? = nil) : Nil
      @result_reads.reject! { |(fid, rev, _), _| fid == file && rev != keep_revision }
      @results.reject! { |(fid, rev, _), _| fid == file && rev != keep_revision }
      if keep_revision
        if (cf = @call_facts[file]?) && cf[0] != keep_revision
          @call_facts.delete(file)
        end
        if @call_facts_complete[file]? != keep_revision
          @call_facts_complete.delete(file)
        end
      else
        @call_facts.delete(file)
        @call_facts_complete.delete(file)
      end
    end

    private def run(state : FileState, body : HIR::Body) : Types::Infer
      # A file body spans every namespace of the file; its own namespace
      # is the program (code inside `class Foo ... end` gets Foo through
      # `type_body_ns`). `namespace_at(0)` would pick a type declared at
      # the start of the file.
      is_def = body_is_def?(state, body)
      ns = is_def ? @def_map.namespace_at(state.id, body.range.start) : Semantics::DefMap::PROGRAM
      info = @def_map[ns]
      self_t = self_type(ns)
      # A def's own `forall` vars are type params inside it (not for the
      # file body, which may start at a leading def).
      free = [] of String
      if is_def && (node = state.tree.node_at(body.range.start, body.range.start + 1))
        while n = node
          if n.kind.method_def?
            n.field(Syntax::Field::Forall).try { |f| free.concat(f.named_children.map(&.text)) }
            if recv = n.fields(Syntax::Field::ClassNode).find(&.named?)
              if recv.text != "self"
                if resolved = @def_map.lookup_path(recv.text, ns)
                  ns = resolved
                  info = @def_map[ns]
                  self_t = self_type(ns)
                end
              end
              # `def self.x` / `def Foo.x`: self is the metaclass.
              self_t = @table.metaclass(self_t) unless @table.unknown?(self_t)
            end
            break
          end
          node = n.parent
        end
      end
      ctx = Types::DefContext.new(ns, self_t, info.type_params + free)
      inf = Types::Infer.new(body, ctx, @table)
      inf.source_loader = ->(site : Semantics::Site) { def_node(site) }
      inf.summaries = @summaries
      inf.current_def = def_site(state, ns, body.range)
      inf.macro_expander = ->(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) do
        expand_macro(site, call, file, locals, scope)
      end
      inf.def_body_expander = ->(site : Semantics::Site, def_node : Syntax::Node, owner_ns : Semantics::TypeId, scope : Types::TyId, bindings : Hash(String, Types::TyId)?) do
        expand_def_body(site, def_node, owner_ns, scope, bindings)
      end
      unless is_def
        # File-level body: inside `class Foo ... end` self is `Foo.class`.
        file = state.id
        inf.type_body_self = ->(offset : UInt32) do
          tns = @def_map.namespace_at(file, offset)
          tns == Semantics::DefMap::PROGRAM ? nil.as(Types::TyId?) : @table.metaclass(self_type(tns)).as(Types::TyId?)
        end
        inf.type_body_ns = ->(offset : UInt32) { @def_map.namespace_at(file, offset) }
      end
      inf.file = state.id
      inf.with_tree(state.tree).run
    end

    # -- macro expansion (issue #25, stage 2) -------------------------------

    private class MacroHost < Macros::Host
      include ConstantStager

      getter staged_constants : Hash({Semantics::TypeId, String}, Macros::Value) = {} of {Semantics::TypeId, String} => Macros::Value

      def initialize(
        @typing : Typing,
        @locals : Set(String),
        @scope : Types::TyId,
        @owner_ns : Semantics::TypeId? = nil,
        @def_node : Syntax::Node? = nil,
        @bindings : Hash(String, Types::TyId)? = nil,
      )
      end

      def local?(name : String) : Bool
        @locals.includes?(name)
      end

      def flag?(name : String) : Bool?
        @typing.def_map.flags.includes?(name)
      end

      def crystal_version : String?
        @typing.crystal_version
      end

      # `@type` is the expansion scope's instance type.
      def at_type : Macros::Value?
        return nil if @typing.table[@scope].kind.unknown?
        Macros::TypeNodeV.new(type_ref(@scope))
      end

      def at_top_level : Macros::Value?
        Macros::TypeNodeV.new(type_ref(@typing.table.named(Semantics::DefMap::PROGRAM)))
      end

      def at_def : Macros::Value?
        @def_node.try { |n| Macros::NodeV.new(n, "Def") }
      end

      def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
        return nil if @typing.table[@scope].kind.unknown?
        MacroTypeRef.resolve(@typing.table, @typing.def_map, node_loader, text, @scope,
          owner_ns: @owner_ns, bindings: @bindings, staged: @staged_constants, file_path: file_path_loader)
      end

      private def type_ref(ty : Types::TyId) : Macros::TypeRef
        MacroTypeRef.new(@typing.table, @typing.def_map, node_loader, ty, file_path: file_path_loader)
      end

      private def node_loader : Semantics::Site -> Syntax::Node?
        ->(site : Semantics::Site) { @typing.def_node(site) }
      end

      private def file_path_loader : FileId -> String?
        ->(file : FileId) { @typing.file_path(file) }
      end
    end

    MAX_EXPANSIONS = 4096
    # Expansion texts by (macro site, macro file revision, call text,
    # caller locals occurring in it, expansion scope); failures are cached as
    # nil. Bounded FIFO like `@trees`.
    @expansions = {} of {Int32, UInt32, UInt64, String, Array(String), Int32} => Macros::Result

    # Expansion text for the macro call *call* resolved to *site*, or
    # nil on failure. *scope* is the expansion scope (the receiver's
    # instance type for `Di[...]` calls, else the caller's self type):
    # `@type` and path resolution in the macro body see it.
    def expand_macro(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) : String?
      expansion_result(site, call, file, locals, scope).text
    end

    # Same as `expand_macro` but returns the whole `Macros::Result`,
    # failure details included (the probe needs them).
    def expansion_result(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) : Macros::Result
      rev = @vfs.revision_of(site.file)
      call_locals = Set(String).new
      call.walk do |n|
        call_locals << n.text if n.kind.identifier? && locals.includes?(n.text)
        true
      end
      key = {site.file.value.to_i32, site.item.range.start, rev, call.text, call_locals.to_a.sort, scope.value}
      @expansions.fetch(key) do
        @expansions.shift if @expansions.size >= MAX_EXPANSIONS
        @expansions[key] = run_expansion(site, call, file, locals, scope)
      end
    end

    private def run_expansion(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) : Macros::Result
      node = macro_node(site) ||
             return Macros::Result.new(nil, Macros::Failure.new("macro def not found", nil, false))
      host = MacroHost.new(self, locals, scope)
      path = file.try { |f| VFS.path_for(@vfs.uri(f)) } || ""
      Macros::Expander.new(host).expand(node, call, path)
    end

    MAX_DEF_BODY_EXPANSIONS =   2048
    DEF_BODY_STEP_LIMIT     = 20_000
    DEF_BODY_MAX_OUTPUT     = 64 * 1024
    # Expanded `def ... end` texts for inline def-body macros, keyed by
    # (file, item object_id, file revision, scope TyId, sorted bindings);
    # failures cache as nil so unsupported/budget-capped bodies fail closed fast.
    @def_body_expansions = {} of {Int32, UInt64, UInt64, Int32, Array({String, Int32})} => String?

    def expand_def_body(
      site : Semantics::Site,
      def_node : Syntax::Node,
      owner_ns : Semantics::TypeId,
      scope : Types::TyId,
      bindings : Hash(String, Types::TyId)? = nil,
    ) : String?
      rev = @vfs.revision_of(site.file)
      bkey = if bindings && !bindings.empty?
               bindings.map { |k, v| {k, v.value} }.sort_by!(&.[0])
             else
               [] of {String, Int32}
             end
      key = {site.file.value.to_i32, site.item.object_id, rev, scope.value, bkey}
      @def_body_expansions.fetch(key) do
        @def_body_expansions.shift if @def_body_expansions.size >= MAX_DEF_BODY_EXPANSIONS
        host = MacroHost.new(self, Set(String).new, scope, owner_ns: owner_ns, def_node: def_node, bindings: bindings)
        path = VFS.path_for(@vfs.uri(site.file)) || ""
        res = Macros::Expander.new(host, step_limit: DEF_BODY_STEP_LIMIT, max_output: DEF_BODY_MAX_OUTPUT)
          .expand_def_body(def_node, path)
        @def_body_expansions[key] = res.text
      end
    end

    # The `macro_def` node spanning the macro's site, in its file (open
    # buffer or saved text; the def-range parse cache is reused).
    private def macro_node(site : Semantics::Site) : Syntax::Node?
      if site.item.origin.macro? && !site.item.exact_source? && (exp = site.item.expansion)
        node = @def_map.expansions.node_at(exp[0], exp[1])
        return node if node && node.kind.macro_def?
        return nil
      end
      r = site.item.range
      if state = @vfs.file?(@vfs.uri(site.file))
        if node = macro_node_at(state.tree, r)
          return node
        end
        return nil if r.end > state.text.bytesize
        macro_node_at(parsed_range({site.file, state.revision, r}, state.text), r)
      else
        text = file_text(site.file) || return nil
        return nil if r.end > text.bytesize
        macro_node_at(parsed_range({site.file, 0_u64, r}, text), r)
      end
    end

    private def macro_node_at(tree : Syntax::Tree, r : TextRange) : Syntax::Node?
      node = tree.node_at(r.start, r.end)
      while n = node
        return n if n.kind.macro_def? && n.range == r
        node = n.parent
      end
      nil
    end

    # The DefMap site of the def whose body spans *range*.
    private def def_site(state : FileState, ns : Semantics::TypeId, range : TextRange) : Semantics::Site?
      @def_map[ns].members.each_value do |sites|
        sites.each { |s| return s if s.file == state.id && s.item.range == range && s.item.kind.def? }
      end
      nil
    end

    private def body_is_def?(state : FileState, body : HIR::Body) : Bool
      node = state.tree.node_at(body.range.start, body.range.end) || return false
      node.kind.method_def? || node.kind.abstract_method_def?
    end

    def file_path(file : FileId) : String?
      VFS.path_for(@vfs.uri(file))
    end

    def constant_type(site : Semantics::Site, owner : Semantics::TypeId) : Types::TyId
      Types::Infer.constant_type(@def_map, @table, site, owner,
        summaries: @summaries,
        source_loader: ->(s : Semantics::Site) { def_node(s) },
        macro_expander: ->(s : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) do
          expand_macro(s, call, file, locals, scope)
        end,
        def_body_expander: ->(s : Semantics::Site, node : Syntax::Node, owner_ns : Semantics::TypeId, scope : Types::TyId, bindings : Hash(String, Types::TyId)?) do
          expand_def_body(s, node, owner_ns, scope, bindings)
        end)
    end

    def ivar_type(owner : Semantics::TypeId?, name : String, class_var : Bool, ctx : Types::DefContext) : Types::TyId
      Types::Infer.ivar_type(@def_map, @table, owner, name, class_var, ctx,
        summaries: @summaries,
        source_loader: ->(site : Semantics::Site) { def_node(site) },
        macro_expander: ->(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) do
          expand_macro(site, call, file, locals, scope)
        end,
        def_body_expander: ->(site : Semantics::Site, node : Syntax::Node, owner_ns : Semantics::TypeId, scope : Types::TyId, bindings : Hash(String, Types::TyId)?) do
          expand_def_body(site, node, owner_ns, scope, bindings)
        end)
    end

    def self_type(ns : Semantics::TypeId) : Types::TyId
      return @table.unknown if ns == Semantics::DefMap::PROGRAM
      info = @def_map[ns]
      if info.kind.module? || info.kind.lib?
        # Instance methods of a module run on includers: unknown self, but
        # its own methods are still found via `extend self`-style lookups.
        return @table.named(ns, info.type_params.map { |p| @table.type_param(p) })
      end
      @table.named(ns, info.type_params.map { |p| @table.type_param(p) })
    end

    # CST node of the def at *site*. Open files use their tree; other files
    # are read and only the def's own byte range is parsed (included
    # ranges), so summarising `String.new` does not parse all of string.cr.
    #
    # A def inside a declaration-level macro block has no node in an open
    # file's tree (the block is `macro_content`): its range is parsed from
    # the buffer's text like a closed file's.
    # The macro that generated a def: the accessor or `record` call
    # around a macro-origin item (`property`). A compiler fact points at
    # the code that expanded it: a macro call (`make_greet`), or `include
    # Hook` / `extend Hook` for the module's hook (`Hook.included`). Nil
    # when there is none (`{% for %}` in a class).
    def generator(site : Semantics::Site) : String?
      item = site.item
      return nil unless item.origin.macro? || item.origin.compiler?
      if item.origin.macro?
        # User-written declarations inside `{{ yield }}` belong to source,
        # not to the enclosing macro call.
        return nil if item.exact_source?
        if exp = item.expansion
          return @def_map.expansions[exp[0]]?.try(&.macro_name)
        end
      end
      tree = full_tree(site.file) || return nil
      node = tree.node_at(item.range.start)
      while n = node
        if item.origin.macro?
          if n.kind.call? && n.field(Syntax::Field::Receiver).nil? && n.range.covers?(item.range)
            return n.field_text(Syntax::Field::Method)
          end
        else
          break unless n.start_byte == item.range.start
          if n.kind.include? || n.kind.extend?
            target = n.named_children.find { |c| !c.kind.comment? } || return nil
            return "#{target.text}.#{n.kind.include? ? "included" : "extended"}"
          end
          return n.field_text(Syntax::Field::Method) if n.kind.call? && n.field(Syntax::Field::Receiver).nil?
          # `make_greet` without arguments parses as an identifier.
          return n.text if n.kind.identifier?
        end
        node = n.parent
      end
      nil
    end

    # The whole tree of *file* (open buffer, else the saved text).
    private def full_tree(file : FileId) : Syntax::Tree?
      @sources.full_tree(file, @vfs)
    end

    def def_node(site : Semantics::Site) : Syntax::Node?
      item = site.item
      # A compiler fact's range is the code that generated the def, not a
      # def; its body comes from the facts.
      if item.origin.compiler?
        return fact_node(item, item.fact_body, item.fact_header)
      end
      # Synthesized declaration-macro items have their CST in the DefMap's
      # ExpansionStore; exact-source (`{{ yield }}`) items use the real file.
      node = if item.origin.macro? && !item.exact_source? && (exp = item.expansion)
               @def_map.expansions.node_at(exp[0], exp[1])
             else
               source_def_node(site)
             end
      # Either kind of macro def can still contain a def-body macro.
      if (fact = @def_map.attached_facts[item.object_id]?) && (node.nil? || unexpanded_macro_body?(node))
        if materialised = fact_node(item, fact[0], fact[1])
          return materialised
        end
      end
      node
    end

    private def source_def_node(site : Semantics::Site) : Syntax::Node?
      r = site.item.range
      if state = @vfs.file?(@vfs.uri(site.file))
        if node = node_at(state.tree, r)
          return node
        end
        return nil if r.end > state.text.bytesize
        node_at(parsed_range({site.file, state.revision, r}, state.text), r)
      else
        text = file_text(site.file) || return nil
        return nil if r.end > text.bytesize
        node_at(parsed_range({site.file, 0_u64, r}, text), r)
      end
    end

    # Synthetic def of a compiler fact, by item: `def <header>` followed by
    # the body the compiler materialised. Positions in it belong to this
    # text, never to the client's file, so nothing here can be published.
    @fact_nodes = {} of Items::Item => Syntax::Node?

    private def fact_node(item : Items::Item, body : String?, header : String?) : Syntax::Node?
      return unless body
      @fact_nodes.fetch(item) do
        @fact_nodes.shift if @fact_nodes.size >= MAX_TREES
        @fact_nodes[item] = parse_fact_node(item, body, header)
      end
    end

    # True when *node* is not a def with a Crystal body, or that body still
    # contains macro syntax (`{%` / `{{`).
    private def unexpanded_macro_body?(node : Syntax::Node) : Bool
      return true unless node.kind.method_def? || node.kind.abstract_method_def?
      body = node.field(Syntax::Field::Body)
      text = body.try(&.text) || ""
      return true if text.strip.empty?
      text.includes?("{%") || text.includes?("{{")
    end

    # Nil when the fact has no usable body or the body does not parse as
    # code; the annotation (or unknown) then types the call, as before.
    private def parse_fact_node(item : Items::Item, body : String, header : String?) : Syntax::Node?
      sig = item.signature || return nil
      src = String.build do |io|
        # The exporter's own header text when there is one: it parsed once
        # already, so it cannot differ from what `signature.to_s` rebuilds.
        head = header || (item.name + sig.to_s)
        io << "def " << (sig.receiver ? "self." : "") << head << '\n'
        io << body << "\nend\n"
      end
      tree = @sources.parse(src)
      return nil if tree.has_error?
      tree.root.named_children.first?
    end

    # The def or constant node spanning exactly *r* in *tree*.
    private def node_at(tree : Syntax::Tree, r : TextRange) : Syntax::Node?
      node = tree.node_at(r.start, r.end)
      while n = node
        return n if (n.kind.method_def? || n.kind.const_assign?) && n.range == r
        node = n.parent
      end
      nil
    end

    # *key*'s range of *text*, parsed alone (cached in shared `SourceCache`).
    private def parsed_range(key : {FileId, UInt64, TextRange}, text : String) : Syntax::Tree
      @sources.parsed_range(key, text)
    end

    # Block parameter names for a completion snippet of the def at
    # *site*: the arity from its block restriction (`& : T, U ->`), else
    # from its first `yield`; names from `yield` arguments that are plain
    # identifiers (`yield elem, i`), else nil (the snippet uses a
    # placeholder). Nil when the def has no block or the arity is unknown.
    #
    # *implicit*: also for a def without a block parameter whose body
    # yields (`def each; yield 1; end`: the compiler adds the block).
    #
    # Nil when the arity comes from a splatted `yield *args`: the text
    # does not say how many values it yields (`Infer#block_arity` reads it
    # from the summary).
    def block_param_names(site : Semantics::Site, implicit = false) : Array(String?)?
      sig = site.item.signature || return nil
      blk = sig.params.find(&.kind.block?)
      return nil unless blk || implicit
      arity = blk.try(&.restriction).try { |r| restriction_arity(r) }
      names = [] of String?
      yielded = false
      splat = false
      if node = def_node(site)
        node.walk do |n|
          next false if n.kind.method_def? && n != node
          if n.kind.yield? && names.empty?
            yielded = true
            args = n.named_children.find(&.kind.argument_list?).try(&.named_children) || [] of Syntax::Node
            names = args.map do |a|
              # `yield *args` yields a count only the summary knows.
              splat = true if a.kind.splat?
              a.kind.identifier? && a.text.matches?(/\A[a-z_][a-z0-9_]*\z/) ? a.text.as(String?) : nil
            end
            # `yield({k, v})`: one tuple argument.
            false
          else
            names.empty?
          end
        end
      end
      return nil unless blk || yielded
      arity ||= names.size if node && !splat
      return nil unless arity
      (0...arity).map { |i| names[i]? }
    end

    # Number of inputs of a block restriction: `T ->` 1, `T, U -> V` 2,
    # `-> T` 0. Nil when it isn't a proc notation.
    private def restriction_arity(r : String) : Int32?
      i = r.index("->") || return nil
      inputs = r[0, i].strip
      # `(T, U) ->` is the same as `T, U ->`.
      inputs = inputs[1..-2].strip if inputs.starts_with?('(') && inputs.ends_with?(')')
      return 0 if inputs.empty?
      depth = 0
      count = 1
      inputs.each_char do |c|
        case c
        when '(', '{', '[' then depth += 1
        when ')', '}', ']' then depth -= 1
        when ','           then count += 1 if depth == 0
        end
      end
      count
    end

    def memory_stats
      results_stale = 0
      @results.each_key do |(file_id, rev, _)|
        cur = @vfs.revision_of(file_id)
        results_stale += 1 if cur == 0_u64 || cur != rev
      end
      call_facts_bodies = 0
      call_facts_calls = 0
      @call_facts.each_value do |(_, per_body)|
        call_facts_bodies += per_body.size
        per_body.each_value do |calls|
          calls.each_value { |arr| call_facts_calls += arr.size }
        end
      end
      {
        results_total:         @results.size,
        results_stale:         results_stale,
        call_facts_files:      @call_facts.size,
        call_facts_bodies:     call_facts_bodies,
        call_facts_calls:      call_facts_calls,
        fact_nodes:            @fact_nodes.size,
        expansions:            @expansions.size,
        summaries_cached:      @summaries.size,
        summaries_computed:    @summaries.computed,
        summaries_hits:        @summaries.hits,
        summaries_uncached:    @summaries.uncached,
        summaries_invalidated: @summaries.invalidated,
        type_table_size:       @table.size,
      }
    end

    private def file_text(file : FileId) : String?
      @sources.file_text(file, @vfs)
    end

    # Fingerprint of the text at *r* in *file*: what a def summary is keyed
    # on. Nil when *r* is not plain text of the file (a compiler fact's
    # range, a synthesized def), so `Summaries` falls back to the revision.
    # Memoized per revision: every summary lookup asks for the def's text.
    def range_fingerprint(file : FileId, rev : UInt64, r : TextRange) : UInt64?
      memo = @fingerprints[file]?
      if memo.nil? || memo[0] != rev
        memo = {rev, {} of TextRange => UInt64}
        @fingerprints[file] = memo
      end
      if fp = memo[1][r]?
        return fp
      end
      text = if state = @vfs.file?(@vfs.uri(file))
               state.revision == rev ? state.text : nil
             else
               file_text(file)
             end
      return nil unless text
      return nil if r.end > text.bytesize || r.start > r.end
      fp = StableHash.hash(text.to_slice[r.start.to_i, r.size.to_i])
      memo[1][r] = fp
      fp
    end

    # Per file: the revision the memo is for, and range fingerprints.
    @fingerprints = {} of FileId => {UInt64, Hash(TextRange, UInt64)}

    # Drops the summaries of *file*'s changed defs (and any in-place removed
    # defs or changed method names) and every summary that read one, and the
    # cached body results and call facts that read any of those. Called after
    # an edit (`Index#update`), before the next request.
    def invalidate_summaries(
      file : FileId,
      removed_items : Enumerable(UInt64)? = nil,
      changed_names : Enumerable(String)? = nil,
    ) : Nil
      @fingerprints.delete(file)
      dropped = @summaries.invalidate_file(file, removed_items: removed_items, changed_names: changed_names)
      if !dropped.empty? && !@result_reads.empty?
        @result_reads.reject! do |key, reads|
          stale = reads.intersects?(dropped)
          @results.delete(key) if stale
          stale
        end
      end
      if changed_names && !changed_names.empty?
        @expansions.clear
        invalidate_call_facts_for_names(file, changed_names)
      end
    end

    private def invalidate_call_facts_for_names(edited_file : FileId, changed_names : Enumerable(String)) : Nil
      return if @call_facts.empty?
      names = Set(String).new
      changed_names.each { |n| names << n }
      names << "new" if names.includes?("initialize")
      @call_facts.each do |fid, (_, per_body)|
        next if fid == edited_file
        any_dropped = false
        per_body.reject! do |_, calls|
          hit = names.any? { |n| calls.has_key?(n) }
          any_dropped ||= hit
          hit
        end
        @call_facts_complete.delete(fid) if any_dropped
      end
    end
  end
end

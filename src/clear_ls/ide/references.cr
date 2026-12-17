require "./analysis"
require "./type_info"
require "./typing"

module ClearLS::IDE
  # One reference found by a workspace search.
  #
  # *exact*: the use resolves to the target (a call whose resolution
  # contains the def, a constant path that names the type). Possible
  # references share the name but their identity is unknown (ambiguous or
  # unresolved calls); they are reported separately and block rename.
  record Reference, file : FileId, range : TextRange, exact : Bool, declaration : Bool

  # What a references request is about.
  abstract class RefTarget
    getter name : String

    def initialize(@name)
    end
  end

  # A method family: every def that a call at the cursor could reach, or
  # the def under the cursor plus its overrides/implementations is NOT
  # included (only the same overload set). Identity is per site.
  class MethodTarget < RefTarget
    getter sites : Array(Semantics::Site)
    getter owner : Semantics::TypeId

    def initialize(name, @sites, @owner)
      super(name)
    end
  end

  # A type (all reopenings) or a constant.
  class PathTarget < RefTarget
    getter full_name : String
    getter sites : Array(Semantics::Site)
    getter? type : Bool

    def initialize(name, @full_name, @sites, @type)
      super(name)
    end
  end

  # An instance or class variable of one type (the nearest ancestor that
  # declares or assigns it, like the compiler's lookup).
  class IvarTarget < RefTarget
    getter owner_name : String
    getter? class_var : Bool

    def initialize(name, @owner_name, @class_var)
      super(name)
    end
  end

  # A generic type parameter (`T` of `class Box(T)`) or `forall` free
  # variable (`U` of `def map forall U`).
  class TypeParamTarget < RefTarget
    getter role : TypeParams::Role
    getter decl_file : FileId
    getter decl_range : TextRange
    getter owner_name : String
    getter owner_sites : Array(Semantics::Site)
    getter owner_member_files : Array(FileId)

    def initialize(name, @role, @decl_file, @decl_range, @owner_name, @owner_sites, @owner_member_files = [] of FileId)
      super(name)
    end
  end

  # Everything one accessor macro argument generates (`property name`):
  # its getters (`name`, `name?`), setter (`name=`) and ivar (`@name`),
  # searched and renamed as one symbol. *base* is the written name
  # (`name`), *name_range* its token in the declaration.
  class AccessorTarget < RefTarget
    getter methods : Array(Semantics::Site)
    getter ivar : IvarTarget?
    getter decl_file : FileId
    getter name_range : TextRange
    # `record` fields: the generated `initialize`, whose named arguments
    # (`Point.new(x: 1)`) name the field.
    getter initializer : Semantics::Site?

    def initialize(name, @methods, @ivar, @decl_file, @name_range, @initializer = nil)
      super(name)
    end

    # `name` → `title`: each member's new name (`name?` → `title?`).
    def renamed(member : String, new_base : String) : String
      member.sub(name, new_base)
    end
  end

  # Too many candidate files for one search (`References#max_candidates`).
  class CandidateLimit < Exception
  end

  # Workspace references by identity.
  #
  # The target comes from the cursor: a def header or a call (methods), a
  # constant path (types and constants). Candidate files are the workspace
  # files whose word set contains the name and that can see the target's
  # declaration (same program view). Method uses are found by inferring
  # candidate bodies and keeping calls whose resolution contains one of
  # the target's sites; constant uses by resolving every constant path of
  # the file in its namespace. Declarations themselves (def names, type
  # names of every reopening) are references too.
  class References
    MAX_RESULTS = 2000

    record Context, state : FileState, bodies : Bodies, typing : Typing

    # *context_for*: analysis context of another file (open buffer or
    # disk), with the typing of its own program view.
    # *describe*: `file:line` of a reference, for messages.
    # *checkpoint*: called between candidate files and bodies with what
    # was covered so far and the file about to be read; it may raise to
    # stop the search (cancellation, budget) and yield to other work.
    def initialize(@index : Workspace::Index, @context_for : Proc(FileId, Context?),
                   @describe : Proc(Reference, String) = ->(r : Reference) { "#{r.file.value}:#{r.range.start}" },
                   @checkpoint : Proc(String, FileId?, Nil) = ->(_p : String, _f : FileId?) { },
                   @typing_for : Proc(FileId, Typing?)? = nil)
    end

    # Most candidate files searched per request (a common name in a big
    # program); over it the search fails clearly instead of running on.
    property max_candidates = 2000

    # Declarations that calls name: defs, macros, and C bindings (`fun`,
    # `$var`, lib struct/union fields; `Infer#lib_member_call`).
    def self.callable?(item : Items::Item) : Bool
      k = item.kind
      k.def? || k.macro? || k.fun? || k.c_var? || k.c_field?
    end

    def target_at(ctx : Context, offset : UInt32) : RefTarget?
      t = ivar_target(ctx, offset) || type_param_target(ctx, offset) || method_target(ctx, offset) || path_target(ctx, offset)
      accessor_target(ctx, offset, t) || t
    end

    # built-in hardcoded accessor/record macro items (`getter`, `property`,
    # `record`): excludes declaration-expanded macros and exact-source
    # (`{{ yield }}`) items.
    private def accessor_macro_item?(item : Items::Item) : Bool
      item.origin.macro? && !item.exact_source? && item.expansion.nil?
    end

    # The accessor declaration whose name is at *offset*, or whose member
    # *t* is (a call of a generated getter/setter, or its `@ivar`).
    private def accessor_target(ctx : Context, offset : UInt32, t : RefTarget?) : AccessorTarget?
      map = ctx.typing.def_map
      seed = case t
             when MethodTarget
               t.sites.find { |s| accessor_macro_item?(s.item) && s.item.kind.def? }
             when IvarTarget
               owner = map.lookup_path("::" + t.owner_name)
               owner.try { |o| map[o].members[t.name]?.try &.find { |s| accessor_macro_item?(s.item) } }
             else
               # On the name in `property name = "x"` (a class-body local
               # for the body lowering, nothing for the targets above).
               ns = map.namespace_at(ctx.state.id, offset)
               found = nil.as(Semantics::Site?)
               map[ns].each_member_site do |s|
                 if s.file == ctx.state.id && accessor_macro_item?(s.item) && s.item.name_range.touches?(offset) &&
                    (s.item.kind.def? || s.item.kind.instance_var? || s.item.kind.class_var?)
                   found = s
                 end
               end
               found
             end
      seed = seed || return nil
      accessor_group(map, seed)
    end

    # Members generated from the same macro argument as *seed* (same file
    # and name token), in the type that declares it.
    private def accessor_group(map : Semantics::DefMap, seed : Semantics::Site) : AccessorTarget?
      owner = map.namespace_at(seed.file, seed.item.range.start)
      methods = [] of Semantics::Site
      ivar = nil.as(IvarTarget?)
      map[owner].each_member_site do |s|
        next unless s.file == seed.file && accessor_macro_item?(s.item) && s.item.name_range == seed.item.name_range
        if s.item.kind.def?
          methods << s
        elsif s.item.kind.instance_var? || s.item.kind.class_var?
          ivar = IvarTarget.new(s.item.name, map[owner].full_name, s.item.kind.class_var?)
        end
      end
      return nil if methods.empty?
      # `record` fields and accessors: the written name is the getter's
      # name without `?`, or the setter's without `=`.
      base = methods.map { |m| m.item.name.rchop('=').rchop('?') }.min_by(&.size)
      # Generated members share the name token: `site_key` alone would
      # merge the getter and the setter.
      init = nil.as(Semantics::Site?)
      if map[owner].sites.any? { |s| accessor_macro_item?(s.item) && s.item.kind.struct? }
        init = map[owner].members["initialize"]?.try &.find { |s| s.file == seed.file && accessor_macro_item?(s.item) }
      end
      AccessorTarget.new(base, methods.uniq { |m| {site_key(m), m.item.name} }, ivar, seed.file, seed.item.name_range, init)
    end

    # References of *target* in every candidate file.
    def find(target : RefTarget, from : FileId) : Array(Reference)
      found = [] of Reference
      return accessor_refs(target, from) if target.is_a?(AccessorTarget)
      return type_param_refs(target) if target.is_a?(TypeParamTarget)
      word = case target
             when PathTarget then target.name.split("::").last
             when IvarTarget then target.name.lchop('@').lchop('@')
             else                 References.setter?(target.name) ? target.name.rchop('=') : target.name
             end
      candidates = @index.files_with_word(word)
      # Ivars: files of the requesting file's program.
      candidates.select! { |f| @index.visible_files(from).includes?(f) } if target.is_a?(IvarTarget)
      target_files = target_sites(target).map(&.file).to_set
      if candidates.size > @max_candidates
        raise CandidateLimit.new("`#{word}` appears in #{candidates.size} files (limit #{@max_candidates}); search not run")
      end
      candidates.each_with_index do |file, i|
        @checkpoint.call("#{i} of #{candidates.size} candidate files searched", file)
        # The file must see the target's declaration (one of them).
        next unless target.is_a?(IvarTarget) || @index.visible_files(file).any? { |f| target_files.includes?(f) }
        if target.is_a?(MethodTarget) && (typing = @typing_for.try(&.call(file)))
          if method_refs_from_complete_facts(file, typing, target, found)
            break if found.size >= MAX_RESULTS
            next
          end
        end
        ctx = @context_for.call(file) || next
        case target
        when MethodTarget then method_refs(ctx, target, found)
        when PathTarget   then path_refs(ctx, target, found)
        when IvarTarget   then ivar_refs(ctx, target, found)
        end
        break if found.size >= MAX_RESULTS
      end
      declarations(target, found)
      dedupe(found)
    end

    # Uses of every member, then the declaration's name token once.
    # Member methods are searched with their override families (a `def
    # name` in a subclass overrides the generated getter).
    private def accessor_refs(target : AccessorTarget, from : FileId) : Array(Reference)
      found = [] of Reference
      target.methods.group_by(&.item.name).each do |name, sites|
        found.concat(find(MethodTarget.new(name, sites, Semantics::DefMap::PROGRAM), from))
      end
      target.ivar.try { |iv| found.concat(find(iv, from)) }
      target.initializer.try { |init| found.concat(named_arg_refs(target, init, from)) }
      # Generated members all point at the declaration's name; report it
      # once, as the declaration.
      found.reject! { |r| r.file == target.decl_file && r.range == target.name_range }
      found << Reference.new(target.decl_file, target.name_range, true, true)
      dedupe(found)
    end

    # `Point.new(x: 1)` for record field `x`: named arguments of calls
    # resolving to the record's `initialize` (through `new`).
    private def named_arg_refs(target : AccessorTarget, init : Semantics::Site, from : FileId) : Array(Reference)
      found = [] of Reference
      key = site_key(init)
      @index.files_with_word(target.name).each do |file|
        next unless @index.visible_files(file).includes?(target.decl_file)
        ctx = @context_for.call(file) || next
        word = /(?<![\w@$])#{Regex.escape(target.name)}(?=\s*:[^:])/
        seen = Set(TextRange).new
        ctx.state.text.scan(word) do |m|
          off = m.byte_begin(0).to_u32
          body = ctx.bodies.at(off) || next
          next unless seen.add?(body.range)
          _, calls = ctx.typing.call_facts(ctx.state, ctx.bodies, off) || next
          calls.each_value do |cs|
            cs.each do |c|
              next unless c.targets.includes?(key) || c.init_targets.includes?(key)
              c.named_args.each { |(n, r)| found << Reference.new(file, r, true, false) if n == target.name }
            end
          end
        end
      end
      found
    end

    # -- rename -----------------------------------------------------------------------

    record RenamePlan, edits : Array(Reference)?, error : String?, range : TextRange?

    METHOD_NAME = /\A[a-z_][A-Za-z0-9_]*[?!=]?\z/
    TYPE_NAME   = /\A[A-Z][A-Za-z0-9_]*\z/
    IVAR_NAME   = /\A@@?[a-z_][A-Za-z0-9_]*\z/

    # Workspace rename of the symbol at *offset*: every exact reference,
    # or a reason to refuse. Refuses when identity is not certain (any
    # possible reference), when a declaration is generated (macro or
    # compiler) or outside the workspace (stdlib, shards), and for
    # operators. *new_name* nil only checks (prepareRename). Without
    # *search* only the static checks run (no reference search; the
    # range is the token under the cursor): prepareRename must be fast,
    # and `rename` repeats every check with the search.
    def rename_plan(ctx : Context, offset : UInt32, new_name : String?, search = true) : RenamePlan
      target = target_at(ctx, offset) || return refuse("nothing to rename here")
      return accessor_rename(ctx, target, offset, new_name, search) if target.is_a?(AccessorTarget)
      return type_param_rename(ctx, target, offset, new_name, search) if target.is_a?(TypeParamTarget)
      sites = target_sites(target)
      case target
      when MethodTarget
        return refuse("operators can't be renamed") unless target.name.matches?(METHOD_NAME)
        return refuse("`#{target.name}` is defined by a macro or the compiler") if sites.any? { |s| !s.item.origin.source? }
        if new_name && !new_name.matches?(METHOD_NAME)
          return refuse("#{new_name.inspect} is not a valid method name")
        end
      when PathTarget
        if sites.any? { |s| !s.item.origin.source? }
          return refuse("`#{target.full_name}` is defined by a macro or the compiler")
        end
        if new_name && !new_name.matches?(TYPE_NAME)
          return refuse("#{new_name.inspect} is not a valid type or constant name")
        end
      when IvarTarget
        if new_name && (!new_name.matches?(IVAR_NAME) || new_name.starts_with?("@@") != target.class_var?)
          return refuse("#{new_name.inspect} is not a valid #{target.class_var? ? "class" : "instance"} variable name")
        end
      end
      if sites.any? { |s| @index.library_file?(s.file) }
        return refuse("`#{target.name}` is declared outside the workspace")
      end
      if target.is_a?(MethodTarget)
        # Overrides and implementations are one virtual method: renaming
        # one alone would break the others (an abstract def left
        # unimplemented, an override that no longer overrides).
        target = family(ctx, target)
        sites = target.sites
        return refuse("`#{target.name}` is defined by a macro or the compiler") if sites.any? { |s| !s.item.origin.source? }
        return refuse("`#{target.name}` overrides a method declared outside the workspace") if sites.any? { |s| @index.library_file?(s.file) }
      end
      if target.is_a?(IvarTarget) && (gen = ivar_generated?(ctx, target))
        return refuse(gen)
      end
      unless search
        r = cursor_range(ctx, target, offset) || return refuse("nothing to rename here")
        return RenamePlan.new(nil, nil, r)
      end
      refs = find(target, ctx.state.id)
      unsure = refs.reject(&.exact)
      unless unsure.empty?
        where = unsure.first(3).map { |r| @describe.call(r) }.join(", ")
        more = unsure.size > 3 ? " and #{unsure.size - 3} more" : ""
        return refuse("#{unsure.size} use(s) of `#{target.name}` can't be confirmed (unknown receiver type): #{where}#{more}")
      end
      if refs.any? { |r| @index.library_file?(r.file) }
        return refuse("`#{target.name}` is used outside the workspace")
      end
      range = refs.find { |r| r.file == ctx.state.id && r.range.touches?(offset) }.try(&.range)
      RenamePlan.new(refs, nil, range)
    end

    ACCESSOR_NAME = /\A[a-z_][A-Za-z0-9_]*\z/

    # `name=` (not `==`, `[]=`, `<=`).
    def self.setter?(name : String) : Bool
      name.ends_with?('=') && name.rchop('=').matches?(ACCESSOR_NAME)
    end

    # Renames every member: `name` → `title` gives `title`, `title?`,
    # `title=`, `@title` and the declaration. Each edit's text depends on
    # what it covers (`RenamePlan#texts`).
    private def accessor_rename(ctx : Context, target : AccessorTarget, offset : UInt32, new_name : String?, search : Bool) : RenamePlan
      if new_name && !new_name.matches?(ACCESSOR_NAME)
        return refuse("#{new_name.inspect} is not a valid accessor name (write it without `?`, `=` or `@`)")
      end
      if @index.library_file?(target.decl_file)
        return refuse("`#{target.name}` is declared outside the workspace")
      end
      unless search
        r = cursor_range(ctx, target, offset) || return refuse("nothing to rename here")
        return RenamePlan.new(nil, nil, r)
      end
      refs = find(target, ctx.state.id)
      unsure = refs.reject(&.exact)
      unless unsure.empty?
        where = unsure.first(3).map { |r| @describe.call(r) }.join(", ")
        more = unsure.size > 3 ? " and #{unsure.size - 3} more" : ""
        return refuse("#{unsure.size} use(s) of `#{target.name}` can't be confirmed (unknown receiver type): #{where}#{more}")
      end
      if refs.any? { |r| @index.library_file?(r.file) }
        return refuse("`#{target.name}` is used outside the workspace")
      end
      # Each reference covers the base name only (`name` in `x.name=`,
      # `@name`'s `name`, `name` in `name?`): one replacement text.
      edits = refs.compact_map { |r| base_range(r, target.name) }
      range = edits.find { |r| r.file == ctx.state.id && r.range.touches?(offset) }.try(&.range)
      RenamePlan.new(edits, nil, range)
    end

    # The part of *r* that spells *base*: references cover `name`,
    # `name?`, `name=`, `@name` or `.name`.
    private def base_range(r : Reference, base : String) : Reference?
      text = @context_for.call(r.file).try(&.state.text) || return nil
      t = text.byte_slice(r.range.start, r.range.size)
      i = t.byte_index(base) || return nil
      start = r.range.start + i.to_u32
      r.copy_with(range: TextRange.new(start, start + base.bytesize.to_u32))
    end

    # Every def with the same name in the targets' hierarchy: from the
    # topmost ancestor that declares it, all descendants that do.
    def family(ctx : Context, target : MethodTarget) : MethodTarget
      map = ctx.typing.def_map
      key = ->(s : Semantics::Site) { s.item.signature.try(&.receiver) ? "self.#{s.item.name}" : s.item.name }
      result = target.sites.dup
      target.sites.each do |site|
        k = key.call(site)
        owner = map.owner_of(site)
        tops = map.ancestors(owner).select { |a| map[a].members[k]?.try &.any?(&.item.kind.def?) }
        tops = [owner] if tops.empty?
        tops.each do |top|
          ([top] + map.descendants(top)).each do |t|
            map[t].members[k]?.try &.each { |s| result << s if s.item.kind.def? }
          end
        end
      end
      MethodTarget.new(target.name, result.uniq { |s| site_key(s) }, target.owner)
    end

    # A def's name under the cursor (takes precedence over the class-body
    # "locals" that accessor macro arguments lower to).
    def def_name_at?(ctx : Context, offset : UInt32) : Bool
      map = ctx.typing.def_map
      ns = map.namespace_at(ctx.state.id, offset)
      map[ns].each_member_site do |site|
        next unless site.file == ctx.state.id && References.callable?(site.item)
        next unless site.item.origin.source? || site.item.exact_source? || accessor_macro_item?(site.item)
        return true if site.item.name_range.touches?(offset)
      end
      false
    end

    # The name token under the cursor: the identifier/constant segment or
    # ivar, for the static prepareRename answer.
    private def cursor_range(ctx : Context, target : RefTarget, offset : UInt32) : TextRange?
      if target.is_a?(AccessorTarget)
        node = ctx.state.tree.node_at(offset, offset, named: true) || return nil
        i = node.text.byte_index(target.name) || return nil
        start = node.start_byte + i.to_u32
        return TextRange.new(start, start + target.name.bytesize.to_u32)
      end
      if target.is_a?(PathTarget)
        hit = Analysis.new(ctx.state, @index, ctx.typing.def_map).resolve_path_at(offset).first?
        return hit.try(&.[:range])
      end
      node = ctx.state.tree.node_at(offset, offset, named: true) || return nil
      return node.range if node.text == target.name
      # `.foo` method token of an implicit-object call, `foo=`, `foo?`.
      t = node.text
      i = t.index(target.name) || return nil
      TextRange.new(node.start_byte + i.to_u32, node.start_byte + (i + target.name.bytesize).to_u32)
    end

    private def refuse(msg : String) : RenamePlan
      RenamePlan.new(nil, msg, nil)
    end

    # Ivars of an accessor macro (`property x`) are renamed by renaming
    # the accessor; refuse here rather than leave `x` behind.
    private def ivar_generated?(ctx : Context, target : IvarTarget) : String?
      map = ctx.typing.def_map
      owner = map.lookup_path("::" + target.owner_name) || return nil
      sites = map[owner].members[target.name]? || return nil
      if sites.any? { |s| accessor_macro_item?(s.item) }
        "`#{target.name}` comes from an accessor macro; rename the accessor instead"
      elsif sites.any? { |s| s.item.origin.macro? && !s.item.exact_source? } || sites.all?(&.item.origin.compiler?)
        # Compiler facts also type ivars written in source; only an ivar
        # known from them alone was made by a macro.
        "`#{target.name}` is defined by a macro"
      end
    end

    private def target_sites(target : RefTarget) : Array(Semantics::Site)
      case target
      when MethodTarget then target.sites
      when PathTarget   then target.sites
      else                   [] of Semantics::Site
      end
    end

    # -- targets ----------------------------------------------------------------------

    private def method_target(ctx : Context, offset : UInt32) : MethodTarget?
      map = ctx.typing.def_map
      # On a def's name: that def.
      ns = map.namespace_at(ctx.state.id, offset)
      map[ns].each_member_site do |site|
        next unless site.file == ctx.state.id
        next unless References.callable?(site.item)
        next unless site.item.origin.source? || site.item.exact_source? || accessor_macro_item?(site.item)
        if site.item.name_range.touches?(offset)
          return MethodTarget.new(site.item.name, [site], ns)
        end
      end
      # On a call: its viable targets (all of them: a reference to any is
      # a reference to the call).
      hit = TypeInfo.new(ctx.state, ctx.bodies, ctx.typing).call_at(offset) || return nil
      call, matches, _ = hit
      return nil if matches.empty?
      MethodTarget.new(call.name.not_nil!, matches.map(&.site).uniq, matches.first.owner)
    end

    private def path_target(ctx : Context, offset : UInt32) : PathTarget?
      analysis = Analysis.new(ctx.state, @index, ctx.typing.def_map)
      hit = analysis.resolve_path_at(offset).first? || return nil
      sites = hit[:sites]
      return nil if sites.empty?
      type = sites.any? { |s| s.item.kind.namespace? || s.item.kind.alias? || s.item.kind.type_def? }
      PathTarget.new(hit[:full_name].split("::").last, hit[:full_name], sites, type)
    end

    private def ivar_target(ctx : Context, offset : UInt32) : IvarTarget?
      node = ctx.state.tree.node_at(offset, offset, named: true) || return nil
      return nil unless node.kind.instance_var? || node.kind.class_var?
      owner = ivar_owner(ctx, node.text, node.kind.class_var?, offset) || return nil
      IvarTarget.new(node.text, ctx.typing.def_map[owner].full_name, node.kind.class_var?)
    end

    private def type_param_target(ctx : Context, offset : UInt32) : TypeParamTarget?
      map = ctx.typing.def_map
      text_of = ->(f : FileId) { f == ctx.state.id ? ctx.state.text : @context_for.call(f).try(&.state.text) }
      hit = TypeParams.at(ctx.state, offset, map, text_of) || return nil
      if hit.role.free_var?
        return TypeParamTarget.new(hit.name, hit.role, hit.decl_file, hit.decl, "", [] of Semantics::Site)
      end
      owner_id = hit.owner_id || return nil
      info = map[owner_id]
      member_files = [] of FileId
      info.each_member_site { |s| member_files << s.file }
      TypeParamTarget.new(hit.name, hit.role, hit.decl_file, hit.decl, info.full_name, info.declaration_sites, member_files.uniq)
    end

    private def type_param_files(target : TypeParamTarget, word : String) : Array(FileId)
      return [target.decl_file] if target.role.free_var?
      files = Set(FileId).new
      target.owner_sites.each { |s| files << s.file }
      files.concat(target.owner_member_files)
      owner_files = target.owner_sites.map(&.file).to_set
      short = target.owner_name.split("::").last
      word_hits = @index.files_with_word(short).to_set
      @index.files_with_word(word).each do |f|
        next unless word_hits.includes?(f)
        files << f if @index.visible_files(f).any? { |vf| owner_files.includes?(vf) }
      end
      if files.size > @max_candidates
        raise CandidateLimit.new("`#{word}` appears in #{files.size} files (limit #{@max_candidates}); search not run")
      end
      files.to_a
    end

    private def matches_type_param_owner?(map : Semantics::DefMap, oid : Semantics::TypeId, target : TypeParamTarget, owner_keys : Set({Int32, UInt32})) : Bool
      return false unless map[oid].full_name == target.owner_name
      owner_keys.empty? || map[oid].sites.any? { |s| owner_keys.includes?(site_key(s)) }
    end

    private def type_param_refs(target : TypeParamTarget) : Array(Reference)
      found = [] of Reference
      no_text = ->(_f : FileId) { nil.as(String?) }
      files = type_param_files(target, target.name)
      owner_keys = target.owner_sites.map { |s| site_key(s) }.to_set
      files.each_with_index do |file, i|
        @checkpoint.call("#{i} of #{files.size} candidate files searched", file)
        ctx = @context_for.call(file) || next
        map = ctx.typing.def_map
        ctx.state.tree.walk_code do |node|
          next !node.kind.comment? unless node.kind.constant?
          if node.text == target.name && (r = TypeParams.resolve(ctx.state, node, target.name, map, no_text))
            if target.role.free_var?
              if r.role.free_var? && r.decl_file == target.decl_file && r.decl == target.decl_range
                found << Reference.new(file, node.range, true, node.range == target.decl_range)
              end
            elsif r.role.type_param? && (oid = r.owner_id) && matches_type_param_owner?(map, oid, target, owner_keys)
              found << Reference.new(file, node.range, true, TypeParams.declaration?(node, r))
            end
          end
          false
        end
      end
      dedupe(found)
    end

    private def type_param_rename(ctx : Context, target : TypeParamTarget, offset : UInt32, new_name : String?, search : Bool) : RenamePlan
      if new_name && !new_name.matches?(TYPE_NAME)
        return refuse("#{new_name.inspect} is not a valid type parameter name")
      end
      if target.role.free_var?
        return refuse("`#{target.name}` is declared outside the workspace") if @index.library_file?(target.decl_file)
      else
        if target.owner_sites.any? { |s| @index.library_file?(s.file) }
          return refuse("`#{target.name}` is declared outside the workspace")
        end
        if target.owner_sites.any? { |s| !s.item.origin.source? && !s.item.exact_source? }
          return refuse("`#{target.name}` is defined by a macro or the compiler")
        end
      end
      unless search
        r = cursor_range(ctx, target, offset) || return refuse("nothing to rename here")
        return RenamePlan.new(nil, nil, r)
      end
      refs = type_param_refs(target)
      if refs.any? { |r| @index.library_file?(r.file) }
        return refuse("`#{target.name}` is used outside the workspace")
      end
      if new_name && new_name != target.name
        if err = type_param_collision(ctx, target, refs, new_name)
          return refuse(err)
        end
      end
      range = refs.find { |r| r.file == ctx.state.id && r.range.touches?(offset) }.try(&.range)
      RenamePlan.new(refs, nil, range)
    end

    private def type_param_collision(ctx : Context, target : TypeParamTarget, refs : Array(Reference), new_name : String) : String?
      if target.role.free_var?
        return free_var_collision(target, new_name)
      end
      map = ctx.typing.def_map
      if (owner_id = map.lookup_path("::" + target.owner_name)) && map[owner_id].type_params.includes?(new_name)
        return "`#{target.owner_name}` already has a type parameter `#{new_name}`"
      end
      refs.each do |r|
        next if r.declaration
        fctx = @context_for.call(r.file) || next
        node = fctx.state.tree.node_at(r.range.start, r.range.end, named: true) || next
        def_node = TypeParams.enclosing_def(node) || next
        if def_node.field(Syntax::Field::Forall).try(&.named_children.any? { |c| c.text == new_name })
          return "renaming `#{target.name}` to `#{new_name}` would be shadowed by `forall #{new_name}`"
        end
      end
      owner_keys = target.owner_sites.map { |s| site_key(s) }.to_set
      type_param_files(target, new_name).each do |file|
        fctx = @context_for.call(file) || next
        fmap = fctx.typing.def_map
        collision = false
        fctx.state.tree.walk_code do |node|
          next !node.kind.comment? unless node.kind.constant?
          next false if node.text.starts_with?("::")
          seg = node.text.split("::", 2).first
          next false unless seg == new_name
          if (oid = collision_owner(fctx.state, node, new_name, fmap)) && matches_type_param_owner?(fmap, oid, target, owner_keys)
            collision = true
            next false
          end
          false
        end
        return "`#{new_name}` is already used in `#{target.owner_name}`" if collision
      end
      nil
    end

    private def free_var_collision(target : TypeParamTarget, new_name : String) : String?
      dctx = @context_for.call(target.decl_file) || return nil
      decl_node = dctx.state.tree.node_at(target.decl_range.start, target.decl_range.end, named: true) || return nil
      def_node = TypeParams.enclosing_def(decl_node) || return nil
      forall_node = def_node.field(Syntax::Field::Forall)
      if forall_node.try(&.named_children.any? { |c| c.text == new_name })
        return "method already has free variable `#{new_name}`"
      end
      def_name = def_node.field(Syntax::Field::Name)
      collision = false
      def_node.walk do |n|
        next !n.kind.comment? unless n.kind.constant?
        next false if forall_node && n.parent == forall_node
        next false if def_name && n.start_byte < def_name.start_byte
        next false if n.text.starts_with?("::")
        seg = n.text.split("::", 2).first
        collision = true if seg == new_name
        false
      end
      collision ? "`#{new_name}` is already referenced in this method" : nil
    end

    private def collision_owner(state : FileState, node : Syntax::Node, name : String, map : Semantics::DefMap) : Semantics::TypeId?
      cur = node.parent
      while n = cur
        if n.kind.method_def? || n.kind.abstract_method_def?
          if (f = n.field(Syntax::Field::Forall)) && f.named_children.any? { |c| c.text == name }
            return nil
          end
          if (recv = n.fields(Syntax::Field::ClassNode).find(&.named?)) && recv.text != "self" &&
             (name_node = n.field(Syntax::Field::Name)) && node.start_byte >= name_node.start_byte
            return map.namespace_at(state.id, name_node.start_byte)
          end
        elsif TypeParams.type_decl?(n)
          header = n.field(Syntax::Field::Name) || return nil
          return nil if node.start_byte < header.end_byte && !TypeParams.in_params?(header, node)
          return map.namespace_at(state.id, n.start_byte + 1)
        end
        cur = n.parent
      end
      nil
    end

    # The type whose `@x` this is: the nearest ancestor of the enclosing
    # namespace with an item for it (else the namespace itself).
    private def ivar_owner(ctx : Context, name : String, cvar : Bool, offset : UInt32) : Semantics::TypeId?
      map = ctx.typing.def_map
      ns = map.namespace_at(ctx.state.id, offset)
      return nil if ns == Semantics::DefMap::PROGRAM
      kind = cvar ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      map.ancestors(ns).find { |a| map[a].members[name]?.try &.any?(&.item.kind.==(kind)) } || ns
    end

    # `@x` tokens in the file whose owner is the target's type. Ivars of
    # the type's own declarations are in its files; subtypes may use
    # inherited ivars anywhere.
    private def ivar_refs(ctx : Context, target : IvarTarget, found : Array(Reference)) : Nil
      ctx.state.tree.walk_code do |node|
        next !node.kind.comment? unless node.kind.instance_var? || node.kind.class_var?
        next false unless node.text == target.name && node.kind.class_var? == target.class_var?
        owner = ivar_owner(ctx, target.name, target.class_var?, node.start_byte) || next false
        if ctx.typing.def_map[owner].full_name == target.owner_name
          found << Reference.new(ctx.state.id, node.range, true, ivar_declaration?(node))
        end
        false
      end
    end

    # `@x : T`, `@x = v` at type level, `getter`-free: a declaration site.
    private def ivar_declaration?(node : Syntax::Node) : Bool
      parent = node.parent || return false
      parent.kind.type_declaration? || parent.kind.param?
    end

    # -- method uses --------------------------------------------------------------------

    private def method_call_names(target : MethodTarget) : Array(String)
      # A C field or `$var` is both read (`s.x`) and written (`s.x = v`).
      names = [target.name]
      names << "#{target.name}=" if target.sites.any? { |st| st.item.kind.c_field? || st.item.kind.c_var? }
      names
    end

    private def record_method_call_fact(file : FileId, keys : Set({Int32, UInt32}), c : Typing::CallFact, found : Array(Reference)) : Nil
      if c.resolved && !c.targets.empty?
        return unless c.targets.any? { |t| keys.includes?(t) }
        exact = c.kind.unique? || c.kind.multiple_runtime_targets? || c.targets.all? { |t| keys.includes?(t) }
        found << Reference.new(file, c.name_range, exact, false)
      elsif !c.resolved || c.kind.name_only? || c.kind.unresolved?
        # Unknown receiver or no fitting overload: same name, unknown
        # identity. A receiverless call that resolved to nothing in a
        # typed scope is not a use.
        possible = !c.resolved || c.kind.name_only? || c.has_receiver
        found << Reference.new(file, c.name_range, false, false) if possible
      end
    end

    private def method_refs_from_complete_facts(file : FileId, typing : Typing, target : MethodTarget, found : Array(Reference)) : Bool
      keys = target.sites.map { |s| site_key(s) }.to_set
      names = method_call_names(target)
      typing.each_complete_call_fact(file, names) do |c|
        record_method_call_fact(file, keys, c, found)
      end
    end

    private def method_refs(ctx : Context, target : MethodTarget, found : Array(Reference)) : Nil
      keys = target.sites.map { |s| site_key(s) }.to_set
      text = ctx.state.text
      # Setters are spelled `x.name = v` / `x.name += v`: find the base
      # word (call facts then pick the `name=` calls).
      spelled = References.setter?(target.name) ? target.name.rchop('=') : target.name
      word = /(?<![\w@$])#{Regex.escape(spelled)}(?![\w?!])/
      # By range: a file body starts where a leading def does.
      seen_bodies = Set(TextRange).new
      names = method_call_names(target)
      text.scan(word) do |m|
        off = m.byte_begin(0).to_u32
        body = ctx.bodies.at(off) || next
        next unless seen_bodies.add?(body.range)
        @checkpoint.call("", nil) if seen_bodies.size > 1
        _, calls = ctx.typing.call_facts(ctx.state, ctx.bodies, off) || next
        names.flat_map { |n| calls[n]? || [] of Typing::CallFact }.each do |c|
          record_method_call_fact(ctx.state.id, keys, c, found)
        end
      end
    end

    private def site_key(s : Semantics::Site) : {Int32, UInt32}
      # Same key as `Typing::CallFact#targets`.
      {s.file.value.to_i32, s.item.name_range.start}
    end

    # -- constant uses ------------------------------------------------------------------

    private def path_refs(ctx : Context, target : PathTarget, found : Array(Reference)) : Nil
      analysis = Analysis.new(ctx.state, @index, ctx.typing.def_map)
      keys = target.sites.map { |s| site_key(s) }.to_set
      last = target.name
      ctx.state.tree.walk_code do |node|
        next !node.kind.comment? unless node.kind.constant?
        text = node.text
        # Every segment equal to the target's name: resolve the prefix up
        # to it (the cursor lookup does exactly that).
        idx = 0
        while (i = text.byte_index(last, idx))
          stop = i + last.bytesize
          boundary = (i == 0 || text.byte_slice(i - 2, 2) == "::") && (stop == text.bytesize || text.byte_slice(stop, 2) == "::")
          if boundary
            hit = analysis.resolve_path_at(node.start_byte + i.to_u32).first?
            if hit && hit[:full_name] == target.full_name && hit[:sites].any? { |s| keys.includes?(site_key(s)) }
              r = TextRange.new(node.start_byte + i.to_u32, node.start_byte + stop.to_u32)
              found << Reference.new(ctx.state.id, r, true, declaration_name?(node))
            end
          end
          idx = stop
        end
        false
      end
    end

    private def declaration_name?(node : Syntax::Node) : Bool
      parent = node.parent || return false
      return parent.field(Syntax::Field::Lhs) == node if parent.kind.const_assign?
      return false unless parent.field(Syntax::Field::Name) == node
      parent.kind.class_def? || parent.kind.struct_def? || parent.kind.module_def? || parent.kind.enum_def? ||
        parent.kind.lib_def? || parent.kind.annotation_def? || parent.kind.alias_node?
    end

    # -- declarations ---------------------------------------------------------------------

    private def declarations(target : RefTarget, found : Array(Reference)) : Nil
      return unless target.is_a?(MethodTarget)
      target.sites.each do |s|
        next unless s.item.origin.source? || s.item.exact_source?
        found << Reference.new(s.file, s.item.name_range, true, true)
      end
    end

    private def dedupe(found : Array(Reference)) : Array(Reference)
      by = {} of {Int32, UInt32} => Reference
      found.each do |r|
        key = {r.file.value.to_i32, r.range.start}
        prev = by[key]?
        by[key] = r if prev.nil? || (r.exact && !prev.exact) || (r.declaration && !prev.declaration)
      end
      by.values.sort_by { |r| {r.file.value, r.range.start} }
    end
  end
end

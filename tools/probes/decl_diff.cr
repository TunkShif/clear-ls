# Declaration-level DefMap dump for tools/macros/diff/decl_diff.py.
#
# Builds the project DefMap with the macro evaluator and without
# CompilerFacts, then prints one JSON object:
#
#   bin/probes/decl_diff ROOT [--entry FILE] [--flag FLAG]...
#
# Timings cover cold `Index#load`, the first `def_map_for`, a warm rebuild
# after a trivial top-level constant edit (ExpansionCache stays warm), a
# comment inserted inside a real method body (fingerprint unchanged), and
# a comment inserted inside a `def` that sits in a DSL macro block.
# The JSON snapshot is taken before any edit. Body and DSL edits are
# limited to `visible_files` of the measured view.
require "json"
require "../../src/clear_ls"

include ClearLS

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))
STDOUT.sync = true
STDERR.sync = true

alias TypeRow = NamedTuple(
  full_name: String,
  kind: String,
  superclass: String,
  includes: Array(String),
  extends: Array(String),
)
alias MethodRow = NamedTuple(
  owner: String,
  class_level: Bool,
  name: String,
  file: String,
  line: Int32,
  origin: String,
  pos: Int32,
  splat: Bool,
  double_splat: Bool,
  block: Bool,
)

def usage : NoReturn
  abort "usage: decl_diff ROOT [--entry FILE] [--flag FLAG]..."
end

# `--flag preview_mt` and `--flag -Dpreview_mt` both store `preview_mt`
# (`flag?(:name)` looks up the bare name).
def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def parse_args : {String, String?, Array(String)}
  root : String? = nil
  entry : String? = nil
  flags = [] of String
  i = 0
  while i < ARGV.size
    arg = ARGV[i]
    case arg
    when "--entry"
      entry = ARGV[i + 1]? || abort "--entry needs a file"
      i += 2
    when "--flag"
      flags << flag_name(ARGV[i + 1]? || abort "--flag needs a name")
      i += 2
    else
      if arg.starts_with?("--")
        abort "unknown option #{arg}"
      elsif root
        usage
      else
        root = arg
        i += 1
      end
    end
  end
  {File.expand_path(root || usage), entry.try { |e| File.expand_path(e) }, flags}
end

def ms(span : Time::Span) : Float64
  span.total_milliseconds.round(1)
end

# Block ranges of declaration-level macro calls. A comment inside one of
# these changes `MacroCall#text_hash`, so the body-edit probe stays outside
# them and the item fingerprint stays the same.
def macro_blocks(tree : Items::ItemTree) : Array(TextRange)
  blocks = [] of TextRange
  tree.macro_calls.each do |m|
    blocks << m.block_range.not_nil! if m.block_range
  end
  tree.each_item do |item|
    item.macro_calls.each do |m|
      blocks << m.block_range.not_nil! if m.block_range
    end
  end
  blocks
end

# Inserts `# decl-diff` on its own line immediately before the closing
# `end` of a multi-line def. Returns nil when the def is one line or the
# range does not end at `end` (a trailing newline is used instead).
def insert_body_comment(text : String, range : TextRange) : String?
  start = range.start.to_i
  stop = Math.min(range.end.to_i, text.bytesize)
  return nil if stop - start < 8
  i = stop
  while i > start && text.byte_at(i - 1).unsafe_chr.ascii_whitespace?
    i -= 1
  end
  return nil if i - start < 3 || text.byte_slice(i - 3, 3) != "end"
  if i - start > 3
    prev = text.byte_at(i - 4).unsafe_chr
    return nil if prev.ascii_alphanumeric? || prev == '_'
  end
  nl = i - 4
  while nl > start && text.byte_at(nl) != '\n'.ord
    nl -= 1
  end
  return nil if nl <= start || text.byte_at(nl) != '\n'.ord
  at = nl + 1
  text.byte_slice(0, at) + "# decl-diff\n" + text.byte_slice(at, text.bytesize - at)
end

record BodyEdit, id : FileId, path : String, text : String

def method_shape(item : Items::Item) : {Int32, Bool, Bool, Bool}
  sig = item.signature
  return {0, false, false, false} unless sig
  pos = 0
  splat = false
  double_splat = false
  block = false
  sig.params.each do |param|
    case param.kind
    when .positional?
      pos += 1
    when .splat?
      splat = true
    when .double_splat?
      double_splat = true
    when .block?
      block = true
    end
  end
  {pos, splat, double_splat, block}
end

def method_row(owner : String, class_level : Bool, item : Items::Item, path : String, line : Int32) : MethodRow
  pos, splat, double_splat, block = method_shape(item)
  {
    owner:        owner,
    class_level:  class_level,
    name:         item.name,
    file:         path,
    line:         line,
    origin:       item.origin.to_s.downcase,
    pos:          pos,
    splat:        splat,
    double_splat: double_splat,
    block:        block,
  }
end

# First source `def` with a body, outside a macro-call block, in *visible*.
# Library files are only used when the view itself has no such def.
def find_body_edit(idx : Workspace::Index, visible : Set(FileId)) : BodyEdit?
  fallback : BodyEdit? = nil
  idx.each_entry do |id, entry|
    next unless visible.includes?(id)
    library = idx.library_file?(id)
    next if library && fallback
    next unless File.file?(entry.path)
    blocks = macro_blocks(entry.items)
    text : String? = nil
    entry.items.each_item do |item|
      next unless item.kind.def? && item.origin.source?
      next if item.signature.try(&.is_abstract)
      next if blocks.any? { |b| b.covers?(item.range) }
      begin
        text ||= File.read(entry.path)
      rescue IO::Error
        break
      end
      if edited = insert_body_comment(text, item.range)
        choice = BodyEdit.new(id, entry.path, edited)
        return choice unless library
        fallback = choice
        break
      end
    end
  end
  fallback
end

# A multi-line source `def` inside a macro-call block: a real DSL body edit.
def find_dsl_body_edit(idx : Workspace::Index, visible : Set(FileId), map : Semantics::DefMap) : BodyEdit?
  fallback : BodyEdit? = nil
  idx.each_entry do |id, entry|
    next unless visible.includes?(id)
    library = idx.library_file?(id)
    next if library && fallback
    next unless File.file?(entry.path)
    blocks = macro_blocks(entry.items)
    next if blocks.empty?
    text = begin
      File.read(entry.path)
    rescue IO::Error
      next
    end
    edited = nil
    map.expansions.for_file(id).each do |exp|
      pending = exp.root_items.reverse
      while !edited && (item = pending.pop?)
        next if item.suppressed?
        item.children.reverse_each { |child| pending << child }
        next unless item.kind.def? && item.exact_source?
        next unless blocks.any? { |b| b.covers?(item.range) }
        edited = insert_body_comment(text, item.range)
      end
      break if edited
    end
    # Lowering skips macro call blocks, and not every macro yields its body.
    unless edited
      Syntax::Parser.new.parse(text).root.walk do |node|
        next false if edited
        if node.kind.method_def? && blocks.any? { |b| b.covers?(node.range) }
          edited = insert_body_comment(text, node.range)
        end
        nil
      end
    end
    next unless edited
    choice = BodyEdit.new(id, entry.path, edited)
    return choice unless library
    fallback = choice
  end
  fallback
end

# The visible workspace (non-library) file with the most expansions whose
# call sits in that file: `{id, path, disk text}`.
def find_shift_file(idx : Workspace::Index, visible : Set(FileId), map : Semantics::DefMap) : {FileId, String, String}?
  best : {FileId, String, Int32}? = nil
  idx.each_entry do |id, entry|
    next unless visible.includes?(id)
    next if idx.library_file?(id)
    next unless File.file?(entry.path)
    n = map.expansions.for_file(id).size
    next if n == 0
    best = {id, entry.path, n} if best.nil? || n > best[2]
  end
  b = best || return nil
  {b[0], b[1], File.read(b[1])}
end

def line_number(vfs : VFS, cache : Hash(FileId, LineIndex?), file : FileId, offset : UInt32) : Int32
  unless cache.has_key?(file)
    cache[file] = vfs.line_index_for(file)
  end
  if li = cache[file]
    (li.point(offset).line + 1).to_i
  else
    1
  end
end

root, entry, flags = parse_args
proj = Workspace::Project.detect(root)
flags.each { |name| proj.flags << name }

vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
load_ms = ms(Time.measure { idx.load })
STDERR.puts "decl_diff: load #{load_ms}ms files=#{idx.size}"

target_id = if entry
              path = entry
              abort "entry not found: #{path}" unless File.file?(path)
              id = vfs.id_for(VFS.uri_for(path))
              unless idx.entry?(id)
                state = vfs.load(VFS.uri_for(path)) || abort "cannot load #{path}"
                idx.update(state)
              end
              id
            elsif (root_path = proj.program_roots.first?)
              vfs.id_for(VFS.uri_for(root_path))
            else
              found : FileId? = nil
              idx.each_entry do |id, _|
                next if idx.library_file?(id)
                found = id
                break
              end
              unless found
                idx.each_entry do |id, _|
                  found = id
                  break
                end
              end
              found || abort "no indexed file under #{root}"
            end

map = nil.as(Semantics::DefMap?)
def_map_ms = ms(Time.measure { map = idx.def_map_for(target_id) })
map = map.not_nil!
expansions = map.expansions.size
stats = map.stats
STDERR.puts "decl_diff: def_map #{def_map_ms}ms types=#{map.types.size} expansions=#{expansions}"

# Snapshot before any buffer edit. `move_to` later rewrites item ranges
# in place; the rows below already hold copied strings and line numbers.
lines = {} of FileId => LineIndex?
type_rows = [] of TypeRow
method_rows = [] of MethodRow
map.types.each do |info|
  next if info.id == Semantics::DefMap::PROGRAM
  sup = map.superclass(info.id).try { |sid| map[sid].full_name } || ""
  incs = map.includes(info.id).map { |iid| map[iid].full_name }
  exts = map.extends(info.id).map { |eid| map[eid].full_name }
  type_rows << {
    full_name:  info.full_name,
    kind:       info.kind.to_s.downcase,
    superclass: sup,
    includes:   incs,
    extends:    exts,
  }
  info.members.each do |key, sites|
    class_level = key.starts_with?("self.")
    sites.each do |site|
      next unless site.item.kind.def?
      path = idx.entry?(site.file).try(&.path) || VFS.path_for(vfs.uri(site.file)) || ""
      method_rows << method_row(info.full_name, class_level, site.item, path, line_number(vfs, lines, site.file, site.item.range.start))
    end
  end
end
# Top-level defs live on the program type (owner "").
map.program.members.each do |key, sites|
  class_level = key.starts_with?("self.")
  sites.each do |site|
    next unless site.item.kind.def?
    path = idx.entry?(site.file).try(&.path) || VFS.path_for(vfs.uri(site.file)) || ""
    method_rows << method_row("", class_level, site.item, path, line_number(vfs, lines, site.file, site.item.range.start))
  end
end

body_edit_ms = -1.0
body_edit_rebuilds = 0
decls_changed = false
rebuild_ms = -1.0
dsl_body_edit_ms = -1.0
dsl_body_edit_rebuilds = 0
dsl_body_edit_decls_changed = false
shift_calls = 0
shift_bottom_ms = -1.0
shift_bottom_misses = 0
shift_top_ms = -1.0
shift_top_misses = 0

begin
  visible = idx.visible_files(target_id)
  edit = find_body_edit(idx, visible)
  dsl_edit = find_dsl_body_edit(idx, visible, map)
  open_version = {} of String => Int64
  if edit
    uri = VFS.uri_for(edit.path)
    before = idx.rebuilds
    opened = vfs.open(uri, edit.text, 1_i64)
    open_version[uri] = 1_i64
    body_edit_ms = ms(Time.measure do
      decls_changed = idx.update(opened)
      idx.def_map_for(target_id)
    end)
    body_edit_rebuilds = idx.rebuilds - before
    STDERR.puts "decl_diff: body edit #{body_edit_ms}ms rebuilds=#{body_edit_rebuilds} decls_changed=#{decls_changed} file=#{edit.path}"
    warmed = opened.text
  else
    # No multi-line source def: a trailing newline still keeps the fingerprint.
    path = idx.entry?(target_id).try(&.path) || VFS.path_for(vfs.uri(target_id)) || abort "no file to edit"
    state = vfs.load(VFS.uri_for(path)) || abort "cannot load #{path}"
    extra = state.text.ends_with?('\n') ? "\n" : "\n"
    before = idx.rebuilds
    opened = vfs.open(state.uri, state.text + extra, 1_i64)
    open_version[state.uri] = 1_i64
    body_edit_ms = ms(Time.measure do
      decls_changed = idx.update(opened)
      idx.def_map_for(target_id)
    end)
    body_edit_rebuilds = idx.rebuilds - before
    STDERR.puts "decl_diff: body edit (trailing newline) #{body_edit_ms}ms rebuilds=#{body_edit_rebuilds} decls_changed=#{decls_changed}"
    warmed = opened.text
  end

  # A new top-level constant changes the item fingerprint, so `map_of`
  # rebuilds. The ExpansionCache on this Index is already warm.
  unless warmed.ends_with?('\n')
    warmed += "\n"
  end
  warmed += "CLEAR_LS_DECL_DIFF = 1\n"
  rebuild_uri = VFS.uri_for(edit.try(&.path) || idx.entry?(target_id).try(&.path) || "")
  rebuild_version = (open_version[rebuild_uri]? || 0_i64) + 1
  open_version[rebuild_uri] = rebuild_version
  reopen = vfs.open(rebuild_uri, warmed, rebuild_version)
  rebuild_ms = ms(Time.measure do
    idx.update(reopen)
    idx.def_map_for(target_id)
  end)
  STDERR.puts "decl_diff: rebuild #{rebuild_ms}ms"

  # Declaration edits at the top vs the bottom of the visible workspace
  # file with the most depth-0 expansions. Both rebuild; the top edit also
  # moves every macro call in that file, so range-keyed cache entries for
  # them miss. The difference is the cost of byte ranges in the key.
  if shift = find_shift_file(idx, visible, map)
    sid, spath, stext = shift
    suri = VFS.uri_for(spath)
    base_version = (open_version[suri]? || 0_i64) + 1
    idx.update(vfs.open(suri, stext, base_version))
    idx.def_map_for(target_id)
    cache = idx.expansion_cache
    marker = "CLEAR_LS_DECL_DIFF_SHIFT = 1\n"
    bottom = stext.ends_with?('\n') ? stext + marker : stext + "\n" + marker
    m0 = cache.misses
    shift_bottom_ms = ms(Time.measure do
      idx.update(vfs.open(suri, bottom, base_version + 1))
      idx.def_map_for(target_id)
    end)
    shift_bottom_misses = cache.misses - m0
    idx.update(vfs.open(suri, stext, base_version + 2))
    idx.def_map_for(target_id)
    m0 = cache.misses
    shift_top_ms = ms(Time.measure do
      idx.update(vfs.open(suri, marker + stext, base_version + 3))
      idx.def_map_for(target_id)
    end)
    shift_top_misses = cache.misses - m0
    shift_calls = map.expansions.for_file(sid).size
    open_version[suri] = base_version + 3
    STDERR.puts "decl_diff: shift file=#{spath} expansions=#{shift_calls} bottom #{shift_bottom_ms}ms misses=#{shift_bottom_misses} top #{shift_top_ms}ms misses=#{shift_top_misses}"
  end

  # Reset the DSL file to its disk text, then insert the comment. The
  # measurement is that edit alone, not the constant added above.
  if dsl = dsl_edit
    uri = VFS.uri_for(dsl.path)
    original = File.read(dsl.path)
    reset_version = (open_version[uri]? || 0_i64) + 1
    idx.update(vfs.open(uri, original, reset_version))
    idx.def_map_for(target_id)
    before = idx.rebuilds
    opened = vfs.open(uri, dsl.text, reset_version + 1)
    dsl_body_edit_ms = ms(Time.measure do
      dsl_body_edit_decls_changed = idx.update(opened)
      idx.def_map_for(target_id)
    end)
    dsl_body_edit_rebuilds = idx.rebuilds - before
    STDERR.puts "decl_diff: dsl body edit #{dsl_body_edit_ms}ms rebuilds=#{dsl_body_edit_rebuilds} decls_changed=#{dsl_body_edit_decls_changed} file=#{dsl.path}"
  end
rescue ex
  STDERR.puts "decl_diff: edit timing failed: #{ex.class}: #{ex.message}"
end

puts({
  timing: {
    load_ms:                     load_ms,
    def_map_ms:                  def_map_ms,
    rebuild_ms:                  rebuild_ms,
    body_edit_ms:                body_edit_ms,
    body_edit_rebuilds:          body_edit_rebuilds,
    body_edit_decls_changed:     decls_changed,
    dsl_body_edit_ms:            dsl_body_edit_ms,
    dsl_body_edit_rebuilds:      dsl_body_edit_rebuilds,
    dsl_body_edit_decls_changed: dsl_body_edit_decls_changed,
    expansions:                  expansions,
    expansion_bytes:             stats.expansion_bytes,
    failed_expansions:           stats.failed,
    expansions_capped:           stats.capped?,
    hooks_capped:                stats.hooks_capped?,
    bytes_capped:                stats.bytes_capped?,
    timed_out:                   stats.timed_out?,
    root_capped:                 stats.root_capped?,
    shift_expansions:            shift_calls,
    shift_bottom_ms:             shift_bottom_ms,
    shift_bottom_misses:         shift_bottom_misses,
    shift_top_ms:                shift_top_ms,
    shift_top_misses:            shift_top_misses,
  },
  types:   type_rows,
  methods: method_rows,
}.to_json)

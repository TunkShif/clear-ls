# Runs declaration-level macro expansion on one or more standalone Crystal
# fixture files, capturing `{% puts %}` output, expansion failures, and the
# resulting `DefMap` types and methods belonging to each file.
#
#   bin/probes/macro_book_probe ROOT [--flag FLAG]... FILE...
#
# ROOT should be an empty workspace directory so the stdlib prelude is loaded
# once and each FILE is evaluated in its own isolated per-file DefMap view.
# Used by tools/macros/parity/macro_book_diff.py.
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
  visibility: String,
  pos: Int32,
  splat: Bool,
  double_splat: Bool,
  block: Bool,
  origin: String,
)

alias FailureRow = NamedTuple(
  phase: String,
  reason: String,
  macro_name: String,
  line: Int32,
)

alias FileResult = NamedTuple(
  file: String,
  stdout: String,
  failures: Array(FailureRow),
  types: Array(TypeRow),
  methods: Array(MethodRow),
)

def usage : NoReturn
  abort "usage: macro_book_probe ROOT [--flag FLAG]... FILE..."
end

def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def parse_args : {String, Array(String), Array(String)}
  root : String? = nil
  flags = [] of String
  files = [] of String
  i = 0
  while i < ARGV.size
    arg = ARGV[i]
    case arg
    when "--flag"
      flags << flag_name(ARGV[i + 1]? || abort "--flag needs a name")
      i += 2
    else
      if arg.starts_with?("--")
        abort "unknown option #{arg}"
      elsif root.nil?
        root = File.expand_path(arg)
        i += 1
      else
        files << File.expand_path(arg)
        i += 1
      end
    end
  end
  usage if root.nil? || files.empty?
  {root, flags, files}
end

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

def included_module_names(map : Semantics::DefMap, id : Semantics::TypeId) : Array(String)
  sup_mods = Set(Semantics::TypeId).new
  if sup = map.superclass(id)
    map.ancestors(sup).each do |a|
      sup_mods << a if map[a].kind.module?
    end
  end
  incs = [] of String
  map.ancestors(id).each do |a|
    next if a == id
    next unless map[a].kind.module?
    next if sup_mods.includes?(a)
    incs << map[a].full_name
  end
  incs
end

root, flags, files = parse_args
proj = Workspace::Project.detect(root)
flags.each { |name| proj.flags << name }

vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
idx.load

results = [] of FileResult

files.each do |path|
  abort "file not found: #{path}" unless File.file?(path)
  state = vfs.load(VFS.uri_for(path)) || abort "cannot load #{path}"
  idx.update(state)

  out_buf = IO::Memory.new
  failures = [] of FailureRow
  idx.macro_stdout_io = out_buf
  idx.on_expansion_failure = ->(f : Semantics::ExpansionFailure) do
    if f.call_file == path
      failures << {
        phase:      f.phase,
        reason:     f.reason,
        macro_name: f.macro_name,
        line:       f.call_line,
      }
    end
  end

  map = idx.def_map_for(state.id)

  type_rows = [] of TypeRow
  method_rows = [] of MethodRow
  file_id = state.id

  map.types.each do |info|
    next if info.id == Semantics::DefMap::PROGRAM
    in_file = info.sites.any? { |s| s.file == file_id }
    has_file_member = false

    info.members.each do |key, sites|
      class_level = key.starts_with?("self.")
      sites.each do |site|
        next unless site.file == file_id
        if site.item.kind.def? || site.item.kind.fun?
          has_file_member = true
          pos, splat, double_splat, block = method_shape(site.item)
          method_rows << {
            owner:        info.full_name,
            class_level:  class_level,
            name:         site.item.name,
            visibility:   site.item.visibility.to_s.downcase,
            pos:          pos,
            splat:        splat,
            double_splat: double_splat,
            block:        block,
            origin:       site.item.origin.to_s.downcase,
          }
        elsif site.item.kind.constant?
          has_file_member = true
        end
      end
    end

    if in_file || has_file_member
      sup = map.superclass(info.id).try { |sid| map[sid].full_name } || ""
      type_rows << {
        full_name:  info.full_name,
        kind:       info.kind.to_s.downcase,
        superclass: sup,
        includes:   included_module_names(map, info.id),
        extends:    map.extends(info.id).map { |eid| map[eid].full_name },
      }
    end
  end

  map.program.members.each do |key, sites|
    class_level = key.starts_with?("self.")
    sites.each do |site|
      next unless site.file == file_id && site.item.kind.def?
      pos, splat, double_splat, block = method_shape(site.item)
      method_rows << {
        owner:        "",
        class_level:  class_level,
        name:         site.item.name,
        visibility:   site.item.visibility.to_s.downcase,
        pos:          pos,
        splat:        splat,
        double_splat: double_splat,
        block:        block,
        origin:       site.item.origin.to_s.downcase,
      }
    end
  end

  results << {
    file:     path,
    stdout:   out_buf.to_s,
    failures: failures,
    types:    type_rows,
    methods:  method_rows,
  }
end

puts results.to_json

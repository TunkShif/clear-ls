require "log"
require "yaml"
require "./require_resolver"

module ClearLS::Workspace
  Log = ::Log.for("clear-ls.workspace")

  # Toolchain and layout of one Crystal project.
  class Project
    getter root : String
    # Absolute `CRYSTAL_PATH` entries (`lib` expanded against root).
    getter crystal_path : Array(String)
    getter stdlib_dir : String?
    getter crystal_version : String?
    getter target_triple : String
    getter flags : Set(String)
    getter resolver : RequireResolver

    # How a project's entry points were determined.
    enum EntrySource
      None              # no shard.yml and no compiler.entries (loose files)
      Configured        # compiler.entries setting (one or more files exist)
      ShardTargets      # targets.*.main in shard.yml (one or more files exist)
      Convention        # src/<name>.cr from shard.yml name
      MissingConfigured # compiler.entries set, but no files exist
      MissingTargets    # shard.yml has targets:, but no main files exist
      Missing           # shard.yml has no targets and no src/<name>.cr
    end

    # Result of resolving a root's entry points for both the static index
    # (`DefMap`) and background compiler checks.
    record ResolvedEntries,
      has_shard : Bool,
      source : EntrySource,
      entries : Array(String),
      missing : Array(String) = [] of String,
      shard_name : String? = nil

    # Lists a directory for the source walk (`Cache::Local#children`
    # when the cache is on).
    property children : Proc(String, Array(String)) = ->(dir : String) { Dir.children(dir) }
    # Optional explicit entry paths (from `compiler.entries`), overriding
    # `shard.yml` targets and conventional `src/<name>.cr` discovery.
    property configured_entries : Array(String)? = nil

    def initialize(@root : String, crystal_path : Array(String), @stdlib_dir, @crystal_version, @target_triple)
      @crystal_path = Project.with_target_path(crystal_path.map { |p| File.expand_path(p, @root) }, @target_triple)
      @flags = Items.flags_for_triple(@target_triple)
      @resolver = RequireResolver.new(@crystal_path)
    end

    # *entries* plus `<entry>/lib_c/<arch>-<os>` for the first entry that
    # has it, as the compiler does (`CrystalPath#add_target_path`): the
    # stdlib's `require "c/stdint"` resolves there.
    def self.with_target_path(entries : Array(String), triple : String) : Array(String)
      target = lib_c_target(triple) || return entries
      entries.each do |e|
        dir = File.join(e, "lib_c", target)
        next unless Dir.exists?(dir)
        return entries.includes?(dir) ? entries : entries + [dir]
      end
      entries
    end

    # `architecture-os_name` of the compiler's `Codegen::Target` for
    # *triple* (`x86_64-unknown-linux-gnu` → `x86_64-linux-gnu`,
    # `aarch64-apple-darwin24.1.0` → `aarch64-darwin`). Nil for a
    # malformed triple.
    def self.lib_c_target(triple : String) : String?
      parts = triple.downcase.split('-', 3)
      return nil if parts.size < 3 || parts.any?(&.empty?)
      arch, vendor, env = parts
      arch = case arch
             when "i486", "i586", "i686" then "i386"
             when "amd64"                then "x86_64"
             when "arm64"                then "aarch64"
             when .starts_with?("arm")   then "arm"
             else                             arch
             end
      if env.starts_with?("linux") && !env.includes?('-') &&
         vendor.in?("suse", "redhat", "slackware", "amazon", "unknown", "montavista", "mti")
        env = "#{env}-gnu"
      end
      os = if env.starts_with?("darwin") || env.starts_with?("macos")
             "darwin"
           elsif (bsd = %w(freebsd dragonfly openbsd netbsd solaris).find { |b| env.starts_with?(b) })
             bsd
           elsif env.split('-').any?(&.starts_with?("android"))
             "android"
           else
             env
           end
      "#{arch}-#{os}"
    end

    # Queries the `crystal` executable (`crystal env`, `crystal --version`).
    # Falls back to `lib` only when no compiler is found. Runs in *root*,
    # so a version manager picks that project's Crystal (`.tool-versions`).
    # Both commands run at once (13–15 ms each). Not cached per executable:
    # `crystal` may be a version manager's shim that picks a Crystal per
    # directory.
    def self.detect(root : String, crystal : String = ENV["CRYSTAL"]? || "crystal") : Project
      env_run = start(crystal, ["env", "CRYSTAL_PATH", "CRYSTAL_VERSION"], root)
      version_run = start(crystal, ["--version"], root)
      env = finish(env_run).try(&.lines) || [] of String
      path = (env[0]? || "lib").split(Process::PATH_DELIMITER, remove_empty: true)
      version = env[1]?.presence
      triple = finish(version_run).try { |text| text[/Default target: (\S+)/, 1]? } || default_triple
      stdlib = path.map { |p| File.expand_path(p, root) }.find { |p| File.file?(File.join(p, "prelude.cr")) }
      Log.info { "project #{root}: crystal #{version || "?"} target #{triple} stdlib #{stdlib || "not found"}" }
      new(root, path, stdlib, version, triple)
    end

    # Workspace source files: everything under root except `lib/` (shards,
    # indexed through requires instead), hidden directories, and nested
    # directories with their own `shard.yml` (separate projects).
    def source_files : Array(String)
      files = [] of String
      walk(@root, files, top: true)
      files.sort!
    end

    # Resolved entry points of this project (respecting `#configured_entries`).
    def resolved_entries : ResolvedEntries
      Project.resolve_entries(@root, @configured_entries)
    end

    # Files that make up the project's program view: explicit
    # `#configured_entries` (`compiler.entries`), else `shard.yml` targets,
    # else conventional `src/<name>.cr` (their require closure is followed by
    # the index), else everything under `src/`, else every source file.
    # Without a `shard.yml` (and without `#configured_entries`), the root is
    # not a project (a folder of loose files): no roots, every file gets a
    # view of its own.
    def program_roots : Array(String)
      resolved = resolved_entries
      return resolved.entries unless resolved.entries.empty?
      return [] of String unless resolved.has_shard
      src = File.join(@root, "src")
      if Dir.exists?(src)
        files = [] of String
        walk(src, files, top: false)
        return files.sort! unless files.empty?
      end
      source_files
    end

    # Resolves entry points under *root* in precedence order:
    # 1. *configured* (`compiler.entries`, when non-nil)
    # 2. `targets.*.main` in `shard.yml` (when `targets:` is present and non-empty)
    # 3. Conventional library entry `src/<name>.cr` (matching `crystal init lib`
    #    and `require "<name>"` verbatim)
    # 4. Otherwise no entries (`EntrySource::Missing` with `shard.yml`, or
    #    `EntrySource::None` without `shard.yml`).
    def self.resolve_entries(root : String, configured : Array(String)? = nil) : ResolvedEntries
      shard_path = File.join(root, "shard.yml")
      has_shard = File.file?(shard_path)

      if configured
        existing = [] of String
        missing = [] of String
        configured.each do |entry|
          full = File.expand_path(entry, root)
          if File.file?(full)
            existing << full
          else
            missing << full
          end
        end
        existing.uniq!
        missing.uniq!
        source = existing.empty? ? EntrySource::MissingConfigured : EntrySource::Configured
        return ResolvedEntries.new(has_shard: has_shard, source: source, entries: existing, missing: missing)
      end

      unless has_shard
        return ResolvedEntries.new(has_shard: false, source: EntrySource::None, entries: [] of String)
      end

      yaml = YAML.parse(File.read(shard_path))
      shard_name = yaml["name"]?.try(&.as_s?).try(&.strip)
      shard_name = nil if shard_name && (shard_name.empty? || shard_name.includes?('/') || shard_name.includes?('\\') || shard_name.in?(".", ".."))

      if (targets = yaml["targets"]?.try(&.as_h?)) && !targets.empty?
        existing = [] of String
        missing = [] of String
        targets.each_value do |t|
          main = t["main"]?.try(&.as_s?) || next
          full = File.expand_path(main, root)
          if File.file?(full)
            existing << full
          else
            missing << full
          end
        end
        existing.uniq!
        missing.uniq!
        source = existing.empty? ? EntrySource::MissingTargets : EntrySource::ShardTargets
        return ResolvedEntries.new(has_shard: true, source: source, entries: existing, missing: missing, shard_name: shard_name)
      end

      if shard_name
        candidate = File.expand_path(File.join("src", "#{shard_name}.cr"), root)
        if File.file?(candidate)
          return ResolvedEntries.new(has_shard: true, source: EntrySource::Convention, entries: [candidate], shard_name: shard_name)
        end
      end

      ResolvedEntries.new(has_shard: true, source: EntrySource::Missing, entries: [] of String, shard_name: shard_name)
    rescue YAML::ParseException | File::Error
      ResolvedEntries.new(has_shard: has_shard || false, source: EntrySource::Missing, entries: [] of String)
    end

    # `targets.*.main` from `shard.yml` under *root*, as absolute paths of
    # existing files.
    def self.shard_targets(root : String) : Array(String)
      path = File.join(root, "shard.yml")
      return [] of String unless File.file?(path)
      yaml = YAML.parse(File.read(path))
      targets = yaml["targets"]?.try(&.as_h?) || return [] of String
      targets.values.compact_map do |t|
        main = t["main"]?.try(&.as_s?) || next
        full = File.expand_path(main, root)
        full if File.file?(full)
      end.uniq!
    rescue YAML::ParseException | File::Error
      [] of String
    end

    # Nearest directory at or above *path*'s directory with a `shard.yml`.
    def self.find_root(path : String) : String?
      dir = File.dirname(path)
      loop do
        return dir if File.file?(File.join(dir, "shard.yml"))
        parent = File.dirname(dir)
        return nil if parent == dir
        dir = parent
      end
    end

    def prelude : String?
      @stdlib_dir.try { |d| File.join(d, "prelude.cr") }
    end

    private def walk(dir : String, files : Array(String), top : Bool) : Nil
      @children.call(dir).each do |name|
        next if name.starts_with?('.')
        full = File.join(dir, name)
        if File.directory?(full)
          next if top && name.in?("lib", "bin", "build", "vendor", "node_modules")
          next if File.file?(File.join(full, "shard.yml")) # nested project
          walk(full, files, top: false) unless File.symlink?(full)
        elsif name.ends_with?(".cr")
          files << full
        end
      end
    rescue File::Error
    end

    # Starts *cmd*; `finish` reads its output (small enough for the pipe
    # buffer, so several can run before any is read).
    private def self.start(cmd : String, args : Array(String), dir : String) : Process?
      dir = Dir.current unless Dir.exists?(dir)
      Process.new(cmd, args, output: Process::Redirect::Pipe, error: Process::Redirect::Close, chdir: dir)
    rescue File::NotFoundError | IO::Error
      nil
    end

    private def self.finish(process : Process?) : String?
      process = process || return nil
      text = process.output.gets_to_end
      process.wait.success? ? text : nil
    rescue IO::Error
      nil
    end

    private def self.default_triple : String
      {% if flag?(:darwin) %}
        {% if flag?(:aarch64) %} "aarch64-apple-darwin" {% else %} "x86_64-apple-darwin" {% end %}
      {% elsif flag?(:win32) %}
        "x86_64-pc-windows-msvc"
      {% elsif flag?(:aarch64) %}
        "aarch64-unknown-linux-gnu"
      {% else %}
        "x86_64-unknown-linux-gnu"
      {% end %}
    end
  end
end

module ClearLS::Types
  # Constants the compiler defines itself, with no declaration in any
  # `.cr` file (so the DefMap has no item for them): `ARGC_UNSAFE` and
  # `ARGV_UNSAFE` (read by `ARGV` and `PROGRAM_NAME` in kernel.cr) and
  # the `Crystal::` constants (`Crystal::VERSION` in
  # `{% compare_versions %}`).
  #
  # From `compiler/crystal/program.cr` (Crystal 1.22): `Program#initialize`
  # and `define_crystal_constants`, with their docs. The two `*_UNSAFE`
  # have no doc there. To refresh on a Crystal upgrade:
  #
  #   rg 'Const.new|define_crystal_|define_string_array' src/compiler/crystal/program.cr
  #
  # Values are not modelled: they belong to the compiler that runs the
  # program (`-D` flags, build), not to the one clear-ls found. A source
  # declaration of the same name wins.
  module CompilerConstants
    record Entry, owner : String, name : String, type : String, doc : String do
      def full_name : String
        owner.empty? ? name : "#{owner}::#{name}"
      end

      def markdown : String
        "```crystal\n#{full_name} : #{type}\n```\n\n#{doc}\n\n_Defined by the compiler (`compiler/crystal/program.cr`); no source._"
      end
    end

    ENTRIES = [
      Entry.new("", "ARGC_UNSAFE", "Int32", "The `argc` given to the program's `main`. Prefer `ARGV`."),
      Entry.new("", "ARGV_UNSAFE", "Pointer(Pointer(UInt8))", "The `argv` given to the program's `main`. Prefer `ARGV` and `PROGRAM_NAME`."),
      Entry.new("Crystal", "BUILD_COMMIT", "String?", "The build commit identifier of the Crystal compiler."),
      Entry.new("Crystal", "BUILD_DATE", "String", "The build date of the Crystal compiler."),
      Entry.new("Crystal", "CACHE_DIR", "String", "The cache directory configured for the Crystal compiler.\n\nThe value is defined by the environment variable `CRYSTAL_CACHE_DIR` and defaults to the user's configured cache directory."),
      Entry.new("Crystal", "DEFAULT_PATH", "String", "The default Crystal path configured in the compiler. This value is baked into the compiler and usually points to the accompanying version of the standard library."),
      Entry.new("Crystal", "DESCRIPTION", "String", "Full version information of the Crystal compiler. Equivalent to `crystal --version`."),
      Entry.new("Crystal", "PATH", "String", "Colon-separated paths where the compiler searches for required source files.\n\nThe value is defined by the environment variable `CRYSTAL_PATH` and defaults to `DEFAULT_PATH`."),
      Entry.new("Crystal", "LIBRARY_PATH", "String", "Colon-separated paths where the compiler searches for (binary) libraries.\n\nThe value is defined by the environment variables `CRYSTAL_LIBRARY_PATH`."),
      Entry.new("Crystal", "VERSION", "String", "The version of the Crystal compiler."),
      Entry.new("Crystal", "LLVM_VERSION", "String", "The version of LLVM used by the Crystal compiler."),
      Entry.new("Crystal", "HOST_TRIPLE", "String", "The LLVM target triple of the host system (the machine that the compiler runs on)."),
      Entry.new("Crystal", "TARGET_TRIPLE", "String", "The LLVM target triple of the target system (the machine that the compiler builds for)."),
      Entry.new("Crystal", "USER_FLAGS", "Array(String)", "The flags provided by the user via the `-D` command line argument."),
      Entry.new("Crystal", "ALL_FLAGS", "Array(String)", "The combined flags of the user and the program, including the target triple and the user flags."),
    ]

    # Entries by owner full name ("" for the top level).
    BY_OWNER = ENTRIES.group_by(&.owner)

    def self.find(owner : String, name : String) : Entry?
      BY_OWNER[owner]?.try &.find(&.name.== name)
    end

    def self.of(owner : String) : Array(Entry)
      BY_OWNER[owner]? || [] of Entry
    end
  end
end

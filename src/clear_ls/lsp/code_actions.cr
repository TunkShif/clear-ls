require "./features"
require "../ide/block_form"

module ClearLS::LSP
  # `textDocument/codeAction`: quick fixes for compiler diagnostics, and
  # `refactor.rewrite` actions at the cursor (block form).
  #
  # Works from the diagnostics the client sends back (`context.diagnostics`,
  # published by `diagnostics.cr`), so every action answers an actual
  # compiler error:
  #
  # - "Did you mean 'x'?" in the message: replace the diagnostic's range
  #   with the compiler's suggestion.
  # - `undefined constant Foo` where a workspace file of the same program
  #   declares `Foo` at the top level: add `require "./relative/path"`
  #   after the file's last top-level require (or at the top).
  class Server
    private def code_action(params : JSON::Any) : Array(CodeAction)
      state = document(params)
      diags = params.dig?("context", "diagnostics").try(&.as_a?) || [] of JSON::Any
      actions = [] of CodeAction
      only = params.dig?("context", "only").try(&.as_a?).try &.map(&.as_s)
      if only.nil? || only.any? { |k| "refactor.rewrite".starts_with?(k) }
        start = offset(state, params["range"]["start"])
        case r = IDE::BlockForm.convert(state, start)
        when IDE::BlockForm::Edit
          edit = WorkspaceEdit.new({@vfs.client_uri(state.id) => [TextEdit.new(range_json(state, r.range), r.text)]})
          actions << CodeAction.new(r.title, "refactor.rewrite", edit: edit)
        when String
          actions << CodeAction.new("Convert block form", "refactor.rewrite", disabled: CodeActionDisabled.new(r))
        end
      end
      return actions if only && only.none? { |k| "quickfix".starts_with?(k) }
      diags.each do |d|
        next unless d["source"]?.try(&.as_s?) == "crystal"
        message = d["message"]?.try(&.as_s?) || next
        if m = message.match(/Did you mean '([^']+)'\?/)
          actions << quick_fix("Replace with '#{m[1]}'", d, @vfs.client_uri(state.id), parse_range(d["range"]), m[1], preferred: true)
        end
        if m = message.match(/\Aundefined constant ([A-Z][\w:]*)/)
          require_actions(state, m[1]).each { |a| actions << a.to_code_action(d) }
        end
      end
      actions
    end

    private def quick_fix(title : String, diag : JSON::Any, uri : String, range : Range, text : String, preferred = false) : CodeAction
      edit = WorkspaceEdit.new({uri => [TextEdit.new(range, text)]})
      CodeAction.new(title, "quickfix", diagnostics: [diag], is_preferred: preferred, edit: edit)
    end

    private def parse_range(json : JSON::Any) : Range
      s = json["start"]
      e = json["end"]
      Range.new(
        Position.new(s["line"].as_i64.to_u32, s["character"].as_i64.to_u32),
        Position.new(e["line"].as_i64.to_u32, e["character"].as_i64.to_u32),
      )
    end

    # `require` edits for workspace files whose top-level declarations
    # include *name* (first path segment). Files already required, the
    # file itself, and library files are skipped.
    private def require_actions(state : FileState, name : String) : Array(RequireAction)
      head = name.split("::").first
      path = VFS.path_for(state.uri) || return [] of RequireAction
      dir = File.dirname(path)
      required = index.entry?(state.id).try(&.requires) || [] of String
      found = [] of RequireAction
      index.files_with_word(head).each do |file|
        next if file == state.id || index.library_file?(file)
        entry = index.entry?(file) || next
        next if required.includes?(entry.path)
        next unless entry.items.items.any? { |i| (i.kind.namespace? || i.kind.alias? || i.kind.constant?) && (i.header.try(&.path.first?) || i.name) == head }
        rel = Path[entry.path].relative_to(dir).to_s.rchop(".cr")
        rel = "./#{rel}" unless rel.starts_with?('.')
        found << RequireAction.new(%(Add require "#{rel}"), @vfs.client_uri(state.id), require_insert(state), %(require "#{rel}"\n))
      end
      found.sort_by(&.title).first(5)
    end

    # After the last top-level `require`, else line 0.
    private def require_insert(state : FileState) : Range
      line = 0_u32
      state.tree.root.named_children.each do |n|
        line = state.line_index.position(n.end_byte, @encoding).line + 1 if n.kind.require?
      end
      pos = Position.new(line, 0_u32)
      Range.new(pos, pos)
    end

    record RequireAction, title : String, uri : String, range : Range, text : String do
      def to_code_action(d : JSON::Any) : CodeAction
        edit = WorkspaceEdit.new({uri => [TextEdit.new(range, text)]})
        CodeAction.new(title, "quickfix", diagnostics: [d], edit: edit)
      end
    end
  end
end

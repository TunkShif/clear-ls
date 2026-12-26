require "../spec_helper"

describe "IDE::PatchedParse" do
  it "scopes patched parses to the enclosing def and falls back outside defs" do
    src = <<-CR
      class Foo
        def alpha(x : Int32)
          y = x + 1
          y
        end
      end
      top = 1
      CR
    vfs = Opal::VFS.new
    state = vfs.open("file:///demo.cr", src, 1)

    in_def = src.byte_index("y\n").not_nil!.to_u32
    patched_in_def = Opal::Syntax::TextEdit.new(Opal::TextRange.new(in_def, in_def + 1), "__cl__").apply(src)
    Opal::IDE::PatchedParse.with_tree(state, patched_in_def, in_def, in_def, in_def + 1) do |tree, scoped|
      scoped.should_not be_nil
      def_start = src.byte_index("def alpha").not_nil!.to_u32
      scoped.not_nil!.start.should eq def_start
      leaf = tree.node_at(in_def, in_def + 6).not_nil!
      leaf.text.should eq "__cl__"
    end

    outside = src.byte_index("top = 1").not_nil!.to_u32
    patched_outside = Opal::Syntax::TextEdit.new(Opal::TextRange.new(outside, outside + 3), "__cl__").apply(src)
    Opal::IDE::PatchedParse.with_tree(state, patched_outside, outside, outside, outside + 3) do |tree, scoped|
      scoped.should be_nil
      leaf = tree.node_at(outside, outside + 6).not_nil!
      leaf.text.should eq "__cl__"
    end
  end

  it "falls back when the unpatched outer tree has an error before a scoped def" do
    broken = <<-CR
      class Broken
        x = )
        def inside
          if
        end
      end
      CR
    vfs = Opal::VFS.new
    state = vfs.open("file:///broken.cr", broken, 1)
    start = broken.byte_index("if\n").not_nil!.to_u32
    stop = start + 2_u32
    patched = Opal::Syntax::TextEdit.new(Opal::TextRange.new(start, stop), Opal::IDE::StatementSite::PLACEHOLDER).apply(broken)

    Opal::IDE::PatchedParse.with_tree(state, patched, start, start, stop) do |tree, scoped|
      scope = if scoped && Opal::IDE::StatementSite.error_before?(state.tree.root, scoped.start, nil)
                Opal::IDE::StatementSite.at(broken, start, stop)
              else
                Opal::IDE::StatementSite.scope(tree, start, broken, start, stop, Opal::IDE::StatementSite::PLACEHOLDER)
              end
      scope.should be_nil
      scope.should eq Opal::IDE::StatementSite.at(broken, start, stop)
    end

    # An unclosed `if` inside `begin` degrades the enclosing `class` to an
    # ERROR in the unpatched tree, yet the patched buffer parses cleanly.
    ok = <<-CR
      class Ok
        def inside
          begin
            if
          end
        end
      end
      CR
    state2 = vfs.open("file:///ok.cr", ok, 1)
    start2 = ok.byte_index("if\n").not_nil!.to_u32
    stop2 = start2 + 2_u32
    patched2 = Opal::Syntax::TextEdit.new(Opal::TextRange.new(start2, stop2), Opal::IDE::StatementSite::PLACEHOLDER).apply(ok)

    Opal::IDE::PatchedParse.with_tree(state2, patched2, start2, start2, stop2) do |tree, scoped|
      scope = if scoped && Opal::IDE::StatementSite.error_before?(state2.tree.root, scoped.start, nil)
                Opal::IDE::StatementSite.at(ok, start2, stop2)
              else
                Opal::IDE::StatementSite.scope(tree, start2, ok, start2, stop2, Opal::IDE::StatementSite::PLACEHOLDER)
              end
      scope.should eq Opal::IDE::StatementSite::Scope::Def
    end
  end
end

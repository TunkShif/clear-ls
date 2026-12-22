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
    vfs = ClearLS::VFS.new
    state = vfs.open("file:///demo.cr", src, 1)

    in_def = src.byte_index("y\n").not_nil!.to_u32
    patched_in_def = ClearLS::Syntax::TextEdit.new(ClearLS::TextRange.new(in_def, in_def + 1), "__cl__").apply(src)
    ClearLS::IDE::PatchedParse.with_tree(state, patched_in_def, in_def, in_def, in_def + 1) do |tree, scoped|
      scoped.should_not be_nil
      def_start = src.byte_index("def alpha").not_nil!.to_u32
      scoped.not_nil!.start.should eq def_start
      leaf = tree.node_at(in_def, in_def + 6).not_nil!
      leaf.text.should eq "__cl__"
    end

    outside = src.byte_index("top = 1").not_nil!.to_u32
    patched_outside = ClearLS::Syntax::TextEdit.new(ClearLS::TextRange.new(outside, outside + 3), "__cl__").apply(src)
    ClearLS::IDE::PatchedParse.with_tree(state, patched_outside, outside, outside, outside + 3) do |tree, scoped|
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
    vfs = ClearLS::VFS.new
    state = vfs.open("file:///broken.cr", broken, 1)
    start = broken.byte_index("if\n").not_nil!.to_u32
    stop = start + 2_u32
    patched = ClearLS::Syntax::TextEdit.new(ClearLS::TextRange.new(start, stop), ClearLS::IDE::StatementSite::PLACEHOLDER).apply(broken)

    ClearLS::IDE::PatchedParse.with_tree(state, patched, start, start, stop) do |tree, scoped|
      scope = if scoped && ClearLS::IDE::StatementSite.error_before?(state.tree.root, scoped.start, nil)
                ClearLS::IDE::StatementSite.at(broken, start, stop)
              else
                ClearLS::IDE::StatementSite.scope(tree, start, broken, start, stop, ClearLS::IDE::StatementSite::PLACEHOLDER)
              end
      scope.should be_nil
      scope.should eq ClearLS::IDE::StatementSite.at(broken, start, stop)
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
    patched2 = ClearLS::Syntax::TextEdit.new(ClearLS::TextRange.new(start2, stop2), ClearLS::IDE::StatementSite::PLACEHOLDER).apply(ok)

    ClearLS::IDE::PatchedParse.with_tree(state2, patched2, start2, start2, stop2) do |tree, scoped|
      scope = if scoped && ClearLS::IDE::StatementSite.error_before?(state2.tree.root, scoped.start, nil)
                ClearLS::IDE::StatementSite.at(ok, start2, stop2)
              else
                ClearLS::IDE::StatementSite.scope(tree, start2, ok, start2, stop2, ClearLS::IDE::StatementSite::PLACEHOLDER)
              end
      scope.should eq ClearLS::IDE::StatementSite::Scope::Def
    end
  end
end

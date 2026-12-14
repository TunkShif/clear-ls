require "spec"
require "../src/clear_ls"

class ClearLS::Semantics::DefMap
  # Test-only convenience helper for populating a DefMap without DefMapBuilder.
  def add_file(file : ClearLS::FileId, tree : ClearLS::Items::ItemTree) : Nil
    invalidate_caches
    tree.items.each { |item| add_test_item(file, item, PROGRAM) }
    tree.mixins.each do |m|
      next if ClearLS::Items::Cond.all(m.conditions, @flags) == false
      site = Site.new(file, ClearLS::Items::Item.new(ClearLS::Items::ItemKind::Module, m.path, m.range, m.range))
      m.extend ? add_extend(PROGRAM, m.path, site) : add_include(PROGRAM, m.path, site)
    end
    invalidate_caches
  end

  private def add_test_item(file : ClearLS::FileId, item : ClearLS::Items::Item, ns : TypeId) : Nil
    return if ClearLS::Items::Cond.all(item.conditions, @flags) == false
    if item.kind.namespace? || item.kind.alias? || item.kind.type_def?
      target = declare_namespace(file, item, ns)
      site = self[target].sites.last
      item.mixins.each do |m|
        next if ClearLS::Items::Cond.all(m.conditions, @flags) == false
        m.extend ? add_extend(target, m.path, site) : add_include(target, m.path, site)
      end
      item.children.each { |child| add_test_item(file, child, target) }
    else
      add_member(ns, file, item)
    end
  end
end

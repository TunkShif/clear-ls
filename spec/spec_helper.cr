require "spec"
require "../src/opal"

class Opal::Semantics::DefMap
  # Test-only convenience helper for populating a DefMap without DefMapBuilder.
  def add_file(file : Opal::FileId, tree : Opal::Items::ItemTree) : Nil
    invalidate_caches
    tree.items.each { |item| add_test_item(file, item, PROGRAM) }
    tree.mixins.each do |m|
      next if Opal::Items::Cond.all(m.conditions, @flags) == false
      site = Site.new(file, Opal::Items::Item.new(Opal::Items::ItemKind::Module, m.path, m.range, m.range))
      m.extend ? add_extend(PROGRAM, m.path, site) : add_include(PROGRAM, m.path, site)
    end
    invalidate_caches
  end

  private def add_test_item(file : Opal::FileId, item : Opal::Items::Item, ns : TypeId) : Nil
    return if Opal::Items::Cond.all(item.conditions, @flags) == false
    if item.kind.namespace? || item.kind.alias? || item.kind.type_def?
      target = declare_namespace(file, item, ns)
      site = self[target].sites.last
      item.mixins.each do |m|
        next if Opal::Items::Cond.all(m.conditions, @flags) == false
        m.extend ? add_extend(target, m.path, site) : add_include(target, m.path, site)
      end
      item.children.each { |child| add_test_item(file, child, target) }
    else
      add_member(ns, file, item)
    end
  end
end

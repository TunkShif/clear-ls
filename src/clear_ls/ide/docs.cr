require "../semantics/def_map"

module ClearLS::IDE
  # Docs as `crystal docs` shows them (Phase 22). `:ditto:` is resolved
  # earlier, when items are lowered (`Items::Lower#doc_for`), like the
  # compiler's `TopLevelVisitor#check_ditto`. Here, where docs are shown:
  #
  # - `:nodoc:`: no doc (completion hides these items itself);
  # - `:showdoc:`: dropped;
  # - a line `:inherit:` becomes the doc of the same method in the
  #   nearest ancestor (same name and number of positional params, not
  #   the compiler's restriction match), or is dropped;
  # - a def with no doc takes the previous overload's in the same type,
  #   else the ancestor's with "Description copied from" (as
  #   `Doc::Method#compute_doc_info`).
  module Docs
    def self.for(map : Semantics::DefMap, site : Semantics::Site) : String?
      item = site.item
      doc = item.doc
      callable = item.kind.def? || item.kind.macro?
      if doc.nil?
        return nil unless callable
        owner = owner_of(map, site)
        return previous_overload_doc(map, owner, site) || ancestor_doc(map, owner, site, copied: true)
      end
      return nil if doc.starts_with?(":nodoc:")
      doc = doc.lchop(":showdoc:").lstrip if doc.starts_with?(":showdoc:")
      if callable && doc.each_line.any? { |l| l.strip == ":inherit:" }
        inherited = ancestor_doc(map, owner_of(map, site), site, copied: false)
        doc = doc.lines.compact_map { |l| l.strip == ":inherit:" ? inherited : l }.join('\n')
      end
      doc.strip.empty? ? nil : doc
    end

    # The type whose body declares *site* (the program for a top-level def).
    private def self.owner_of(map : Semantics::DefMap, site : Semantics::Site) : Semantics::TypeId
      map.namespace_at(site.file, site.item.range.start)
    end

    private def self.key(item : Items::Item) : String
      item.signature.try(&.receiver) ? "self.#{item.name}" : item.name
    end

    private def self.arity(item : Items::Item) : Int32
      item.signature.try(&.params.count(&.kind.positional?)) || 0
    end

    # `previous_def_docs`: an earlier overload of the same name in the
    # same type that has a doc.
    private def self.previous_overload_doc(map : Semantics::DefMap, owner : Semantics::TypeId, site : Semantics::Site) : String?
      sites = map[owner].members[key(site.item)]? || return nil
      idx = sites.index(site) || return nil
      sites[0...idx].reverse_each do |s|
        next unless s.item.kind == site.item.kind
        if d = s.item.doc
          return d.starts_with?(":nodoc:") ? nil : d
        end
      end
      nil
    end

    private def self.ancestor_doc(map : Semantics::DefMap, owner : Semantics::TypeId, site : Semantics::Site, copied : Bool) : String?
      k = key(site.item)
      n = arity(site.item)
      map.ancestors(owner).each do |anc|
        next if anc == owner
        sites = map[anc].members[k]? || next
        found = sites.find { |s| s.item.kind == site.item.kind && arity(s.item) == n && s.item.doc } || next
        doc = self.for(map, found) || next
        return copied ? "#{doc}\n\n_Description copied from `#{map[anc].full_name}`_" : doc
      end
      nil
    end
  end
end

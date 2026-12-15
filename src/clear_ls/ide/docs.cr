require "../semantics/def_map"

module ClearLS::IDE
  # Docs as `crystal docs` shows them. `:ditto:` is resolved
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
    #
    # Several classes emitted by one macro call share `call_range`.
    # `namespace_at` then picks whichever class was registered first.
    # A macro item is owned by the type that lists that item.
    private def self.owner_of(map : Semantics::DefMap, site : Semantics::Site) : Semantics::TypeId
      if owner = map.member_owner_of(site)
        return owner
      end
      if site.item.origin.macro? || site.item.expansion
        if ref = site.item.expansion
          if exp = map.expansions[ref[0]]?
            if found = unique_member_owner(map, exp.owner_ns, site)
              return found
            end
          end
        end
        if found = unique_member_owner(map, Semantics::DefMap::PROGRAM, site)
          return found
        end
      end
      map.namespace_at(site.file, site.item.range.start)
    end

    private def self.unique_member_owner(map : Semantics::DefMap, ns : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId?
      found = [] of Semantics::TypeId
      collect_member_owners(map, ns, site, found)
      found.size == 1 ? found[0] : nil
    end

    private def self.collect_member_owners(map : Semantics::DefMap, ns : Semantics::TypeId, site : Semantics::Site, found : Array(Semantics::TypeId)) : Nil
      info = map[ns]
      found << info.id if owns_member?(info, site)
      return if found.size > 1
      info.types.each_value { |child| collect_member_owners(map, child, site, found) }
    end

    private def self.owns_member?(info : Semantics::TypeInfo, site : Semantics::Site) : Bool
      info.members.each_value do |sites|
        return true if sites.any? { |s| s.file == site.file && s.item.same?(site.item) }
      end
      false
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

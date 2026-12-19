module ShowcaseDocs
  abstract class Storage
    # Reads the record identified by *id* from storage.
    abstract def fetch(id : Int32) : String?
  end

  class MemoryStorage < Storage
    def initialize(@entries : Hash(Int32, String))
    end

    # Reads the record identified by *id* from memory.
    def fetch(id : Int32) : String?
      @entries[id]?
    end

    # :ditto:
    def lookup(id : Int32) : String?
      fetch(id)
    end
  end

  def self.demo
    store = MemoryStorage.new({1 => "crystal"})
    store.lookup(1)
  end
end

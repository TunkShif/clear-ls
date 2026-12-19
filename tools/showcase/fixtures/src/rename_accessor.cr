module RenameDemo
  class Item
    property name = "crystal"

    def initialize(@name : String)
    end
  end

  def self.update
    item = Item.new(name: "clear-ls")
    item.name = "opal"
    puts item.name
  end
end

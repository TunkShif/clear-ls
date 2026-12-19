module HintsDemo
  alias TagList = Array(String)

  class Note
    property title = "Release"
    property tags : TagList = ["lsp", "crystal"]

    def slug
      @title.downcase
    end
  end

  def self.demo(notes : Array(Note))
    titles = notes.map { |n| n.slug }
    first = notes.first?
    {titles, first}
  end
end

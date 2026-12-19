require "json"

module CompDemo
  record Article, title : String, tags : Array(String)

  def self.preview(articles : Array(Article))
    first_title = articles.map(&.title).first
    first_title.st
  end
end

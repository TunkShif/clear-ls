module BlockDemo
  def self.print_names(names : Array(String))
    names.each { |n| puts n.upcase }
  end
end

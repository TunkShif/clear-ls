module NavDemo
  class User
    property name : String

    def initialize(@name)
    end

    def greet : String
      "Hello, #{@name}"
    end
  end

  # Reopened class in another section/file
  class User
    def badge : String
      "[#{@name}]"
    end
  end
end

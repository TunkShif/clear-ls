module Demo
  module Models
    # Represents an application user.
    class User
      ROLE = :member

      getter name : String
      getter age : Int32

      def initialize(@name : String, @age : Int32)
      end

      # Formats a greeting for this user.
      def greet(prefix : String, exclaim : Bool = false) : String
        suffix = exclaim ? "!" : "."
        "#{prefix}, #{@name}#{suffix}"
      end
    end
  end
end

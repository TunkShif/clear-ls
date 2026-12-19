module MacroLiveDemo
  class Model
    FIELDS = {} of String => String

    macro field(name, type)
      {% FIELDS[name.stringify] = type.stringify %}
      property {{name.id}} : {{type}}
    end

    macro finished
      def field_names : Array(String)
        {{ FIELDS.keys }}
      end
    end
  end

  class User < Model
    field username, String
    field age, Int32
  end

  def self.demo(user : User)
    name = user.username
    bytes = Slice[1_u8, 2_u8, 3_u8]
    {name, user.field_names, bytes}
  end
end

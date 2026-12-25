module Plug
  macro included
    def plugged : String; "yes"; end
  end
end

class Square
  include Plug
  {% for n in %w(width height) %}
    def {{n.id}} : Int32; 2; end
  {% end %}
  getter name : String = "sq"

  def initialize
    @label = "square"
  end

  def area
    @label.size * width
  end
end
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
macro define_fsm(name, transitions)
  class {{name.id}}
    enum State
      {% for pair in transitions %}
        {{pair[0].id.camelcase}}
        {{pair[2].id.camelcase}}
      {% end %}
    end

    {% for pair in transitions %}
      def {{pair[1].id}}! : State
        State::{{pair[2].id.camelcase}}
      end
    {% end %}
  end
end

define_fsm(StepJob, [{:idle, :run, :done}])

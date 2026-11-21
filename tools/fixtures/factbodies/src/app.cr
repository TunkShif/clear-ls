class Crate
  delegate size, each, to: @items
  @items = [1, 2]

  {% for n in %w(width) %}
    def {{n.id}}_wrap
      {{n.id}}_impl
    end
  {% end %}

  def width_impl : Int32
    1
  end
end

crate = Crate.new
s = crate.size
w = crate.width_wrap
crate.each { |i| puts i }

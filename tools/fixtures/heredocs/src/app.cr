SINGLE = {
  "src/nav.cr" => <<-CR,
    class Shape
    end
    CR
}

MULTI = {
  "a.cr" => <<-A,
    one
    A
  "b.cr" => <<-B,
    two
    B
}

ARR = [
  <<-A,
    one
    A
]

def render(count : Int32)
  <<-TEXT
    count=#{count.abs}
    TEXT
end

msg = render(3)

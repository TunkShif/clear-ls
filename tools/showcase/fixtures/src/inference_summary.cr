module SummaryDemo
  record Item, name : String, price : Int32

  def self.add(a, b)
    a + b
  end

  def self.demo(items : Array(Item))
    total = add(40, 2)
    greeting = add("hello ", "crystal")
    grouped = items.group_by(&.name)
    prices = items.compact_map { |i| i.price > 0 ? i.price : nil }
    {total, greeting, grouped, prices}
  end
end

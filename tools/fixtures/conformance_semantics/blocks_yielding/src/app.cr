class Builder
  getter items = [] of String

  def add(item : String) : Nil
    @items << item
  end

  def self.build(&) : Array(String)
    b = new
    with b yield
    b.items
  end
end

def map_num(n : Int32, &block : Int32 -> String) : String
  yield n
end

def with_pair(&)
  yield 10, "ok"
end

def run_blocks(arr : Array(Int32) | Array(String)) : String
  mapped = map_num(3) { |v| v.to_s }
  # ^ hover:String
  #                      ^ hover:Int32

  pair_res = with_pair do |num, label|
    # ^ hover:String
    #                      ^ hover:Int32
    #                           ^ hover:String
    "#{label}:#{num}"
  end

  proc_fn = ->(x : Int32) { x * 2 }
  # ^ hover:"Proc(Int32, Int32)"
  doubled = proc_fn.call(5)
  # ^ hover:Int32

  arr.each do |elem|
    elem_str = elem.to_s
    # ^ hover:String
    #          ^ hover:"Int32 | String"
    elem_str
  end

  built = Builder.build do
  # ^ hover:Array(String)
    add("one")
    # ^ def:src/app.cr:4
  end

  "#{mapped} #{pair_res} #{doubled} #{built.size}"
end

run_blocks([1, 2])
run_blocks(["a", "b"])

class ItemRepo
  def all_items : Array(String)
    ["a", "b"]
  end
end

def run_shorthand_chains(opt_text : String?, opt_repo : ItemRepo?) : Nil
  span = opt_text.try(&.to_i?).try &.seconds
  # ^ hover:Time::Span?
  all = opt_repo.try(&.all_items)
  # ^ hover:"Array(String)?"
  _ = {span, all}
end

run_shorthand_chains("5", ItemRepo.new)

class HookConfig
  property hook

  def hook(&@hook : Int32 ->)
  end
end

def run_hook_config(cfg : HookConfig) : Nil
  hook_fn = cfg.hook
  # ^ hover:"Proc(Int32, Nil)?"
  cfg.hook.try &.call(1)
  _ = hook_fn
end

hc = HookConfig.new
hc.hook { |n| _ = n }
run_hook_config(hc)

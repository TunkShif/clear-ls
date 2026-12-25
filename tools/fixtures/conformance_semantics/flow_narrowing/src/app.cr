def maybe_str(flag : Bool) : String?
  flag ? "hello" : nil
end

def analyze(flag : Bool, val : Int32 | String) : Int32
  str = maybe_str(flag)
  # ^ hover:String?
  if str
    len = str.size
    # ^ hover:Int32
    #     ^ hover:String
  end

  unless str.nil?
    up = str.upcase
    # ^ hover:String
  end

  if val.is_a?(String)
    sz = val.size
    # ^ hover:Int32
    #    ^ hover:String
  else
    ab = val.abs
    # ^ hover:Int32
    #    ^ hover:Int32
  end

  picked = case val
  # ^ hover:Int32
           when Int32
             val.abs
             # ^ hover:Int32
           when String
             val.size
             # ^ hover:String
           else
             0
           end

  tried = str.try { |inner| inner.size }
  # ^ hover:Int32?
  #                  ^ hover:String

  return 0 unless str
  after_guard = str.size
  # ^ hover:Int32
  #             ^ hover:String

  begin
    after_guard + picked + (tried || 0)
  rescue ex : ArgumentError
    msg = ex.message
    # ^ hover:String?
    #     ^ hover:ArgumentError
    msg ? msg.size : 0
  end
end

analyze(true, "abc")
analyze(false, -7)

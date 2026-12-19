module CfgDemo
  def self.format(input : Int32 | String | Nil)
    return "empty" if input.nil?

    if input.is_a?(Int32)
      doubled = input * 2
      doubled.to_s
    else
      trimmed = input.strip
      trimmed.upcase
    end
  end
end

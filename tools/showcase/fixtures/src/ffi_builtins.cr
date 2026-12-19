lib LibDemo
  # Cosine of *x* radians.
  fun cos(x : Float64) : Float64
end

module FfiDemo
  def self.demo(ptr : Pointer(UInt8))
    val = LibDemo.cos(0.5)
    len = LibC.strlen(ptr)
    sz = sizeof(Int64)
    ver = Crystal::VERSION
    {val, len, sz, ver}
  end
end

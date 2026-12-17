class Holder(T)
  @value : T

  def initialize(@value : T)
  end

  def get : T
    @value
  end

  def map(& : T -> U) : Holder(U) forall U
    Holder(U).new(yield @value)
  end
end

b = Holder(Int32).new(1)
n = b.get

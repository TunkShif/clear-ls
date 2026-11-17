class P1(A)
  def initialize(@a : A, @flag = false)
  end
end

args = ARGV
input = STDIN
name = PROGRAM_NAME
argc = ARGC_UNSAFE
ver = Crystal::VERSION
words = Array.new(3) { "x" }
box = P1.new(1, flag: true)
sprintf "%s", "hi"
sprintf "%s", ["hi"]

# Architectural comparison suite: whole-program single-entry compiler
# inference vs. modular per-declaration static analysis.
# Pattern credit: marmenlind/marmennill-lsp-bench (https://github.com/marmenlind/marmennill-lsp-bench).

class AppConfig
  getter host : String

  def initialize(@host : String)
  end
end

class Connection
  getter? closed : Bool = false
end

# 1. Unannotated def parameters inferred only from a single call site
def consume_unannotated(cfg, buf) : String
  host_val = cfg.host
  buf << host_val
  buf.to_s
end

# 2. Generic parameter T inside a generic class instantiated with one type
class Pool(T)
  def initialize(@item : T)
  end

  def checkout(resource : T) : T
    local_res = resource
    local_res
  end
end

# 3. Abstract supertype parameter narrowed by a single concrete caller
def double_int(num : Int) : Int
  num + num
end

# 4. Abstract def called from base class with a single concrete override
abstract class ItemFactory
  abstract def build_label : String

  def render : String
    build_label
  end
end

class JsonFactory < ItemFactory
  def build_label : String
    "json"
  end
end

# 5. Unconstrained generic module parameter Stmt instantiated in one includer
class Statement
  def scalar : Int32
    1
  end
end

module QueryMethods(Stmt)
  abstract def build(sql : String) : Stmt

  def run_scalar(sql : String)
    # scratch_stmt
    build(sql).scalar
  end
end

class Database
  include QueryMethods(Statement)

  def build(sql : String) : Statement
    Statement.new
  end
end

def run_tradeoffs : Nil
  cfg = AppConfig.new("localhost")
  buf = IO::Memory.new
  _ = consume_unannotated(cfg, buf)

  conn = Connection.new
  pool = Pool(Connection).new(conn)
  _ = pool.checkout(conn)

  _ = double_int(21)

  factory : ItemFactory = JsonFactory.new
  _ = factory.render

  db = Database.new
  _ = db.run_scalar("select 1")
end

run_tradeoffs

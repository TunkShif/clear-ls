require "./lucky_env"
require "./models"

# 1. Built-in LuckyEnv.development? (generated inside module LuckyEnv)
dev_flag = LuckyEnv.development?
# ^ hover:Bool
#                   ^ hover:Bool

# 2. Top-level macro call dynamically adding LuckyEnv.foobaz?
LuckyEnv.add_env :foobaz
foobar = LuckyEnv.foobaz?
# ^ hover:Bool
#                 ^ hover:Bool

LuckyEnv.add_env :hahaha
branched = if LuckyEnv.hahaha?
# ^ hover:"Int32 | String"
             777
           else
             "ss"
           end

# 3. Avram ORM generated query chain + block argument inference
has_admin = UserQuery.new.email("foobar").any? { |elem| elem.admin?.not_nil! }
# ^ hover:Bool
#                         ^ hover:UserQuery
#                                                 ^ hover:User
#                                                       ^ hover:User

# scratch line for completion checks
"#{dev_flag} #{foobar} #{branched} #{has_admin}"

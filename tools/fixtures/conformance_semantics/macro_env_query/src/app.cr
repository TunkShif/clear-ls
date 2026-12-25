require "./app_env"
require "./models"

# 1. Module-body generated predicate (AppEnv.development?)
dev_flag = AppEnv.development?
# ^ hover:Bool
#                 ^ hover:Bool

# 2. Top-level macro call dynamically adding AppEnv.staging? / AppEnv.canary?
AppEnv.register_env :staging
staging_flag = AppEnv.staging?
# ^ hover:Bool
#                     ^ hover:Bool

AppEnv.register_env :canary
branched = if AppEnv.canary?
# ^ hover:"Int32 | String"
             100
           else
             "fallback"
           end

# 3. Two-stage schema/query macro chain + Enumerable(Account) block inference
has_verified = AccountQuery.new.handle("ada").any? { |rec| rec.verified?.not_nil! }
# ^ hover:Bool
#                               ^ hover:AccountQuery
#                                                     ^ hover:Account
#                                                          ^ hover:Account

# scratch line for completion checks
"#{dev_flag} #{staging_flag} #{branched} #{has_verified}"

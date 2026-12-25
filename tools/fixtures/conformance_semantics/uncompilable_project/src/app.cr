require "./broken_wip"
require "./models"

# 1. Macros while the project does NOT compile (including an invalid call below)
dev_flag = AppEnv.development?
# ^ hover:Bool
#                 ^ hover:Bool
AppEnv.register_env :staging
AppEnv.nonexistent_call
staging_flag = AppEnv.staging?
# ^ hover:Bool

has_verified = AccountQuery.new.handle("ada").any? { |rec| rec.verified?.not_nil! }
# ^ hover:Bool
#                               ^ hover:AccountQuery
#                                                     ^ hover:Account

MiniWeb.configure do |config|
  url = config.plugin.endpoint_url
  # ^ hover:String
  #                   ^ def:src/models.cr:145
  # scratch_cfg
  url
end

def run_mixed(items : Array(Item), maybe : String?, io : IO) : String
  # 2. Macro-generated ORM methods while uncompilable
  rec = ChannelConfig.get(channel_id: "c1")
  # ^ hover:ChannelConfig?
  created = ChannelConfig.create(channel_id: "c1")
  # ^ hover:ChannelConfig
  alerts = created.alerts_enabled?
  # ^ hover:Bool

  # 3. Non-macro Crystal features: flow narrowing, stdlib chains, generics, navigation
  narrowed_len = if maybe
  # ^ hover:Int32
                   maybe.size
                   # ^ hover:String
                 else
                   0
                 end

  names = items.map(&.label)
  # ^ hover:Array(String)
  #                   ^ def:src/models.cr:173
  counts = names.tally
  # ^ hover:"Hash(String, Int32)"

  box = Wrapper.wrap(42)
  # ^ hover:Wrapper(Int32)
  #             ^ def:src/models.cr:162
  unwrapped = box.value
  # ^ hover:Int32

  line = io.gets(10)
  # ^ hover:String?
  #         ^ def:io.cr

  greeted = format_greeting("ada", true)
  # ^ hover:String
  #         ^ def:src/models.cr:178

  # scratch_body
  "#{rec} #{alerts} #{narrowed_len} #{counts.size} #{unwrapped} #{line} #{greeted}"
end

run_mixed([Item.new("a")], "hi", STDOUT)

require "./settings"
require "./group_setting"

# 1. Marten `namespace :dian` settings usage inside `configure :development`
MiniMarten.configure :development do |config|
  config.debug = true
  dian_cfg = config.dian
  # ^ hover:Dian::Settings
  #                 ^ def:src/settings.cr:5
  url = config.dian.napcat_http_url
  # ^ hover:String
  #                 ^ def:src/settings.cr:7
  config.dian.napcat_token = "tok"
  # scratch_config
  url
end

# 2. Marten ORM model usage (GroupSetting.get / GroupSetting.create / field predicates)
def notify_status(gid : String) : Bool
  setting = GroupSetting.get(group_id: gid)
  # ^ hover:GroupSetting?
  #                      ^ hover:GroupSetting?
  created = GroupSetting.create(group_id: gid)
  # ^ hover:GroupSetting
  #                      ^ hover:GroupSetting
  enabled = setting.try(&.enabled?) || false
  # ^ hover:Bool
  #                       ^ hover:Bool
  steam_on = created.steam_status_enabled?
  # ^ hover:Bool
  # scratch_model
  enabled || steam_on
end

notify_status("10001")

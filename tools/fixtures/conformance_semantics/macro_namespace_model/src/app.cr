require "./settings"
require "./channel_config"

# 1. Settings `namespace :plugin` usage inside `configure :development`
MiniWeb.configure :development do |config|
  config.debug = true
  plugin_cfg = config.plugin
  # ^ hover:Plugin::Settings
  #                   ^ def:src/settings.cr:5
  url = config.plugin.endpoint_url
  # ^ hover:String
  #                   ^ def:src/settings.cr:7
  config.plugin.auth_token = "tok"
  # scratch_config
  url
end

# 2. Model usage (ChannelConfig.get / ChannelConfig.create / field predicates)
def check_channel(cid : String) : Bool
  record = ChannelConfig.get(channel_id: cid)
  # ^ hover:ChannelConfig?
  #                      ^ hover:ChannelConfig?
  created = ChannelConfig.create(channel_id: cid)
  # ^ hover:ChannelConfig
  #                       ^ hover:ChannelConfig
  enabled = record.try(&.enabled?) || false
  # ^ hover:Bool
  #                      ^ hover:Bool
  alerts = created.alerts_enabled?
  # ^ hover:Bool
  # scratch_model
  enabled || alerts
end

check_channel("ch-101")

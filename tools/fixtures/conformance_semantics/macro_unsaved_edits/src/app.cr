require "./defs"

# unsaved_env_register
# unsaved_env_use

def run_unsaved : String
  q = AccountQuery.new.handle("ada")
  # unsaved_query_use
  cfg_url = ""
  MiniWeb.configure do |config|
    cfg_url = config.plugin.endpoint_url
    # unsaved_cfg_use
  end
  rec = ChannelConfig.create
  # unsaved_rec_use
  # unsaved_broken_line
  "#{q.class} #{cfg_url} #{rec.channel_id}"
end

run_unsaved

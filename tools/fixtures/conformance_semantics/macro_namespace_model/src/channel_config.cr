require "./mini_web"

class ChannelConfig < MiniWeb::DB::Model
  table_name :channel_configs

  field :id, :big_int
  field :channel_id, :string
  field :enabled, :bool, default: false
  field :alerts_enabled, :bool, default: false

  def initialize(@channel_id : String = "", @enabled : Bool = false)
  end
end

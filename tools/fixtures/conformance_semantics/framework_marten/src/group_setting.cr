require "./mini_marten"

class GroupSetting < MiniMarten::DB::Model
  db_table :group_settings

  field :id, :big_int
  field :group_id, :string
  field :enabled, :bool, default: false
  field :steam_status_enabled, :bool, default: false

  def initialize(@group_id : String = "", @enabled : Bool = false)
  end
end

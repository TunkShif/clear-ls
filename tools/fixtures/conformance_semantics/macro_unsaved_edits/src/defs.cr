require "./framework"

class Account < MiniORM::Model
  schema do
    field handle : String
    # unsaved_schema_field
  end
end

class AccountQuery < Account::BaseQuery
end

module Plugin
  class Settings < MiniWeb::Conf::Settings
    namespace :plugin
    property endpoint_url = ""
    # unsaved_setting_prop
  end
end
# unsaved_new_namespace

class ChannelConfig < MiniWeb::Record
  field :channel_id, :string
  # unsaved_record_field
end

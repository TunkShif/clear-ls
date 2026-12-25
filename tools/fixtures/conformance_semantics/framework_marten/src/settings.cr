require "./mini_marten"

module Dian
  class Settings < MiniMarten::Conf::Settings
    namespace :dian

    property napcat_http_url = ""
    property napcat_token = ""
    property steam_api_key = ""
  end
end

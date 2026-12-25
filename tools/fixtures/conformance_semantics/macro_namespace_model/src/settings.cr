require "./mini_web"

module Plugin
  class Settings < MiniWeb::Conf::Settings
    namespace :plugin

    property endpoint_url = ""
    property auth_token = ""
    property api_key = ""
  end
end

# Minimal, neutralized reproduction of the explicit-receiver predicate-generator
# macro pattern inspired by Lucky's LuckyEnv (https://luckyframework.org/).
module AppEnv
  macro register_env(name)
    def AppEnv.{{ name.id }}? : Bool
      current == {{ name.id.stringify }}
    end
  end

  def self.current : String
    ENV.fetch("APP_ENV", "development")
  end

  register_env :development
  register_env :production
  register_env :test
end

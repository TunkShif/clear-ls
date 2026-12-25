# Minimal reproduction of LuckyEnv (explicit-receiver macro `def LuckyEnv.<name>? : Bool`,
# invoked both inside the module and dynamically at top level from another file).
module LuckyEnv
  macro add_env(name)
    def LuckyEnv.{{ name.id }}? : Bool
      environment == {{ name.id.stringify }}
    end
  end

  def self.environment : String
    ENV.fetch("LUCKY_ENV", "development")
  end

  add_env :development
  add_env :production
  add_env :test
end

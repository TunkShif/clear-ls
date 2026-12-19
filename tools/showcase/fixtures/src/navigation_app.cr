require "./navigation_models"

module NavDemo
  def self.render_card(user : User) : String
    header = user.badge
    "#{header} #{user.greet}"
  end

  def self.run
    u = User.new("Ada")
    render_card(u)
    u.badge
  end
end

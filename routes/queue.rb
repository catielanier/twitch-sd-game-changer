module QueueRoutes
  def self.registered(app)
    app.get "/queue" do
      success(
        scoreboard_service.queue
      )
    end
  end
end
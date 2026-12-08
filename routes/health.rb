module HealthRoutes
  def self.registered(app)
    app.get "/health" do
      success(
        {
          service: "whiff-city-stream-deck-api",
          version: "0.1.0",
          uptime: (
            Process.clock_gettime(Process::CLOCK_MONOTONIC) -
            settings.started_at
          ).to_i
        }
      )
    end

    app.get "/" do
      redirect "/health"
    end
  end
end
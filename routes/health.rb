module HealthRoutes
  def self.registered(app)
    app.get "/health" do
      realtime = settings.realtime_service
      state = realtime&.snapshot || {}

      success(
        {
          service: "whiff-city-stream-deck-api",
          version: "0.2.0",

          uptime: (
            Process.clock_gettime(Process::CLOCK_MONOTONIC) -
            settings.started_at
          ).to_i,

          services: {
            firebase: {
              listener_running: realtime&.running? || false,
              connected: state[:connected] == true,
              synchronized: state[:synchronized] == true,
              last_updated_at: state[:last_updated_at],
              error: state[:error]
            },

            twitch: {
              initialized: !settings.twitch_client.nil?,
              validation_running:
                settings.validation_thread&.alive? || false
            }
          }
        }
      )
    end

    app.get "/" do
      redirect "/health"
    end
  end
end
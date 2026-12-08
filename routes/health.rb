module HealthRoutes
  def self.registered(app)
    app.get "/health" do
      realtime = settings.realtime_service
      state = realtime&.snapshot || {}

      queue_manager = settings.queue_manager

      success(
        {
          service: "whiff-city-stream-deck-api",
          version: "0.3.0",

          uptime: (
            Process.clock_gettime(
              Process::CLOCK_MONOTONIC
            ) - settings.started_at
          ).to_i,

          services: {
            firebase: {
              listener_running:
                realtime&.running? || false,

              connected:
                state[:connected] == true,

              synchronized:
                state[:synchronized] == true,

              last_updated_at:
                state[:last_updated_at],

              error:
                state[:error]
            },

            twitch: {
              initialized:
                !settings.twitch_client.nil?,

              validation_running:
                settings.validation_thread&.alive? ||
                  false
            },

            startgg: {
              enabled:
                Settings.startgg_queue_enabled?,

              running:
                queue_manager&.running? || false,

              manager:
                queue_manager&.status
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
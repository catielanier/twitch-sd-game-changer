module QueueRoutes
  def self.registered(app)
    app.helpers do
      def queue_manager
        manager = settings.queue_manager

        unless manager && manager.running?
          failure(
            "Automatic queue management is disabled " \
            "or unavailable",
            status_code: 503,
            code: "queue_manager_unavailable"
          )
        end

        manager
      end
    end

    app.get "/queue" do
      success(
        scoreboard_service.queue
      )
    end

    app.get "/queue/status" do
      manager = settings.queue_manager

      success(
        {
          enabled: Settings.startgg_queue_enabled?,
          running: manager&.running? || false,

          manager:
            manager&.status
        }
      )
    end

    app.post "/queue/refresh" do
      success(
        queue_manager.refresh
      )
    end

    app.post "/queue/rotate" do
      success(
        queue_manager.rotate
      )
    end
  end
end
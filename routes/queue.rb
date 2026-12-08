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
          manager: manager&.status
        }
      )
    end

    app.post "/queue/refresh" do
      success(
        queue_manager.refresh
      )
    end

    app.post "/queue/rotate" do
      payload = json_payload

      context = required_match_context(payload)

      success(
        queue_manager.rotate(
          expected_context: context
        )
      )
    end

    app.post "/queue/submit" do
      payload = json_payload

      set_id = required_string(
        payload,
        "set_id"
      )

      context = required_match_context(payload)

      success(
        queue_manager.submit(
          expected_set_id: set_id,
          expected_context: context
        )
      )
    end

    app.post "/queue/reconcile" do
      success(
        queue_manager.reconcile_submission
      )
    end

    app.post "/queue/abandon-submission" do
      payload = json_payload

      submission_id = required_string(
        payload,
        "submission_id"
      )

      success(
        queue_manager.abandon_submission(
          expected_submission_id: submission_id
        )
      )
    end
  end
end
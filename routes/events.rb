require "json"

module EventsRoutes
  HEARTBEAT_INTERVAL = 15

  def self.registered(app)
    app.get "/events" do
      service = settings.realtime_service

      unless service
        failure(
          "Real-time service is unavailable",
          status_code: 503,
          code: "realtime_unavailable"
        )
      end

      broker = service.broker

      content_type "text/event-stream"

      headers(
        "Cache-Control" => "no-cache, no-transform",
        "X-Accel-Buffering" => "no"
      )

      stream do |out|
        begin
          current = broker.snapshot

          out << format_sse(current)

          revision = current[:revision]

          loop do
            update = broker.wait_for_update(
              revision,
              timeout: HEARTBEAT_INTERVAL
            )

            if update
              out << format_sse(update)

              revision = update[:revision]
            else
              out << ": heartbeat\n\n"
            end
          end

        rescue IOError, SystemCallError
          # Client disconnected.

        ensure
          out.close
        end
      end
    end

    app.get "/events/state" do
      service = settings.realtime_service

      unless service
        failure(
          "Real-time service is unavailable",
          status_code: 503,
          code: "realtime_unavailable"
        )
      end

      success(service.snapshot)
    end

    app.helpers do
      def format_sse(update)
        [
          "id: #{update[:revision]}",
          "event: scoreboard",
          "data: #{JSON.generate(update[:state])}",
          "",
          ""
        ].join("\n")
      end
    end
  end
end
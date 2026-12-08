module ScoreboardRoutes
  def self.registered(app)
    app.helpers do
      def firebase_client
        settings.firebase_mutex.synchronize do
          unless settings.firebase_client
            settings.set(
              :firebase_client,
              FirebaseClient.new
            )
          end

          settings.firebase_client
        end
      end

      def scoreboard_service
        client = firebase_client

        settings.firebase_mutex.synchronize do
          unless settings.scoreboard_service
            settings.set(
              :scoreboard_service,
              ScoreboardService.new(client)
            )
          end

          settings.scoreboard_service
        end
      end

      def required_match_context(payload)
        token = required_string(
          payload,
          "context_token"
        )

        unless token.match?(/\A[a-f0-9]{64}\z/)
          failure(
            "Invalid match context token",
            status_code: 400,
            code: "invalid_match_context"
          )
        end

        token
      end
    end

    app.get "/scoreboard" do
      success(
        scoreboard_service.state
      )
    end

    app.get "/scoreboard/cached" do
      realtime = settings.realtime_service

      unless realtime
        failure(
          "Real-time scoreboard service unavailable",
          status_code: 503,
          code: "realtime_unavailable"
        )
      end

      snapshot = realtime.snapshot

      unless snapshot[:connected] &&
             snapshot[:synchronized] &&
             snapshot[:scoreboard]

        failure(
          "Scoreboard state is not synchronized",
          status_code: 503,
          code: "scoreboard_not_synchronized"
        )
      end

      success(snapshot[:scoreboard])
    end

    app.post "/scoreboard/:side/increment" do
      context = required_match_context(
        json_payload
      )

      success(
        scoreboard_service.increment_score(
          params[:side],
          expected_context: context
        )
      )
    end

    app.post "/scoreboard/:side/decrement" do
      context = required_match_context(
        json_payload
      )

      success(
        scoreboard_service.decrement_score(
          params[:side],
          expected_context: context
        )
      )
    end

    app.post "/scoreboard/:side/losers/toggle" do
      context = required_match_context(
        json_payload
      )

      success(
        scoreboard_service.toggle_losers(
          params[:side],
          expected_context: context
        )
      )
    end

    app.post "/scoreboard/clear" do
      context = required_match_context(
        json_payload
      )

      success(
        scoreboard_service.clear_scores(
          expected_context: context
        )
      )
    end

    app.post "/scoreboard/swap" do
      context = required_match_context(
        json_payload
      )

      success(
        scoreboard_service.swap_sides(
          expected_context: context
        )
      )
    end
  end
end
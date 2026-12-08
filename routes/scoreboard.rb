module ScoreboardRoutes
  def self.registered(app)
    app.helpers do
      def scoreboard_service
        settings.firebase_mutex.synchronize do
          unless settings.scoreboard_service
            client = FirebaseClient.new

            settings.set(
              :scoreboard_service,
              ScoreboardService.new(client)
            )
          end

          settings.scoreboard_service
        end
      end
    end

    app.get "/scoreboard" do
      success(
        scoreboard_service.state
      )
    end

    app.post "/scoreboard/:side/increment" do
      success(
        scoreboard_service.increment_score(
          params[:side]
        )
      )
    end

    app.post "/scoreboard/:side/decrement" do
      success(
        scoreboard_service.decrement_score(
          params[:side]
        )
      )
    end

    app.post "/scoreboard/:side/losers/toggle" do
      success(
        scoreboard_service.toggle_losers(
          params[:side]
        )
      )
    end

    app.post "/scoreboard/clear" do
      success(
        scoreboard_service.clear_scores
      )
    end

    app.post "/scoreboard/swap" do
      success(
        scoreboard_service.swap_sides
      )
    end
  end
end
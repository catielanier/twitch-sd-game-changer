module TwitchRoutes
  def self.registered(app)
    app.helpers do
      def twitch_client
        settings.twitch_mutex.synchronize do
          unless settings.twitch_client
            settings.set(
              :twitch_client,
              TwitchClient.new
            )
          end

          settings.twitch_client
        end
      end

      def update_twitch_category
        payload = json_payload

        game_name = required_string(
          payload,
          "game_name"
        )

        result = twitch_client.change_category(game_name)

        success(
          {
            message: "Twitch category updated successfully"
          }.merge(result)
        )
      end
    end

    app.get "/twitch/category" do
      success(twitch_client.current_category)
    end

    app.put "/twitch/category" do
      update_twitch_category
    end

    # Backwards compatibility.
    app.put "/" do
      update_twitch_category
    end
  end
end
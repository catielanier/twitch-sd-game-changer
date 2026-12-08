require "dotenv/load"

module Settings
  ROOT = File.expand_path("..", __dir__)

  module_function

  # Local API

  def api_host
    ENV.fetch("API_HOST", "127.0.0.1")
  end

  def api_port
    Integer(ENV.fetch("API_PORT", "4567"))
  end

  # Twitch

  def twitch_client_id
    required("TWITCH_CLIENT_ID")
  end

  def twitch_client_secret
    required("TWITCH_CLIENT_SECRET")
  end

  def twitch_broadcaster_id
    required("TWITCH_BROADCASTER_ID")
  end

  def twitch_redirect_uri
    ENV.fetch(
      "TWITCH_REDIRECT_URI",
      "http://localhost:4568/callback"
    )
  end

  def twitch_token_file
    File.expand_path(
      ENV.fetch(
        "TWITCH_TOKEN_FILE",
        "storage/twitch-tokens.json"
      ),
      ROOT
    )
  end

  # Firebase

  def firebase_api_key
    required("FIREBASE_API_KEY")
  end

  def firebase_database_url
    required("FIREBASE_DATABASE_URL")
      .sub(%r{/+\z}, "")
  end

  def firebase_email
    required("FIREBASE_EMAIL")
  end

  def firebase_password
    value = ENV["FIREBASE_PASSWORD"]

    if value.nil? || value.empty?
      raise ArgumentError,
            "Missing configuration: FIREBASE_PASSWORD"
    end

    value
  end

  # Whiff City

  def scoreboard_id
    required("WHIFF_CITY_SCOREBOARD_ID")
  end

  # Start.gg

  def startgg_api_token
    required("STARTGG_API_TOKEN")
  end

  def startgg_queue_enabled?
    ENV.fetch(
      "STARTGG_QUEUE_ENABLED",
      "false"
    ).strip.downcase == "true"
  end

  def startgg_poll_interval
    interval = Integer(
      ENV.fetch("STARTGG_POLL_INTERVAL", "30")
    )

    unless interval.between?(10, 300)
      raise ArgumentError,
            "STARTGG_POLL_INTERVAL must be between 10 and 300 seconds"
    end

    interval
  end

  # Shared

  def required(key)
    value = ENV[key].to_s.strip

    if value.empty?
      raise ArgumentError,
            "Missing configuration: #{key}"
    end

    value
  end
end
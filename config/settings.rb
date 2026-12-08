require "dotenv/load"

module Settings
  ROOT = File.expand_path("..", __dir__)

  module_function

  def api_host
    ENV.fetch("API_HOST", "127.0.0.1")
  end

  def api_port
    Integer(ENV.fetch("API_PORT", "4567"))
  end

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

  def required(key)
    value = ENV[key].to_s.strip

    if value.empty?
      raise ArgumentError, "Missing configuration: #{key}"
    end

    value
  end
end
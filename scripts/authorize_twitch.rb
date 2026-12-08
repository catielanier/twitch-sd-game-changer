require "webrick"
require "securerandom"
require "net/http"
require "uri"
require "json"
require "openssl"

require_relative "../config/settings"
require_relative "../services/twitch_client"

class TwitchAuthorization
  AUTH_URL = "https://id.twitch.tv/oauth2"

  def initialize
    @client_id = Settings.twitch_client_id
    @client_secret = Settings.twitch_client_secret
    @broadcaster_id = Settings.twitch_broadcaster_id
    @redirect_uri = Settings.twitch_redirect_uri

    @callback = URI(@redirect_uri)
    @state = SecureRandom.hex(32)
    @authorized = false

    validate_callback!
  end

  def run
    server = WEBrick::HTTPServer.new(
      BindAddress: "127.0.0.1",
      Port: @callback.port,
      AccessLog: [],
      Logger: WEBrick::Log.new(
        $stderr,
        WEBrick::Log::WARN
      )
    )

    server.mount_proc(@callback.path) do |request, response|
      handle_callback(request, response, server)
    end

    trap("INT") { server.shutdown }
    trap("TERM") { server.shutdown }

    puts
    puts "Authorize Whiff City Stream Deck API"
    puts
    puts "Open this URL in your browser:"
    puts
    puts authorization_url
    puts
    puts "Sign in using the broadcasting Twitch account."
    puts "Waiting for Twitch authorization..."
    puts

    server.start

    @authorized
  end

  private

  def validate_callback!
    unless @callback.scheme == "http" &&
           ["localhost", "127.0.0.1"].include?(@callback.host) &&
           !@callback.path.empty?

      raise ArgumentError,
            "Twitch callback must use a local HTTP URL"
    end
  end

  def authorization_url
    uri = URI("#{AUTH_URL}/authorize")

    uri.query = URI.encode_www_form(
      client_id: @client_id,
      redirect_uri: @redirect_uri,
      response_type: "code",
      scope: TwitchClient::REQUIRED_SCOPE,
      state: @state,
      force_verify: "true"
    )

    uri.to_s
  end

  def handle_callback(request, response, server)
    response["Content-Type"] = "text/plain; charset=utf-8"

    unless request.request_method == "GET"
      response.status = 405
      response.body = "Method not allowed."
      return
    end

    unless valid_state?(request.query["state"])
      response.status = 400
      response.body = "Invalid OAuth state."
      return
    end

    if request.query["error"]
      response.status = 400
      response.body = "Twitch authorization was denied."

      warn "Authorization denied."
      server.shutdown
      return
    end

    code = request.query["code"]

    unless code.is_a?(String) && !code.empty?
      response.status = 400
      response.body = "Authorization code missing."
      return
    end

    begin
      tokens = exchange_code(code)

      validate_identity!(tokens.fetch("access_token"))

      TwitchClient.write_tokens(
        Settings.twitch_token_file,
        {
          access_token: tokens.fetch("access_token"),
          refresh_token: tokens.fetch("refresh_token")
        }
      )

      @authorized = true

      response.status = 200
      response.body =
        "Whiff City authorization successful. " \
        "You may close this window."

      puts "Twitch authorization successful."
      puts "Tokens saved to:"
      puts Settings.twitch_token_file

    rescue StandardError => e
      response.status = 500
      response.body = "Authorization failed. Check the terminal."

      warn "Authorization failed: #{e.message}"

    ensure
      server.shutdown
    end
  end

  def valid_state?(provided)
    return false unless provided.is_a?(String)
    return false unless provided.bytesize == @state.bytesize

    OpenSSL.fixed_length_secure_compare(
      provided,
      @state
    )
  end

  def exchange_code(code)
    uri = URI("#{AUTH_URL}/token")

    request = Net::HTTP::Post.new(uri)

    request.set_form_data(
      client_id: @client_id,
      client_secret: @client_secret,
      code: code,
      grant_type: "authorization_code",
      redirect_uri: @redirect_uri
    )

    response = perform_request(uri, request)

    unless response.code.to_i == 200
      raise "Token exchange failed (HTTP #{response.code})"
    end

    JSON.parse(response.body)
  end

  def validate_identity!(access_token)
    uri = URI("#{AUTH_URL}/validate")

    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "OAuth #{access_token}"

    response = perform_request(uri, request)

    unless response.code.to_i == 200
      raise "Token validation failed (HTTP #{response.code})"
    end

    identity = JSON.parse(response.body)

    unless identity["client_id"] == @client_id
      raise "Twitch application mismatch"
    end

    unless identity["user_id"] == @broadcaster_id
      raise "You authorized the wrong Twitch account"
    end

    unless Array(identity["scopes"]).include?(
      TwitchClient::REQUIRED_SCOPE
    )
      raise "Required Twitch authorization scope missing"
    end

    puts "Authorized broadcaster: #{identity['login']}"
  end

  def perform_request(uri, request)
    Net::HTTP.start(
      uri.host,
      uri.port,
      nil,
      use_ssl: true,
      open_timeout: 5,
      read_timeout: 10,
      write_timeout: 5,
      max_retries: 0
    ) do |http|
      http.request(request)
    end
  end
end

begin
  authorized = TwitchAuthorization.new.run

  exit(authorized ? 0 : 1)
rescue StandardError => e
  warn "Authorization failed: #{e.message}"
  exit(1)
end
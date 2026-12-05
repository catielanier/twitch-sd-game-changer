require "sinatra"
require "dotenv/load"
require "json"
require "net/http"
require "uri"
require "fileutils"
require "tempfile"
require "thread"
require "timeout"

set :bind, "127.0.0.1"
set :port, 4567
set :server, :puma
set :show_exceptions, false

class TwitchError < StandardError
  attr_reader :status

  def initialize(message, status = 502)
    super(message)
    @status = status
  end
end

class TwitchClient
  API_URL = "https://api.twitch.tv/helix"
  AUTH_URL = "https://id.twitch.tv/oauth2"
  REQUIRED_SCOPE = "channel:manage:broadcast"
  VALIDATION_INTERVAL = 3600

  def initialize
    @client_id = ENV.fetch("TWITCH_CLIENT_ID")
    @client_secret = ENV.fetch("TWITCH_CLIENT_SECRET")
    @broadcaster_id = ENV.fetch("TWITCH_BROADCASTER_ID")

    @token_file = File.expand_path(
      ENV.fetch("TWITCH_TOKEN_FILE", ".twitch-tokens.json"),
      __dir__
    )

    @mutex = Mutex.new
    @last_validation = nil

    load_tokens
  end

  def change_game(game_name)
    @mutex.synchronize do
      validate_if_needed

      response = api_request(
        Net::HTTP::Get,
        "/games",
        params: { name: game_name }
      )

      ensure_success(response, "Failed to retrieve Twitch category")

      games = JSON.parse(response.body).fetch("data", [])

      if games.empty?
        raise TwitchError.new(
          "Game not found on Twitch: #{game_name}",
          404
        )
      end

      game = games.first

      response = api_request(
        Net::HTTP::Patch,
        "/channels",
        params: {
          broadcaster_id: @broadcaster_id
        },
        body: {
          game_id: game.fetch("id")
        }
      )

      unless response.code.to_i == 204
        ensure_success(response, "Failed to update Twitch category")

        raise TwitchError.new(
          "Unexpected response from Twitch"
        )
      end

      {
        status: "success",
        message: "Twitch category updated successfully",
        game_name: game.fetch("name"),
        game_id: game.fetch("id")
      }
    end
  end

  def validate_session
    @mutex.synchronize do
      validate_if_needed
    end
  end

  private

  def load_tokens
    if File.file?(@token_file)
      tokens = JSON.parse(File.read(@token_file))

      @access_token = tokens.fetch("access_token")
      @refresh_token = tokens.fetch("refresh_token")
    else
      @access_token = ENV.fetch("TWITCH_ACCESS_TOKEN")
      @refresh_token = ENV.fetch("TWITCH_REFRESH_TOKEN")

      save_tokens
    end
  end

  def save_tokens
    directory = File.dirname(@token_file)

    FileUtils.mkdir_p(directory, mode: 0o700)

    Tempfile.create(["twitch-tokens", ".json"], directory) do |file|
      file.chmod(0o600)

      file.write(
        JSON.pretty_generate(
          access_token: @access_token,
          refresh_token: @refresh_token
        )
      )

      file.flush
      file.fsync
      file.close

      File.rename(file.path, @token_file)
    end
  end

  def validate_if_needed
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    return if @last_validation &&
      now - @last_validation < VALIDATION_INTERVAL

    validate_token
  end

  def validate_token
    response = validation_request

    if response.code.to_i == 401
      refresh_token
      response = validation_request
    end

    ensure_success(response, "Failed to validate Twitch token")

    token = JSON.parse(response.body)

    unless token["client_id"] == @client_id
      raise TwitchError.new(
        "OAuth token belongs to a different Twitch application",
        503
      )
    end

    unless token["user_id"] == @broadcaster_id
      raise TwitchError.new(
        "OAuth token belongs to a different Twitch broadcaster",
        503
      )
    end

    unless Array(token["scopes"]).include?(REQUIRED_SCOPE)
      raise TwitchError.new(
        "OAuth token is missing the #{REQUIRED_SCOPE} scope",
        503
      )
    end

    @last_validation = Process.clock_gettime(
      Process::CLOCK_MONOTONIC
    )
  end

  def validation_request
    uri = URI("#{AUTH_URL}/validate")

    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "OAuth #{@access_token}"

    perform_request(uri, request)
  end

  def refresh_token
    uri = URI("#{AUTH_URL}/token")

    request = Net::HTTP::Post.new(uri)

    request.set_form_data(
      grant_type: "refresh_token",
      refresh_token: @refresh_token,
      client_id: @client_id,
      client_secret: @client_secret
    )

    response = perform_request(uri, request)

    unless response.code.to_i == 200
      raise TwitchError.new(
        "Twitch OAuth refresh failed (HTTP #{response.code}). " \
        "Reauthorization may be required.",
        503
      )
    end

    tokens = JSON.parse(response.body)

    @access_token = tokens.fetch("access_token")
    @refresh_token = tokens.fetch("refresh_token")

    save_tokens

    @last_validation = nil
  end

  def api_request(method, path, params: {}, body: nil)
    uri = URI("#{API_URL}#{path}")

    unless params.empty?
      uri.query = URI.encode_www_form(params)
    end

    request = method.new(uri)

    request["Client-ID"] = @client_id
    request["Authorization"] = "Bearer #{@access_token}"
    request["Accept"] = "application/json"

    if body
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(body)
    end

    response = perform_request(uri, request)

    if response.code.to_i == 401
      refresh_token
      validate_token

      request["Authorization"] = "Bearer #{@access_token}"

      response = perform_request(uri, request)
    end

    response
  end

  def perform_request(uri, request)
    Net::HTTP.start(
      uri.host,
      uri.port,
      nil,
      use_ssl: uri.scheme == "https",
      open_timeout: 5,
      read_timeout: 10,
      write_timeout: 5,
      max_retries: 0
    ) do |http|
      http.request(request)
    end
  rescue Timeout::Error
    raise TwitchError.new("Twitch API request timed out", 504)
  rescue SocketError, SystemCallError, IOError,
         OpenSSL::SSL::SSLError
    raise TwitchError.new("Unable to connect to Twitch API", 502)
  end

  def ensure_success(response, message)
    return if response.is_a?(Net::HTTPSuccess)

    upstream_status = response.code.to_i

    status = case upstream_status
             when 401, 403 then 503
             when 429 then 429
             else 502
             end

    raise TwitchError.new(
      "#{message} (Twitch HTTP #{upstream_status})",
      status
    )
  end
end

configure do
  set :twitch, TwitchClient.new

  # Validate at startup and periodically thereafter.
  Thread.new do
    loop do
      begin
        settings.twitch.validate_session
      rescue StandardError => e
        warn "Twitch session validation failed: #{e.class}"
      end

      sleep 60
    end
  end
end

helpers do
  def json_response(status_code, payload)
    content_type :json
    status status_code

    JSON.generate(payload)
  end

  def json_error(status_code, message)
    halt json_response(
      status_code,
      {
        status: "error",
        message: message
      }
    )
  end
end

get "/" do
  json_response(
    200,
    {
      status: "success",
      service: "twitch-sd-game-changer"
    }
  )
end

put "/" do
  unless request.media_type == "application/json"
    json_error(415, "Content-Type must be application/json")
  end

  raw_body = request.body.read(4097)

  if raw_body.bytesize > 4096
    json_error(413, "Request body is too large")
  end

  begin
    payload = JSON.parse(raw_body)
  rescue JSON::ParserError
    json_error(400, "Invalid JSON payload")
  end

  unless payload.is_a?(Hash)
    json_error(400, "Expected a JSON object")
  end

  game_name = payload["game_name"]

  unless game_name.is_a?(String) && !game_name.strip.empty?
    json_error(400, "game_name must be a non-empty string")
  end

  begin
    result = settings.twitch.change_game(game_name.strip)

    json_response(200, result)
  rescue TwitchError => e
    json_error(e.status, e.message)
  end
end

not_found do
  json_response(
    404,
    {
      status: "error",
      message: "Endpoint not found"
    }
  )
end

error do
  warn "Internal service error: #{env['sinatra.error'].class}"

  json_response(
    500,
    {
      status: "error",
      message: "Internal service error"
    }
  )
end

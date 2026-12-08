require "json"
require "net/http"
require "uri"
require "fileutils"
require "tempfile"
require "thread"
require "timeout"
require "openssl"

require_relative "../config/settings"
require_relative "../errors/api_error"

class TwitchClient
  API_URL = "https://api.twitch.tv/helix"
  AUTH_URL = "https://id.twitch.tv/oauth2"

  REQUIRED_SCOPE = "channel:manage:broadcast"
  VALIDATION_INTERVAL = 3600

  def initialize
    @client_id = Settings.twitch_client_id
    @client_secret = Settings.twitch_client_secret
    @broadcaster_id = Settings.twitch_broadcaster_id
    @token_file = Settings.twitch_token_file

    @mutex = Mutex.new
    @last_validation = nil

    load_tokens
  end

  def change_category(game_name)
    @mutex.synchronize do
      validate_if_needed

      game = find_game(game_name)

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

      ensure_success!(
        response,
        "Failed to update Twitch category"
      )

      unless response.code.to_i == 204
        raise ApiError.new(
          "Unexpected Twitch category response",
          status: 502,
          code: "twitch_unexpected_response"
        )
      end

      {
        game_name: game.fetch("name"),
        game_id: game.fetch("id")
      }
    end
  end

  def current_category
    @mutex.synchronize do
      validate_if_needed

      response = api_request(
        Net::HTTP::Get,
        "/channels",
        params: {
          broadcaster_id: @broadcaster_id
        }
      )

      ensure_success!(
        response,
        "Failed to retrieve Twitch category"
      )

      channel = parse_response(response)
        .fetch("data", [])
        .first

      unless channel
        raise ApiError.new(
          "Twitch broadcaster not found",
          status: 404,
          code: "twitch_broadcaster_not_found"
        )
      end

      {
        game_name: channel["game_name"],
        game_id: channel["game_id"]
      }
    end
  end

  def validate_session
    @mutex.synchronize do
      validate_if_needed
    end
  end

  private

  def find_game(game_name)
    response = api_request(
      Net::HTTP::Get,
      "/games",
      params: {
        name: game_name
      }
    )

    ensure_success!(
      response,
      "Failed to retrieve Twitch category"
    )

    game = parse_response(response)
      .fetch("data", [])
      .first

    unless game
      raise ApiError.new(
        "Game not found on Twitch: #{game_name}",
        status: 404,
        code: "twitch_game_not_found"
      )
    end

    game
  end

  def load_tokens
    unless File.file?(@token_file)
      raise ApiError.new(
        "Twitch authorization required. " \
        "Run scripts/authorize_twitch.rb.",
        status: 503,
        code: "twitch_authorization_required"
      )
    end

    tokens = JSON.parse(File.read(@token_file))

    @access_token = tokens.fetch("access_token")
    @refresh_token = tokens.fetch("refresh_token")
  rescue JSON::ParserError, KeyError
    raise ApiError.new(
      "Invalid Twitch token file. Reauthorization required.",
      status: 503,
      code: "twitch_invalid_token_file"
    )
  end

  def save_tokens
    self.class.write_tokens(
      @token_file,
      {
        access_token: @access_token,
        refresh_token: @refresh_token
      }
    )
  end

  def self.write_tokens(path, tokens)
    directory = File.dirname(path)

    FileUtils.mkdir_p(directory, mode: 0o700)

    Tempfile.create(["twitch-tokens", ".json"], directory) do |file|
      file.chmod(0o600)
      file.write(JSON.pretty_generate(tokens))
      file.flush
      file.fsync
      file.close

      File.rename(file.path, path)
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

    ensure_success!(
      response,
      "Failed to validate Twitch token"
    )

    token = parse_response(response)

    unless token["client_id"] == @client_id
      raise ApiError.new(
        "OAuth token belongs to a different application",
        status: 503,
        code: "twitch_client_mismatch"
      )
    end

    unless token["user_id"] == @broadcaster_id
      raise ApiError.new(
        "OAuth token belongs to a different broadcaster",
        status: 503,
        code: "twitch_broadcaster_mismatch"
      )
    end

    unless Array(token["scopes"]).include?(REQUIRED_SCOPE)
      raise ApiError.new(
        "Missing Twitch OAuth scope: #{REQUIRED_SCOPE}",
        status: 503,
        code: "twitch_missing_scope"
      )
    end

    @last_validation = Process.clock_gettime(
      Process::CLOCK_MONOTONIC
    )

    true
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
      raise ApiError.new(
        "Twitch token refresh failed " \
        "(HTTP #{response.code}).",
        status: 503,
        code: "twitch_refresh_failed"
      )
    end

    tokens = parse_response(response)

    @access_token = tokens.fetch("access_token")
    @refresh_token = tokens.fetch("refresh_token")

    @last_validation = nil

    save_tokens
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
    raise ApiError.new(
      "Twitch API request timed out",
      status: 504,
      code: "twitch_timeout"
    )
  rescue SocketError, SystemCallError, IOError,
         OpenSSL::SSL::SSLError
    raise ApiError.new(
      "Unable to connect to Twitch",
      status: 502,
      code: "twitch_connection_failed"
    )
  end

  def parse_response(response)
    JSON.parse(response.body)
  rescue JSON::ParserError
    raise ApiError.new(
      "Invalid response from Twitch",
      status: 502,
      code: "twitch_invalid_response"
    )
  end

  def ensure_success!(response, message)
    return if response.is_a?(Net::HTTPSuccess)

    upstream_status = response.code.to_i

    status = case upstream_status
             when 401, 403 then 503
             when 429 then 429
             else 502
             end

    raise ApiError.new(
      "#{message} (HTTP #{upstream_status})",
      status: status,
      code: "twitch_api_error"
    )
  end
end
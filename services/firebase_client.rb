require "json"
require "net/http"
require "uri"
require "thread"
require "timeout"
require "openssl"

require_relative "../config/settings"
require_relative "../errors/api_error"

class FirebaseClient
  AUTH_URL = "https://identitytoolkit.googleapis.com/v1"
  TOKEN_URL = "https://securetoken.googleapis.com/v1/token"

  TOKEN_EXPIRY_BUFFER = 60
  MAX_TRANSACTION_ATTEMPTS = 5

  def initialize
    @api_key = Settings.firebase_api_key
    @database_url = Settings.firebase_database_url
    @email = Settings.firebase_email
    @password = Settings.firebase_password

    @id_token = nil
    @refresh_token = nil
    @expires_at = nil

    @auth_mutex = Mutex.new

    validate_database_url!
  end

  def get(path)
    response = database_request(
      Net::HTTP::Get,
      path
    )

    ensure_success!(response)

    parse_response(response)
  end

  def transaction(path)
    MAX_TRANSACTION_ATTEMPTS.times do |attempt|
      response = database_request(
        Net::HTTP::Get,
        path,
        headers: {
          "X-Firebase-ETag" => "true"
        }
      )

      ensure_success!(response)

      etag = response["ETag"]

      if etag.nil? || etag.empty?
        raise ApiError.new(
          "Firebase did not return an ETag",
          status: 502,
          code: "firebase_missing_etag"
        )
      end

      current_value = parse_response(response)
      updated_value = yield(current_value)

      write_response = database_request(
        Net::HTTP::Put,
        path,
        body: updated_value,
        headers: {
          "if-match" => etag
        }
      )

      if write_response.code.to_i == 412
        sleep(0.05 * (attempt + 1))
        next
      end

      ensure_success!(write_response)

      return parse_response(write_response)
    end

    raise ApiError.new(
      "Firebase transaction conflicted with another update. " \
      "Please retry.",
      status: 409,
      code: "firebase_transaction_conflict"
    )
  end

  private

  def validate_database_url!
    uri = URI(@database_url)

    valid_host = uri.host &&
      (
        uri.host.end_with?(".firebaseio.com") ||
        uri.host.end_with?(".firebasedatabase.app")
      )

    unless uri.scheme == "https" &&
           valid_host &&
           uri.userinfo.nil? &&
           uri.query.nil? &&
           uri.fragment.nil? &&
           ["", "/"].include?(uri.path)

      raise ArgumentError,
            "Invalid Firebase Realtime Database URL"
    end
  rescue URI::InvalidURIError
    raise ArgumentError,
          "Invalid Firebase Realtime Database URL"
  end

  def access_token
    @auth_mutex.synchronize do
      if token_valid?
        return @id_token
      end

      if @refresh_token
        refresh_session!
      else
        sign_in!
      end

      @id_token
    end
  end

  def token_valid?
    return false unless @id_token && @expires_at

    monotonic_time <
      (@expires_at - TOKEN_EXPIRY_BUFFER)
  end

  def monotonic_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def sign_in!
    uri = URI("#{AUTH_URL}/accounts:signInWithPassword")

    uri.query = URI.encode_www_form(
      key: @api_key
    )

    request = Net::HTTP::Post.new(uri)

    request["Content-Type"] = "application/json"

    request.body = JSON.generate(
      email: @email,
      password: @password,
      returnSecureToken: true
    )

    response = perform_request(uri, request)

    unless response.is_a?(Net::HTTPSuccess)
      raise ApiError.new(
        "Firebase authentication failed " \
        "(HTTP #{response.code}).",
        status: 503,
        code: "firebase_auth_failed"
      )
    end

    data = parse_response(response)

    store_session!(
      id_token: data["idToken"],
      refresh_token: data["refreshToken"],
      expires_in: data["expiresIn"]
    )
  end

  def refresh_session!
    uri = URI(TOKEN_URL)

    uri.query = URI.encode_www_form(
      key: @api_key
    )

    request = Net::HTTP::Post.new(uri)

    request.set_form_data(
      grant_type: "refresh_token",
      refresh_token: @refresh_token
    )

    response = perform_request(uri, request)

    unless response.is_a?(Net::HTTPSuccess)
      if [400, 401].include?(response.code.to_i)
        clear_session!
        sign_in!
        return
      end

      raise ApiError.new(
        "Firebase token refresh failed " \
        "(HTTP #{response.code}).",
        status: 503,
        code: "firebase_refresh_failed"
      )
    end

    data = parse_response(response)

    store_session!(
      id_token: data["id_token"],
      refresh_token: data["refresh_token"],
      expires_in: data["expires_in"]
    )
  end

  def store_session!(id_token:, refresh_token:, expires_in:)
    lifetime = Integer(expires_in)

    unless id_token.is_a?(String) &&
           !id_token.empty? &&
           refresh_token.is_a?(String) &&
           !refresh_token.empty? &&
           lifetime.positive?

      raise ArgumentError,
            "Invalid Firebase session"
    end

    @id_token = id_token
    @refresh_token = refresh_token
    @expires_at = monotonic_time + lifetime

  rescue ArgumentError, TypeError
    raise ApiError.new(
      "Firebase returned an invalid authentication session",
      status: 502,
      code: "firebase_invalid_session"
    )
  end

  def clear_session!
    @id_token = nil
    @refresh_token = nil
    @expires_at = nil
  end

  def invalidate_token!(token)
    @auth_mutex.synchronize do
      if @id_token == token
        @id_token = nil
        @expires_at = nil
      end
    end
  end

  def database_request(
    method,
    path,
    body: nil,
    headers: {}
  )
    token = access_token

    response = authenticated_request(
      method,
      path,
      token,
      body,
      headers
    )

    if response.code.to_i == 401
      invalidate_token!(token)

      response = authenticated_request(
        method,
        path,
        access_token,
        body,
        headers
      )
    end

    response
  end

  def authenticated_request(
    method,
    path,
    token,
    body,
    headers
  )
    uri = database_uri(path, token)
    request = method.new(uri)

    request["Accept"] = "application/json"

    headers.each do |key, value|
      request[key] = value
    end

    unless body.nil?
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(body)
    end

    perform_request(uri, request)
  end

  def database_uri(path, token)
    segments = path
      .to_s
      .split("/")
      .reject(&:empty?)

    if segments.empty?
      raise ArgumentError,
            "Firebase root access is not permitted"
    end

    encoded_path = segments.map do |segment|
      validate_key!(segment)

      URI.encode_www_form_component(segment)
        .gsub("+", "%20")
    end.join("/")

    uri = URI(
      "#{@database_url}/#{encoded_path}.json"
    )

    uri.query = URI.encode_www_form(
      auth: token
    )

    uri
  end

  def validate_key!(key)
    if key.empty? ||
       key.match?(/[.#$\[\]\/\x00-\x1F\x7F]/)

      raise ApiError.new(
        "Invalid Firebase database key",
        status: 400,
        code: "firebase_invalid_key"
      )
    end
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

  rescue Timeout::Error
    raise ApiError.new(
      "Firebase request timed out",
      status: 504,
      code: "firebase_timeout"
    )

  rescue SocketError, SystemCallError, IOError,
         OpenSSL::SSL::SSLError

    raise ApiError.new(
      "Unable to connect to Firebase",
      status: 502,
      code: "firebase_connection_failed"
    )
  end

  def parse_response(response)
    JSON.parse(response.body)

  rescue JSON::ParserError
    raise ApiError.new(
      "Invalid response from Firebase",
      status: 502,
      code: "firebase_invalid_response"
    )
  end

  def ensure_success!(response)
    return if response.is_a?(Net::HTTPSuccess)

    upstream_status = response.code.to_i

    status = case upstream_status
             when 401, 403 then 403
             when 404 then 404
             when 429 then 429
             else 502
             end

    raise ApiError.new(
      "Firebase request failed " \
      "(HTTP #{upstream_status}).",
      status: status,
      code: "firebase_api_error"
    )
  end
end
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

  def put(path, value)
    response = database_request(
      Net::HTTP::Put,
      path,
      body: value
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

  def subscribe(path)
    token = access_token
    uri = database_uri(path, token)
    redirects = 0

    loop do
      redirect_uri = nil

      request = Net::HTTP::Get.new(uri)
      request["Accept"] = "text/event-stream"
      request["Cache-Control"] = "no-cache"

      Net::HTTP.start(
        uri.host,
        uri.port,
        nil,
        use_ssl: true,
        open_timeout: 5,
        read_timeout: 90,
        write_timeout: 5,
        max_retries: 0
      ) do |http|
        http.request(request) do |response|
          case response.code.to_i
          when 307, 308
            location = response["Location"]

            if location.nil? || location.empty?
              raise ApiError.new(
                "Firebase redirect is missing its location",
                status: 502,
                code: "firebase_invalid_redirect"
              )
            end

            redirect_uri = URI.join(
              uri.to_s,
              location
            )

            validate_stream_uri!(redirect_uri)

            query = URI.decode_www_form(
              redirect_uri.query.to_s
            )

            unless query.any? { |key, _| key == "auth" }
              query << ["auth", token]

              redirect_uri.query =
                URI.encode_www_form(query)
            end

          when 401
            invalidate_token!(token)

            raise ApiError.new(
              "Firebase subscription authorization expired",
              status: 503,
              code: "firebase_auth_expired"
            )

          when 200
            unless response["Content-Type"].to_s
              .start_with?("text/event-stream")

              raise ApiError.new(
                "Firebase returned an invalid stream",
                status: 502,
                code: "firebase_invalid_stream"
              )
            end

            read_event_stream(response) do |event, data|
              if event == "auth_revoked"
                invalidate_token!(token)

                raise ApiError.new(
                  "Firebase subscription authorization revoked",
                  status: 503,
                  code: "firebase_auth_revoked"
                )
              end

              if event == "cancel"
                raise ApiError.new(
                  "Firebase subscription cancelled",
                  status: 403,
                  code: "firebase_stream_cancelled"
                )
              end

              yield(event, data)
            end

          else
            ensure_success!(response)
          end
        end
      end

      break unless redirect_uri

      redirects += 1

      if redirects > 5
        raise ApiError.new(
          "Too many Firebase streaming redirects",
          status: 502,
          code: "firebase_redirect_limit"
        )
      end

      uri = redirect_uri
    end

  rescue Timeout::Error
    raise ApiError.new(
      "Firebase subscription timed out",
      status: 504,
      code: "firebase_stream_timeout"
    )

  rescue SocketError, SystemCallError, IOError,
         OpenSSL::SSL::SSLError

    raise ApiError.new(
      "Firebase subscription disconnected",
      status: 502,
      code: "firebase_stream_disconnected"
    )
  end

  private

  def validate_stream_uri!(uri)
    valid_host = uri.host &&
      (
        uri.host.end_with?(".firebaseio.com") ||
        uri.host.end_with?(".firebasedatabase.app")
      )

    unless uri.scheme == "https" &&
           valid_host &&
           uri.userinfo.nil? &&
           uri.fragment.nil?

      raise ApiError.new(
        "Untrusted Firebase streaming redirect",
        status: 502,
        code: "firebase_untrusted_redirect"
      )
    end
  end

  def read_event_stream(response)
    buffer = +"".b
    event_name = nil
    data_lines = []

    response.read_body do |chunk|
      buffer << chunk.b

      while (newline = buffer.index("\n"))
        line = buffer.slice!(0, newline + 1)
          .delete_suffix("\n")
          .delete_suffix("\r")
          .force_encoding(Encoding::UTF_8)

        if line.empty?
          unless data_lines.empty?
            begin
              data = JSON.parse(
                data_lines.join("\n")
              )
            rescue JSON::ParserError
              raise ApiError.new(
                "Invalid Firebase streaming event",
                status: 502,
                code: "firebase_invalid_event"
              )
            end

            yield(
              event_name || "message",
              data
            )
          end

          event_name = nil
          data_lines = []

          next
        end

        next if line.start_with?(":")

        field, value = line.split(":", 2)
        value = value.to_s.delete_prefix(" ")

        case field
        when "event"
          event_name = value
        when "data"
          data_lines << value
        end
      end
    end
  end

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
      return @id_token if token_valid?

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
    Process.clock_gettime(
      Process::CLOCK_MONOTONIC
    )
  end

  def sign_in!
    uri = URI(
      "#{AUTH_URL}/accounts:signInWithPassword"
    )

    uri.query = URI.encode_www_form(
      key: @api_key
    )

    request = Net::HTTP::Post.new(uri)

    request["Content-Type"] =
      "application/json"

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

  def store_session!(
    id_token:,
    refresh_token:,
    expires_in:
  )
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

    unless body.nil? &&
           method == Net::HTTP::Get

      request["Content-Type"] =
        "application/json"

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
       key.match?(/[.\#$\[\]\/\x00-\x1F\x7F]/)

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
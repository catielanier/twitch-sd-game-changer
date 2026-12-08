require "json"

module ResponseHelpers
  def json_response(status_code, payload)
    content_type :json
    status status_code

    JSON.generate(payload)
  end

  def success(data = {}, status_code: 200)
    json_response(
      status_code,
      {
        status: "success"
      }.merge(data)
    )
  end

  def failure(message, status_code: 400, code: "bad_request")
    halt(
      status_code,
      { "Content-Type" => "application/json" },
      JSON.generate(
        status: "error",
        code: code,
        message: message
      )
    )
  end

  def json_payload
    unless request.media_type == "application/json"
      failure(
        "Content-Type must be application/json",
        status_code: 415,
        code: "unsupported_media_type"
      )
    end

    body = request.body.read(16_385)

    if body.bytesize > 16_384
      failure(
        "Request body is too large",
        status_code: 413,
        code: "payload_too_large"
      )
    end

    payload = JSON.parse(body)

    unless payload.is_a?(Hash)
      failure(
        "Expected a JSON object",
        code: "invalid_payload"
      )
    end

    payload
  rescue JSON::ParserError
    failure(
      "Invalid JSON payload",
      code: "invalid_json"
    )
  end

  def required_string(payload, key)
    value = payload[key]

    unless value.is_a?(String) && !value.strip.empty?
      failure(
        "#{key} must be a non-empty string",
        code: "invalid_parameter"
      )
    end

    value.strip
  end
end
require "json"
require "net/http"
require "uri"
require "timeout"
require "openssl"

require_relative "../config/settings"
require_relative "../errors/api_error"
require_relative "startgg/queries"

class StartGGClient
  API_URL = "https://api.start.gg/gql/alpha"

  PAGE_SIZE = 50
  MAX_PAGES = 100

  def initialize
    @token = Settings.startgg_api_token
    @uri = URI(API_URL)
  end

  def tournament_id(tournament_url)
    slug = normalize_slug(tournament_url)

    data = request(
      StartGG::Queries::TOURNAMENT,
      {
        slug: slug
      }
    )

    id = data.dig("tournament", "id").to_s

    if id.empty?
      raise ApiError.new(
        "Tournament not found on Start.gg",
        status: 404,
        code: "startgg_tournament_not_found"
      )
    end

    id
  end

  def stream_queue(tournament_id, stream_name)
    data = request(
      StartGG::Queries::STREAM_QUEUE,
      {
        tournamentId: tournament_id
      }
    )

    queues = data["streamQueue"]

    unless queues.is_a?(Array)
      invalid_response!(
        "Start.gg returned an invalid stream queue"
      )
    end

    target = stream_name.to_s.strip.downcase

    if target.empty?
      raise ApiError.new(
        "A stream channel is required",
        status: 409,
        code: "stream_channel_missing"
      )
    end

    queue = queues.find do |entry|
      entry.dig("stream", "streamName")
        .to_s
        .strip
        .downcase == target
    end

    return [] unless queue

    sets = queue["sets"]

    return [] if sets.nil?

    unless sets.is_a?(Array)
      invalid_response!(
        "Start.gg returned invalid stream sets"
      )
    end

    sets.compact
  end

  def phase_group_sets(phase_group_id)
    results = []

    page = 1

    loop do
      data = request(
        StartGG::Queries::PHASE_GROUP_SETS,
        {
          phaseGroupId: phase_group_id,
          page: page,
          perPage: PAGE_SIZE
        }
      )

      connection = data.dig(
        "phaseGroup",
        "sets"
      )

      unless connection.is_a?(Hash)
        invalid_response!(
          "Invalid Start.gg phase group response"
        )
      end

      nodes = connection["nodes"]

      unless nodes.is_a?(Array)
        invalid_response!(
          "Invalid Start.gg phase group sets"
        )
      end

      results.concat(nodes.compact)

      total_pages = Integer(
        connection.dig(
          "pageInfo",
          "totalPages"
        ) || 1
      )

      break if page >= total_pages

      if page >= MAX_PAGES
        raise ApiError.new(
          "Start.gg pagination limit exceeded",
          status: 502,
          code: "startgg_pagination_limit"
        )
      end

      page += 1
    end

    results
  end

  def get_set(set_id)
    data = request(
      StartGG::Queries::SET,
      {
        setId: set_id
      }
    )

    set_data = data["set"]

    unless set_data.is_a?(Hash)
      raise ApiError.new(
        "Start.gg set not found",
        status: 404,
        code: "startgg_set_not_found"
      )
    end

    set_data
  end

  def report_set(set_id:, winner_id:, game_data:)
    data = request(
      StartGG::Queries::REPORT_SET,
      {
        setId: set_id,
        winnerId: winner_id,
        gameData: game_data
      }
    )

    affected_sets = data["reportBracketSet"]

    unless affected_sets.is_a?(Array)
      invalid_response!(
        "Start.gg did not return affected sets"
      )
    end

    affected_sets.compact
  end

  private

  def normalize_slug(value)
    slug = value
      .to_s
      .strip
      .sub(
        %r{\Ahttps?://(?:www\.)?start\.gg/}i,
        ""
      )
      .split(/[?#]/, 2)
      .first
      .to_s
      .sub(%r{/+\z}, "")

    # Accept a full tournament URL, including an event URL.
    match = slug.match(
      %r{\Atournament/([^/]+)(?:/.*)?\z}i
    )

    if match
      return "tournament/#{match[1]}"
    end

    # Also accept a bare tournament slug.
    if slug.match?(/\A[a-z0-9_-]+\z/i)
      return "tournament/#{slug}"
    end

    raise ApiError.new(
      "A valid Start.gg tournament URL or slug is required",
      status: 400,
      code: "invalid_tournament_url"
    )
  end

  def request(query, variables)
    http_request = Net::HTTP::Post.new(@uri)

    http_request["Authorization"] =
      "Bearer #{@token}"

    http_request["Content-Type"] =
      "application/json"

    http_request["Accept"] =
      "application/json"

    http_request.body = JSON.generate(
      query: query,
      variables: variables
    )

    response = Net::HTTP.start(
      @uri.host,
      @uri.port,
      nil,
      use_ssl: true,
      open_timeout: 5,
      read_timeout: 15,
      write_timeout: 5,
      max_retries: 0
    ) do |http|
      http.request(http_request)
    end

    ensure_success!(response)

    payload = JSON.parse(response.body)

    unless payload.is_a?(Hash)
      invalid_response!(
        "Invalid Start.gg response"
      )
    end

    errors = payload["errors"]

    if errors.is_a?(Array) && !errors.empty?
      message = errors.map do |error|
        error["message"].to_s
      end.join("; ")

      raise ApiError.new(
        message,
        status: 502,
        code: "startgg_graphql_error"
      )
    end

    data = payload["data"]

    unless data.is_a?(Hash)
      invalid_response!(
        "Start.gg returned no response data"
      )
    end

    data

  rescue JSON::ParserError
    invalid_response!(
      "Start.gg returned invalid JSON"
    )

  rescue Timeout::Error
    raise ApiError.new(
      "Start.gg request timed out",
      status: 504,
      code: "startgg_timeout"
    )

  rescue SocketError, SystemCallError, IOError,
         OpenSSL::SSL::SSLError

    raise ApiError.new(
      "Unable to connect to Start.gg",
      status: 502,
      code: "startgg_connection_failed"
    )
  end

  def ensure_success!(response)
    return if response.is_a?(Net::HTTPSuccess)

    upstream_status = response.code.to_i

    status = case upstream_status
             when 401, 403 then 503
             when 429 then 429
             else 502
             end

    raise ApiError.new(
      "Start.gg request failed (HTTP #{upstream_status})",
      status: status,
      code: "startgg_api_error"
    )
  end

  def invalid_response!(message)
    raise ApiError.new(
      message,
      status: 502,
      code: "startgg_invalid_response"
    )
  end
end
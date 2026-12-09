require "thread"

require_relative "../config/settings"
require_relative "../errors/api_error"
require_relative "match_context"
require_relative "tournament_ownership"

class ScoreboardService
  ROUND_ABBREVIATIONS = {
    "pools" => "POOLS",
    "winners quarter finals" => "WQ",
    "winners quarterfinals" => "WQ",
    "winners quarters" => "WQ",
    "winners semi finals" => "WS",
    "winners semifinals" => "WS",
    "winners semis" => "WS",
    "winners finals" => "WF",
    "losers quarter finals" => "LQ",
    "losers quarterfinals" => "LQ",
    "losers quarters" => "LQ",
    "losers qtrs" => "LQ",
    "losers semi finals" => "LS",
    "losers semifinals" => "LS",
    "losers semis" => "LS",
    "losers finals" => "LF",
    "grand finals" => "GF",
    "grand final" => "GF",
    "gf" => "GF",
    "grand finals reset" => "GFR",
    "grand finals (reset)" => "GFR",
    "grand final reset" => "GFR",
    "grand finals + reset" => "GFR",
    "gf + reset" => "GFR",
    "gfr" => "GFR"
  }.freeze

  def initialize(firebase)
    @firebase = firebase
    @scoreboard_id = Settings.scoreboard_id
    @mutation_mutex = Mutex.new

    validate_key!(@scoreboard_id)
  end

  def state
    @mutation_mutex.synchronize do
      present_scoreboard(load_scoreboard)
    end
  end

  def increment_score(side, expected_context: nil)
    adjust_score(side, 1, expected_context)
  end

  def decrement_score(side, expected_context: nil)
    adjust_score(side, -1, expected_context)
  end

  def clear_scores(expected_context: nil)
    mutate_players(expected_context) do |players|
      players.map do |player|
        player.merge("score" => 0)
      end
    end
  end

  def swap_sides(expected_context: nil)
    mutate_players(expected_context) do |players|
      [
        players[1].merge("id" => 1),
        players[0].merge("id" => 2)
      ]
    end
  end

  def toggle_losers(side, expected_context: nil)
    index = player_index(side)

    mutate_players(expected_context) do |players|
      player = players.fetch(index)

      players[index] = player.merge(
        "isLosersBracket" =>
          player["isLosersBracket"] != true
      )

      players
    end
  end

  def queue
    scoreboard = load_scoreboard

    stream_name = scoreboard["streamUrl"]
      .to_s
      .strip

    if stream_name.empty?
      raise ApiError.new(
        "No stream channel is configured for this scoreboard",
        status: 409,
        code: "stream_channel_missing"
      )
    end

    validate_key!(stream_name)

    value = @firebase.get(
      "/streamQueue/#{stream_name}"
    )

    matches = normalize_queue(value)

    {
      scoreboard_id: @scoreboard_id,
      stream_name: stream_name,
      count: matches.length,
      current: matches[0],
      next: matches[1],
      queue: matches
    }
  end

  def present_snapshot(snapshot)
    present_scoreboard(snapshot)
  end

  def subscription_path
    scoreboard_path
  end

  def queue_transition(expected_context: nil)
    @mutation_mutex.synchronize do
      updated = @firebase.transaction(
        scoreboard_path
      ) do |scoreboard|
        validate_scoreboard!(scoreboard)

        validate_context!(
          scoreboard,
          expected_context
        )

        TournamentOwnership.assert_ruby!(scoreboard)

        yield(scoreboard)
      end

      present_scoreboard(updated)
    end
  end

  private

  def scoreboard_path
    "/scoreboards/#{@scoreboard_id}"
  end

  def load_scoreboard
    scoreboard = @firebase.get(scoreboard_path)

    validate_scoreboard!(scoreboard)

    scoreboard
  end

  def validate_scoreboard!(scoreboard)
    unless scoreboard.is_a?(Hash)
      raise ApiError.new(
        "Scoreboard not found: #{@scoreboard_id}",
        status: 404,
        code: "scoreboard_not_found"
      )
    end
  end

  def validate_context!(scoreboard, expected_context)
    return if expected_context.nil?

    MatchContext.validate!(
      scoreboard,
      expected_context
    )
  end

  def pending_submission?(scoreboard)
    scoreboard["pendingSubmission"].is_a?(Hash)
  end

  def match_available?(scoreboard)
    return false unless
      TournamentOwnership.deck_scoring_allowed?(scoreboard)

    requires_active_match =
      TournamentOwnership.owner(scoreboard) == "ruby" &&
      (
        scoreboard["tournamentOwnership"] ||
        Settings.startgg_queue_enabled?
      )

    return true unless requires_active_match

    manager = scoreboard["queueManager"]

    manager.is_a?(Hash) &&
      manager["status"] == "playing" &&
      !manager["currentSetId"].to_s.empty? &&
      manager["tournamentUrl"] ==
        scoreboard["startGGUri"].to_s.strip &&
      manager["streamName"] ==
        scoreboard["streamUrl"].to_s.strip
  end

  def validate_match_available!(scoreboard)
    if pending_submission?(scoreboard)
      raise ApiError.new(
        "Scoring is locked while a result is pending",
        status: 409,
        code: "submission_pending"
      )
    end

    return if match_available?(scoreboard)

    raise ApiError.new(
      "No playable tournament match is currently loaded",
      status: 409,
      code: "no_active_match"
    )
  end

  def mutate_players(expected_context)
    @mutation_mutex.synchronize do
      updated_scoreboard = @firebase.transaction(
        scoreboard_path
      ) do |scoreboard|
        validate_scoreboard!(scoreboard)

        validate_context!(
          scoreboard,
          expected_context
        )

        validate_match_available!(scoreboard)

        players = normalize_players(
          scoreboard["players"]
        )

        updated_players = yield(players)

        scoreboard.merge(
          "players" => updated_players
        )
      end

      present_scoreboard(updated_scoreboard)
    end
  end

  def adjust_score(side, amount, expected_context)
    index = player_index(side)

    mutate_players(expected_context) do |players|
      player = players.fetch(index)

      current_score = normalize_score(
        player["score"]
      )

      updated_score = [
        current_score + amount,
        0
      ].max

      players[index] = player.merge(
        "score" => updated_score
      )

      players
    end
  end

  def player_index(side)
    case side.to_s.downcase
    when "p1", "1", "left"
      0
    when "p2", "2", "right"
      1
    else
      raise ApiError.new(
        "Invalid player side: #{side}",
        status: 400,
        code: "invalid_player_side"
      )
    end
  end

  def normalize_score(value)
    return 0 unless value.is_a?(Numeric)
    return 0 unless value.finite?

    [value.floor, 0].max
  end

  def normalize_players(value)
    players = case value
              when Array
                value
              when Hash
                if value.keys.sort == ["0", "1"]
                  [value["0"], value["1"]]
                else
                  []
                end
              else
                []
              end

    unless players.length == 2 &&
           players.all? { |player| player.is_a?(Hash) }

      raise ApiError.new(
        "Scoreboard does not contain two valid player records",
        status: 409,
        code: "invalid_scoreboard_players"
      )
    end

    players.map do |player|
      player.merge(
        "score" => normalize_score(player["score"])
      )
    end
  end

  def normalize_queue(value)
    case value
    when nil
      []
    when Array
      value.compact
    when Hash
      if value.keys.all? { |key| key.match?(/\A\d+\z/) }
        value.sort_by { |key, _| key.to_i }
          .map(&:last)
          .compact
      else
        value.values.compact
      end
    else
      raise ApiError.new(
        "Invalid Firebase stream queue",
        status: 502,
        code: "invalid_stream_queue"
      )
    end
  end

  def abbreviate_round(round)
    normalized = round
      .to_s
      .downcase
      .gsub(/['’]/, "")
      .gsub(/[-_]/, " ")
      .gsub(/\s+/, " ")
      .strip

    return "—" if normalized.empty?

    ROUND_ABBREVIATIONS.fetch(
      normalized,
      round.to_s
    )
  end

  def present_scoreboard(scoreboard)
    validate_scoreboard!(scoreboard)

    players = normalize_players(
      scoreboard["players"]
    )

    game_info = scoreboard["gameInfo"]
    game_info = {} unless game_info.is_a?(Hash)

    manager = scoreboard["queueManager"]
    manager = {} unless manager.is_a?(Hash)

    pending = scoreboard["pendingSubmission"]
    pending = nil unless pending.is_a?(Hash)

    managed = TournamentOwnership.ruby_managed?(scoreboard)
    ready = match_available?(scoreboard)

    reset = managed &&
      manager["grandFinalReset"] == true

    match_status = if pending
      "submitting"
    elsif managed
      manager.fetch("status", "initializing")
    else
      "manual"
    end

    {
      scoreboard_id: @scoreboard_id,
      scoreboard_name: scoreboard["scoreboardName"],
      stream_name: scoreboard["streamUrl"],
      tournament_url: scoreboard["startGGUri"],
      is_teams: scoreboard["isTeams"] == true,

      players: players,

      game: {
        id: game_info["title"],
        round: game_info["round"],
        round_abbreviation:
          reset ?
            "GFR" :
            abbreviate_round(game_info["round"])
      },

      match: {
        managed: managed,
        owner: TournamentOwnership.owner(scoreboard),

        id:
          managed || pending ?
            manager["currentSetId"] :
            nil,

        context_token: MatchContext.token(scoreboard),
        status: match_status,
        ready: ready,
        grand_final_reset: reset
      },

      submission: {
        pending: !pending.nil?,
        pending_id: pending&.dig("id"),
        set_id: pending&.dig("setId"),
        created_at: pending&.dig("createdAt"),
        last_confirmed: scoreboard["lastSubmission"]
      },

      commentators: scoreboard["commentators"] || []
    }
  end

  def validate_key!(key)
    if key.empty? ||
       key.match?(/[.#$\[\]\/\x00-\x1F\x7F]/)

      raise ApiError.new(
        "Invalid scoreboard or stream identifier",
        status: 400,
        code: "invalid_identifier"
      )
    end
  end
end
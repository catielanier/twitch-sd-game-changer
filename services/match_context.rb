require "digest"
require "json"

require_relative "../config/settings"
require_relative "../errors/api_error"
require_relative "tournament_ownership"

module MatchContext
  module_function

  def token(scoreboard)
    manager = scoreboard["queueManager"]
    manager = {} unless manager.is_a?(Hash)

    managed = TournamentOwnership.ruby_managed?(scoreboard)

    identity = [
      Settings.scoreboard_id,
      scoreboard["startGGUri"].to_s.strip,
      scoreboard["streamUrl"].to_s.strip,
      managed,
      TournamentOwnership.owner(scoreboard),
      TournamentOwnership.generation(scoreboard)
    ]

    if managed
      current_set_id = manager["currentSetId"].to_s

      queue_head = Array(
        manager["queueOrder"]
      ).first.to_s

      identity.concat(
        [
          manager["tournamentId"].to_s,
          current_set_id,
          current_set_id.empty? ? queue_head : nil
        ]
      )
    end

    Digest::SHA256.hexdigest(
      JSON.generate(identity)
    )
  end

  def validate!(scoreboard, expected_token)
    unless expected_token.is_a?(String) &&
           expected_token.match?(/\A[a-f0-9]{64}\z/)

      raise ApiError.new(
        "A valid match context token is required",
        status: 400,
        code: "invalid_match_context"
      )
    end

    return if token(scoreboard) == expected_token

    raise ApiError.new(
      "The active match has changed. Refresh and try again.",
      status: 409,
      code: "active_match_changed"
    )
  end
end
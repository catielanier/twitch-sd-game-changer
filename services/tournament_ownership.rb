require "securerandom"
require "time"

require_relative "../config/settings"
require_relative "../errors/api_error"

class TournamentOwnership
  OWNERS = %w[ruby browser manual].freeze

  def self.owner(scoreboard)
    ownership = scoreboard["tournamentOwnership"]

    if ownership.nil?
      return scoreboard["queueManager"].is_a?(Hash) ?
        "ruby" : "browser"
    end

    return nil unless ownership.is_a?(Hash)
    return nil unless OWNERS.include?(ownership["owner"])
    return nil if ownership["generation"].to_s.empty?

    ownership["owner"]
  end

  def self.generation(scoreboard)
    ownership = scoreboard["tournamentOwnership"]

    return "" unless ownership.is_a?(Hash)

    ownership["generation"].to_s
  end

  def self.ruby_managed?(scoreboard)
    Settings.startgg_queue_enabled? &&
      owner(scoreboard) == "ruby"
  end

  def self.assert_ruby!(scoreboard)
    return if owner(scoreboard) == "ruby"

    raise ApiError.new(
      "Tournament management belongs to another controller",
      status: 409,
      code: "tournament_not_owned"
    )
  end

  def self.deck_scoring_allowed?(scoreboard)
    return false if scoreboard["pendingSubmission"]

    operation = scoreboard["tournamentOperation"]

    if operation
      return false unless operation.is_a?(Hash)
      return false unless operation["owner"] == "ruby"
    end

    ownership = scoreboard["tournamentOwnership"]

    # Preserve ordinary scoring for legacy scoreboards.
    if ownership.nil?
      return true
    end

    # Browser mode lacks persistent match activation
    # identities until Phase 5B.5.
    %w[ruby manual].include?(owner(scoreboard))
  end

  def initialize(firebase:, path:)
    @firebase = firebase
    @path = path
  end

  def with_operation
    operation_id = SecureRandom.uuid

    acquire!(operation_id)

    begin
      yield
    ensure
      release!(operation_id)
    end
  end

  def acquire!(operation_id)
    started_at = Time.now.utc.iso8601

    @firebase.transaction(@path) do |scoreboard|
      validate_scoreboard!(scoreboard)

      self.class.assert_ruby!(scoreboard)

      if scoreboard["tournamentOperation"]
        raise ApiError.new(
          "A tournament operation is already active",
          status: 409,
          code: "tournament_operation_busy"
        )
      end

      scoreboard.merge(
        "tournamentOperation" => {
          "id" => operation_id,
          "owner" => "ruby",
          "generation" =>
            self.class.generation(scoreboard),
          "startedAt" => started_at
        }
      )
    end
  end

  def release!(operation_id)
    @firebase.transaction(@path) do |scoreboard|
      validate_scoreboard!(scoreboard)

      operation = scoreboard["tournamentOperation"]

      unless operation.is_a?(Hash) &&
             operation["id"] == operation_id &&
             operation["owner"] == "ruby" &&
             operation["generation"] ==
               self.class.generation(scoreboard)

        raise ApiError.new(
          "The tournament operation lock has changed",
          status: 409,
          code: "tournament_operation_changed"
        )
      end

      updated = scoreboard.dup

      updated.delete("tournamentOperation")

      updated
    end
  end

  private

  def validate_scoreboard!(scoreboard)
    return if scoreboard.is_a?(Hash)

    raise ApiError.new(
      "Scoreboard not found",
      status: 404,
      code: "scoreboard_not_found"
    )
  end
end
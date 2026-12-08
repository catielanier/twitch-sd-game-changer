require "time"
require "securerandom"

require_relative "../../errors/api_error"
require_relative "match"

module StartGG
  class SubmissionService
    MAX_SCORE = 99

    attr_reader :client

    def initialize(firebase:, scoreboard:, client:)
      @firebase = firebase
      @scoreboard = scoreboard
      @client = client
    end

    def pending?(source)
      source["pendingSubmission"].is_a?(Hash)
    end

    def submit(expected_set_id:)
      source = load_scoreboard

      if pending?(source)
        raise ApiError.new(
          "A previous submission requires reconciliation",
          status: 409,
          code: "submission_pending"
        )
      end

      manager = manager_data(source)

      validate_active_match!(
        source,
        manager,
        expected_set_id
      )

      set_id = manager["currentSetId"].to_s

      match = Match.new(
        @client.get_set(set_id)
      )

      if match.completed?
        raise ApiError.new(
          "This Start.gg set is already completed",
          status: 409,
          code: "set_already_completed"
        )
      end

      submission = build_submission(
        source,
        manager,
        match
      )

      persist_pending!(
        source,
        submission
      )

      begin
        affected = @client.report_set(
          set_id: submission["setId"],
          winner_id: submission["winnerId"],
          game_data: submission["gameData"]
        )

        reported = affected.find do |data|
          data["id"].to_s ==
            submission["setId"] &&
            data["state"].to_i == 3
        end

        unless reported &&
               result_matches?(
                 reported,
                 submission
               )

          reported = @client.get_set(
            submission["setId"]
          )
        end

        verify_result!(
          reported,
          submission
        )

        finalize!(
          submission
        )

      rescue StandardError => error
        warn(
          "Start.gg submission requires reconciliation: " \
          "#{error.class}: #{error.message}"
        )

        raise ApiError.new(
          "Unable to confirm submission. " \
          "The result will be reconciled with Start.gg. " \
          "Do not submit the set again.",
          status: 409,
          code: "submission_unconfirmed"
        )
      end
    end

    def reconcile
      source = load_scoreboard

      submission = source[
        "pendingSubmission"
      ]

      return nil unless submission.is_a?(Hash)

      reported = @client.get_set(
        submission["setId"]
      )

      unless reported["state"].to_i == 3
        raise ApiError.new(
          "Start.gg has not confirmed the pending submission. " \
          "Operator review is required before retrying.",
          status: 409,
          code: "submission_pending"
        )
      end

      verify_result!(
        reported,
        submission
      )

      finalize!(
        submission
      )
    end

    def abandon_pending(expected_submission_id:)
      source = load_scoreboard

      submission = source[
        "pendingSubmission"
      ]

      unless submission.is_a?(Hash)
        raise ApiError.new(
          "There is no pending submission",
          status: 409,
          code: "no_pending_submission"
        )
      end

      unless submission["id"] ==
             expected_submission_id.to_s

        raise ApiError.new(
          "The pending submission has changed",
          status: 409,
          code: "submission_changed"
        )
      end

      reported = @client.get_set(
        submission["setId"]
      )

      if reported["state"].to_i == 3
        raise ApiError.new(
          "The set is already completed on Start.gg. " \
          "Reconcile it instead of abandoning the submission.",
          status: 409,
          code: "set_already_completed"
        )
      end

      @scoreboard.queue_transition do |current|
        validate_pending!(
          current,
          submission
        )

        validate_submission_context!(
          current,
          submission
        )

        updated = current.merge(
          "queueManager" =>
            manager_data(current).merge(
              "status" => "playing"
            )
        )

        updated.delete(
          "pendingSubmission"
        )

        updated
      end
    end

    private

    def load_scoreboard
      source = @firebase.get(
        @scoreboard.subscription_path
      )

      unless source.is_a?(Hash)
        raise ApiError.new(
          "Scoreboard not found",
          status: 404,
          code: "scoreboard_not_found"
        )
      end

      source
    end

    def manager_data(source)
      value = source["queueManager"]

      value.is_a?(Hash) ?
        value :
        {}
    end

    def validate_active_match!(
      source,
      manager,
      expected_set_id
    )
      set_id = manager["currentSetId"]
        .to_s

      unless manager["status"] == "playing" &&
             !set_id.empty? &&
             manager["tournamentUrl"] ==
               source["startGGUri"].to_s.strip &&
             manager["streamName"] ==
               source["streamUrl"].to_s.strip

        raise ApiError.new(
          "No playable Start.gg match is loaded",
          status: 409,
          code: "no_active_match"
        )
      end

      unless set_id == expected_set_id.to_s
        raise ApiError.new(
          "The active match has changed. " \
          "Refresh the scoreboard before submitting.",
          status: 409,
          code: "active_match_changed"
        )
      end

      submitted = Array(
        manager["submittedSetIds"]
      ).map(&:to_s)

      if submitted.include?(set_id)
        raise ApiError.new(
          "This set has already been submitted",
          status: 409,
          code: "set_already_submitted"
        )
      end
    end

    def normalize_players(source)
      players = source["players"]

      if players.is_a?(Hash) &&
         players.keys.sort == ["0", "1"]

        players = [
          players["0"],
          players["1"]
        ]
      end

      unless players.is_a?(Array) &&
             players.length == 2 &&
             players.all? { |p| p.is_a?(Hash) }

        raise ApiError.new(
          "Two valid players are required",
          status: 409,
          code: "invalid_scoreboard_players"
        )
      end

      players
    end

    def validate_score!(value)
      unless value.is_a?(Numeric) &&
             value.finite? &&
             value == value.to_i &&
             value.between?(0, MAX_SCORE)

        raise ApiError.new(
          "Invalid tournament score",
          status: 409,
          code: "invalid_match_score"
        )
      end

      value.to_i
    end

    def build_submission(source, manager, match)
      unless match.id ==
             manager["currentSetId"].to_s

        raise ApiError.new(
          "Start.gg returned an unexpected set",
          status: 409,
          code: "active_match_changed"
        )
      end

      players = normalize_players(source)

      scores = players.map do |player|
        validate_score!(
          player["score"]
        )
      end

      if scores[0] == scores[1]
        raise ApiError.new(
          "A tied score cannot be submitted",
          status: 409,
          code: "tied_match_score"
        )
      end

      entrant_ids = players.map do |player|
        player["startId"].to_s
      end

      if entrant_ids.any?(&:empty?) ||
         entrant_ids.uniq.length != 2

        raise ApiError.new(
          "The scoreboard is missing valid entrant IDs",
          status: 409,
          code: "invalid_entrant_ids"
        )
      end

      unless match.fully_populated? &&
             match.entrant_ids.sort ==
               entrant_ids.sort

        raise ApiError.new(
          "The scoreboard players do not match " \
          "the current Start.gg set",
          status: 409,
          code: "active_entrants_changed"
        )
      end

      winner_index =
        scores[0] > scores[1] ? 0 : 1

      loser_index =
        winner_index == 0 ? 1 : 0

      winner_id = entrant_ids[winner_index]
      loser_id = entrant_ids[loser_index]

      winner_score = scores[winner_index]
      loser_score = scores[loser_index]

      needs_reset =
        match.grand_final? &&
        players[winner_index][
          "isLosersBracket"
        ] == true

      if needs_reset &&
         match.phase_group_id.empty?

        raise ApiError.new(
          "Unable to identify the Grand Finals phase group",
          status: 409,
          code: "missing_phase_group"
        )
      end

      game_data = []

      loser_score.times do
        game_data << {
          "winnerId" => loser_id,
          "gameNum" => game_data.length + 1
        }
      end

      winner_score.times do
        game_data << {
          "winnerId" => winner_id,
          "gameNum" => game_data.length + 1
        }
      end

      submission = {
        "id" => SecureRandom.uuid,

        "setId" => match.id,

        "tournamentId" =>
          manager["tournamentId"].to_s,

        "tournamentUrl" =>
          manager["tournamentUrl"],

        "streamName" =>
          manager["streamName"],

        "winnerId" => winner_id,
        "loserId" => loser_id,

        "winnerScore" => winner_score,
        "loserScore" => loser_score,

        "players" => players,

        "gameData" => game_data,

        "grandFinalReset" =>
          match.grand_final_reset?,

        "needsReset" => needs_reset,

        "phaseGroupId" =>
          match.phase_group_id,

        "gameId" => match.game_id,

        "createdAt" =>
          Time.now.utc.iso8601
      }

      submission
    end

    def persist_pending!(source, submission)
      @scoreboard.queue_transition do |current|
        validate_submission_context!(
          current,
          submission
        )

        unless manager_data(current) ==
               manager_data(source) &&
               normalize_players(current) ==
                 normalize_players(source) &&
               current["grandFinalResetContext"] ==
                 source["grandFinalResetContext"] &&
               !pending?(current)

          raise ApiError.new(
            "The scoreboard changed before submission",
            status: 409,
            code: "scoreboard_changed"
          )
        end

        current.merge(
          "pendingSubmission" => submission,

          "queueManager" =>
            manager_data(current).merge(
              "status" => "submitting"
            )
        )
      end
    end

    def validate_submission_context!(
      source,
      submission
    )
      manager = manager_data(source)

      valid =
        manager["currentSetId"].to_s ==
          submission["setId"].to_s &&

        manager["tournamentId"].to_s ==
          submission["tournamentId"].to_s &&

        source["startGGUri"].to_s.strip ==
          submission["tournamentUrl"] &&

        source["streamUrl"].to_s.strip ==
          submission["streamName"]

      return if valid

      raise ApiError.new(
        "The tournament context changed during submission",
        status: 409,
        code: "submission_context_changed"
      )
    end

    def validate_pending!(source, submission)
      pending = source["pendingSubmission"]

      unless pending.is_a?(Hash) &&
             pending["id"] == submission["id"]

        raise ApiError.new(
          "The pending submission has changed",
          status: 409,
          code: "submission_changed"
        )
      end
    end

    def result_matches?(reported, submission)
      return false unless reported.is_a?(Hash)

      return false unless
        reported["id"].to_s ==
          submission["setId"].to_s

      return false unless
        reported["state"].to_i == 3

      return false unless
        reported["winnerId"].to_s ==
          submission["winnerId"].to_s

      games = reported["games"]

      return false unless games.is_a?(Array)

      actual_scores = Hash.new(0)

      games.each do |game|
        return false unless game.is_a?(Hash)

        winner_id = game["winnerId"].to_s

        return false if winner_id.empty?

        actual_scores[winner_id] += 1
      end

      expected_scores = {
        submission["winnerId"].to_s =>
          submission["winnerScore"].to_i,

        submission["loserId"].to_s =>
          submission["loserScore"].to_i
      }

      expected_scores.delete_if do |_id, score|
        score.zero?
      end

      actual_scores == expected_scores
    end

    def verify_result!(reported, submission)
      return if result_matches?(
        reported,
        submission
      )

      raise ApiError.new(
        "Start.gg has not confirmed the exact " \
        "submitted winner and score",
        status: 409,
        code: "submission_result_mismatch"
      )
    end

    def build_reset_context(submission)
      players = submission[
        "players"
      ].each_with_index.map do |player, index|
        player.merge(
          "id" => index + 1,
          "score" => 0,
          "isLosersBracket" => true
        )
      end

      {
        "tournamentId" =>
          submission["tournamentId"],

        "phaseGroupId" =>
          submission["phaseGroupId"],

        "submittedSetId" =>
          submission["setId"],

        "players" => players
      }
    end

    def finalize!(submission)
      @scoreboard.queue_transition do |current|
        validate_pending!(
          current,
          submission
        )

        validate_submission_context!(
          current,
          submission
        )

        manager = manager_data(current)

        submitted = Array(
          manager["submittedSetIds"]
        ).map(&:to_s)

        submitted << submission["setId"]

        queue_order = Array(
          manager["queueOrder"]
        ).reject do |id|
          id.to_s == submission["setId"].to_s
        end

        next_status =
          submission["needsReset"] == true ?
            "waiting_reset" :
            "advancing"

        updated = current.merge(
          "queueManager" =>
            manager.merge(
              "currentSetId" => "",

              "submittedSetIds" =>
                submitted.uniq,

              "queueOrder" =>
                queue_order,

              "lastGameId" =>
                submission["gameId"],

              "status" =>
                next_status,

              "grandFinalReset" =>
                false
            ),

          "lastSubmission" => {
            "id" => submission["id"],

            "setId" =>
              submission["setId"],

            "winnerId" =>
              submission["winnerId"],

            "winnerScore" =>
              submission["winnerScore"],

            "loserScore" =>
              submission["loserScore"],

            "confirmedAt" =>
              Time.now.utc.iso8601
          }
        )

        if submission["needsReset"] == true
          updated["grandFinalResetContext"] =
            build_reset_context(submission)

        elsif submission["grandFinalReset"] == true
          updated.delete(
            "grandFinalResetContext"
          )
        end

        updated.delete(
          "pendingSubmission"
        )

        updated
      end
    end
  end
end
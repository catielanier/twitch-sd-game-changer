require "set"

require_relative "match"
require_relative "../../errors/api_error"

module StartGG
  class QueueEngine
    def initialize
      @submitted_ids = Set.new
    end

    def mark_submitted(id)
      value = id.to_s

      @submitted_ids.add(value) unless value.empty?
    end

    def submitted?(id)
      @submitted_ids.include?(id.to_s)
    end

    def reset!
      @submitted_ids.clear
    end

    def merge(
      incoming_sets:,
      previous_order:,
      active_game_id: nil,
      forced_reset: nil
    )
      matches = {}

      incoming_sets.each do |data|
        match = wrap(data)

        next if match.id.empty?
        next if completed?(match)

        matches[match.id] = match
      end

      ordered = []

      previous_order.each do |id|
        match = matches.delete(id.to_s)

        ordered << match if match
      end

      new_matches = matches.values

      active_game = first_present(
        active_game_id,
        ordered.first&.game_id,
        new_matches.first&.game_id
      )

      new_matches.each do |match|
        if active_game.nil? ||
           match.game_id != active_game

          ordered << match

          next
        end

        last_matching_index = ordered.rindex do |queued|
          queued.game_id == active_game
        end

        insertion_index =
          last_matching_index.nil? ?
            0 :
            last_matching_index + 1

        ordered.insert(
          insertion_index,
          match
        )
      end

      prioritize_reset(
        ordered,
        forced_reset
      )
    end

    def rotate(matches, reset_pending: false)
      if reset_pending
        raise ApiError.new(
          "The stream queue cannot be rotated " \
          "during a Grand Finals reset",
          status: 409,
          code: "grand_final_reset_pending"
        )
      end

      if matches.length < 2
        raise ApiError.new(
          "There is no other match available to rotate to",
          status: 409,
          code: "queue_rotation_unavailable"
        )
      end

      current = matches[0]
      following = matches[1]

      move_count = if following.depends_on?(
        current.id
      )
        2
      else
        1
      end

      if matches.length <= move_count
        raise ApiError.new(
          "There is no independent match " \
          "available to rotate to",
          status: 409,
          code: "queue_rotation_dependency"
        )
      end

      matches.drop(move_count) +
        matches.take(move_count)
    end

    def next_match(
      matches,
      reset_pending: false,
      forced_reset_id: nil
    )
      return nil if matches.empty?

      if reset_pending &&
         forced_reset_id.to_s.empty?

        return nil
      end

      candidate = matches.first

      return nil if completed?(candidate)

      if reset_pending &&
         candidate.id != forced_reset_id.to_s

        return nil
      end

      if !forced_reset_id.to_s.empty? &&
         candidate.id == forced_reset_id.to_s &&
         candidate.grand_final_reset?

        return candidate
      end

      candidate.fully_populated? ?
        candidate :
        nil
    end

    def waiting_for_entrants?(
      matches,
      forced_reset_id: nil
    )
      candidate = matches.first

      return false unless candidate

      if !forced_reset_id.to_s.empty? &&
         candidate.id == forced_reset_id.to_s &&
         candidate.grand_final_reset?

        return false
      end

      !candidate.fully_populated?
    end

    def find_reset(candidates, context)
      return nil unless context.is_a?(Hash)

      expected_ids = Array(
        context["players"]
      ).map do |player|
        player["startId"].to_s
      end.to_set

      return nil unless expected_ids.length == 2
      return nil if expected_ids.include?("")

      candidates
        .map { |data| wrap(data) }
        .find do |match|
          !match.id.empty? &&
            match.grand_final_reset? &&
            !completed?(match) &&
            match.id !=
              context["submittedSetId"].to_s &&
            match.phase_group_id ==
              context["phaseGroupId"].to_s &&
            match.entrant_ids.all? do |id|
              expected_ids.include?(id)
            end
        end
    end

    def apply_affected_sets(matches, affected_sets)
      replacements = {}

      affected_sets.each do |data|
        match = wrap(data)

        next if match.id.empty?

        if match.completed?
          mark_submitted(match.id)
        end

        replacements[match.id] = match
      end

      matches
        .map do |match|
          replacements.fetch(
            match.id,
            match
          )
        end
        .reject do |match|
          completed?(match)
        end
    end

    def queue_entries(
      matches,
      forced_reset_id: nil,
      reset_players: nil
    )
      matches.map do |match|
        use_preserved_players =
          !forced_reset_id.to_s.empty? &&
          match.id == forced_reset_id.to_s &&
          match.grand_final_reset? &&
          reset_players.is_a?(Array)

        match.queue_entry(
          player_override:
            use_preserved_players ?
              reset_players :
              nil
        )
      end
    end

    private

    def wrap(value)
      value.is_a?(Match) ?
        value :
        Match.new(value)
    end

    def completed?(match)
      match.completed? ||
        submitted?(match.id)
    end

    def first_present(*values)
      values.find do |value|
        !value.to_s.empty?
      end
    end

    def prioritize_reset(matches, forced_reset)
      return matches unless forced_reset

      reset = wrap(forced_reset)

      refreshed = matches.find do |match|
        match.id == reset.id
      end

      reset = refreshed || reset

      return matches if completed?(reset)

      [
        reset,
        *matches.reject do |match|
          match.id == reset.id
        end
      ]
    end
  end
end
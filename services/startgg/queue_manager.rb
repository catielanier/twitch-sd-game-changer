require "thread"
require "time"

require_relative "../../config/settings"
require_relative "../../errors/api_error"
require_relative "../match_context"
require_relative "../tournament_ownership"

require_relative "queue_engine"
require_relative "submission_service"

module StartGG
  class QueueManager
    def initialize(
      firebase:,
      scoreboard:,
      client:,
      poll_interval: Settings.startgg_poll_interval
    )
      @firebase = firebase
      @scoreboard = scoreboard
      @client = client
      @poll_interval = poll_interval

      @ownership = TournamentOwnership.new(
        firebase: firebase,
        path: scoreboard.subscription_path
      )

      @engine = QueueEngine.new

      @submission = SubmissionService.new(
        firebase: firebase,
        scoreboard: scoreboard,
        client: client
      )

      @mutex = Mutex.new
      @worker_mutex = Mutex.new
      @health_mutex = Mutex.new

      @worker = nil
      @last_poll_at = nil
      @last_error = nil
      @tournament_url = nil
      @tournament_id = nil
    end

    def start!
      @worker_mutex.synchronize do
        return if @worker&.alive?

        @worker = Thread.new do
          polling_loop
        end
      end
    end

    def running?
      @worker_mutex.synchronize do
        @worker&.alive? || false
      end
    end

    def status
      running = running?

      @health_mutex.synchronize do
        {
          running: running,
          last_poll_at: @last_poll_at,
          error: @last_error
        }
      end
    end

    def refresh
      execute_operation do
        source = load_scoreboard

        if @submission.pending?(source)
          @submission.reconcile
        end

        synchronize_queue
      end
    end

    def rotate(expected_context: nil)
      execute_operation do
        reject_pending_submission!

        synchronize_queue(
          rotate: true,
          expected_context: expected_context
        )
      end
    end

    def submit(expected_set_id:, expected_context: nil)
      execute_operation do
        source = load_scoreboard

        validate_context!(
          source,
          expected_context
        )

        reject_pending_submission!

        confirmed = @submission.submit(
          expected_set_id: expected_set_id
        )

        advance_after_submission(confirmed)
      end
    end

    def reconcile_submission
      execute_operation do
        confirmed = @submission.reconcile

        if confirmed
          advance_after_submission(confirmed)
        else
          @scoreboard.state
        end
      end
    end

    def abandon_submission(expected_submission_id:)
      execute_operation do
        @submission.abandon_pending(
          expected_submission_id: expected_submission_id
        )
      end
    end

    private

    def validate_context!(source, expected_context)
      return if expected_context.nil?

      MatchContext.validate!(
        source,
        expected_context
      )
    end

    def reject_pending_submission!
      return unless @submission.pending?(
        load_scoreboard
      )

      raise ApiError.new(
        "A pending result must be reconciled first",
        status: 409,
        code: "submission_pending"
      )
    end

    def advance_after_submission(confirmed)
      result = synchronize_queue

      result.merge(
        submission_confirmed: true,
        advancement_pending: false
      )

    rescue StandardError => error
      warn(
        "Result confirmed, but queue advancement failed: " \
        "#{error.message}"
      )

      # The scoreboard may already have advanced
      # even if publishing the overlay failed.
      current = begin
        @scoreboard.state
      rescue StandardError
        confirmed
      end

      current.merge(
        submission_confirmed: true,
        advancement_pending: true,
        advancement_error: error.message
      )
    end

    def polling_loop
      loop do
        begin
          refresh

        rescue StandardError => error
          warn(
            "Start.gg queue manager: " \
            "#{error.class}: #{error.message}"
          )
        end

        sleep(@poll_interval)
      end
    end

    def execute_operation
      @mutex.synchronize do
        begin
          result = @ownership.with_operation { yield }

          @health_mutex.synchronize do
            @last_poll_at = Time.now.utc.iso8601
            @last_error = result[:advancement_error]
          end

          result

        rescue StandardError => error
          @health_mutex.synchronize do
            @last_error = error.message
          end

          raise
        end
      end
    end

    def synchronize_queue(
      rotate: false,
      expected_context: nil
    )
      source = load_scoreboard

      validate_context!(
        source,
        expected_context
      )

      if @submission.pending?(source)
        raise ApiError.new(
          "A pending result must be reconciled first",
          status: 409,
          code: "submission_pending"
        )
      end

      tournament_url = source["startGGUri"]
        .to_s
        .strip

      stream_name = source["streamUrl"]
        .to_s
        .strip

      validate_configuration!(
        tournament_url,
        stream_name
      )

      tournament_id = resolve_tournament(
        tournament_url
      )

      previous_manager = manager_data(source)

      same_tournament =
        previous_manager["tournamentId"].to_s ==
          tournament_id &&
        previous_manager["streamName"] ==
          stream_name

      manager = same_tournament ?
        previous_manager :
        {}

      reset_context = source["grandFinalResetContext"]

      if reset_context.is_a?(Hash) &&
         reset_context["tournamentId"].to_s != tournament_id

        raise ApiError.new(
          "A Grand Finals reset context belongs " \
          "to a different tournament",
          status: 409,
          code: "reset_context_mismatch"
        )
      end

      reset_context = nil unless reset_context.is_a?(Hash)

      @engine.reset!

      Array(manager["submittedSetIds"]).each do |id|
        @engine.mark_submitted(id)
      end

      if reset_context
        @engine.mark_submitted(
          reset_context["submittedSetId"]
        )
      end

      incoming = @client.stream_queue(
        tournament_id,
        stream_name
      )

      forced_reset = find_forced_reset(
        incoming,
        reset_context
      )

      previous_order = restore_order(
        manager,
        stream_name,
        same_tournament: same_tournament,
        previous_manager: previous_manager
      )

      current_id = manager["currentSetId"].to_s

      current_match = incoming
        .map { |data| Match.new(data) }
        .find { |match| match.id == current_id }

      if current_match.nil? &&
         forced_reset&.id == current_id

        current_match = forced_reset
      end

      if !current_id.empty? &&
         (current_match.nil? || current_match.completed?)

        # Rotation must not accidentally rotate the
        # next set when the expected set has completed.
        if rotate
          raise ApiError.new(
            "The active set is no longer available. Refresh first.",
            status: 409,
            code: "active_match_changed"
          )
        end

        begin
          current_match = Match.new(
            @client.get_set(current_id)
          )

        rescue ApiError => error
          block_active_match!(
            source,
            error.message,
            error.code
          )
        end

        unless current_match.completed?
          block_active_match!(
            source,
            "The active set has disappeared from the stream queue",
            "active_set_missing"
          )
        end

        if current_match.grand_final? ||
           current_match.grand_final_reset?

          block_active_match!(
            source,
            "Externally completed Grand Finals " \
            "requires operator reconciliation",
            "grand_finals_reconciliation"
          )
        end

        @engine.mark_submitted(current_id)
        current_id = ""
      end

      active_game_id =
        current_match&.game_id ||
        manager["lastGameId"]

      matches = @engine.merge(
        incoming_sets: incoming,
        previous_order: previous_order,
        active_game_id: active_game_id,
        forced_reset: forced_reset
      )

      unless current_id.empty?
        active = matches.find do |match|
          match.id == current_id
        end

        unless active
          block_active_match!(
            source,
            "Unable to identify the active set",
            "active_set_missing"
          )
        end

        matches = [
          active,
          *matches.reject { |match| match.id == current_id }
        ]
      end

      if rotate
        expected_head = if current_id.empty?
          Array(manager["queueOrder"]).first.to_s
        else
          current_id
        end

        if expected_context &&
           (
             expected_head.empty? ||
             matches.first&.id != expected_head
           )

          raise ApiError.new(
            "The head of the stream queue has changed",
            status: 409,
            code: "active_match_changed"
          )
        end

        matches = @engine.rotate(
          matches,
          reset_pending: !reset_context.nil?
        )

        current_id = ""
      end

      candidate = @engine.next_match(
        matches,
        reset_pending: !reset_context.nil?,
        forced_reset_id: forced_reset&.id
      )

      if !current_id.empty? && candidate.nil?
        block_active_match!(
          source,
          "The active set no longer has valid entrants",
          "active_set_unresolved"
        )
      end

      next_status = determine_status(
        matches,
        candidate,
        reset_context
      )

      next_id = candidate&.id.to_s

      submitted_ids = Array(
        manager["submittedSetIds"]
      ).map(&:to_s)

      previous_id = manager["currentSetId"].to_s

      if !previous_id.empty? &&
         @engine.submitted?(previous_id)

        submitted_ids << previous_id
      end

      if reset_context
        submitted_ids << reset_context["submittedSetId"].to_s
      end

      next_manager = {
        "tournamentId" => tournament_id,
        "tournamentUrl" => tournament_url,
        "streamName" => stream_name,
        "currentSetId" => next_id,

        "lastGameId" =>
          candidate&.game_id ||
          active_game_id.to_s,

        "queueOrder" => matches.map(&:id),

        "submittedSetIds" =>
          submitted_ids.reject(&:empty?).uniq,

        "status" => next_status,

        "grandFinalReset" =>
          candidate&.grand_final_reset? == true
      }

      begin
        result = commit_transition(
          source: source,
          manager: next_manager,
          candidate: candidate,
          reset_context: reset_context,
          rotate: rotate,
          same_tournament: same_tournament,
          expected_context: expected_context
        )

      rescue ApiError => error
        if error.code == "active_entrants_changed"
          block_active_match!(
            source,
            error.message,
            error.code
          )
        end

        raise
      end

      publish_queue(
        stream_name,
        matches,
        forced_reset,
        reset_context
      )

      result
    end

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

    def manager_data(scoreboard)
      value = scoreboard["queueManager"]

      value.is_a?(Hash) ? value : {}
    end

    def validate_configuration!(tournament_url, stream_name)
      if tournament_url.empty?
        raise ApiError.new(
          "No tournament URL is configured",
          status: 409,
          code: "tournament_url_missing"
        )
      end

      if stream_name.empty? ||
         stream_name.match?(/[.#$\[\]\/\x00-\x1F\x7F]/)

        raise ApiError.new(
          "Invalid or missing stream channel",
          status: 409,
          code: "stream_channel_invalid"
        )
      end
    end

    def resolve_tournament(url)
      if @tournament_url != url ||
         @tournament_id.nil?

        id = @client.tournament_id(url)

        @tournament_url = url
        @tournament_id = id.to_s
      end

      @tournament_id
    end

    def restore_order(
      manager,
      stream_name,
      same_tournament:,
      previous_manager:
    )
      if same_tournament
        return Array(manager["queueOrder"])
      end

      return [] unless previous_manager.empty?

      value = @firebase.get(
        "/streamQueue/#{stream_name}"
      )

      normalize_queue(value).filter_map do |entry|
        entry["id"]&.to_s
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
          "Invalid stream queue data",
          status: 502,
          code: "invalid_stream_queue"
        )
      end
    end

    def find_forced_reset(incoming, context)
      return nil unless context

      reset = @engine.find_reset(
        incoming,
        context
      )

      return reset if reset

      phase_group_id = context["phaseGroupId"].to_s

      return nil if phase_group_id.empty?

      candidates = @client.phase_group_sets(
        phase_group_id
      )

      @engine.find_reset(
        candidates,
        context
      )
    end

    def determine_status(matches, candidate, reset_context)
      return "playing" if candidate
      return "waiting_reset" if reset_context
      return "empty" if matches.empty?

      "waiting_entrants"
    end

    def commit_transition(
      source:,
      manager:,
      candidate:,
      reset_context:,
      rotate:,
      same_tournament:,
      expected_context:
    )
      old_manager = manager_data(source)

      @scoreboard.queue_transition(
        expected_context: expected_context
      ) do |current|
        validate_unchanged_context!(
          source,
          current
        )

        old_id = old_manager["currentSetId"].to_s
        new_id = manager["currentSetId"].to_s

        if rotate &&
           !old_id.empty? &&
           has_scores?(current)

          raise ApiError.new(
            "Clear the current scores before rotating the set",
            status: 409,
            code: "rotation_has_scores"
          )
        end

        if !same_tournament && has_scores?(current)
          raise ApiError.new(
            "Clear existing scores before " \
            "initializing automatic queue management",
            status: 409,
            code: "initialization_has_scores"
          )
        end

        updated = current.merge(
          "queueManager" => manager
        )

        if candidate
          if old_id != new_id || !same_tournament
            players = if reset_context &&
                         candidate.grand_final_reset?

              reset_players(reset_context)

            else
              candidate.players
            end

            updated["players"] = players

            updated["gameInfo"] =
              (current["gameInfo"] || {}).merge(
                candidate.game_info
              )

          else
            validate_active_entrants!(
              current,
              candidate,
              reset_context
            )

            updated["gameInfo"] =
              (current["gameInfo"] || {}).merge(
                "title" => candidate.scoreboard_game
              )
          end
        end

        updated
      end
    end

    def validate_active_entrants!(
      scoreboard,
      candidate,
      reset_context
    )
      players = scoreboard["players"]
      players = players.values if players.is_a?(Hash)

      current_ids = Array(players)
        .filter_map do |player|
          player["startId"]&.to_s if player.is_a?(Hash)
        end
        .sort

      expected_ids = if reset_context &&
                        candidate.grand_final_reset?

        Array(reset_context["players"]).map do |player|
          player["startId"].to_s
        end

      else
        candidate.entrant_ids
      end

      return if current_ids == expected_ids.sort

      raise ApiError.new(
        "The loaded players no longer match the Start.gg set",
        status: 409,
        code: "active_entrants_changed"
      )
    end

    def validate_unchanged_context!(source, current)
      keys = [
        "startGGUri",
        "streamUrl",
        "queueManager",
        "grandFinalResetContext",
        "pendingSubmission",
        "tournamentOwnership",
        "tournamentOperation"
      ]

      unchanged = keys.all? do |key|
        source[key] == current[key]
      end

      return if unchanged

      raise ApiError.new(
        "Tournament configuration changed " \
        "during queue synchronization",
        status: 409,
        code: "queue_context_changed"
      )
    end

    def block_active_match!(source, message, code)
      @scoreboard.queue_transition do |current|
        validate_unchanged_context!(
          source,
          current
        )

        current.merge(
          "queueManager" =>
            manager_data(current).merge(
              "status" => "blocked"
            )
        )
      end

      raise ApiError.new(
        message,
        status: 409,
        code: code
      )
    end

    def has_scores?(scoreboard)
      players = scoreboard["players"]
      players = players.values if players.is_a?(Hash)

      Array(players).any? do |player|
        player.is_a?(Hash) &&
          player["score"].to_i.positive?
      end
    end

    def reset_players(context)
      players = context["players"]

      unless players.is_a?(Array) &&
             players.length == 2 &&
             players.all? { |p| p.is_a?(Hash) }

        raise ApiError.new(
          "Invalid Grand Finals reset players",
          status: 409,
          code: "invalid_reset_players"
        )
      end

      players.each_with_index.map do |player, index|
        player.merge(
          "id" => index + 1,
          "score" => 0,
          "isLosersBracket" => true
        )
      end
    end

    def publish_queue(
      stream_name,
      matches,
      forced_reset,
      reset_context
    )
      entries = @engine.queue_entries(
        matches,
        forced_reset_id: forced_reset&.id,
        reset_players: reset_context&.dig("players")
      )

      path = "/streamQueue/#{stream_name}"

      existing = normalize_queue(
        @firebase.get(path)
      )

      return if existing == entries

      @firebase.put(
        path,
        entries
      )
    end
  end
end
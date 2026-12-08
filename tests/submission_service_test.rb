require "minitest/autorun"

require_relative "../services/scoreboard_service"
require_relative "../services/startgg/submission_service"

class SubmissionFakeFirebase
  def initialize(data)
    @data = data
  end

  def get(path)
    copy(@data[path])
  end

  def put(path, value)
    @data[path] = copy(value)

    copy(value)
  end

  def transaction(path)
    updated = yield(
      copy(@data[path])
    )

    @data[path] = copy(updated)

    copy(updated)
  end

  private

  def copy(value)
    Marshal.load(
      Marshal.dump(value)
    )
  end
end

class SubmissionFakeStartGG
  attr_accessor :set_data
  attr_accessor :fail_before_commit
  attr_accessor :fail_after_commit
  attr_accessor :incorrect_result

  attr_reader :report_calls

  def initialize(set_data)
    @set_data = set_data
    @report_calls = []

    @fail_before_commit = false
    @fail_after_commit = false
    @incorrect_result = false
  end

  def get_set(id)
    unless @set_data["id"].to_s == id.to_s
      raise ApiError.new(
        "Set not found",
        status: 404,
        code: "set_not_found"
      )
    end

    copy(@set_data)
  end

  def report_set(set_id:, winner_id:, game_data:)
    @report_calls << {
      set_id: set_id,
      winner_id: winner_id,
      game_data: copy(game_data)
    }

    if @fail_before_commit
      raise ApiError.new(
        "Connection failed before commit",
        status: 502,
        code: "startgg_connection_failed"
      )
    end

    @set_data["state"] = 3

    @set_data["winnerId"] = winner_id

    @set_data["games"] = game_data.map do |game|
      {
        "id" => game["gameNum"],
        "winnerId" => game["winnerId"]
      }
    end

    if @incorrect_result
      @set_data["games"].pop
    end

    if @fail_after_commit
      raise ApiError.new(
        "Connection failed after commit",
        status: 504,
        code: "startgg_timeout"
      )
    end

    [
      copy(@set_data)
    ]
  end

  private

  def copy(value)
    Marshal.load(
      Marshal.dump(value)
    )
  end
end

class SubmissionServiceTest < Minitest::Test
  PATH = "/scoreboards/submission-test"

  TOURNAMENT_URL =
    "https://www.start.gg/tournament/test"

  def setup
    @previous_env = {
      "WHIFF_CITY_SCOREBOARD_ID" =>
        ENV["WHIFF_CITY_SCOREBOARD_ID"],

      "STARTGG_QUEUE_ENABLED" =>
        ENV["STARTGG_QUEUE_ENABLED"]
    }

    ENV["WHIFF_CITY_SCOREBOARD_ID"] =
      "submission-test"

    ENV["STARTGG_QUEUE_ENABLED"] =
      "true"

    @firebase = SubmissionFakeFirebase.new(
      {
        PATH => {
          "scoreboardName" => "Submission Test",
          "startGGUri" => TOURNAMENT_URL,
          "streamUrl" => "test-stream",

          "players" => [
            player(
              1,
              "100",
              "Player A",
              3
            ),

            player(
              2,
              "200",
              "Player B",
              1
            )
          ],

          "gameInfo" => {
            "title" => "sf6",
            "round" => "Winners Finals"
          },

          "queueManager" => {
            "tournamentId" => "tournament-1",
            "tournamentUrl" => TOURNAMENT_URL,
            "streamName" => "test-stream",

            "currentSetId" => "set-a",

            "queueOrder" => [
              "set-a",
              "set-b"
            ],

            "submittedSetIds" => [],

            "lastGameId" => "1",
            "status" => "playing",
            "grandFinalReset" => false
          }
        }
      }
    )

    @startgg = SubmissionFakeStartGG.new(
      make_set
    )

    @scoreboard = ScoreboardService.new(
      @firebase
    )

    @service = build_service
  end

  def teardown
    @previous_env.each do |key, value|
      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end

  def player(id, entrant_id, name, score)
    {
      "id" => id,
      "startId" => entrant_id,
      "playerName" => name,
      "teamName" => "",
      "score" => score,
      "isLosersBracket" => false
    }
  end

  def make_set(round: "Winners Finals")
    {
      "id" => "set-a",
      "state" => 1,
      "fullRoundText" => round,

      "phaseGroup" => {
        "id" => "phase-1"
      },

      "event" => {
        "videogame" => {
          "id" => "1",
          "name" => "Street Fighter 6"
        }
      },

      "slots" => [
        {
          "entrant" => {
            "id" => "100",
            "name" => "Player A"
          }
        },
        {
          "entrant" => {
            "id" => "200",
            "name" => "Player B"
          }
        }
      ]
    }
  end

  def build_service
    StartGG::SubmissionService.new(
      firebase: @firebase,
      scoreboard: @scoreboard,
      client: @startgg
    )
  end

  def source
    @firebase.get(PATH)
  end

  def modify_scoreboard
    current = source

    yield(current)

    @firebase.put(
      PATH,
      current
    )
  end

  def submit
    @service.submit(
      expected_set_id: "set-a"
    )
  end

  def test_successful_submission
    result = submit

    assert_equal(
      "advancing",
      result[:match][:status]
    )

    refute result[:match][:ready]

    refute(
      result[:submission][:pending]
    )

    assert_equal(
      ["set-a"],
      source["queueManager"]["submittedSetIds"]
    )

    assert_equal(
      ["set-b"],
      source["queueManager"]["queueOrder"]
    )

    assert_nil source["pendingSubmission"]

    assert_equal(
      "100",
      source["lastSubmission"]["winnerId"]
    )

    assert_equal 1,
                 @startgg.report_calls.length
  end

  def test_generates_game_data
    submit

    data = @startgg.report_calls.first[
      :game_data
    ]

    assert_equal(
      ["200", "100", "100", "100"],
      data.map { |game| game["winnerId"] }
    )

    assert_equal(
      [1, 2, 3, 4],
      data.map { |game| game["gameNum"] }
    )
  end

  def test_rejects_tied_score
    modify_scoreboard do |current|
      current["players"][1]["score"] = 3
    end

    error = assert_raises(ApiError) do
      submit
    end

    assert_equal "tied_match_score",
                 error.code

    assert_empty @startgg.report_calls
  end

  def test_rejects_stale_set_id
    error = assert_raises(ApiError) do
      @service.submit(
        expected_set_id: "previous-set"
      )
    end

    assert_equal "active_match_changed",
                 error.code

    assert_empty @startgg.report_calls
  end

  def test_rejects_duplicate_submission
    submit

    assert_raises(ApiError) do
      submit
    end

    assert_equal 1,
                 @startgg.report_calls.length
  end

  def test_rejects_wrong_entrants
    modify_scoreboard do |current|
      current["players"][0]["startId"] =
        "wrong-entrant"
    end

    error = assert_raises(ApiError) do
      submit
    end

    assert_equal "active_entrants_changed",
                 error.code

    assert_empty @startgg.report_calls
  end

  def test_side_swap_reports_correct_winner
    @scoreboard.swap_sides

    submit

    assert_equal(
      "100",
      @startgg.report_calls.first[:winner_id]
    )
  end

  def test_losers_side_grand_final_creates_reset
    @startgg.set_data = make_set(
      round: "Grand Finals"
    )

    modify_scoreboard do |current|
      current["players"][0]["score"] = 1
      current["players"][1]["score"] = 3

      current["players"][1][
        "isLosersBracket"
      ] = true
    end

    result = submit

    context = source[
      "grandFinalResetContext"
    ]

    assert_equal "waiting_reset",
                 result[:match][:status]

    assert_equal "set-a",
                 context["submittedSetId"]

    assert_equal "phase-1",
                 context["phaseGroupId"]

    assert_equal(
      [0, 0],
      context["players"].map do |player|
        player["score"]
      end
    )

    assert(
      context["players"].all? do |player|
        player["isLosersBracket"]
      end
    )
  end

  def test_winners_side_grand_final_does_not_reset
    @startgg.set_data = make_set(
      round: "Grand Finals"
    )

    modify_scoreboard do |current|
      current["players"][1][
        "isLosersBracket"
      ] = true
    end

    result = submit

    assert_equal "advancing",
                 result[:match][:status]

    assert_nil source[
      "grandFinalResetContext"
    ]
  end

  def test_completed_reset_clears_context
    @startgg.set_data = make_set(
      round: "Grand Finals Reset"
    )

    modify_scoreboard do |current|
      current["queueManager"][
        "grandFinalReset"
      ] = true

      current["grandFinalResetContext"] = {
        "submittedSetId" => "previous-gf",
        "tournamentId" => "tournament-1"
      }

      current["players"].each do |player|
        player["isLosersBracket"] = true
      end
    end

    submit

    assert_nil source[
      "grandFinalResetContext"
    ]
  end

  def test_timeout_preserves_pending_submission
    @startgg.fail_after_commit = true

    error = assert_raises(ApiError) do
      submit
    end

    assert_equal "submission_unconfirmed",
                 error.code

    assert source["pendingSubmission"]

    assert_equal(
      "submitting",
      @scoreboard.state[:match][:status]
    )
  end

  def test_pending_submission_blocks_scoring
    @startgg.fail_after_commit = true

    assert_raises(ApiError) do
      submit
    end

    error = assert_raises(ApiError) do
      @scoreboard.increment_score("p1")
    end

    assert_equal "submission_pending",
                 error.code
  end

  def test_reconciliation_after_restart
    @startgg.fail_after_commit = true

    assert_raises(ApiError) do
      submit
    end

    restarted = build_service

    result = restarted.reconcile

    refute result[:submission][:pending]

    assert_equal "advancing",
                 result[:match][:status]

    assert_equal 1,
                 @startgg.report_calls.length
  end

  def test_reconciliation_never_resubmits
    @startgg.fail_before_commit = true

    assert_raises(ApiError) do
      submit
    end

    error = assert_raises(ApiError) do
      @service.reconcile
    end

    assert_equal "submission_pending",
                 error.code

    assert_equal 1,
                 @startgg.report_calls.length

    assert source["pendingSubmission"]
  end

  def test_rejects_mismatched_reported_score
    @startgg.incorrect_result = true

    assert_raises(ApiError) do
      submit
    end

    error = assert_raises(ApiError) do
      @service.reconcile
    end

    assert_equal "submission_result_mismatch",
                 error.code

    assert source["pendingSubmission"]

    assert_nil source["lastSubmission"]
  end

  def test_explicit_abandonment_of_uncompleted_set
    @startgg.fail_before_commit = true

    assert_raises(ApiError) do
      submit
    end

    submission_id = source[
      "pendingSubmission"
    ]["id"]

    result = @service.abandon_pending(
      expected_submission_id: submission_id
    )

    assert result[:match][:ready]

    refute result[:submission][:pending]

    assert_nil source["pendingSubmission"]

    assert_equal 3,
                 result[:players][0]["score"]
  end

  def test_cannot_abandon_completed_set
    @startgg.fail_after_commit = true

    assert_raises(ApiError) do
      submit
    end

    submission_id = source[
      "pendingSubmission"
    ]["id"]

    error = assert_raises(ApiError) do
      @service.abandon_pending(
        expected_submission_id: submission_id
      )
    end

    assert_equal "set_already_completed",
                 error.code

    assert source["pendingSubmission"]
  end

  def test_pending_submission_blocks_manual_scoring
    @startgg.fail_before_commit = true

    assert_raises(ApiError) do
      submit
    end

    ENV["STARTGG_QUEUE_ENABLED"] = "false"

    error = assert_raises(ApiError) do
      @scoreboard.clear_scores
    end

    assert_equal "submission_pending",
                 error.code
  end
end
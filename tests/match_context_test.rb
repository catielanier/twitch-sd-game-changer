require "minitest/autorun"

require_relative "../services/match_context"
require_relative "../services/scoreboard_service"

class MatchContextFakeFirebase
  def initialize(data)
    @data = data
  end

  def get(_path)
    copy(@data)
  end

  def transaction(_path)
    updated = yield(copy(@data))

    @data = copy(updated)

    copy(updated)
  end

  def replace(data)
    @data = copy(data)
  end

  private

  def copy(value)
    Marshal.load(Marshal.dump(value))
  end
end

class MatchContextTest < Minitest::Test
  def setup
    @previous_env = {
      "WHIFF_CITY_SCOREBOARD_ID" =>
        ENV["WHIFF_CITY_SCOREBOARD_ID"],

      "STARTGG_QUEUE_ENABLED" =>
        ENV["STARTGG_QUEUE_ENABLED"]
    }

    ENV["WHIFF_CITY_SCOREBOARD_ID"] =
      "context-test"

    ENV["STARTGG_QUEUE_ENABLED"] =
      "true"

    @firebase = MatchContextFakeFirebase.new(
      make_scoreboard
    )

    @service = ScoreboardService.new(
      @firebase
    )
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

  def make_scoreboard(
    set_id: "set-a",
    queue_order: ["set-a", "set-b"],
    status: "playing"
  )
    url = "https://start.gg/tournament/test"

    {
      "scoreboardName" => "Context Test",
      "startGGUri" => url,
      "streamUrl" => "test-stream",

      "players" => [
        {
          "id" => 1,
          "playerName" => "Player A",
          "startId" => "100",
          "score" => 0,
          "isLosersBracket" => false
        },
        {
          "id" => 2,
          "playerName" => "Player B",
          "startId" => "200",
          "score" => 0,
          "isLosersBracket" => false
        }
      ],

      "gameInfo" => {
        "title" => "sf6",
        "round" => "Winners Finals"
      },

      "queueManager" => {
        "tournamentId" => "tournament-1",
        "tournamentUrl" => url,
        "streamName" => "test-stream",
        "currentSetId" => set_id,
        "queueOrder" => queue_order,
        "status" => status,
        "grandFinalReset" => false
      }
    }
  end

  def context_token
    @service.state[:match][:context_token]
  end

  def test_returns_valid_context_token
    assert_match(
      /\A[a-f0-9]{64}\z/,
      context_token
    )
  end

  def test_token_remains_stable_after_scoring
    original = context_token

    @service.increment_score(
      "p1",
      expected_context: original
    )

    @service.increment_score(
      "p1",
      expected_context: original
    )

    assert_equal original, context_token

    assert_equal(
      2,
      @service.state[:players][0]["score"]
    )
  end

  def test_token_remains_stable_after_side_swap
    original = context_token

    @service.swap_sides(
      expected_context: original
    )

    assert_equal original, context_token
  end

  def test_token_remains_stable_after_losers_toggle
    original = context_token

    @service.toggle_losers(
      "p1",
      expected_context: original
    )

    assert_equal original, context_token
  end

  def test_active_set_change_invalidates_token
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    refute_equal original, context_token
  end

  def test_stale_increment_does_not_modify_new_match
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    error = assert_raises(ApiError) do
      @service.increment_score(
        "p1",
        expected_context: original
      )
    end

    assert_equal "active_match_changed",
                 error.code

    assert_equal(
      0,
      @service.state[:players][0]["score"]
    )
  end

  def test_stale_decrement_is_rejected
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    error = assert_raises(ApiError) do
      @service.decrement_score(
        "p1",
        expected_context: original
      )
    end

    assert_equal "active_match_changed",
                 error.code
  end

  def test_stale_clear_is_rejected
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    @service.increment_score(
      "p1",
      expected_context: context_token
    )

    error = assert_raises(ApiError) do
      @service.clear_scores(
        expected_context: original
      )
    end

    assert_equal "active_match_changed",
                 error.code

    assert_equal(
      1,
      @service.state[:players][0]["score"]
    )
  end

  def test_stale_swap_is_rejected
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    error = assert_raises(ApiError) do
      @service.swap_sides(
        expected_context: original
      )
    end

    assert_equal "active_match_changed",
                 error.code

    assert_equal(
      "Player A",
      @service.state[:players][0]["playerName"]
    )
  end

  def test_stale_losers_toggle_is_rejected
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    error = assert_raises(ApiError) do
      @service.toggle_losers(
        "p1",
        expected_context: original
      )
    end

    assert_equal "active_match_changed",
                 error.code
  end

  def test_queue_tail_change_preserves_active_context
    original = context_token

    @firebase.replace(
      make_scoreboard(
        queue_order: [
          "set-a",
          "set-c",
          "set-b"
        ]
      )
    )

    assert_equal original, context_token
  end

  def test_waiting_queue_head_change_invalidates_token
    @firebase.replace(
      make_scoreboard(
        set_id: "",
        status: "waiting_entrants",
        queue_order: [
          "set-a",
          "set-b"
        ]
      )
    )

    original = context_token

    @firebase.replace(
      make_scoreboard(
        set_id: "",
        status: "waiting_entrants",
        queue_order: [
          "set-b",
          "set-a"
        ]
      )
    )

    refute_equal original, context_token
  end

  def test_stale_queue_transition_is_rejected
    original = context_token

    @firebase.replace(
      make_scoreboard(set_id: "set-b")
    )

    error = assert_raises(ApiError) do
      @service.queue_transition(
        expected_context: original
      ) do |_scoreboard|
        flunk(
          "A stale transition must not execute"
        )
      end
    end

    assert_equal "active_match_changed",
                 error.code
  end

  def test_invalid_token_is_rejected
    error = assert_raises(ApiError) do
      @service.increment_score(
        "p1",
        expected_context: "invalid"
      )
    end

    assert_equal "invalid_match_context",
                 error.code
  end

  def test_manual_mode_invalidates_managed_token
    original = context_token

    ENV["STARTGG_QUEUE_ENABLED"] = "false"

    refute_equal original, context_token
  end

  def test_manual_mode_supports_protected_scoring
    ENV["STARTGG_QUEUE_ENABLED"] = "false"

    result = @service.increment_score(
      "p1",
      expected_context: context_token
    )

    assert_equal 1,
                 result[:players][0]["score"]

    assert_equal "manual",
                 result[:match][:status]
  end
end
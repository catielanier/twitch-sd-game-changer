require "minitest/autorun"
require "thread"

require_relative "../services/scoreboard_service"

class FakeFirebase
  attr_reader :data, :transactions

  def initialize(data)
    @data = data
    @transactions = []
    @mutex = Mutex.new
  end

  def get(path)
    @mutex.synchronize do
      deep_copy(@data.fetch(path))
    end
  end

  def transaction(path)
    @mutex.synchronize do
      @transactions << path

      current = deep_copy(@data.fetch(path))

      updated = yield(current)

      @data[path] = deep_copy(updated)

      deep_copy(updated)
    end
  end

  private

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end
end

class ScoreboardServiceTest < Minitest::Test
  SCOREBOARD_PATH = "/scoreboards/test-scoreboard"

  def setup
    @previous_scoreboard_id =
      ENV["WHIFF_CITY_SCOREBOARD_ID"]

    ENV["WHIFF_CITY_SCOREBOARD_ID"] =
      "test-scoreboard"

    @firebase = FakeFirebase.new(
      {
        SCOREBOARD_PATH => {
          "scoreboardName" => "Test Scoreboard",
          "streamUrl" => "test-stream",
          "startGGUri" => "",
          "isTeams" => false,

          "players" => [
            {
              "id" => 1,
              "teamName" => "Bandits",
              "playerName" => "MenaRD",
              "score" => 0,
              "startId" => "100",
              "seed" => 1,
              "isLosersBracket" => false
            },
            {
              "id" => 2,
              "teamName" => "FlyQuest",
              "playerName" => "Punk",
              "score" => 0,
              "startId" => "200",
              "seed" => 2,
              "isLosersBracket" => true
            }
          ],

          "gameInfo" => {
            "title" => "sf6",
            "round" => "Grand Finals"
          },

          "commentators" => [],

          "customProperty" => "preserve-me"
        },

        "/streamQueue/test-stream" => [
          {
            "id" => "match-1",
            "game" => "Street Fighter 6"
          }
        ]
      }
    )

    @service = ScoreboardService.new(@firebase)
  end

  def teardown
    if @previous_scoreboard_id.nil?
      ENV.delete("WHIFF_CITY_SCOREBOARD_ID")
    else
      ENV["WHIFF_CITY_SCOREBOARD_ID"] =
        @previous_scoreboard_id
    end
  end

  def test_retrieves_scoreboard
    state = @service.state

    assert_equal "test-scoreboard",
                 state[:scoreboard_id]

    assert_equal "MenaRD",
                 state[:players][0]["playerName"]

    assert_equal "Punk",
                 state[:players][1]["playerName"]

    assert_equal "GF",
                 state[:game][:round_abbreviation]
  end

  def test_increments_player_one
    state = @service.increment_score("p1")

    assert_equal 1, state[:players][0]["score"]
    assert_equal 0, state[:players][1]["score"]
  end

  def test_increments_player_two
    state = @service.increment_score("p2")

    assert_equal 0, state[:players][0]["score"]
    assert_equal 1, state[:players][1]["score"]
  end

  def test_decrements_score
    @service.increment_score("p1")

    state = @service.decrement_score("p1")

    assert_equal 0, state[:players][0]["score"]
  end

  def test_score_cannot_go_below_zero
    state = @service.decrement_score("p1")

    assert_equal 0, state[:players][0]["score"]
  end

  def test_clears_both_scores
    @service.increment_score("p1")
    @service.increment_score("p2")

    state = @service.clear_scores

    assert_equal 0, state[:players][0]["score"]
    assert_equal 0, state[:players][1]["score"]
  end

  def test_toggles_losers_status
    state = @service.toggle_losers("p1")

    assert_equal true,
                 state[:players][0]["isLosersBracket"]

    state = @service.toggle_losers("p1")

    assert_equal false,
                 state[:players][0]["isLosersBracket"]
  end

  def test_swaps_entire_player_records
    @service.increment_score("p1")

    state = @service.swap_sides

    p1 = state[:players][0]
    p2 = state[:players][1]

    assert_equal "Punk", p1["playerName"]
    assert_equal "FlyQuest", p1["teamName"]
    assert_equal "200", p1["startId"]
    assert_equal 2, p1["seed"]
    assert_equal true, p1["isLosersBracket"]
    assert_equal 1, p1["id"]
    assert_equal 0, p1["score"]

    assert_equal "MenaRD", p2["playerName"]
    assert_equal "Bandits", p2["teamName"]
    assert_equal "100", p2["startId"]
    assert_equal 1, p2["seed"]
    assert_equal false, p2["isLosersBracket"]
    assert_equal 2, p2["id"]
    assert_equal 1, p2["score"]
  end

  def test_mutation_returns_complete_scoreboard
    state = @service.increment_score("p1")

    assert_equal "test-scoreboard",
                 state[:scoreboard_id]

    assert_equal "sf6", state[:game][:id]

    assert_equal "GF",
                 state[:game][:round_abbreviation]

    assert_equal 2, state[:players].length

    assert_equal [],
                 state[:commentators]
  end

  def test_mutation_preserves_unrelated_properties
    @service.increment_score("p1")

    stored = @firebase.data[SCOREBOARD_PATH]

    assert_equal "preserve-me",
                 stored["customProperty"]

    assert_equal "Grand Finals",
                 stored["gameInfo"]["round"]
  end

  def test_mutation_uses_full_scoreboard_transaction
    @service.increment_score("p1")

    assert_equal [SCOREBOARD_PATH],
                 @firebase.transactions
  end

  def test_concurrent_increments
    workers = 10.times.map do
      Thread.new do
        @service.increment_score("p1")
      end
    end

    workers.each(&:value)

    state = @service.state

    assert_equal 10,
                 state[:players][0]["score"]
  end

  def test_invalid_player_side
    error = assert_raises(ApiError) do
      @service.increment_score("p3")
    end

    assert_equal 400, error.status

    assert_equal "invalid_player_side",
                 error.code
  end

  def test_queue_retrieval
    queue = @service.queue

    assert_equal "test-stream",
                 queue[:stream_name]

    assert_equal 1, queue[:count]

    assert_equal "match-1",
                 queue[:current]["id"]
  end
end
require "minitest/autorun"

require_relative "../services/scoreboard_service"
require_relative "../services/startgg/queue_manager"

class QueueManagerFakeFirebase
  attr_reader :data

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

class QueueManagerFakeStartGG
  attr_accessor :sets, :phase_sets, :completed_sets

  def initialize
    @sets = []
    @phase_sets = []
    @completed_sets = {}
  end

  def tournament_id(_url)
    "tournament-1"
  end

  def stream_queue(_tournament_id, _stream_name)
    copy(@sets)
  end

  def phase_group_sets(_phase_group_id)
    copy(@phase_sets)
  end

  def get_set(id)
    set = @completed_sets[id] ||
      @sets.find do |entry|
        entry["id"] == id
      end

    unless set
      raise ApiError.new(
        "Set not found",
        status: 404,
        code: "startgg_set_not_found"
      )
    end

    copy(set)
  end

  private

  def copy(value)
    Marshal.load(
      Marshal.dump(value)
    )
  end
end

class QueueManagerTest < Minitest::Test
  SCOREBOARD_PATH =
    "/scoreboards/queue-test"

  QUEUE_PATH =
    "/streamQueue/test-stream"

  def setup
    @previous_env = {
      "WHIFF_CITY_SCOREBOARD_ID" =>
        ENV["WHIFF_CITY_SCOREBOARD_ID"],

      "STARTGG_QUEUE_ENABLED" =>
        ENV["STARTGG_QUEUE_ENABLED"]
    }

    ENV["WHIFF_CITY_SCOREBOARD_ID"] =
      "queue-test"

    ENV["STARTGG_QUEUE_ENABLED"] =
      "true"

    @firebase = QueueManagerFakeFirebase.new(
      {
        SCOREBOARD_PATH => {
          "scoreboardName" => "Queue Test",

          "tournamentOwnership" => {
            "owner" => "ruby",
            "generation" => "test-generation",
            "updatedAt" => "2026-01-01T00:00:00Z"
          },
          "streamUrl" => "test-stream",

          "startGGUri" =>
            "https://www.start.gg/tournament/test",

          "players" => [
            empty_player(1),
            empty_player(2)
          ],

          "gameInfo" => {
            "title" => "sf6",
            "round" => "Pools"
          },

          "commentators" => [
            {
              "commentatorName" => "Caster"
            }
          ]
        },

        QUEUE_PATH => []
      }
    )

    @scoreboard = ScoreboardService.new(
      @firebase
    )

    @startgg = QueueManagerFakeStartGG.new

    @manager = build_manager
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

  def build_manager
    StartGG::QueueManager.new(
      firebase: @firebase,
      scoreboard: @scoreboard,
      client: @startgg,
      poll_interval: 30
    )
  end

  def empty_player(id)
    {
      "id" => id,
      "playerName" => "",
      "teamName" => "",
      "score" => 0,
      "startId" => "",
      "isLosersBracket" => false
    }
  end

  def make_entrant(id, name)
    return nil if id.nil?

    {
      "id" => id,
      "name" => name
    }
  end

  def make_set(
    id,
    game_name: "Street Fighter 6",
    game_id: "1",
    round: "Winners Finals",
    state: 1,
    entrant_ids: ["100", "200"],
    dependency: nil
  )
    {
      "id" => id,
      "state" => state,
      "fullRoundText" => round,

      "phaseGroup" => {
        "id" => "phase-1"
      },

      "event" => {
        "videogame" => {
          "id" => game_id,
          "name" => game_name
        }
      },

      "slots" => [
        {
          "entrant" => make_entrant(
            entrant_ids[0],
            "Team A | Player A"
          )
        },
        {
          "entrant" => make_entrant(
            entrant_ids[1],
            "Team B | Player B"
          ),

          "prereqType" =>
            dependency ? "set" : nil,

          "prereqId" => dependency
        }
      ]
    }
  end

  def queue_ids
    @firebase.get(QUEUE_PATH)
      .map { |entry| entry["id"] }
  end

  def test_initial_match_loading
    @startgg.sets = [
      make_set("a")
    ]

    result = @manager.refresh

    assert_equal "a",
                 result[:match][:id]

    assert result[:match][:ready]

    assert_equal "Player A",
                 result[:players][0]["playerName"]

    assert_equal "Player B",
                 result[:players][1]["playerName"]

    assert_equal "WF",
                 result[:game][:round_abbreviation]

    assert_equal ["a"],
                 queue_ids
  end

  def test_poll_preserves_scores_and_sides
    @startgg.sets = [
      make_set("a")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")
    @scoreboard.increment_score("p1")
    @scoreboard.swap_sides

    result = @manager.refresh

    assert_equal "Player B",
                 result[:players][0]["playerName"]

    assert_equal 2,
                 result[:players][1]["score"]

    assert_equal "a",
                 result[:match][:id]
  end

  def test_restart_preserves_scores
    @startgg.sets = [
      make_set("a")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")

    restarted = build_manager

    result = restarted.refresh

    assert_equal 1,
                 result[:players][0]["score"]

    assert_equal "a",
                 result[:match][:id]
  end

  def test_new_matches_do_not_displace_active_set
    @startgg.sets = [
      make_set("a"),

      make_set(
        "b",
        game_name: "Tekken 8",
        game_id: "2"
      )
    ]

    @manager.refresh

    @startgg.sets = [
      make_set("c"),
      *@startgg.sets
    ]

    result = @manager.refresh

    assert_equal "a",
                 result[:match][:id]

    assert_equal(
      ["a", "c", "b"],
      queue_ids
    )
  end

  def test_rotation_loads_next_match
    @startgg.sets = [
      make_set("a"),

      make_set(
        "b",
        game_name: "Tekken 8",
        game_id: "2"
      )
    ]

    @manager.refresh

    result = @manager.rotate

    assert_equal "b",
                 result[:match][:id]

    assert_equal "tekken8",
                 result[:game][:id]

    assert_equal(
      ["b", "a"],
      queue_ids
    )
  end

  def test_rotation_rejects_nonzero_scores
    @startgg.sets = [
      make_set("a"),
      make_set("b")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")

    error = assert_raises(ApiError) do
      @manager.rotate
    end

    assert_equal "rotation_has_scores",
                 error.code

    assert_equal(
      ["a", "b"],
      queue_ids
    )

    assert_equal 1,
                 @scoreboard.state[:players][0]["score"]
  end

  def test_rotation_moves_dependent_tbd_set
    @startgg.sets = [
      make_set("a"),

      make_set(
        "b",
        dependency: "a",
        entrant_ids: ["100", nil]
      ),

      make_set("c")
    ]

    @manager.refresh

    result = @manager.rotate

    assert_equal "c",
                 result[:match][:id]

    assert_equal(
      ["c", "a", "b"],
      queue_ids
    )
  end

  def test_waiting_for_entrants
    @startgg.sets = [
      make_set(
        "a",
        entrant_ids: ["100", nil]
      )
    ]

    result = @manager.refresh

    assert_equal "waiting_entrants",
                 result[:match][:status]

    refute result[:match][:ready]

    error = assert_raises(ApiError) do
      @scoreboard.increment_score("p1")
    end

    assert_equal "no_active_match",
                 error.code

    @startgg.sets = [
      make_set("a")
    ]

    result = @manager.refresh

    assert result[:match][:ready]

    assert_equal "a",
                 result[:match][:id]
  end

  def test_recovers_from_empty_queue
    result = @manager.refresh

    assert_equal "empty",
                 result[:match][:status]

    refute result[:match][:ready]

    @startgg.sets = [
      make_set("a")
    ]

    result = @manager.refresh

    assert result[:match][:ready]

    assert_equal "a",
                 result[:match][:id]
  end

  def test_preserves_commentators
    @startgg.sets = [
      make_set("a"),
      make_set("b")
    ]

    @manager.refresh

    result = @manager.rotate

    assert_equal "Caster",
                 result[:commentators][0]["commentatorName"]
  end

  def test_externally_completed_normal_set
    @startgg.sets = [
      make_set("a"),
      make_set("b")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")

    @startgg.completed_sets["a"] =
      make_set("a", state: 3)

    @startgg.sets = [
      make_set("b")
    ]

    result = @manager.refresh

    assert_equal "b",
                 result[:match][:id]

    assert_equal 0,
                 result[:players][0]["score"]
  end

  def test_forced_reset_survives_polling
    reset = make_set(
      "reset",
      round: "Grand Finals Reset",
      entrant_ids: [nil, nil]
    )

    @startgg.phase_sets = [reset]

    source = @firebase.get(
      SCOREBOARD_PATH
    )

    source["grandFinalResetContext"] = {
      "tournamentId" => "tournament-1",
      "phaseGroupId" => "phase-1",
      "submittedSetId" => "gf",

      "players" => [
        empty_player(1).merge(
          "playerName" => "Player A",
          "startId" => "100"
        ),

        empty_player(2).merge(
          "playerName" => "Player B",
          "startId" => "200"
        )
      ]
    }

    @firebase.put(
      SCOREBOARD_PATH,
      source
    )

    result = @manager.refresh

    assert_equal "reset",
                 result[:match][:id]

    assert_equal "GFR",
                 result[:game][:round_abbreviation]

    @scoreboard.increment_score("p2")

    result = @manager.refresh

    assert_equal "reset",
                 result[:match][:id]

    assert_equal 1,
                 result[:players][1]["score"]

    assert result[:players][0]["isLosersBracket"]
    assert result[:players][1]["isLosersBracket"]
  end

  def test_missing_active_set_blocks_scoring
    @startgg.sets = [
      make_set("a"),
      make_set("b")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")

    @startgg.completed_sets["a"] =
      make_set("a", state: 1)

    @startgg.sets = [
      make_set("b")
    ]

    error = assert_raises(ApiError) do
      @manager.refresh
    end

    assert_equal "active_set_missing",
                 error.code

    result = @scoreboard.state

    assert_equal "blocked",
                 result[:match][:status]

    assert_equal "a",
                 result[:match][:id]

    assert_equal 1,
                 result[:players][0]["score"]

    refute result[:match][:ready]

    scoring_error = assert_raises(ApiError) do
      @scoreboard.increment_score("p1")
    end

    assert_equal "no_active_match",
                 scoring_error.code
  end

  def test_active_set_recovers_after_blocking
    @startgg.sets = [
      make_set("a")
    ]

    @manager.refresh

    @scoreboard.increment_score("p1")

    @startgg.sets = [
      make_set(
        "a",
        entrant_ids: ["100", nil]
      )
    ]

    error = assert_raises(ApiError) do
      @manager.refresh
    end

    assert_equal "active_set_unresolved",
                 error.code

    refute @scoreboard.state[:match][:ready]

    @startgg.sets = [
      make_set("a")
    ]

    result = @manager.refresh

    assert result[:match][:ready]

    assert_equal "a",
                 result[:match][:id]

    assert_equal 1,
                 result[:players][0]["score"]
  end
end
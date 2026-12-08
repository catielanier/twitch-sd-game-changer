require "minitest/autorun"

require_relative "../services/startgg/queue_engine"
require_relative "../services/startgg/game_catalog"

class QueueEngineTest < Minitest::Test
  def setup
    @engine = StartGG::QueueEngine.new
  end

  def make_set(
    id,
    game_id: "1",
    game_name: "Street Fighter 6",
    round: "Winners Finals",
    state: 1,
    dependency: nil,
    entrant_ids: ["100", "200"],
    phase_group_id: "500"
  )
    {
      "id" => id.to_s,
      "state" => state,
      "fullRoundText" => round,

      "phaseGroup" => {
        "id" => phase_group_id
      },

      "event" => {
        "videogame" => {
          "id" => game_id,
          "name" => game_name,
          "displayName" => game_name
        }
      },

      "slots" => [
        {
          "entrant" => make_entrant(
            entrant_ids[0],
            "Team A | Player One"
          )
        },
        {
          "prereqType" =>
            dependency ? "set" : nil,

          "prereqId" => dependency,

          "entrant" => make_entrant(
            entrant_ids[1],
            "Team B | Player Two"
          )
        }
      ]
    }
  end

  def make_entrant(id, name)
    return nil if id.nil?

    {
      "id" => id,
      "name" => name,
      "initialSeedNum" => 1,

      "participants" => [
        {
          "user" => {
            "genderPronoun" => "She/Her",

            "authorizations" => [
              {
                "type" => "TWITTER",
                "externalUsername" => "player"
              }
            ]
          }
        }
      ]
    }
  end

  def wrap(*sets)
    sets.map do |data|
      StartGG::Match.new(data)
    end
  end

  def ids(matches)
    matches.map(&:id)
  end

  def test_preserves_existing_queue_order
    matches = @engine.merge(
      incoming_sets: [
        make_set("a"),
        make_set("b"),
        make_set("c")
      ],

      previous_order: [
        "c",
        "a",
        "b"
      ]
    )

    assert_equal(
      ["c", "a", "b"],
      ids(matches)
    )
  end

  def test_inserts_new_match_after_active_game
    matches = @engine.merge(
      incoming_sets: [
        make_set("a"),
        make_set("b"),

        make_set(
          "c",
          game_id: "2",
          game_name: "Tekken 8"
        ),

        make_set("d")
      ],

      previous_order: [
        "a",
        "b",
        "c"
      ],

      active_game_id: "1"
    )

    assert_equal(
      ["a", "b", "d", "c"],
      ids(matches)
    )
  end

  def test_new_game_is_appended
    matches = @engine.merge(
      incoming_sets: [
        make_set("a"),

        make_set(
          "b",
          game_id: "2"
        )
      ],

      previous_order: ["a"],
      active_game_id: "1"
    )

    assert_equal(
      ["a", "b"],
      ids(matches)
    )
  end

  def test_completed_sets_are_removed
    matches = @engine.merge(
      incoming_sets: [
        make_set("a", state: 3),
        make_set("b")
      ],

      previous_order: [
        "a",
        "b"
      ]
    )

    assert_equal ["b"], ids(matches)
  end

  def test_submitted_sets_are_removed
    @engine.mark_submitted("a")

    matches = @engine.merge(
      incoming_sets: [
        make_set("a"),
        make_set("b")
      ],

      previous_order: [
        "a",
        "b"
      ]
    )

    assert_equal ["b"], ids(matches)
  end

  def test_normal_rotation
    matches = wrap(
      make_set("a"),
      make_set("b"),
      make_set("c")
    )

    result = @engine.rotate(matches)

    assert_equal(
      ["b", "c", "a"],
      ids(result)
    )
  end

  def test_rotation_moves_dependent_match
    matches = wrap(
      make_set("a"),

      make_set(
        "b",
        dependency: "a",
        entrant_ids: ["100", nil]
      ),

      make_set("c"),
      make_set("d")
    )

    result = @engine.rotate(matches)

    assert_equal(
      ["c", "d", "a", "b"],
      ids(result)
    )
  end

  def test_rotation_rejects_no_independent_match
    matches = wrap(
      make_set("a"),

      make_set(
        "b",
        dependency: "a",
        entrant_ids: ["100", nil]
      )
    )

    error = assert_raises(ApiError) do
      @engine.rotate(matches)
    end

    assert_equal(
      "queue_rotation_dependency",
      error.code
    )
  end

  def test_rotation_rejects_single_match
    matches = wrap(
      make_set("a")
    )

    error = assert_raises(ApiError) do
      @engine.rotate(matches)
    end

    assert_equal(
      "queue_rotation_unavailable",
      error.code
    )
  end

  def test_rotation_rejects_grand_final_reset
    matches = wrap(
      make_set("a"),
      make_set("b")
    )

    error = assert_raises(ApiError) do
      @engine.rotate(
        matches,
        reset_pending: true
      )
    end

    assert_equal(
      "grand_final_reset_pending",
      error.code
    )
  end

  def test_waits_for_tbd
    matches = wrap(
      make_set(
        "a",
        entrant_ids: ["100", nil]
      ),

      make_set("b")
    )

    assert_nil(
      @engine.next_match(matches)
    )

    assert(
      @engine.waiting_for_entrants?(matches)
    )
  end

  def test_empty_queue_can_recover
    assert_nil(
      @engine.next_match([])
    )

    matches = @engine.merge(
      incoming_sets: [
        make_set("new-set")
      ],

      previous_order: []
    )

    assert_equal(
      "new-set",
      @engine.next_match(matches).id
    )
  end

  def test_grand_final_player_flags
    match = StartGG::Match.new(
      make_set(
        "gf",
        round: "Grand Finals"
      )
    )

    players = match.players

    refute players[0]["isLosersBracket"]
    assert players[1]["isLosersBracket"]
  end

  def test_grand_final_reset_player_flags
    match = StartGG::Match.new(
      make_set(
        "gfr",
        round: "Grand Finals Reset"
      )
    )

    players = match.players

    assert players[0]["isLosersBracket"]
    assert players[1]["isLosersBracket"]
  end

  def test_player_metadata
    match = StartGG::Match.new(
      make_set("a")
    )

    player = match.player(0)

    assert_equal "Player One",
                 player["playerName"]

    assert_equal "Team A",
                 player["teamName"]

    assert_equal "100",
                 player["startId"]

    assert_equal "She/Her",
                 player["pronouns"]

    assert_equal "player",
                 player["xHandle"]

    assert_equal 0,
                 player["score"]
  end

  def test_game_resolution
    match = StartGG::Match.new(
      make_set("a")
    )

    assert_equal "sf6",
                 match.scoreboard_game
  end

  def test_unknown_game_falls_back_to_third_strike
    match = StartGG::Match.new(
      make_set(
        "a",
        game_name: "Unknown Fighting Game"
      )
    )

    assert_equal "sf33s",
                 match.scoreboard_game
  end

  def test_round_mapping
    match = StartGG::Match.new(
      make_set(
        "a",
        round: "Losers Quarterfinals"
      )
    )

    assert_equal "Losers Qtrs",
                 match.display_round
  end

  def test_unknown_round_is_pools
    match = StartGG::Match.new(
      make_set(
        "a",
        round: "Winners Round 2"
      )
    )

    assert_equal "Pools",
                 match.display_round
  end

  def test_finds_grand_final_reset
    context = {
      "submittedSetId" => "gf",
      "phaseGroupId" => "500",

      "players" => [
        {
          "startId" => "100"
        },
        {
          "startId" => "200"
        }
      ]
    }

    reset = @engine.find_reset(
      [
        make_set(
          "wrong-reset",
          round: "Grand Finals Reset",
          phase_group_id: "999"
        ),

        make_set(
          "correct-reset",
          round: "Grand Finals Reset",
          entrant_ids: [nil, nil]
        )
      ],

      context
    )

    assert_equal "correct-reset",
                 reset.id
  end

  def test_forced_reset_is_prioritized
    reset = make_set(
      "gfr",
      round: "Grand Finals Reset",
      entrant_ids: [nil, nil]
    )

    matches = @engine.merge(
      incoming_sets: [
        make_set("a"),
        make_set("b")
      ],

      previous_order: [
        "a",
        "b"
      ],

      forced_reset: reset
    )

    assert_equal(
      ["gfr", "a", "b"],
      ids(matches)
    )

    assert_equal(
      "gfr",

      @engine.next_match(
        matches,
        reset_pending: true,
        forced_reset_id: "gfr"
      ).id
    )
  end

  def test_affected_sets_replace_stale_data
    matches = wrap(
      make_set("a"),

      make_set(
        "b",
        entrant_ids: ["100", nil]
      )
    )

    result = @engine.apply_affected_sets(
      matches,

      [
        make_set(
          "a",
          state: 3
        ),

        make_set(
          "b",
          entrant_ids: ["100", "200"]
        )
      ]
    )

    assert_equal ["b"],
                 ids(result)

    assert result.first.fully_populated?
    assert @engine.submitted?("a")
  end

  def test_queue_entry_preserves_tbd
    match = StartGG::Match.new(
      make_set(
        "a",
        entrant_ids: ["100", nil]
      )
    )

    entry = match.queue_entry

    assert(
      entry["players"][0]["isResolved"]
    )

    refute(
      entry["players"][1]["isResolved"]
    )

    assert_equal "",
                 entry["players"][1]["name"]
  end

  def test_reset_waits_for_matching_reset_set
    matches = wrap(
      make_set("unrelated-match")
    )

    assert_nil(
      @engine.next_match(
        matches,
        reset_pending: true
      )
    )
  end
end
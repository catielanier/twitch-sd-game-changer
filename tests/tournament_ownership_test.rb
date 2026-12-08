require "minitest/autorun"

require_relative "../services/tournament_ownership"
require_relative "../services/match_context"

class OwnershipFakeFirebase
  attr_reader :data

  def initialize(data)
    @data = data
    @mutex = Mutex.new
  end

  def transaction(_path)
    @mutex.synchronize do
      updated = yield(
        Marshal.load(Marshal.dump(@data))
      )

      @data = Marshal.load(
        Marshal.dump(updated)
      )
    end
  end
end

class TournamentOwnershipTest < Minitest::Test
  def setup
    @firebase = OwnershipFakeFirebase.new(
      {
        "tournamentOwnership" => {
          "owner" => "ruby",
          "generation" => "generation-1"
        }
      }
    )

    @ownership = TournamentOwnership.new(
      firebase: @firebase,
      path: "/scoreboards/test"
    )
  end

  def test_ruby_can_acquire_operation
    @ownership.acquire!("operation-1")

    operation =
      @firebase.data["tournamentOperation"]

    assert_equal "ruby", operation["owner"]
    assert_equal "operation-1", operation["id"]
    assert_equal "generation-1", operation["generation"]
  end

  def test_browser_ownership_blocks_ruby
    @firebase.data["tournamentOwnership"]["owner"] =
      "browser"

    error = assert_raises(ApiError) do
      @ownership.acquire!("operation-1")
    end

    assert_equal "tournament_not_owned", error.code

    refute @firebase.data["tournamentOperation"]
  end

  def test_manual_ownership_blocks_ruby
    @firebase.data["tournamentOwnership"]["owner"] =
      "manual"

    error = assert_raises(ApiError) do
      @ownership.acquire!("operation-1")
    end

    assert_equal "tournament_not_owned", error.code
  end

  def test_cannot_acquire_second_operation
    @ownership.acquire!("operation-1")

    error = assert_raises(ApiError) do
      @ownership.acquire!("operation-2")
    end

    assert_equal "tournament_operation_busy",
                 error.code

    assert_equal(
      "operation-1",
      @firebase.data["tournamentOperation"]["id"]
    )
  end

  def test_release_requires_exact_operation_id
    @ownership.acquire!("operation-1")

    error = assert_raises(ApiError) do
      @ownership.release!("operation-2")
    end

    assert_equal "tournament_operation_changed",
                 error.code

    assert @firebase.data["tournamentOperation"]
  end

  def test_release_preserves_unrelated_data
    @firebase.data["scoreboardName"] = "Whiff City"

    @ownership.acquire!("operation-1")
    @ownership.release!("operation-1")

    refute @firebase.data["tournamentOperation"]

    assert_equal(
      "Whiff City",
      @firebase.data["scoreboardName"]
    )
  end

  def test_operation_is_released_after_failure
    assert_raises(RuntimeError) do
      @ownership.with_operation do
        raise "Unexpected failure"
      end
    end

    refute @firebase.data["tournamentOperation"]
  end

  def test_operation_returns_block_result
    result = @ownership.with_operation do
      assert @firebase.data["tournamentOperation"]

      :success
    end

    assert_equal :success, result

    refute @firebase.data["tournamentOperation"]
  end

  def test_legacy_managed_scoreboard_defaults_to_ruby
    scoreboard = {
      "queueManager" => {
        "status" => "playing"
      }
    }

    assert_equal(
      "ruby",
      TournamentOwnership.owner(scoreboard)
    )
  end

  def test_legacy_unmanaged_scoreboard_defaults_to_browser
    assert_equal(
      "browser",
      TournamentOwnership.owner({})
    )
  end

  def test_explicit_browser_owner_blocks_deck_scoring
    @firebase.data["tournamentOwnership"]["owner"] =
      "browser"

    refute TournamentOwnership.deck_scoring_allowed?(
      @firebase.data
    )
  end

  def test_manual_owner_allows_deck_scoring
    @firebase.data["tournamentOwnership"]["owner"] =
      "manual"

    assert TournamentOwnership.deck_scoring_allowed?(
      @firebase.data
    )
  end

  def test_pending_submission_blocks_deck_scoring
    @firebase.data["pendingSubmission"] = {
      "id" => "submission-1"
    }

    refute TournamentOwnership.deck_scoring_allowed?(
      @firebase.data
    )
  end

  def test_browser_operation_blocks_deck_scoring
    scoreboard = {
      "tournamentOperation" => {
        "owner" => "browser",
        "id" => "operation-1"
      }
    }

    refute TournamentOwnership.deck_scoring_allowed?(
      scoreboard
    )
  end
end
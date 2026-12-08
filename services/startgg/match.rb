require_relative "game_catalog"
require_relative "../../errors/api_error"

module StartGG
  class Match
    COMPLETED_STATE = 3

    attr_reader :data

    def initialize(data)
      @data = data
    end

    def id
      @data["id"].to_s
    end

    def game_id
      videogame["id"].to_s
    end

    def game_name
      videogame["name"] || "Unknown Game"
    end

    def scoreboard_game
      GameCatalog.resolve(videogame)
    end

    def phase_group_id
      @data.dig(
        "phaseGroup",
        "id"
      ).to_s
    end

    def completed?
      @data["state"].to_i == COMPLETED_STATE
    end

    def grand_final?
      [
        "grandfinal",
        "grandfinals"
      ].include?(normalized_round)
    end

    def grand_final_reset?
      [
        "grandfinalreset",
        "grandfinalsreset"
      ].include?(normalized_round)
    end

    def display_round
      case normalized_round
      when "winnerssemifinal",
           "winnerssemifinals",
           "winnerssemis"

        "Winners Semis"

      when "winnersfinal",
           "winnersfinals"

        "Winners Finals"

      when "losersquarterfinal",
           "losersquarterfinals",
           "losersquarters",
           "losersqtrs"

        "Losers Qtrs"

      when "loserssemifinal",
           "loserssemifinals",
           "loserssemis"

        "Losers Semis"

      when "losersfinal",
           "losersfinals"

        "Losers Finals"

      when "grandfinal",
           "grandfinals",
           "grandfinalreset",
           "grandfinalsreset"

        "Grand Finals"

      else
        "Pools"
      end
    end

    def slots
      value = @data["slots"]

      value.is_a?(Array) ? value : []
    end

    def entrant(index)
      slots[index]&.dig("entrant")
    end

    def fully_populated?
      slots.length >= 2 &&
        [0, 1].all? do |index|
          !entrant(index)&.dig("id").nil?
        end
    end

    def entrant_ids
      slots.filter_map do |slot|
        id = slot&.dig(
          "entrant",
          "id"
        )

        id&.to_s
      end
    end

    def depends_on?(prerequisite_set_id)
      unresolved_slots = slots.select do |slot|
        slot && slot["entrant"].nil?
      end

      return false unless unresolved_slots.length == 1

      unresolved = unresolved_slots.first

      unresolved["prereqType"]
        .to_s
        .downcase == "set" &&
        unresolved["prereqId"].to_s ==
          prerequisite_set_id.to_s
    end

    def player(index)
      entrant_data = entrant(index)

      unless entrant_data &&
             !entrant_data["id"].nil?

        raise ApiError.new(
          "Match contains an unresolved entrant",
          status: 409,
          code: "match_has_tbd"
        )
      end

      participant = Array(
        entrant_data["participants"]
      ).first || {}

      user = participant["user"] || {}

      twitter = Array(
        user["authorizations"]
      ).compact.find do |authorization|
        authorization["type"] == "TWITTER"
      end

      entrant_name = entrant_data["name"].to_s

      result = {
        "id" => index + 1,

        "playerName" => entrant_name.sub(
          /^.*\s\|\s/,
          ""
        ),

        "teamName" => player_team_name(
          entrant_name
        ),

        "score" => 0,

        "isLosersBracket" =>
          grand_final_reset? ||
          (grand_final? && index == 1),

        "startId" => entrant_data["id"].to_s,

        "xHandle" =>
          twitter&.dig("externalUsername") || "",

        "pronouns" =>
          user["genderPronoun"] || "",

        "teammates" => []
      }

      seed = entrant_data["initialSeedNum"]

      result["seed"] = seed unless seed.nil?

      result
    end

    def players
      [
        player(0),
        player(1)
      ]
    end

    def game_info
      {
        "title" => scoreboard_game,
        "round" => display_round
      }
    end

    def queue_entry(player_override: nil)
      queue_players = if player_override
        player_override.map do |player|
          {
            "name" => player["playerName"],
            "teamName" => player["teamName"],
            "isResolved" => true
          }
        end
      else
        [
          queued_player(0),
          queued_player(1)
        ]
      end

      {
        "id" => id,
        "game" => game_name,
        "players" => queue_players
      }
    end

    private

    def videogame
      @data.dig(
        "event",
        "videogame"
      ) || {}
    end

    def normalized_round
      @data["fullRoundText"]
        .to_s
        .downcase
        .gsub(/[^a-z0-9]/, "")
    end

    def player_team_name(name)
      return "" unless name.include?(" | ")

      name.sub(/\|.*/, "").strip
    end

    def queued_player(index)
      entrant_data = entrant(index)

      unless entrant_data
        return {
          "name" => "",
          "teamName" => "",
          "isResolved" => false
        }
      end

      name = entrant_data["name"].to_s

      team = if name.include?("|")
        name
          .sub(/\s*\|\s*[^|]+$/, "")
          .gsub(/\s*\|\s*/, "")
          .strip
      else
        ""
      end

      {
        "name" => name.sub(/^.*\s\|\s/, ""),
        "teamName" => team,
        "isResolved" => true
      }
    end
  end
end
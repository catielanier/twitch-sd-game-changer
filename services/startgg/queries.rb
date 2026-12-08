module StartGG
  module Queries
    SET_FIELDS = <<~GRAPHQL.freeze
      fragment StreamSetFields on Set {
        id
        fullRoundText
        round
        state
        winnerId
        displayScore

        games {
          id
          winnerId
        }

        phaseGroup {
          id
        }

        slots {
          id
          slotIndex
          prereqId
          prereqType
          prereqPlacement

          entrant {
            id

            team {
              id
              name
            }

            name
            initialSeedNum

            participants {
              prefix

              user {
                authorizations {
                  externalUsername
                  type
                }

                genderPronoun
              }
            }
          }
        }

        event {
          id

          videogame {
            name
            displayName
            id
          }
        }
      }
    GRAPHQL

    TOURNAMENT = <<~GRAPHQL.freeze
      query Tournament($slug: String) {
        tournament(slug: $slug) {
          id
        }
      }
    GRAPHQL

    STREAM_QUEUE = <<~GRAPHQL.freeze
      query TournamentQueue($tournamentId: ID!) {
        streamQueue(tournamentId: $tournamentId) {
          id

          stream {
            streamName
          }

          sets {
            ...StreamSetFields
          }
        }
      }

      #{SET_FIELDS}
    GRAPHQL

    PHASE_GROUP_SETS = <<~GRAPHQL.freeze
      query PhaseGroupSets(
        $phaseGroupId: ID!,
        $page: Int!,
        $perPage: Int!
      ) {
        phaseGroup(id: $phaseGroupId) {
          id

          sets(
            page: $page
            perPage: $perPage
            sortType: STANDARD
          ) {
            pageInfo {
              totalPages
            }

            nodes {
              ...StreamSetFields
            }
          }
        }
      }

      #{SET_FIELDS}
    GRAPHQL

    SET = <<~GRAPHQL.freeze
      query TournamentSet($setId: ID!) {
        set(id: $setId) {
          ...StreamSetFields
        }
      }

      #{SET_FIELDS}
    GRAPHQL

    REPORT_SET = <<~GRAPHQL.freeze
      mutation ReportSetMutation(
        $setId: ID!,
        $winnerId: ID,
        $gameData: [BracketSetGameDataInput]
      ) {
        reportBracketSet(
          setId: $setId,
          winnerId: $winnerId,
          gameData: $gameData
        ) {
          ...StreamSetFields
        }
      }

      #{SET_FIELDS}
    GRAPHQL
  end
end
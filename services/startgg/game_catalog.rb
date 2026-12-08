module StartGG
  module GameCatalog
    FALLBACK = "sf33s"

    GAMES = {
      "Blazblue Central Fiction" => "bbcf",
      "Fatal Fury: City of the Wolves" => "cotw",
      "Granblue Fantasy Versus" => "gbvs",
      "Guilty Gear Strive" => "ggst",
      "Street Fighter 6" => "sf6",
      "Street Fighter III: 3rd Strike" => "sf33s",
      "Super Street Fighter II Turbo" => "st",
      "Tekken 8" => "tekken8",
      "Under Night In-Birth II [Sys:Celes]" => "uni2",
      "Virtua Fighter 5 R.E.V.O." => "vf5",
      "Killer Instinct" => "ki",
      "Nidhogg" => "nidhogg",
      "ARMS" => "arms",
      "Lethal League Blaze" => "llb",
      "Dragonball FighterZ" => "dbfz",
      "2XKO" => "xxko",
      "Avatar" => "avatar",
      "Marvel Tokon" => "tokon",
      "Samurai Shodown" => "samsho"
    }.freeze

    ALIASES = {
      "streetfighter6" => "sf6",
      "streetfighteriii3rdstrike" => "sf33s",
      "streetfighteriiithirdstrikefightforthefuture" => "sf33s",
      "superstreetfighter2turbo" => "st",
      "avatarlegends" => "avatar",
      "avatarlegendsthefightinggame" => "avatar",
      "marveltokonfightingsouls" => "tokon",
      "undernightinbirthii" => "uni2"
    }.freeze

    module_function

    def normalize(value)
      value
        .to_s
        .unicode_normalize(:nfkd)
        .downcase
        .gsub(/[^a-z0-9]/, "")
    end

    def resolve(videogame)
      videogame ||= {}

      names = [
        normalize(videogame["name"]),
        normalize(videogame["displayName"])
      ].reject(&:empty?)

      GAMES.each do |name, key|
        return key if names.include?(
          normalize(name)
        )
      end

      names.each do |name|
        key = ALIASES[name]

        return key if key && GAMES.value?(key)
      end

      FALLBACK
    end

    def name_for(key)
      GAMES.key(key)
    end
  end
end
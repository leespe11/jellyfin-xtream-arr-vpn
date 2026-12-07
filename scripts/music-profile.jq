# Builds Lidarr's music quality profile from its blank one (GET qualityprofile/schema).
# $tiers lists the allowed qualities best first, each tier an array of names that count as
# equal (one group). The best tier is the cutoff: once an album has one of those, Lidarr
# stops upgrading it; anything in a lower tier (YouTube's AAC-VBR, say) is replaced when a
# better release turns up. Every other quality is off.
# Arguments: $name, $tiers (array of arrays of quality names).
. as $schema
| [.items[] | if .quality then .quality else .items[].quality end] as $all
| ($tiers | flatten) as $listed
| ([.items[] | select(.quality == null) | .id] | max // 999) as $maxgroup
| def entry: {quality: ., items: [], allowed: false};
# Lidarr lists items worst first, so the tiers go in reverse, after every unused quality.
  [$tiers | to_entries | reverse[] | .key as $i | .value
   | map(. as $n | $all[] | select(.name == $n))
   | if length == 1 then .[0] | entry | .allowed = true
     else {id: ($maxgroup + 1 + $i), name: (map(.name) | join(" / ")), allowed: true,
           items: map(entry | .allowed = true)} end] as $allowed
| $schema
| .name = $name
| .upgradeAllowed = true
| .items = [$all[] | select(.name | IN($listed[]) | not) | entry] + $allowed
| .cutoff = ($allowed[-1] | .id // .quality.id)

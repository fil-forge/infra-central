# shellcheck shell=bash
# Readers for the appliances map in a platform root's terraform.tfvars, as
# `tofu fmt` leaves it. The map has one of two shapes:
#
#   - one address per region:  eu-central-3 = "23.83.66.244"
#   - machines per region:     eu-central-3 = { a = "23.83.66.244" }, written
#     across lines or on one
#
# The first shape stays until a stage moves to the second together with the
# provision image that understands it; see
# docs/decisions/2026-12-machines-per-node.md.

# read_appliances <tfvars> — print "<region> <address>" for each entry of a map
# with one address per region, or "<region> <machine> <address>" for each
# machine of a map with machines. A missing or empty map prints nothing.
read_appliances() {
  awk '
    /^appliances *= *\{ *\}/ { exit }
    /^appliances *= *\{/     { inside = 1; next }
    !inside                  { next }
    {
      sub(/#.*/, ""); gsub(/[ \t"]/, "")
      if ($0 == "") next
    }
    # The closing brace of a region block, or of the map itself.
    $0 == "}" {
      if (region != "") { region = ""; next }
      exit
    }
    # A region with its machines on one line: region={a=x,b=y}
    match($0, /^[^=]+=\{.*\}$/) {
      split($0, head, "=\\{")
      body = substr($0, length(head[1]) + 3, length($0) - length(head[1]) - 3)
      n = split(body, entries, ",")
      for (i = 1; i <= n; i++) {
        if (entries[i] == "") continue
        split(entries[i], pair, "=")
        print head[1], pair[1], pair[2]
      }
      next
    }
    # A region block opening: region={
    /=\{$/ { region = substr($0, 1, length($0) - 2); next }
    {
      split($0, pair, "=")
      if (region != "") print region, pair[1], pair[2]
      else print pair[1], pair[2]
    }
  ' "$1"
}

# appliances_shape <tfvars> — print "machines" for a map with machines,
# "addresses" for one with an address per region, and nothing for an empty map.
appliances_shape() {
  read_appliances "$1" | awk 'NR == 1 { print (NF == 3 ? "machines" : "addresses"); exit }'
}

# read_appliance_regions <tfvars> — print each region label once, sorted, for
# either shape.
read_appliance_regions() {
  read_appliances "$1" | awk '{ print $1 }' | sort -u
}

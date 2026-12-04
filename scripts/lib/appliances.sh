# shellcheck shell=bash
# Readers for the appliances map in a platform root's terraform.tfvars, as
# `tofu fmt` leaves it. Each region maps to its machines, written across lines
# or on one:
#
#   eu-central-3 = { a = "23.83.66.244" }

# read_appliances <tfvars> — print "<region> <machine> <address>" for each
# machine. A missing or empty map prints nothing, and a region mapped straight
# to an address fails.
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
    region == "" {
      print "appliances maps a region to something other than its machines: " $0 > "/dev/stderr"
      exit 1
    }
    {
      split($0, pair, "=")
      print region, pair[1], pair[2]
    }
  ' "$1"
}

# read_appliance_regions <tfvars> — print each region label once, sorted.
read_appliance_regions() {
  read_appliances "$1" | awk '{ print $1 }' | sort -u
}

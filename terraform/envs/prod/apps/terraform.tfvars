# Pinned per service, by digest. A digest names one artifact and cannot move
# underneath a running service, so a redeploy cannot silently change what runs.
#
# Seeded from the digests staging ran when prod was created. Later versions
# arrive by merging the "Promote staging's images to prod" pull request, which
# scripts/promote.sh keeps open.
#
# The blank lines between the pins are what keeps two services' bumps from
# conflicting. Each bump rewrites one line, and git conflicts on changes to
# adjacent lines.
image_digests = {
  sprue = "sha256:fb18c16cabea3eeb626724fce9df593f9a0d18bc1ce78dc4744a16b4240c6fb3"

  hilt = "sha256:de5ecd36cd12c368cf4873a19b4bb190e4f877319dda568ab233e2698a424de8"

  swarf = "sha256:e6fd78d769124f0d2340057c3be3812346917b665a4c52746a1db860a153ae9e"

  delegator = "sha256:1c52f05005050601cea87b07b7ff071c8ce9d8dcf439de6382a92d0a6aafd654"

  signing_service = "sha256:2766d9932c317442224a76e9cdc16eaf6b998f3d96d1f341142046910a4b01cc"

  plc = "sha256:5adecd74dc3b5ba523ac070bfcda9b05b3be44cc2f3c2df448f89f8401761e4a"
}

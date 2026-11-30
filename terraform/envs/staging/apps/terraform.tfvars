# Pinned per service, by digest. A digest names one artifact and cannot move
# underneath a running service, so staging runs the build that was merged
# rather than whatever a rolling tag points at when a task restarts.
#
# Every image a service publishes from its main branch arrives here through a
# bump pull request that bump-deployed-image.yml opens and the bot merges. Each
# digest carries linux/arm64, which the tasks run on. Bump one by hand with
# scripts/set-pin.sh.
#
# The blank lines between the pins are what keeps two services' bumps from
# conflicting. Each bump rewrites one line, and git conflicts on changes to
# adjacent lines, so six consecutive pins made every pair of open bump pull
# requests a conflict waiting for the second one to merge.
image_digests = {
  sprue = "sha256:e9cd607c5a5e6f40ab893c18d5d8decfe2fd8acb2eb1957348e315712f86153d"

  hilt = "sha256:db87af06bea3444ca8c282efd9852aca353fe137e120611eb7ed273e62dd03d5"

  swarf = "sha256:a6864d9a7c7f57e069ad628ae3def3d11a079e2ded08c9c43f45a68b13b049d6"

  delegator = "sha256:1c52f05005050601cea87b07b7ff071c8ce9d8dcf439de6382a92d0a6aafd654"

  signing_service = "sha256:6c17e7eb59ce72f082458c4601c3b720d064cfd4319bf122eee449ecc98adf28"

  plc = "sha256:5adecd74dc3b5ba523ac070bfcda9b05b3be44cc2f3c2df448f89f8401761e4a"
}

#!/bin/bash
# Prints the docker build arguments for one branch of versions.json, in the
# multi-line "args<<EOF" format expected by $GITHUB_OUTPUT.
#
# Usage: .github/scripts/build-args.sh 5.2

set -euo pipefail

branch="${1:?branch}"
v=versions.json
jq -e --arg b "${branch}" '.branches[$b]' "${v}" > /dev/null || { echo "unknown branch ${branch}" >&2; exit 1; }

# The time of Debian's newest index for trixie, for the Dockerfile's step that
# applies Debian's updates: it changes when Debian publishes a fix, so that
# step is built again instead of coming from the build cache.
latest=0
for dist in debian/dists/trixie debian/dists/trixie-updates debian-security/dists/trixie-security; do
  stamp="$(curl -fsSL --retry 5 --retry-all-errors "https://deb.debian.org/${dist}/InRelease" | sed -n 's/^Date: //p')"
  t="$(date -u -d "${stamp:?no Date in ${dist}/InRelease}" +%s)"
  if [ "${t}" -gt "${latest}" ]; then latest="${t}"; fi
done

echo 'args<<EOF'
jq -r --arg b "${branch}" '
  "PHP_VERSION=\(.branches[$b].php)",
  "MOODLE_VERSION=\(.branches[$b].moodle)",
  "MOODLE_SHA256=\(.branches[$b].sha256)",
  "ACCESS_VERSION=\(.access.version)",
  "ACCESS_SHA256=\(.access.sha256)",
  (.branches[$b].php as $p | .php_images[$p] // empty | "PHP_IMAGE=php:\($p)-apache-trixie@\(.)")' "${v}"
echo "DEBIAN_UPDATES=$(date -u -d "@${latest}" +%Y-%m-%dT%H:%M:%SZ)"
echo 'EOF'
echo "moodle=$(jq -r --arg b "${branch}" '.branches[$b].moodle' "${v}")"

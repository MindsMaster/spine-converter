#!/usr/bin/env bash
# Prints the commits of spine-runtimes after the reviewed ones of tools/runtimes.txt that touch the format or the pose
# Prints a default branch missing from the file and nothing when every branch is reviewed
# With --review it records the branch tips as reviewed instead
# Usage: tools/watch-runtimes.sh <spine-runtimes checkout> [--review]
set -euo pipefail

src=${1:?usage: watch-runtimes.sh <spine-runtimes checkout> [--review]}
pins="$(cd "$(dirname "$0")" && pwd)/runtimes.txt"
url=https://github.com/EsotericSoftware/spine-runtimes

if [ "${2:-}" = --review ]; then
	reviewed=$(while read -r version _; do echo "$version $(git -C "$src" rev-parse "origin/$version")"; done <"$pins")
	echo "$reviewed" >"$pins"
	exit 0
fi

core=spine-libgdx/spine-libgdx/src/com/esotericsoftware/spine
paths=(
	"$core"
	":(exclude,glob)$core/AnimationState*"
	":(exclude,glob)$core/SkeletonRenderer*"
	":(exclude)$core/SkeletonBounds.java"
	":(exclude)$core/vertexeffects"
	":(exclude,glob)$core/utils/Skeleton[ADP]*"
	":(exclude)$core/utils/TwoColorPolygonBatch.java"
)

while read -r version pin; do
	commits=$(git -C "$src" rev-list "$pin..origin/$version" -- "${paths[@]}")
	[ -n "$commits" ] || continue
	echo "## $version"
	echo
	echo "[$(wc -l <<<"$commits") commits since ${pin:0:9}]($url/compare/$pin...$version)"
	echo
	for commit in $commits; do
		# backticks keep names and issue numbers of upstream from notifying anyone
		git -C "$src" log -1 --format="- [%h]($url/commit/%H) %cs \`%s\`" "$commit"
		git -C "$src" diff-tree -r --root --no-commit-id --name-only "$commit" -- "${paths[@]}" | sed "s/.*/  - \`&\`/" | awk 'NR <= 20; END { if (NR > 20) print "  - " NR - 20 " more files" }'
	done
	echo
done <"$pins"

newest=$(tail -1 "$pins" | cut -d" " -f1)
current=$(git -C "$src" symbolic-ref --short refs/remotes/origin/HEAD)
current=${current#origin/}
if ! grep -q "^$current " "$pins"; then
	echo "## $current"
	echo
	echo "New default branch, [changes since $newest]($url/compare/$newest...$current)"
fi

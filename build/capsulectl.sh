#!/usr/bin/env bash
# capsulectl.sh OUT: build capsulectl and its deal and book plugins from the evidencebook commit versions.lock pins,
# into OUT/bin, OUT/agent (the deal skill) and OUT/plugin-assets. The core is the capsule-cli version that commit's
# capsulectl/go.mod requires, so the plugins' handshake core_version matches. Needs go, git, jq and GNU tar.
set -euo pipefail
OUT=$1
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../versions.lock"
core=github.com/action-state-group/capsule-cli
version=v0.1.6-main-${EVIDENCEBOOK_COMMIT:0:7}
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT

git clone --quiet --filter=blob:none "$EVIDENCEBOOK_REPO" "$src/eb"
git -C "$src/eb" checkout --quiet --detach "$EVIDENCEBOOK_COMMIT"
# The repository's own release build, so the binaries and asset archives are laid out as a release's are.
"$src/eb/capsulectl/scripts/release-build.sh" "$version" "$EVIDENCEBOOK_COMMIT" "$src/dist" >/dev/null

arch=$(go env GOARCH)
core_version=$(cd "$src/eb/capsulectl" && go list -m -f '{{.Version}}' "$core")
core_commit=$(cd "$src/eb/capsulectl" && go mod download -json "$core@$core_version" | jq -er .Origin.Hash)
GOBIN=$src/core CGO_ENABLED=0 go install -trimpath -buildvcs=false \
  -ldflags "-s -w -buildid= -X $core/cli.CLIVersion=$core_version -X $core/cli.CLICommit=$core_commit" "$core/cmd/capsulectl@$core_version" "$core/cmd/capsulectl-presentation@$core_version" "$core/cmd/capsulectl-settlement@$core_version"

mkdir -p "$OUT/bin" "$OUT/agent" "$OUT/plugin-assets"
# The core draws no pages and reads no settlement legs: `presentation build` and `settlement` are its plugins,
# installed beside the deal and book plugins.
for c in capsulectl capsulectl-presentation capsulectl-settlement; do install -m 0755 "$src/core/$c" "$OUT/bin/$c"; done
for p in deal book; do install -m 0755 "$src/dist/capsulectl-$p-$version-linux-$arch" "$OUT/bin/capsulectl-$p"; done
tar -xzf "$src/dist/deal-skill-$version.tar.gz" -C "$OUT/agent"
tar -xzf "$src/dist/deal-view-$version.tar.gz" -C "$OUT/plugin-assets"
tar -xzf "$src/dist/standard-history-$version.tar.gz" -C "$OUT/plugin-assets"

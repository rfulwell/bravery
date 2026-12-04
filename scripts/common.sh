# Shared helpers for Bravery scripts. Source, don't execute.
# shellcheck shell=bash

BRAVERY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BRAVERY_CONF="${BRAVERY_CONF:-$HOME/.bravery/bravery.conf}"

log() { printf '\n\033[1;34m[bravery]\033[0m %s\n' "$*" >&2; }
die() { printf '\n\033[1;31m[bravery] error:\033[0m %s\n' "$*" >&2; exit 1; }

load_config() {
  [[ -f "$BRAVERY_CONF" ]] || die "missing $BRAVERY_CONF (copy config/bravery.conf.example)"
  # shellcheck source=/dev/null
  source "$BRAVERY_CONF"
  : "${BRAVERY_REPO:?set BRAVERY_REPO in $BRAVERY_CONF}"
  BRAVERY_WORKDIR="${BRAVERY_WORKDIR:-$HOME/bravery-build}"
  BRAVERY_TARGET_ARCH="${BRAVERY_TARGET_ARCH:-arm64}"
  BRAVERY_OFFICIAL_BUILD="${BRAVERY_OFFICIAL_BUILD:-1}"
  BRAVERY_SRC="$BRAVERY_WORKDIR/src"
  BRAVERY_BRAVE_CORE="$BRAVERY_SRC/brave"
  BRAVERY_REVISION="$(tr -d '[:space:]' < "$BRAVERY_ROOT/BRAVERY_REVISION")"
}

# Release tag for a Brave version, e.g. v1.98.61 -> v1.98.61-bravery1
release_tag_for() {
  echo "v${1#v}-bravery${BRAVERY_REVISION}"
}

# Puts the Node.js and pnpm versions that brave-core's package.json asks for
# (devEngines) first on PATH. Brave raises these over time; a missing one is
# downloaded once (Node checksum-verified) into $BRAVERY_WORKDIR/toolchain, so
# the build container doesn't need rebuilding. Run from the brave-core dir.
use_brave_toolchain() {
  local semver node_range pnpm_range node_ver arch dir base tarball spec
  semver="$(npm root -g)/npm/node_modules/semver"
  [[ -d "$semver" ]] || die "npm's bundled semver not found at $semver"
  node_range="$(node -p "require('./package.json').devEngines?.runtime?.version ?? ''")"
  pnpm_range="$(node -p "require('./package.json').devEngines?.packageManager?.version ?? ''")"

  # Earlier downloads first.
  for dir in "$BRAVERY_WORKDIR"/toolchain/node-*/bin "$BRAVERY_WORKDIR/toolchain/pnpm/bin"; do
    [[ -d "$dir" ]] && PATH="$dir:$PATH"
  done
  export PATH
  if [[ -n "$node_range" ]] && ! SEMVER="$semver" RANGE="$node_range" node -e \
      'process.exit(require(process.env.SEMVER).satisfies(process.version, process.env.RANGE) ? 0 : 1)'; then
    node_ver="$(curl -fsSL https://nodejs.org/dist/index.json | SEMVER="$semver" RANGE="$node_range" node -e '
      const v = JSON.parse(require("fs").readFileSync(0)).map(r => r.version);
      console.log(require(process.env.SEMVER).maxSatisfying(v, process.env.RANGE) ?? "")')"
    [[ -n "$node_ver" ]] || die "no Node.js release matches brave-core's $node_range"
    case "$(uname -m)" in x86_64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) die "unknown CPU $(uname -m)" ;; esac
    dir="$BRAVERY_WORKDIR/toolchain/node-$node_ver-linux-$arch"
    if [[ ! -x "$dir/bin/node" ]]; then
      log "Installing Node.js $node_ver (brave-core requires $node_range)"
      base="https://nodejs.org/dist/$node_ver"
      tarball="node-$node_ver-linux-$arch.tar.xz"
      rm -rf "$dir.tmp" && mkdir -p "$dir.tmp"
      ( cd "$dir.tmp" \
        && curl -fsSLO "$base/SHASUMS256.txt" && curl -fsSLO "$base/$tarball" \
        && grep " $tarball\$" SHASUMS256.txt | sha256sum -c --quiet - \
        && tar -xJf "$tarball" --strip-components=1 && rm -f "$tarball" SHASUMS256.txt ) \
        || die "downloading Node.js $node_ver failed"
      mv "$dir.tmp" "$dir"
    fi
    export PATH="$dir/bin:$PATH"
  fi

  if [[ -n "$pnpm_range" ]] && ! SEMVER="$semver" RANGE="$pnpm_range" V="$(pnpm --version 2>/dev/null || echo 0.0.0)" \
      node -e 'process.exit(require(process.env.SEMVER).satisfies(process.env.V, process.env.RANGE) ? 0 : 1)'; then
    dir="$BRAVERY_WORKDIR/toolchain/pnpm"
    # The newest release in the lowest major version allowed (">=11.28" means
    # 11.x, not a new major Brave hasn't moved to yet).
    spec="$(SEMVER="$semver" RANGE="$pnpm_range" node -p '
      const s = require(process.env.SEMVER), min = s.minVersion(process.env.RANGE);
      `${process.env.RANGE} <${min.major + 1}.0.0-0`')"
    log "Installing pnpm $spec (brave-core requires $pnpm_range)"
    npm install --global --prefix "$dir" --no-audit --no-fund "pnpm@$spec" >&2 \
      || die "installing pnpm $spec failed"
    export PATH="$dir/bin:$PATH"
  fi
  log "Using Node.js $(node --version), pnpm $(pnpm --version)"
}

# The patch files to apply to a Brave version, in order. A file in
# patches/v<X.Y>/ replaces the same-named patch in patches/ for Brave X.Y and
# later, for patches that must differ between stable and beta (e.g. when Brave
# moves a file). Once every built version is X.Y or later, move its files up
# into patches/ and delete the directory.
bravery_patches() {
  local version="${1#v}" patch name dir best
  for patch in "$BRAVERY_ROOT"/patches/*.patch; do
    name="$(basename "$patch")"
    best="$patch"
    for dir in $(ls -d "$BRAVERY_ROOT"/patches/v*/ 2>/dev/null | sort -V); do
      dir="${dir%/}"
      [[ -f "$dir/$name" ]] || continue
      # Use the override if its version is not newer than the Brave version.
      [[ "$(printf '%s\n%s\n' "${dir##*/v}" "$version" | sort -V | head -n1)" == "${dir##*/v}" ]] \
        && best="$dir/$name"
    done
    echo "$best"
  done
}

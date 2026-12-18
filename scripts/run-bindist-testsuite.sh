#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: run-bindist-testsuite.sh [CONFIG]

Run the GHC testsuite for a bindist described by CONFIG (default: riscv-test.yml).
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi

CONFIG=${1:-riscv-test.yml}
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
cd "$ROOT"

if [ ! -f "$CONFIG" ]; then
  echo "error: config file not found: $CONFIG" >&2
  exit 2
fi

PYTHON=${PYTHON:-python3}

config_vars=$("$PYTHON" - "$CONFIG" <<'PY'
import shlex
import sys

try:
    import yaml
except ImportError:
    sys.exit("error: PyYAML is required (apt install python3-yaml)")

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    cfg = yaml.safe_load(f) or {}

if not isinstance(cfg, dict):
    sys.exit(f"error: {path} must contain a YAML mapping")


def section(name):
    value = cfg.get(name, {}) or {}
    if not isinstance(value, dict):
        sys.exit(f"error: {name} must be a YAML mapping")
    return value


ghc = section("ghc")
bindist = section("bindist")
testsuite = section("testsuite")

repo = str(ghc.get("repo", "ghc/ghc")).strip()
ref = str(ghc.get("ref", "")).strip()
url = str(bindist.get("url", "")).strip()
timeout = testsuite.get("timeout", 1200)
threads = testsuite.get("threads", "")
broken = testsuite.get("broken_tests", [])
extra = testsuite.get("extra_runtest_opts", "")
configure_args = bindist.get("configure_args", "LD=ld.lld")

if not ref:
    sys.exit("error: ghc.ref is required")
if repo.count("/") != 1 or any(not p for p in repo.split("/")):
    sys.exit("error: ghc.repo must be of the form owner/name")
if not url.startswith("https://"):
    sys.exit("error: bindist.url must be an https:// URL")

try:
    timeout = int(timeout)
except (TypeError, ValueError):
    sys.exit("error: testsuite.timeout must be an integer")
if timeout <= 0:
    sys.exit("error: testsuite.timeout must be positive")

if threads in ("", None):
    threads = ""
else:
    try:
        threads = int(threads)
    except (TypeError, ValueError):
        sys.exit("error: testsuite.threads must be an integer")
    if threads <= 0:
        sys.exit("error: testsuite.threads must be positive")

if isinstance(broken, str):
    broken = broken.split()
elif broken is None:
    broken = []
elif not isinstance(broken, list) or not all(isinstance(x, str) for x in broken):
    sys.exit("error: testsuite.broken_tests must be a list of strings")

if not isinstance(extra, str):
    sys.exit("error: testsuite.extra_runtest_opts must be a string")
if not isinstance(configure_args, str):
    sys.exit("error: bindist.configure_args must be a string")

values = {
    "GHC_REPO": repo,
    "GHC_REF": ref,
    "BINDIST_TARBALL_URL": url,
    "TEST_TIMEOUT": timeout,
    "TEST_THREADS": threads,
    "BROKEN_TESTS": " ".join(broken),
    "EXTRA_RUNTEST_OPTS": extra,
    "INSTALL_CONFIGURE_ARGS": configure_args,
}
for key, value in values.items():
    print(f"{key}={shlex.quote(str(value))}")
PY
) || {
  echo "error: failed to read $CONFIG" >&2
  exit 2
}
eval "$config_vars"

GHC_DIR="$ROOT/ghc"
WORK_DIR="$ROOT/.riscv-testsuite"
BINDIST_ARCHIVE="$WORK_DIR/bindist"
BINDIST_SRC="$WORK_DIR/bindist-src"
INSTALL_DIR="$WORK_DIR/ghc-install"
GHC_BIN="$INSTALL_DIR/bin/ghc"

mkdir -p "$WORK_DIR"
rm -rf "$GHC_DIR" "$BINDIST_SRC" "$INSTALL_DIR"
mkdir -p "$BINDIST_SRC" "$INSTALL_DIR"

echo "GHC repository: https://github.com/${GHC_REPO}.git"
echo "GHC ref:        ${GHC_REF}"
echo "Bindist URL:    ${BINDIST_TARBALL_URL}"

echo "Checking out GHC..."
git init -q "$GHC_DIR"
git -C "$GHC_DIR" remote add origin "https://github.com/${GHC_REPO}.git"
git -C "$GHC_DIR" fetch --depth 1 --no-tags origin "$GHC_REF"
git -C "$GHC_DIR" checkout --detach -q FETCH_HEAD
git -C "$GHC_DIR" submodule update --init --depth 1 --jobs "$(nproc)"

git -C "$GHC_DIR" config user.email "ghc-riscv-ci@users.noreply.github.com"
git -C "$GHC_DIR" config user.name "GHC RISC-V CI"
git -C "$GHC_DIR" config gc.auto 0

if [ -s "$BINDIST_ARCHIVE" ] && tar -tf "$BINDIST_ARCHIVE" >/dev/null 2>&1; then
  echo "Using cached bindist at $BINDIST_ARCHIVE"
else
  echo "Downloading bindist..."
  rm -f "$BINDIST_ARCHIVE" "$BINDIST_ARCHIVE.tmp"
  curl --fail --location --retry 5 --retry-delay 5 --retry-all-errors \
    --proto '=https' --tlsv1.2 \
    --output "$BINDIST_ARCHIVE.tmp" "$BINDIST_TARBALL_URL"

  if [ ! -s "$BINDIST_ARCHIVE.tmp" ]; then
    echo "error: downloaded bindist is empty" >&2
    exit 1
  fi

  mv "$BINDIST_ARCHIVE.tmp" "$BINDIST_ARCHIVE"
fi

echo "Extracting bindist..."
tar -xf "$BINDIST_ARCHIVE" -C "$BINDIST_SRC"
BINDIST_DIR=$(find "$BINDIST_SRC" -mindepth 1 -maxdepth 3 -type f -name configure -printf '%d\t%h\n' | sort -n | awk 'NR == 1 { sub(/^[0-9]+\t/, ""); print }')
if [ -z "$BINDIST_DIR" ] || [ ! -x "$BINDIST_DIR/configure" ]; then
  echo "error: could not find an executable configure script in bindist" >&2
  exit 1
fi

echo "Installing bindist from $BINDIST_DIR..."
read -r -a configure_args <<< "${INSTALL_CONFIGURE_ARGS:-}"
(
  cd "$BINDIST_DIR"
  ./configure --prefix="$INSTALL_DIR" "${configure_args[@]}"
  make -j"$(nproc)" install
)

if [ ! -x "$GHC_BIN" ]; then
  echo "error: installed compiler not found at $GHC_BIN" >&2
  exit 1
fi

"$GHC_BIN" --numeric-version
"$GHC_BIN" --info

TARGET_PLATFORM=$("$GHC_BIN" --info | grep -o '"Target platform","[^"]*"' | cut -d'"' -f4 || true)
case "$TARGET_PLATFORM" in
  riscv64-*linux*)
    ;;
  *)
    echo "error: expected a riscv64 Linux bindist, got target platform '${TARGET_PLATFORM:-unknown}'" >&2
    exit 1
    ;;
esac

GHC_PKG_BIN="$INSTALL_DIR/bin/ghc-pkg"
HELPER_BIN="$GHC_DIR/inplace/bin"
CABAL_TOOLS_DIR="$WORK_DIR/cabal-tools"
HELPER_TOOLS=(
  check-ppr
  check-exact
  count-deps
  dump-decls
  changelog-d
)

echo "Building testsuite helper tools..."
if ! command -v cabal >/dev/null 2>&1; then
  echo "error: cabal-install is required to build testsuite helper tools" >&2
  exit 1
fi
if ! dpkg --compare-versions "$(cabal --numeric-version)" ge 3.12; then
  echo "error: cabal-install >= 3.12 is required" >&2
  exit 1
fi

rm -rf "$CABAL_TOOLS_DIR"
mkdir -p "$CABAL_TOOLS_DIR" "$HELPER_BIN"

cat > "$CABAL_TOOLS_DIR/cabal.project" <<EOF
packages:
  $GHC_DIR/utils/check-ppr
  $GHC_DIR/utils/check-exact
  $GHC_DIR/utils/count-deps
  $GHC_DIR/utils/dump-decls
  $GHC_DIR/utils/changelog-d
with-compiler: $GHC_BIN
with-hc-pkg: $GHC_PKG_BIN
package-dbs: clear, global
active-repositories: :none
EOF

TOOL_TARGETS=()
for tool in "${HELPER_TOOLS[@]}"; do
  TOOL_TARGETS+=("$tool:exe:$tool")
done

if ! cabal build \
  --project-file="$CABAL_TOOLS_DIR/cabal.project" \
  --builddir="$CABAL_TOOLS_DIR/dist" \
  --offline \
  "${TOOL_TARGETS[@]}"; then
  echo "error: failed to build testsuite helper tools" >&2
  exit 1
fi

for tool in "${HELPER_TOOLS[@]}"; do
  tool_bin=$(cabal list-bin \
    --project-file="$CABAL_TOOLS_DIR/cabal.project" \
    --builddir="$CABAL_TOOLS_DIR/dist" \
    "$tool:exe:$tool")
  install -m 0755 "$tool_bin" "$HELPER_BIN/$tool"
done

export CHECK_PPR="$HELPER_BIN/check-ppr"
export CHECK_EXACT="$HELPER_BIN/check-exact"
export COUNT_DEPS="$HELPER_BIN/count-deps"
export DUMP_DECLS="$HELPER_BIN/dump-decls"
export CHANGELOG_D="$HELPER_BIN/changelog-d"

echo "Configuring GHC..."
(
  cd "$GHC_DIR"
  "$PYTHON" boot
  GHC="$GHC_BIN" ./configure --disable-numa --enable-bootstrap-with-devel-snapshot
)

if [ -n "${TEST_THREADS:-}" ]; then
  THREADS=$TEST_THREADS
else
  THREADS=$(nproc)
  if [ "$THREADS" -gt 16 ]; then
    THREADS=16
  fi
fi

BROKEN_ARGS=()
for test in ${BROKEN_TESTS:-}; do
  BROKEN_ARGS+=("--broken-test=$test")
done

RUNTEST_OPTS="--unexpected-output-dir=$ROOT/unexpected-test-output"
if [ ${#BROKEN_ARGS[@]} -gt 0 ]; then
  RUNTEST_OPTS="$RUNTEST_OPTS ${BROKEN_ARGS[*]}"
fi
if [ -n "${EXTRA_RUNTEST_OPTS:-}" ]; then
  RUNTEST_OPTS="$RUNTEST_OPTS ${EXTRA_RUNTEST_OPTS}"
fi

rm -rf "$ROOT/unexpected-test-output" "$ROOT/unexpected-test-output.tar.gz"
rm -f "$ROOT/junit.xml" "$ROOT/testsuite_summary.txt" "$ROOT/testsuite.log"

echo "Running testsuite with ${THREADS} threads (timeout ${TEST_TIMEOUT}s)..."
set +e
make -C "$GHC_DIR/testsuite" test \
  TEST_HC="$GHC_BIN" \
  THREADS="$THREADS" \
  TIMEOUT="$TEST_TIMEOUT" \
  JUNIT_FILE="$ROOT/junit.xml" \
  SUMMARY_FILE="$ROOT/testsuite_summary.txt" \
  EXTRA_RUNTEST_OPTS="$RUNTEST_OPTS" 2>&1 | tee "$ROOT/testsuite.log"
TEST_STATUS=${PIPESTATUS[0]}
set -e

if [ -d "$ROOT/unexpected-test-output" ]; then
  tar -czf "$ROOT/unexpected-test-output.tar.gz" -C "$ROOT" unexpected-test-output
else
  echo "No unexpected-test-output directory was produced."
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## RISC-V GHC bindist testsuite"
    echo
    echo "- GHC: \`${GHC_REPO}@${GHC_REF}\`"
    echo "- Target platform: \`${TARGET_PLATFORM}\`"
    echo "- Bindist: ${BINDIST_TARBALL_URL}"
    echo "- Threads: ${THREADS}"
    echo "- Per-test timeout: ${TEST_TIMEOUT}s"
    if [ "$TEST_STATUS" -eq 0 ]; then
      echo "- Result: **passed**"
    else
      echo "- Result: **failed** (exit ${TEST_STATUS})"
    fi
    if [ -f "$ROOT/testsuite_summary.txt" ]; then
      echo
      echo '```'
      cat "$ROOT/testsuite_summary.txt"
      echo '```'
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

exit "$TEST_STATUS"

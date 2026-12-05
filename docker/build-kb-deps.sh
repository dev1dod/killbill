#!/usr/bin/env bash
#
# Builds, from their public GitHub source, the Kill Bill libraries that this
# repository's parent POM (killbill-oss-parent) pins but that are not published
# on Maven Central. Recent versions are only published to Kill Bill's private
# Cloudsmith repository; this script is the alternative that needs no credentials.
#
# Usage:
#   docker/build-kb-deps.sh resolve   Print the pinned versions (used as a cache key)
#   docker/build-kb-deps.sh build     Build what is missing from Maven Central
#
# Environment:
#   OUT_DIR      Output folder (default: ./kb-deps). The built artifacts are written to
#                OUT_DIR/repository in the Maven repository layout.
#   WORK_DIR     Scratch folder for clones and Maven downloads (default: a temporary folder)
#   MVN          Maven command (default: mvn). Use Maven 3.10+ and Java 21.
#   MAVEN_SETTINGS  Optional Maven settings.xml (e.g. to use a Maven Central mirror)
#   GITHUB_BASE  Base URL of the repositories (default: https://github.com/killbill)
#   CENTRAL_URL  Maven Central URL (default: https://repo1.maven.org/maven2)
#
# How it works:
#   1. Read the killbill-oss-parent version from ./pom.xml and check out that tag.
#   2. Read the library versions the parent pins.
#   3. Skip each library that Maven Central already has. Clone the others at their
#      release tag, check the tag's commit against docker/kb-deps.lock, point the
#      library's parent at the same killbill-oss-parent version (so every library
#      compiles against the versions this repository uses), and run `mvn install`.
#
# killbill-platform and killbill-base-plugin depend on each other, so the platform
# is built in two passes: first the modules killbill-base-plugin needs, then all of it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOCK_FILE="${SCRIPT_DIR}/kb-deps.lock"

OUT_DIR="${OUT_DIR:-${REPO_ROOT}/kb-deps}"
MVN="${MVN:-mvn}"
GITHUB_BASE="${GITHUB_BASE:-https://github.com/killbill}"
CENTRAL_URL="${CENTRAL_URL:-https://repo1.maven.org/maven2}"
if [ -z "${WORK_DIR:-}" ]; then
  WORK_DIR="$(mktemp -d)"
  trap 'rm -rf "${WORK_DIR}"' EXIT
fi
M2_REPO="${WORK_DIR}/m2"

# name | GitHub repository | tag prefix | version property in the parent | groupId | artifactId
LIBRARIES=(
  "api|killbill-api|killbill-api-|killbill-api.version|org.kill-bill.billing|killbill-api"
  "plugin-api|killbill-plugin-api|killbill-plugin-api-|killbill-plugin-api.version|org.kill-bill.billing.plugin|killbill-plugin-api"
  "commons|killbill-commons|killbill-commons-|killbill-commons.version|org.kill-bill.commons|killbill-commons"
  "platform|killbill-platform|killbill-platform-|killbill-platform.version|org.kill-bill.billing|killbill-platform"
  "base-plugin|killbill-plugin-framework-java|killbill-base-plugin-|killbill-base-plugin.version|org.kill-bill.billing.plugin.java|killbill-base-plugin"
  "client|killbill-client-java|killbill-client-java-|killbill-client.version|org.kill-bill.billing|killbill-client-java"
)

# Platform modules that killbill-base-plugin needs (first platform pass).
# killbill-platform-test copies the two test bundles from their target/ folders while
# it builds, so they must be part of the same pass.
PLATFORM_FOR_BASE_PLUGIN=":killbill-platform-osgi-api,:killbill-platform-osgi-bundles-lib-killbill,:killbill-platform-osgi-bundles-test-beatrix,:killbill-platform-osgi-bundles-test-payment,:killbill-platform-test"

log() { echo "[kb-deps] $*" >&2; }
die() { echo "[kb-deps] ERROR: $*" >&2; exit 1; }

# The version of the killbill-oss-parent declared in a pom.xml
parent_version_of() {
  sed -n '/<artifactId>killbill-oss-parent<\/artifactId>/{n;s:.*<version>\(.*\)</version>.*:\1:p;q;}' "$1"
}

# A property value from a pom.xml
property_of() {
  sed -n "s:.*<$2>\(.*\)</$2>.*:\1:p" "$1" | head -n1
}

on_central() {
  local group_path="${1//.//}" artifact="$2" version="$3"
  local url="${CENTRAL_URL}/${group_path}/${artifact}/${version}/${artifact}-${version}.pom"
  [ "$(curl -s -o /dev/null -w '%{http_code}' "${url}")" = "200" ]
}

# Clone <repo> at <tag> into <dir>, after checking the tag's commit against the lock file
checkout_tag() {
  local repo="$1" tag="$2" dir="$3"
  local url="${GITHUB_BASE}/${repo}.git"
  local refs sha expected
  refs="$(git ls-remote --tags "${url}" "refs/tags/${tag}" "refs/tags/${tag}^{}")" \
    || die "cannot reach ${url}"
  # Annotated tags list the tag object and then the commit (^{}); use the commit
  sha="$(echo "${refs}" | awk '/\^\{\}$/ {print $1}')"
  [ -n "${sha}" ] || sha="$(echo "${refs}" | awk 'NR==1 {print $1}')"
  [ -n "${sha}" ] || die "tag ${tag} not found in ${url}"

  expected="$(awk -v r="${repo}" -v t="${tag}" '$1==r && $2==t {print $3}' "${LOCK_FILE}" 2>/dev/null || true)"
  if [ -z "${expected}" ]; then
    log "WARNING: ${repo} ${tag} is not in docker/kb-deps.lock. Add this line:"
    log "  ${repo} ${tag} ${sha}"
  elif [ "${expected}" != "${sha}" ]; then
    die "${repo} tag ${tag} points to ${sha}, but docker/kb-deps.lock expects ${expected}. The tag may have been moved upstream."
  fi

  git -c advice.detachedHead=false -c core.longpaths=true clone --quiet --depth 1 --branch "${tag}" "${url}" "${dir}"
  [ "$(git -C "${dir}" rev-parse HEAD)" = "${sha}" ] || die "checked out ${repo} ${tag} does not match ${sha}"
  log "checked out ${repo} ${tag} (${sha})"
}

mvn_install() {
  local dir="$1"; shift
  local settings=()
  if [ -n "${MAVEN_SETTINGS:-}" ] && [ -s "${MAVEN_SETTINGS}" ]; then
    settings=(-s "${MAVEN_SETTINGS}")
  fi
  # Retry longer when the repository rate-limits (HTTP 429) or is unavailable (503)
  "${MVN}" --batch-mode --errors --no-transfer-progress \
    "${settings[@]}" \
    -f "${dir}/pom.xml" \
    -Dmaven.repo.local="${M2_REPO}" \
    -Daether.transport.http.retryHandler.count=10 \
    -Daether.transport.http.retryHandler.interval=10000 \
    -Daether.transport.http.retryHandler.serviceUnavailable=429,503 \
    -DskipTests=true \
    -Dmaven.javadoc.skip=true \
    -Dmaven.source.skip=true \
    -Dgpg.skip=true \
    -Dcheck.skip-dependency=true \
    -Dcheck.skip-dependency-scope=true \
    -Dcheck.skip-dependency-versions=true \
    -Dcheck.skip-duplicate-finder=true \
    -Dcheck.skip-enforcer=true \
    -Dcheck.skip-rat=true \
    -Dcheck.skip-spotbugs=true \
    "$@" install
}

PARENT_VERSION="$(parent_version_of "${REPO_ROOT}/pom.xml")"
[ -n "${PARENT_VERSION}" ] || die "no killbill-oss-parent version found in ${REPO_ROOT}/pom.xml"
case "${PARENT_VERSION}" in *SNAPSHOT*) die "parent version ${PARENT_VERSION} is a SNAPSHOT, which has no release tag";; esac

mkdir -p "${WORK_DIR}"
PARENT_DIR="${WORK_DIR}/killbill-oss-parent"
checkout_tag killbill-oss-parent "killbill-oss-parent-${PARENT_VERSION}" "${PARENT_DIR}"
PARENT_POM="${PARENT_DIR}/pom.xml"

declare -A VERSION
for entry in "${LIBRARIES[@]}"; do
  IFS='|' read -r name _ _ prop _ _ <<< "${entry}"
  VERSION[${name}]="$(property_of "${PARENT_POM}" "${prop}")"
  [ -n "${VERSION[${name}]}" ] || die "property ${prop} not found in killbill-oss-parent ${PARENT_VERSION}"
done

command="${1:-}"
case "${command}" in
  resolve)
    echo "killbill-oss-parent=${PARENT_VERSION}"
    for entry in "${LIBRARIES[@]}"; do
      IFS='|' read -r name _ _ _ _ _ <<< "${entry}"
      echo "${name}=${VERSION[${name}]}"
    done
    exit 0
    ;;
  build) ;;
  *) echo "Usage: $0 resolve|build" >&2; exit 2 ;;
esac

# Decide what to build
declare -A NEEDED
if on_central org.kill-bill.billing killbill-oss-parent "${PARENT_VERSION}"; then
  log "killbill-oss-parent ${PARENT_VERSION} is on Maven Central"
  BUILD_PARENT=false
else
  BUILD_PARENT=true
fi
for entry in "${LIBRARIES[@]}"; do
  IFS='|' read -r name repo prefix _ group artifact <<< "${entry}"
  version="${VERSION[${name}]}"
  if on_central "${group}" "${artifact}" "${version}"; then
    log "${artifact} ${version} is on Maven Central: skipping"
    NEEDED[${name}]=false
  else
    case "${version}" in
      *SNAPSHOT*) die "${artifact} ${version} is pinned as a SNAPSHOT and is not on Maven Central: there is no release tag to build" ;;
    esac
    log "${artifact} ${version} is not on Maven Central: building from ${repo}"
    NEEDED[${name}]=true
  fi
done

# Clone the libraries to build and point their parent at PARENT_VERSION
declare -A DIR
for entry in "${LIBRARIES[@]}"; do
  IFS='|' read -r name repo prefix _ _ _ <<< "${entry}"
  [ "${NEEDED[${name}]}" = true ] || continue
  DIR[${name}]="${WORK_DIR}/${repo}"
  checkout_tag "${repo}" "${prefix}${VERSION[${name}]}" "${DIR[${name}]}"
  pom="${DIR[${name}]}/pom.xml"
  original="$(parent_version_of "${pom}")"
  if [ -n "${original}" ] && [ "${original}" != "${PARENT_VERSION}" ]; then
    sed -i "/<artifactId>killbill-oss-parent<\/artifactId>/{n;s:<version>[^<]*</version>:<version>${PARENT_VERSION}</version>:;}" "${pom}"
    [ "$(parent_version_of "${pom}")" = "${PARENT_VERSION}" ] || die "could not update the parent of ${repo}"
    log "${repo}: parent ${original} -> ${PARENT_VERSION}"
  fi
done

# Build, in dependency order
if [ "${BUILD_PARENT}" = true ]; then
  log "building killbill-oss-parent ${PARENT_VERSION}"
  mvn_install "${PARENT_DIR}"
fi
for name in api plugin-api commons; do
  [ "${NEEDED[${name}]}" = true ] || continue
  log "building ${name} ${VERSION[${name}]}"
  mvn_install "${DIR[${name}]}"
done
if [ "${NEEDED[platform]}" = true ] && [ "${NEEDED[base-plugin]}" = true ]; then
  log "building platform ${VERSION[platform]} (pass 1: modules needed by killbill-base-plugin)"
  mvn_install "${DIR[platform]}" -pl "${PLATFORM_FOR_BASE_PLUGIN}" -am
fi
if [ "${NEEDED[base-plugin]}" = true ]; then
  log "building base-plugin ${VERSION[base-plugin]}"
  mvn_install "${DIR[base-plugin]}"
fi
if [ "${NEEDED[platform]}" = true ]; then
  log "building platform ${VERSION[platform]}"
  mvn_install "${DIR[platform]}"
fi
if [ "${NEEDED[client]}" = true ]; then
  log "building client ${VERSION[client]}"
  mvn_install "${DIR[client]}"
fi

# Keep only the Kill Bill artifacts
rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}/repository/org"
if [ -d "${M2_REPO}/org/kill-bill" ]; then
  cp -a "${M2_REPO}/org/kill-bill" "${OUT_DIR}/repository/org/"
fi
{
  echo "killbill-oss-parent=${PARENT_VERSION} built=${BUILD_PARENT}"
  for entry in "${LIBRARIES[@]}"; do
    IFS='|' read -r name _ _ _ _ _ <<< "${entry}"
    echo "${name}=${VERSION[${name}]} built=${NEEDED[${name}]}"
  done
} > "${OUT_DIR}/manifest.txt"
log "done: artifacts in ${OUT_DIR}/repository"
cat "${OUT_DIR}/manifest.txt" >&2

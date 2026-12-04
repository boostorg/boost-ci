#!/bin/bash
#
# Copyright 2017 - 2019 James E. King III
# Copyright 2022 - 2026 Alexander Grund
# Distributed under the Boost Software License, Version 1.0.
# (See accompanying file LICENSE_1_0.txt or copy at
#      http://www.boost.org/LICENSE_1_0.txt)
#
# Bash script to perform a Coverity Scan build
# To skip the coverity integration download (which is huge) if
# you already have it from a previous run, add --skipdownload
#
# This is the shared implementation used by the CI specific wrappers
# ci/travis/coverity.sh and ci/github/coverity.sh.
#

#
# Environment Variables
#
# COVERITY_SCAN_NOTIFICATION_EMAIL  - email address to notify
# COVERITY_SCAN_TOKEN               - the Coverity Scan token (should be secure)
# BOOST_REPO                        - repo this is run on, e.g. boostorg/foo
# BOOST_BRANCH                      - target branch of PR or current branch
# SELF                              - the boost libs directory name
#
# Optional overrides:
#
# COVERITY_PROJECT                  - Coverity project to download for/upload to
#                                     (default: BOOST_REPO)
# COVERITY_VERSION                  - version reported to Coverity
#                                     (default: BOOST_BRANCH)
# COVERITY_DESCRIPTION              - description reported to Coverity
#                                     (default: COVERITY_PROJECT)
# COVERITY_COMPILER                 - compiler to configure Coverity for, e.g. clang++.
#                                     If set, cov-configure is run before the build.
# COVERITY_CLEAN_BUILD              - set to 0 to skip the "clean"-build
#                                     (default: 1)

set -eux

function print_on_gha {
    [[ "${GITHUB_ACTIONS:-false}" != "true" ]] || printf '%s\n' "$*"
}

function error {
  (
    set +x
    print_on_gha "::error title=Coverity::$1"
    echo "ERROR: $1"
  ) 2>/dev/null
}

CI_DIR="$(dirname "${BASH_SOURCE[0]}")"

: "${COVERITY_PROJECT:=${BOOST_REPO:-}}"
: "${COVERITY_VERSION:=${BOOST_BRANCH:-}}"
: "${COVERITY_DESCRIPTION:=${COVERITY_PROJECT}}"
: "${COVERITY_CLEAN_BUILD:=1}"
RESULTS_DIR="$(pwd)/cov-int" # Name expected by Coverity

: "${COVERITY_SCAN_TOKEN:?COVERITY_SCAN_TOKEN must be set}"
echo "Project: ${COVERITY_PROJECT:?COVERITY_PROJECT or BOOST_REPO must be set}"
echo "Version: ${COVERITY_VERSION:?COVERITY_VERSION must be set}"
echo "Description: ${COVERITY_DESCRIPTION:?COVERITY_DESCRIPTION must be set}"
echo "Email: ${COVERITY_SCAN_NOTIFICATION_EMAIL:?COVERITY_SCAN_NOTIFICATION_EMAIL must be set}"

if [[ "${1:-}" == "--skipdownload" ]]; then
  echo "Skipping Coverity Scan tools download."
elif [[ -n "${1:-}" ]]; then
  echo "ERROR: Unknown option: $1"
  exit 1
else
  { print_on_gha "::group::Download Coverity Scan tools"; } 2>/dev/null
  pushd /tmp
  rm -rf coverity_tool.tgz cov-analysis*
  echo "cURL command hidden to protect token"
  if ! (set +x
      curl --fail --silent --show-error -L \
          --data-urlencode "token=$COVERITY_SCAN_TOKEN" \
          --data-urlencode "project=$COVERITY_PROJECT" \
          https://scan.coverity.com/download/cxx/linux64 \
          -o coverity_tool.tgz \
      && echo "Download succeeded"
  ); then
      error "Failed to download Coverity Scan tools."
      { print_on_gha "::endgroup::"; } 2>/dev/null
      exit 1
  fi
  if ! tar xzf coverity_tool.tgz; then
      error "Failed to extract Coverity Scan tools."
      { print_on_gha "::endgroup::"; } 2>/dev/null
      exit 1
  fi
  popd
  { print_on_gha "::endgroup::"; } 2>/dev/null
fi

{ print_on_gha "::group::Prepare build with Coverity Scan"; } 2>/dev/null

cov_bins=(/tmp/cov-analysis*/bin)
if [[ ! -d "${cov_bins[0]}" ]]; then
  error "Coverity tools not found in /tmp. Run without --skipdownload."
  exit 1
fi
export PATH="${cov_bins[0]}:$PATH"
{
  echo "Coverity Scan tool version:"
  cov-build --help | grep -i version| head -2
} 2>/dev/null

if [[ "${COVERITY_CLEAN_BUILD}" == "1" ]]; then
  "$CI_DIR"/build.sh clean
fi
rm -rf "${RESULTS_DIR}"
mkdir -p "${RESULTS_DIR}"

if [[ -n "${COVERITY_COMPILER:-}" ]]; then
  if [[ $COVERITY_COMPILER == *clang* ]]; then
    comptype="clangcxx"
  else
    comptype="gcc"
  fi
  cov-configure --template --compiler "${COVERITY_COMPILER}" --comptype "$comptype"
  unset CXX
fi
{ print_on_gha "::endgroup::"; } 2>/dev/null

{ print_on_gha "::group::Build"; } 2>/dev/null
export BOOST_CI_IN_GHA_GROUP=true
cov-build --dir "${RESULTS_DIR}" "$CI_DIR"/build.sh
BOOST_CI_IN_GHA_GROUP=false
{ print_on_gha "::endgroup::"; } 2>/dev/null

{ print_on_gha "::group::Prepare upload"; } 2>/dev/null
ls -ls "${RESULTS_DIR}"
tail -50 "${RESULTS_DIR}/build-log.txt"

COVERITY_ARCHIVE=cov-int.tar.xz
# Strip parent folders when archiving
tar cJf "${COVERITY_ARCHIVE}" -C "$(dirname "${RESULTS_DIR}")" "$(basename "${RESULTS_DIR}")"
{ print_on_gha "::endgroup::"; } 2>/dev/null

{ print_on_gha "::group::Upload Coverity Scan results"; } 2>/dev/null
response_file=$(mktemp)
if http_code=$(
        set +x
        curl --silent --show-error \
          --output "$response_file" \
          --write-out "%{http_code}" \
          --form project="$COVERITY_PROJECT" \
          --form token="$COVERITY_SCAN_TOKEN" \
          --form email="$COVERITY_SCAN_NOTIFICATION_EMAIL" \
          --form file=@"${COVERITY_ARCHIVE}" \
          --form version="$COVERITY_VERSION" \
          --form description="$COVERITY_DESCRIPTION" \
          "https://scan.coverity.com/builds"); then
    curl_status=0
else
    curl_status=$?
fi

response=$(cat "$response_file")
rm -f "$response_file"
{ print_on_gha "::endgroup::"; } 2>/dev/null

{ set +x; } &>/dev/null # Only reporting follows

if [ "$curl_status" -ne 0 ]; then
    error "Upload failed due to a network or curl error (exit code $curl_status)."
    echo "$response"
    exit 1
fi

echo "Response (HTTP $http_code): $response"
echo
echo

if grep -qF "Your build is already in the queue" <<< "$response"; then
    error "Upload skipped. A previous build is still being analyzed."
    exit 0
fi

if grep -qF "Access denied" <<< "$response"; then
    error "Access denied. Check the Coverity project name and token."
    exit 1
fi

case "$http_code" in
    2??)
        echo "Build successfully uploaded to Coverity." ;;
    429)
        error "Rate limit reached. Try again later." ;;
    5??)
        error "Server error (HTTP $http_code)."
        exit 1 ;;
    *)
        error "Upload failed with HTTP $http_code."
        exit 1 ;;
esac

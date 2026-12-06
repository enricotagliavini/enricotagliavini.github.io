#!/usr/bin/env bash
#
# release.sh — package a DNF repository and publish it as a GitHub release, in
# one step.
#
# Combines what used to be scripts/package-repo.sh and scripts/publish-release.sh
# into a single, single-purpose tool:
#
#   1. purge old RPMs from the INPUT repo dir with `dnf repomanage` (keep only
#      the newest version of each package). This modifies the input in place —
#      unless --dry-run (which only lists what would be removed, against the
#      staged copy) or the confirmation prompt is declined (see below)
#   2. stage a COPY of the (now purged) repo dir
#   3. reorganize the RPMs into the standard <repo>/$releasever/$basearch layout
#      (releasever + basearch parsed from each RPM name; only x86_64 is
#      published), split across three repos:
#        - ${REPO_NAME}            binaries
#        - ${REPO_NAME}-source     *.src.rpm
#        - ${REPO_NAME}-debuginfo  *-debuginfo- / *-debugsource-
#   4. regenerate repodata with createrepo_c for each versioned tree
#      (MUST — otherwise new RPMs are invisible to dnf); repodata sits at each
#      <repo>/$releasever/$basearch/ alongside the RPMs, referencing the
#      repo-relative $releasever/$basearch paths
#   5. verify each repo is a usable DNF repo (repomd.xml + >=1 .rpm)
#   6. write dist/<REPO_NAME>-<version>.tar.zst with the three repo dirs at
#      ARCHIVE ROOT (ai-custom-infra/…, ai-custom-infra-source/…, …) — the
#      archive-root layout is required because repomd.xml references
#      repo-relative paths
#   7. create the GitHub release ai-custom-infra-<version> with that tarball as
#      the asset; the release triggers .github/workflows/deploy.yml
#   8. delete the local tarball — on success OR failure (see cleanup below)
#
# Add --dry-run to stop after step 4 (repodata regenerated, layout verified)
# without writing the tarball or creating the release — no GitHub side effects,
# so you can inspect the result before publishing. In --dry-run the purge step
# (1) only lists what would be removed and runs against the staged copy, so the
# inspected layout is post-purge while the input is left untouched.
#
# The tarball is always generated (there is no "package without publishing" mode
# unless --dry-run is given), so cleanup is unconditional: an EXIT trap removes
# the tarball (and the temp staging dir) no matter how the script exits. A failed
# attempt simply re-runs from a fresh staged copy.
#
# Requirements: createrepo_c, zstd, tar (with zstd support), dnf (for
# `dnf repomanage`, used to purge old packages), git, gh (authenticated, e.g.
# via `gh auth login` or GH_TOKEN), gpg (for signing RPMs; required unless
# --dry-run).

# Signing flow (see the functions below): before the tarball is written, every
# staged RPM is signed with Enrico's OpenPGP key (id BA6964F5F824913C) via
# `rpmsign --addsign`. rpm-sign-key.pub is copied into each published repo dir so it
# ships in the archive and is served from <repo>/rpm-sign-key.pub (a stable URL,
# since the key never changes between releases — unlike the versioned
# $releasever/ tree), and it is embedded in the generated .repo file as gpgkey=
# alongside gpgcheck=1. The signing PRIVATE key must be unlocked/unencrypted and
# importable on the build host (default: your gpg keyring; or pass
# RPM_SIGN_SECRET_KEY). --dry-run stages the public key but skips signing, since
# it only previews the layout without writing the tarball.

set -euo pipefail

REPO_NAME="ai-custom-infra"
SITE_URL="https://enricotagliavini.github.io/repositories/ai-custom-infra"
# The three repos published under the archive root, in order.
REPOS=("$REPO_NAME" "${REPO_NAME}-source" "${REPO_NAME}-debuginfo")

# Project root (dir holding this scripts/), used for paths relative to here.
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# --- GPG signing (key id BA6964F5F824913C) ---
# RPMs are signed before the tarball is written so dnf clients can verify them
# with gpgcheck=1. The signing PRIVATE key must be importable on the build host:
#   - default: assume it is already imported into your gpg keyring, or
#   - set RPM_SIGN_SECRET_KEY to a .asc file, imported into a throwaway GNUPGHOME
#     (see setup_signing). The PUBLIC key (rpm-sign-key.pub) ships with every
#     archive and is embedded in the generated .repo file as gpgkey=.
SIGN_KEY="${RPM_SIGN_KEY:-BA6964F5F824913C}"
SIGN_PUBKEY="${ROOT}/rpm-sign-key.pub"
GNUPGHOME=""

# --- state (filled by parse_args) ---
repo_dir=""
version=""
notes=""
dry_run=0
force=0
stage_dir=""
tarball=""

# Print CLI help to stdout.
usage() {
  cat <<EOF
Usage: $(basename "$0") [options] <dnf-repo-dir> <version>

Package the DNF repository at <dnf-repo-dir>, publish it as the GitHub release
${REPO_NAME}-<version> (the tarball attached as the asset), then remove the
local tarball. This triggers .github/workflows/deploy.yml.

The RPMs are reorganized into the standard per-version layout
(\$releasever/\$basearch), split across three repos: ${REPO_NAME},
${REPO_NAME}-source (source RPMs) and ${REPO_NAME}-debuginfo (debuginfo/
debugsource). Only x86_64 is published.

Options:
  -n, --notes TEXT     release notes (default: "${REPO_NAME} DNF repository, version <version>.")
  --dry-run            stage, reorganize and index the repo, then stop without
                       writing the tarball or creating the release (no GitHub
                       side effects) — inspect the resulting layout first. The
                       purge step only lists what would be removed and leaves
                       the input untouched
  --force              for the purge step below, remove the old packages
                       without the confirmation prompt
  -h, --help           show this help and exit

The <dnf-repo-dir> is purged in place with `dnf repomanage` before it is staged
(only the newest version of each package is kept) — unless --dry-run, which
only lists what would be removed and leaves the input untouched, or the
confirmation prompt is declined. The local tarball is removed automatically
after the release is created — on success or failure.

Example:
  $(basename "$0") --dry-run f44 1.1.0
  $(basename "$0") f44 1.1.0
EOF
}

# Print an error to stderr and exit 1.
die() {
  echo "error: $*" >&2
  exit 1
}

# Remove the temp staging dir and the local tarball. Registered as an EXIT trap
# by stage_repo; `|| return 0` keeps the script's real exit status: under
# `set -e` a failing `[ -n ]` in an `&&` list would otherwise become the final
# exit code. Both paths are optional, so a missing stage_dir or tarball is fine.
cleanup() {
  [ -n "$stage_dir" ] && rm -rf -- "$stage_dir" || return 0
  [ -n "$tarball" ] && rm -f -- "$tarball" || return 0
  return 0
}

# Abort early if any required build tool is missing, with an install hint.
check_build_tools() {
  local dep
  for dep in createrepo_c zstd tar; do
    command -v "$dep" >/dev/null 2>&1 || die "$dep not found (dnf install $dep)"
  done
}

# gh must be authenticated; exercise the token gh will actually use
# (not `gh auth status`, which can fail on a stale unrelated credential).
check_gh() {
  gh api rate_limit >/dev/null 2>&1 \
    || die "gh is not authenticated (run: gh auth login, or export GH_TOKEN)"
}

# The version becomes part of the release tag and asset name, so keep it to
# characters that are safe in git refs and file names.
validate_version() {
  [[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] \
    || die "invalid version '$version' (allowed: letters, digits, . _ + -)"
}

# Purge old RPMs from <dir>, keeping only the newest version of each package.
# Uses `dnf repomanage -o -k 1`, which lists (never deletes) every package that
# is not the newest of its (name, arch) group; the listed paths are removed
# here. <prompt> is 1 to ask before deleting (original mode) or 0 to delete
# silently (copy mode, used by --dry-run on the throwaway staged copy). --force
# skips the prompt in original mode. <dir> is modified in place.
purge_old_rpms() {
  local dir="$1" prompt="$2"
  [ -d "$dir" ] || die "dir '$dir' not found"
  # Capture repomanage's list (stdout); a non-zero exit means dnf/repomanage
  # itself failed, which is fatal — distinct from "nothing to purge" (exit 0,
  # empty output).
  local to_purge
  to_purge=$(dnf repomanage -o -k 1 -- "$dir" 2>/dev/null) \
    || die "repomanage failed (is dnf installed?)"
  # Empty / whitespace-only output means nothing is older than a kept package.
  if [ -z "${to_purge//[[:space:]]/}" ]; then
    echo "repomanage: nothing to purge in '$dir'"
    return 0
  fi
  local count
  count=$(printf '%s\n' "$to_purge" | wc -l)
  count=$((count))
  echo "repomanage: $count old package(s) to remove (older than the newest per package):"
  printf '%s\n' "$to_purge" | sed 's/^/  /'
  # Ask before touching the caller's repo, unless --force. A read EOF
  # (non-interactive) is treated as a decline — safer than deleting.
  if [ "$prompt" -eq 1 ] && [ "$force" -ne 1 ]; then
    local answer
    if ! IFS= read -r -p "Purge those $count package(s) from '$dir'? [y/N] " answer; then
      die "aborted: no confirmation received; nothing was removed"
    fi
    case $answer in
      [Yy]|[Yy][Ee][Ss]) ;;
      *) die "aborted: nothing was removed" ;;
    esac
  fi
  # Remove only regular .rpm files (repomanage lists files, but guard against
  # any non-.rpm path it might ever emit).
  local n=0 path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case $path in
      *.rpm) : ;;
      *) continue ;;
    esac
    [ -f "$path" ] || continue
    if rm -f -- "$path"; then
      n=$((n + 1))
    else
      echo "  warning: could not remove '$path'" >&2
    fi
  done <<< "$to_purge"
  if [ "$prompt" -eq 0 ]; then
    echo "dry-run: purged the staging copy; the input '$repo_dir' was left untouched."
  else
    echo "purged $n package(s) from '$dir'."
  fi
}

# Copy the input repo into a fresh temp dir. Everything below operates on the
# copy. (The input may have been purged in place by purge_old_rpms before this
# call; this copy step itself never touches it.)
stage_repo() {
  [ -d "$repo_dir" ] || die "repo dir '$repo_dir' not found"
  stage_dir=$(mktemp -d)
  trap cleanup EXIT
  cp -a -- "$repo_dir/." "$stage_dir/input"
}

# Classify an RPM (by basename) into one of the three published repos,
# returning the repo directory name:
#   *.src.rpm                        -> ${REPO_NAME}-source
#   *-debuginfo- / *-debugsource-    -> ${REPO_NAME}-debuginfo
#   everything else                  -> ${REPO_NAME}
classify_rpm() {
  local rpm="$1"
  if [[ $rpm == *.src.rpm ]]; then
    echo "${REPO_NAME}-source"
  elif [[ $rpm == *-debuginfo-* || $rpm == *-debugsource-* ]]; then
    echo "${REPO_NAME}-debuginfo"
  else
    echo "$REPO_NAME"
  fi
}

# Extract $releasever from an RPM basename: the release tag (e.g. fc44) with a
# leading 'fc' stripped -> 44. Works for .src.rpm and binary RPMs alike.
extract_releasever() {
  local base="${1%.rpm}"
  local tag="${base%.*}"; tag="${tag##*.}"
  echo "${tag#fc}"
}

# Extract the arch field from an RPM basename: the last dotted field (e.g.
# x86_64), or 'src' for source RPMs, which have no arch.
extract_basearch() {
  local base="${1%.rpm}"
  echo "${base##*.}"
}

# Split the flat RPM tree into the three versioned repos, each laid out as
# <repo>/$releasever/$basearch/, then regenerate repodata for each. RPMs are
# classified by name (see classify_rpm); $releasever and $basearch are parsed
# from each name. Source RPMs are arch-independent and published under x86_64
# (where dnf's $basearch resolves). Only x86_64 is published; other arches are
# skipped with a warning so nothing silently disappears into an unpublished arch
# tree. The input copy is never modified.
reorganize() {
  local root="$stage_dir/repo"
  local rpm base repo arch releasever dest
  rm -rf -- "${REPOS[@]/#/$root/}"
  while IFS= read -r -d '' rpm; do
    base=$(basename -- "$rpm")
    repo=$(classify_rpm "$base")
    releasever=$(extract_releasever "$base")
    arch=$(extract_basearch "$base")
    # Source RPMs are arch-independent; publish under x86_64 (where dnf's
    # $basearch resolves) so the source repo is reachable via baseurl.
    [[ $repo == "${REPO_NAME}-source" ]] && arch="x86_64"
    if [[ $repo != "${REPO_NAME}-source" && $arch != x86_64 ]]; then
      echo "skip $base: basearch '$arch' (only x86_64 is published)" >&2
      continue
    fi
    dest="$root/$repo/$releasever/$arch"
    mkdir -p -- "$dest"
    cp -a -- "$rpm" "$dest/"
  done < <(find "$stage_dir/input" -name '*.rpm' -type f -print0)

  # Sign every staged RPM (binaries, source, debuginfo) with Enrico's GPG key,
  # then regenerate repodata once so the metadata carries the new signatures.
  # Always stage the public key (so you can inspect the archive in --dry-run);
  # signing itself needs the private key and is skipped for --dry-run. This runs
  # on the staged copy only — the caller's input is never touched here.
  publish_sign_key
  if [ "$dry_run" -ne 1 ]; then
    sign_rpms
  fi
  index_repos
}

# Full regenerate (not --update): deterministic output, no stale metadata files
# left behind, and stale package references (e.g. an RPM that was removed) are
# dropped. This project has no comps/updateinfo, so nothing is lost by
# regenerating from scratch. $1 is the repo dir to index.
regenerate_repodata() {
  local repo_dir="$1"
  rm -rf -- "$repo_dir/repodata"
  createrepo_c --general-compress-type=zstd "$repo_dir" >/dev/null
}

# Prepare GPG for signing: choose an isolated keyring when RPM_SIGN_SECRET_KEY
# points at an .asc (import it into a throwaway GNUPGHOME), otherwise reuse the
# caller's default keyring. Then confirm the secret key is actually available —
# a silent failure here would risk signing with the wrong or no key, so we fail
# loudly instead of producing an unsigned tarball.
setup_signing() {
  GNUPGHOME=""
  if [ -n "${RPM_SIGN_SECRET_KEY:-}" ] && [ -f "$RPM_SIGN_SECRET_KEY" ]; then
    GNUPGHOME=$(mktemp -d)
    export GNUPGHOME
    gpg --homedir "$GNUPGHOME" --import "$RPM_SIGN_SECRET_KEY" \
      || die "could not import signing key from '$RPM_SIGN_SECRET_KEY' (is it readable?)"
  fi
  # Confirm the private key exists and is of the expected type before we rely on it.
  gpg --list-secret-keys --with-colons "$SIGN_KEY" \
    | awk -F: '/^rec:/ {print $5; exit}' \
    | grep -q "^RSA:" \
      || die "signing key ${SIGN_KEY} not found as a secret key (check RPM_SIGN_SECRET_KEY / your gpg keyring)"
}

# Sign every staged RPM with Enrico's OpenPGP key. On rpm v6 signing lives in
# the `rpmsign` front-end: `rpmsign --addsign` inserts a new OpenPGP signature
# in place (the payload is not rewritten), so repodata must be regenerated
# afterwards (see index_repos) — otherwise the signature is not carried in the
# metadata dnf reads. `--key-id` selects the key; the keyring is $GNUPGHOME,
# i.e. the caller's default keyring when unset, or the throwaway keyring that
# setup_signing exports when RPM_SIGN_SECRET_KEY is set. The legacy `rpm
# --addsig` / `__gpg_name` options no longer exist in rpm v6, so they are not
# used. Skipped under --dry-run, since that mode previews the layout without
# needing the private key. If any RPM fails to sign (e.g. the private key is not
# imported/unlocked), print the error once and abort the release — never publish
# an unsigned tarball. Runs on the staged copy only; the caller's input is never
# touched.
sign_rpms() {
  local rpm base
  while IFS= read -r -d '' rpm; do
    base=$(basename -- "$rpm")
    if rpmsign --key-id "${SIGN_KEY}" --addsign "$rpm" 2>/dev/null; then
      :
    else
      die "could not sign '$base' (is the signing key available?) — aborting without creating a release"
    fi
  done < <(find "$stage_dir/repo" -name '*.rpm' -type f -print0)
}

# Copy the public key into each published repo dir so it ships inside the
# archive and is served from <repo>/rpm-sign-key.pub (a stable URL independent
# of $releasever, unlike the versioned tree). Runs even under --dry-run so you
# can inspect the archive before publishing.
publish_sign_key() {
  local repo
  for repo in "${REPOS[@]}"; do
    mkdir -p -- "$stage_dir/repo/$repo"
    cp -f -- "$SIGN_PUBKEY" "$stage_dir/repo/$repo/rpm-sign-key.pub" \
      || die "could not copy rpm-sign-key.pub into '$repo' (missing $SIGN_PUBKEY?)"
  done
}

# Regenerate repodata for every versioned leaf tree so the freshly added
# signatures (from sign_rpms) land in the metadata dnf reads. Each
# <repo>/$releasever/$basearch/ leaf holds only RPMs, and createrepo_c places
# repodata/ alongside them (one repomd.xml per leaf). Runs on the staged copy
# only; the caller's input is never touched.
index_repos() {
  local leaf
  for leaf in "$stage_dir/repo"/*/*/*/; do
    [ -d "$leaf" ] || continue
    regenerate_repodata "$leaf"
  done
}

# Fail if any repo is not a usable DNF repo: each must have repomd.xml (one per
# <repo>/$releasever/$basearch/, since repodata now sits alongside the RPMs)
# and at least one .rpm.
verify_repos() {
  local repo repomd_count rpm_count
  for repo in "${REPOS[@]}"; do
    repomd_count=$(find "$stage_dir/repo/$repo" -name repomd.xml -type f | wc -l)
    [ "$repomd_count" -ge 1 ] \
      || die "$repo: createrepo_c did not produce repomd.xml (expected one per <repo>/\$releasever/\$basearch/)"
    rpm_count=$(find "$stage_dir/repo/$repo" -name '*.rpm' -type f | wc -l)
    [ "$rpm_count" -ge 1 ] \
      || die "$repo: no .rpm files — nothing classified into it (check names?)"
    echo "  $repo: $rpm_count RPMs"
  done
}

# Let the user eyeball the archive layout: the top-level entries must be the
# three repo directories (ai-custom-infra/…), not a wrapper dir.
print_top_level_entries() {
  echo "top-level archive entries:"
  zstd -dc "$tarball" | tar -t | grep -vE '^\./$' | sed 's|^\./||' | cut -d/ -f1 | sort -u | sed 's/^/  /'
}

# Write dist/<REPO_NAME>-<version>.tar.zst. The final "." is what puts the three
# repo dirs at the ARCHIVE ROOT (mandatory — see header comment).
write_tarball() {
  local root
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  tarball="$root/dist/${REPO_NAME}-${version}.tar.zst"
  mkdir -p "$(dirname -- "$tarball")"
  tar --zstd -cf "$tarball" -C "$stage_dir/repo" .
  echo "wrote $tarball ($(du -h "$tarball" | cut -f1))"
  print_top_level_entries
}

# True if a release with this tag already exists. Release tags are unique, so an
# update always requires a new version (this is the hard error in main(), hit
# before packaging so an already-published version never produces a tarball).
release_exists() {
  gh release view "${REPO_NAME}-${version}" >/dev/null 2>&1
}

# Create the release with the tarball as the only asset, tagged at a fresh
# marker commit (see note below) so the deploy lands on a never-used SHA.
#
# Why a marker commit: GitHub Pages caches a deployment per commit SHA and
# skips a redeploy for a SHA it already served. A release that targets main's
# HEAD re-deploys that already-served SHA, so Pages no-ops and the new RPMs
# never go live. `git commit-tree` builds a new commit object with the exact
# same tree as the current HEAD (identical site content) but a unique SHA;
# tagging the release at it forces Pages to rebuild. The marker is a bare
# commit (no branch), so main's history stays clean — git pushes it alongside
# the tag, keeping it reachable for the workflow's checkout.
create_release() {
  local marker_sha
  marker_sha=$(git commit-tree HEAD^{tree} -m "release marker: ${REPO_NAME}-${version}")
  # Push the marker first: --target resolves the SHA server-side, and an
  # unpushed commit is what caused the 422 "target_commitish is invalid". The
  # marker is a bare commit (no branch), so it can only be pushed via a ref
  # pointing at it — use the release tag, which also becomes this release's git
  # tag (matching releases 1.0.x).
  git tag "${REPO_NAME}-${version}" "$marker_sha" >/dev/null
  if ! git push origin "${REPO_NAME}-${version}"; then
    # The push failed before anything was published, so drop the local tag —
    # `git tag -d` (not `rm -f`, which cannot touch a ref). This also drops its
    # now-orphaned marker commit. On success below we leave it in place, so
    # this release stays cleanly re-runnable with the same version after a
    # retry that eventually pushes.
    git tag -d "${REPO_NAME}-${version}" >/dev/null \
      || die "could not delete stale local tag '${REPO_NAME}-${version}' — aborting before publishing"
    die "could not push release marker/tag '${REPO_NAME}-${version}' — aborting before publishing"
  fi

  gh release create "${REPO_NAME}-${version}" \
    --title "${REPO_NAME} ${version}" \
    --target "$marker_sha" \
    --notes "${notes:-${REPO_NAME} DNF repository, version ${version}.}" \
    "$tarball"
}

# Parse CLI arguments. `eval set -- "$parsed"` is the standard getopt idiom:
# it replaces the positional parameters with getopt's normalized output
# (options first, then "--", then the remaining positional arguments).
parse_args() {
  local script_name parsed
  script_name=$(basename "$0")
  parsed=$(getopt -o n:h --long notes:,help,dry-run,force -n "$script_name" -- "$@") \
    || { usage >&2; exit 2; }
  eval set -- "$parsed"
  while true; do
    case $1 in
      -n|--notes) notes=$2; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --force) force=1; shift ;;
      -h|--help) usage; exit 0 ;;
      --) shift; break ;;
      *) die "internal error: unhandled option '$1'" ;;
    esac
  done
  [ $# -eq 2 ] || { usage >&2; exit 2; }
  repo_dir=$1
  version=$2
}

main() {
  parse_args "$@"
  validate_version
  check_build_tools
  if [ "$dry_run" -ne 1 ]; then
    check_gh
    # Fail fast if the tag already exists, before staging or packaging.
    if release_exists; then
      die "release '${REPO_NAME}-${version}' already exists — use a new version"
    fi
  fi
  if [ "$dry_run" -eq 1 ]; then
    # Purge the staged copy (not the input) so --dry-run has no side effects on
    # the user's repo yet still shows a post-purge layout.
    stage_repo
    purge_old_rpms "$stage_dir/input" 0
  else
    # Purge the input in place (newest version per package kept), then stage it.
    purge_old_rpms "$repo_dir" 1
    stage_repo
  fi
  reorganize
  verify_repos
  if [ "$dry_run" -eq 1 ]; then
    echo
    echo "dry-run: skipped tarball + release. Resulting repo layout:"
    ( cd "$stage_dir/repo" && find "${REPOS[@]}" -type f \( -name '*.rpm' -o -name repomd.xml \) | sort | sed 's/^/  /' )
    return 0
  fi
  write_tarball
  create_release
  echo
  echo "release ${REPO_NAME}-${version} created; the pipeline is deploying the site now."
  echo "verify in a few minutes:"
  echo "  curl -fsS ${SITE_URL}/repodata/repomd.xml"
}

# Run only when executed directly, so the purge logic can be sourced and tested
# in isolation.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

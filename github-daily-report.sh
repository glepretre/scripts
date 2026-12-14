#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./github-daily-report.sh
#   ./github-daily-report.sh 2026-08-19
#
# Dependencies:
#   gh
#   jq
#   GNU date
#
# Private repositories require an authenticated gh token with access to them.
#
# For classic PATs, "repo" is normally sufficient.

DAY="${1:-$(date +%F)}"

# ---------------------------------------------------------------------------
# Dependencies / authentication
# ---------------------------------------------------------------------------

for cmd in gh jq date; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Missing dependency: $cmd" >&2
    exit 1
  }
done

gh auth status >/dev/null 2>&1 || {
  echo "gh is not authenticated. Run: gh auth login" >&2
  exit 1
}

if ! date -d "$DAY" +%F >/dev/null 2>&1; then
  echo "Invalid date: $DAY (expected YYYY-MM-DD)" >&2
  exit 1
fi

LOGIN="$(gh api user --jq .login)"

# ===========================================================================
# Date ranges
# ===========================================================================
#
# IMPORTANT:
#
# We intentionally use TWO different date ranges.
#
# 1. PROFILE_FROM / PROFILE_TO
#
#    Used for GitHub contributionsCollection.
#    This identifies the contribution DAY as displayed by GitHub.
#
# 2. DETAIL_FROM / DETAIL_TO
#
#    Used for commit searches and details, creation searches and comment filtering.
#
#    GitHub uses timezone information from the original Git commit timestamp
#    when assigning a commit to a contribution day.
#
#    REST API timestamps, however, are returned normalized to UTC.
#
#    Example:
#
#      Git author timestamp:
#        2026-08-20 00:04:32 +0200
#
#      REST API:
#        2026-08-19T22:04:32Z
#
#    Therefore REST resolution must use the local day's boundaries converted
#    to UTC, while GraphQL contribution counting must NOT use those boundaries.
# ===========================================================================

PROFILE_FROM="${DAY}T00:00:00Z"
PROFILE_TO="${DAY}T23:59:59Z"

NEXT_DAY="$(date -d "$DAY +1 day" +%F)"

DETAIL_FROM_LOCAL="$(
  date -d "$DAY 00:00:00" --iso-8601=seconds
)"

DETAIL_TO_LOCAL="$(
  date -d "$NEXT_DAY 00:00:00" --iso-8601=seconds
)"

DETAIL_FROM="$(
  date -u -d "$DETAIL_FROM_LOCAL" +'%Y-%m-%dT%H:%M:%SZ'
)"

DETAIL_TO="$(
  date -u -d "$DETAIL_TO_LOCAL" +'%Y-%m-%dT%H:%M:%SZ'
)"

# GitHub search ranges include both endpoints.
DETAIL_LAST="$(date -u -d "$DETAIL_TO_LOCAL -1 second" +'%Y-%m-%dT%H:%M:%SZ')"
DETAIL_RANGE="${DETAIL_FROM}..${DETAIL_LAST}"

# ---------------------------------------------------------------------------
# GraphQL: profile contributions
# ---------------------------------------------------------------------------

QUERY='
query($from: DateTime!, $to: DateTime!) {
  viewer {
    login

    contributionsCollection(from: $from, to: $to) {
      totalPullRequestReviewContributions

      commitContributionsByRepository(maxRepositories: 100) {
        repository {
          nameWithOwner
          isPrivate

          defaultBranchRef {
            name
          }

          ghPages: ref(qualifiedName: "refs/heads/gh-pages") {
            name
          }
        }
      }

      pullRequestReviewContributions(first: 100) {
        nodes {
          occurredAt

          repository {
            nameWithOwner
          }

          pullRequest {
            number
            title
            url

            author {
              login
            }
          }

          pullRequestReview {
            state
            submittedAt
            url
          }
        }
      }
    }

    issueComments(
      first: 100
      orderBy: {
        field: UPDATED_AT
        direction: DESC
      }
    ) {
      nodes {
        createdAt
        url
        bodyText

        repository {
          nameWithOwner
        }

        issue {
          number
          title
          url
        }

        pullRequest {
          number
          title
          url
        }
      }
    }
  }
}
'

DATA="$(
  gh api graphql \
    -f query="$QUERY" \
    -f from="$PROFILE_FROM" \
    -f to="$PROFILE_TO"
)"

printf '# GitHub report — %s — @%s\n\n' "$DAY" "$LOGIN"

# ===========================================================================
# Commits
# ===========================================================================

printf '## Commits\n\n'

# Search finds commits in accessible private repositories even when the profile
# only reports anonymous contributions. It only indexes default branches.
SEARCH_COMMITS="$(
  gh search commits \
    --author "$LOGIN" \
    --author-date "$DETAIL_RANGE" \
    --limit 1000 \
    --json sha,commit,repository,url
)"

# Keep resolving the default and gh-pages branches of repositories identified
# by the profile, including commits that search has not indexed.
PROFILE_COMMITS="$(
  while IFS=$'\t' read -r repo is_private branch; do
    if ! gh api \
      --paginate \
      -X GET \
      "repos/$repo/commits" \
      -f sha="$branch" \
      -f author="$LOGIN" \
      -f since="$DETAIL_FROM" \
      -f until="$DETAIL_LAST" \
      -F per_page=100 \
    | jq -c \
        --arg repo "$repo" --argjson private "$is_private" \
        --arg from "$DETAIL_FROM" --arg to "$DETAIL_TO" '
        .[]
        | select(.commit.author.date >= $from and .commit.author.date < $to)
        | {
            sha, commit, url: .html_url,
            repository: {fullName: $repo, isPrivate: $private}
          }
      '
    then
      printf 'Warning: failed to resolve commits for %s on branch %s\n' \
        "$repo" "$branch" >&2
    fi
  done < <(
    jq -r '
      .data.viewer.contributionsCollection.commitContributionsByRepository[]
      | .repository as $repo
      | [$repo.defaultBranchRef.name, $repo.ghPages.name] | unique[]
      | select(. != null)
      | [$repo.nameWithOwner, $repo.isPrivate, .]
      | @tsv
    ' <<<"$DATA"
  )
)"

COMMITS="$(
  jq -s '.[0] + .[1:] | unique_by([.repository.fullName, .sha])' \
    <<<"$SEARCH_COMMITS"$'\n'"$PROFILE_COMMITS"
)"
COMMIT_COUNT="$(jq 'length' <<<"$COMMITS")"

if (( COMMIT_COUNT == 0 )); then
  printf '_None._\n\n'
else
  jq -r '
    def author_time:
      .commit.author.date
      | capture("^(?<time>.{19})(?:Z|(?<sign>[+-])(?<hour>[0-9]{2}):(?<minute>[0-9]{2}))$")
      | ((.time + "Z") | fromdateiso8601) -
        (((.hour // "0" | tonumber) * 60 + (.minute // "0" | tonumber)) * 60
         * (if .sign == "-" then -1 else 1 end));

    group_by(.repository.fullName)[]
    | (.[0].repository | if .isPrivate then " [private]" else "" end) as $private_label
    | "### \(.[0].repository.fullName) — \(length) commit(s)\($private_label)\n",
      (sort_by(author_time)[]
       | "- `\(.sha[0:7])` \(.commit.message | split("\n")[0]) — \(.url)"),
      ""
  ' <<<"$COMMITS"
fi

# ===========================================================================
# Pull requests created
# ===========================================================================

printf '## Pull requests created\n\n'

PR_CREATED="$(
  gh search prs \
    --author "$LOGIN" \
    --created "$DETAIL_RANGE" \
    --sort created \
    --order asc \
    --limit 1000 \
    --json repository,number,title,url
)"

if [[ "$(jq 'length' <<<"$PR_CREATED")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]
    | "- \(.repository.nameWithOwner)#\(.number) — \(.title)\n  \(.url)"
  ' <<<"$PR_CREATED"

  printf '\n'

fi

# ===========================================================================
# Pull request reviews
# ===========================================================================

printf '## Pull request reviews\n\n'

REVIEWS="$(
  jq \
    '.data.viewer.contributionsCollection.pullRequestReviewContributions.nodes' \
    <<<"$DATA"
)"

if [[ "$(jq 'length' <<<"$REVIEWS")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]
    | "- [\(.pullRequestReview.state)] \(.repository.nameWithOwner)#\(.pullRequest.number) — \(.pullRequest.title)\n  \(.pullRequestReview.url // .pullRequest.url)"
  ' <<<"$REVIEWS"

  printf '\n'

fi

# ===========================================================================
# My pull requests merged
#
# PR authored by me whose merge date is DAY.
# ===========================================================================

printf '## My pull requests merged\n\n'

MERGED_PRS="$(
  gh search prs \
    --author "$LOGIN" \
    --merged-at "$DAY" \
    --limit 100 \
    --json repository,number,title,url
)"

if [[ "$(jq 'length' <<<"$MERGED_PRS")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]
    | "- \(.repository.nameWithOwner)#\(.number) — \(.title)\n  \(.url)"
  ' <<<"$MERGED_PRS"

  printf '\n'

fi

# ===========================================================================
# Issues created
# ===========================================================================

printf '## Issues created\n\n'

ISSUES_CREATED="$(
  gh search issues \
    --author "$LOGIN" \
    --created "$DETAIL_RANGE" \
    --sort created \
    --order asc \
    --limit 1000 \
    --json repository,number,title,url
)"

if [[ "$(jq 'length' <<<"$ISSUES_CREATED")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]
    | "- \(.repository.nameWithOwner)#\(.number) — \(.title)\n  \(.url)"
  ' <<<"$ISSUES_CREATED"

  printf '\n'

fi

# ===========================================================================
# My issues closed
#
# Issue authored by me whose close date is DAY.
# ===========================================================================

printf '## My issues closed\n\n'

CLOSED_ISSUES="$(
  gh search issues \
    --author "$LOGIN" \
    --closed "$DAY" \
    --limit 100 \
    --json repository,number,title,url
)"

if [[ "$(jq 'length' <<<"$CLOSED_ISSUES")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]
    | "- \(.repository.nameWithOwner)#\(.number) — \(.title)\n  \(.url)"
  ' <<<"$CLOSED_ISSUES"

  printf '\n'

fi

# ===========================================================================
# Issue / PR comments
#
# Comments are not contribution graph objects, so use the local day's actual
# time boundaries converted to UTC.
# ===========================================================================

printf '## Comments\n\n'

COMMENTS="$(
  jq \
    --arg from "$DETAIL_FROM" \
    --arg to "$DETAIL_TO" \
    '[
      .data.viewer.issueComments.nodes[]
      | select(
          .createdAt >= $from
          and
          .createdAt < $to
        )
    ]' \
    <<<"$DATA"
)"

if [[ "$(jq 'length' <<<"$COMMENTS")" -eq 0 ]]; then

  printf '_None._\n\n'

else

  jq -r '
    .[]

    | (
        .bodyText
        | gsub("[\r\n]+"; " ")
        | if length > 120
          then .[0:117] + "..."
          else .
          end
      ) as $body

    | if .pullRequest then
        "- PR comment: \(.repository.nameWithOwner)#\(.pullRequest.number) — \($body)\n  \(.url)"
      else
        "- Issue comment: \(.repository.nameWithOwner)#\(.issue.number) — \($body)\n  \(.url)"
      end
  ' <<<"$COMMENTS"

  printf '\n'

fi

# ===========================================================================
# Summary
# ===========================================================================

printf '## Summary\n\n'

printf -- '- Commits: %s\n' "$COMMIT_COUNT"

printf -- '- PRs created: %s\n' \
  "$(jq 'length' <<<"$PR_CREATED")"

printf -- '- PR reviews: %s\n' \
  "$(
    jq -r \
      '.data.viewer.contributionsCollection.totalPullRequestReviewContributions' \
      <<<"$DATA"
  )"

printf -- '- PRs merged (authored by me): %s\n' \
  "$(jq 'length' <<<"$MERGED_PRS")"

printf -- '- Issues created: %s\n' \
  "$(jq 'length' <<<"$ISSUES_CREATED")"

printf -- '- Issues closed (authored by me): %s\n' \
  "$(jq 'length' <<<"$CLOSED_ISSUES")"

printf -- '- Comments: %s\n' \
  "$(jq 'length' <<<"$COMMENTS")"

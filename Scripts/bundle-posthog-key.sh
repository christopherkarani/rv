#!/usr/bin/env bash
# Writes the PostHog project key from RV_POSTHOG_API_KEY into
# AnalyticsCredentials.bundledAPIKey before a release build. Open trees keep
# the key empty (no analytics); only the release workflow runs this.
# A missing key leaves analytics off and says so; a malformed one fails.
set -euo pipefail
file="Sources/RVAnalytics/AnalyticsCredentials.swift"
key="${RV_POSTHOG_API_KEY:-}"
if [[ -z "$key" ]]; then
  echo "::warning::RV_POSTHOG_API_KEY is not set: this release sends no analytics"
  exit 0
fi
if [[ ! "$key" =~ ^phc_[A-Za-z0-9]{20,80}$ ]]; then
  echo "bundle-posthog-key: RV_POSTHOG_API_KEY is not a PostHog project key (phc_…)" >&2
  exit 1
fi
grep -q 'public static let bundledAPIKey = ""' "$file" || {
  echo "bundle-posthog-key: bundledAPIKey line not found in $file" >&2
  exit 1
}
sed -i.bak "s/public static let bundledAPIKey = \"\"/public static let bundledAPIKey = \"$key\"/" "$file"
rm -f "$file.bak"
grep -q "bundledAPIKey = \"phc_" "$file"
echo "bundle-posthog-key: release build carries the PostHog project key"

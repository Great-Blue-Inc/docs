#!/usr/bin/env bash
# Turn off (or back on) the active scheduled flows in a SANDBOX. Run by hand.
#   sandbox-flows.sh -o <alias> [--dry-run] [--yes]
#   sandbox-flows.sh -o <alias> --restore <saved.json>
# Refuses to do anything unless the org is a sandbox (Organization.IsSandbox).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
API=v62.0
# Flows that always stay on (DeveloperName).
KEEP_ON=("Scheduled_Delete_Talent_History_Records_After_30_Days")
export SF_HIDE_RELEASE_NOTES=true SF_DISABLE_AUTOUPDATE=true

usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
die() { echo "ERROR: $*" >&2; exit 1; }

ORG=""; DRY=0; YES=0; RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o|--target-org) ORG="${2:-}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --restore) RESTORE="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done
[ -n "$ORG" ] || usage
command -v jq >/dev/null || die "jq is required"

# --- guard: first call, always ---
org_json=$(sf data query -o "$ORG" --json -q "SELECT Id, Name, IsSandbox FROM Organization" 2>/dev/null) \
  || die "could not query org '$ORG' (is it authorized?)"
ORG_ID=$(jq -r '.result.records[0].Id // empty' <<<"$org_json")
IS_SBX=$(jq -r '.result.records[0].IsSandbox' <<<"$org_json")
[ -n "$ORG_ID" ] || die "could not read the org id for '$ORG'"
if [ "$IS_SBX" != "true" ]; then
  echo "REFUSED: '$ORG' ($ORG_ID) is not a sandbox (IsSandbox=$IS_SBX). Nothing was changed." >&2
  exit 3
fi
echo "Org: $ORG ($ORG_ID), IsSandbox=true"

tooling() { sf data query -o "$ORG" --use-tooling-api --json -q "$1" 2>/dev/null; }

# The only write: set a flow's active version (0 = off).
set_active_version() { # flowDefinitionId version
  [ -n "${SANDBOX_FLOWS_WRITE_LOG:-}" ] && echo "PATCH $1 $2" >> "$SANDBOX_FLOWS_WRITE_LOG"
  local out
  out=$(sf api request rest -o "$ORG" -X PATCH "/services/data/$API/tooling/sobjects/FlowDefinition/$1" \
        --body "{\"Metadata\":{\"activeVersionNumber\":$2}}" 2>&1) || { echo "  failed: $out" >&2; return 1; }
  grep -q '"errorCode"' <<<"$out" && { echo "  failed: $out" >&2; return 1; }
  return 0
}

# Active scheduled flows (not from managed packages), with active version numbers.
# Prints JSON array: [{developerName,label,flowDefinitionId,activeVersionNumber}]
active_scheduled() {
  local fdv names ids
  fdv=$(sf data query -o "$ORG" --json -q "SELECT ApiName, Label, DurableId FROM FlowDefinitionView WHERE ProcessType = 'AutoLaunchedFlow' AND TriggerType = 'Scheduled' AND IsActive = true AND NamespacePrefix = null ORDER BY ApiName" 2>/dev/null) \
    || die "flow query failed"
  ids=$(jq -r '[.result.records[].DurableId|"'"'"'\(.)'"'"'"]|join(",")' <<<"$fdv")
  [ -n "$ids" ] || { echo "[]"; return; }
  vers=$(tooling "SELECT Id, ActiveVersion.VersionNumber FROM FlowDefinition WHERE Id IN ($ids)") || die "version query failed"
  jq -n --argjson f "$fdv" --argjson v "$vers" '
    ($v.result.records|map({key:.Id[0:15],value:.ActiveVersion.VersionNumber})|from_entries) as $m
    | [$f.result.records[] | {developerName:.ApiName, label:.Label, flowDefinitionId:.DurableId,
        activeVersionNumber:$m[.DurableId[0:15]]}]'
}

print_still_active() {
  echo "Still active scheduled flows:"
  active_scheduled | jq -r '.[]|"  \(.developerName) (v\(.activeVersionNumber))"'
}

# --- restore ---
if [ -n "$RESTORE" ]; then
  [ -f "$RESTORE" ] || die "file not found: $RESTORE"
  saved_org=$(jq -r .orgId "$RESTORE")
  [ "$saved_org" = "$ORG_ID" ] || die "saved file is for org $saved_org, not $ORG_ID"
  echo "Restoring from $RESTORE:"
  fails=0
  while IFS=$'\t' read -r id ver name; do
    echo "  $name -> v$ver"
    set_active_version "$id" "$ver" || fails=$((fails+1))
  done < <(jq -r '.flows[]|[.flowDefinitionId,.activeVersionNumber,.developerName]|@tsv' "$RESTORE")
  print_still_active
  [ "$fails" -eq 0 ] || die "$fails flow(s) failed to restore"
  exit 0
fi

# --- list, save, confirm, turn off ---
all=$(active_scheduled)
keep_json=$(printf '%s\n' "${KEEP_ON[@]}" | jq -R . | jq -s .)
off=$(jq --argjson k "$keep_json" '[.[]|select(.developerName as $n|$k|index($n)|not)]' <<<"$all")
kept=$(jq --argjson k "$keep_json" '[.[]|select(.developerName as $n|$k|index($n))]' <<<"$all")

echo "Active scheduled flows to turn off: $(jq length <<<"$off")"
jq -r '.[]|"  \(.developerName) (v\(.activeVersionNumber))  \(.label)"' <<<"$off"
echo "Keep on (not changed):"
jq -r '.[]|"  \(.developerName) (v\(.activeVersionNumber))"' <<<"$kept"

ts=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$HERE/saved"
file="$HERE/saved/$ORG_ID-$ts.json"
jq -n --arg org "$ORG_ID" --arg alias "$ORG" --arg ts "$ts" --argjson f "$off" \
  '{orgId:$org, orgAlias:$alias, savedAt:$ts, flows:$f}' > "$file" || die "could not write $file"
echo "Saved: saved/$(basename "$file")"

if [ "$(jq length <<<"$off")" -eq 0 ]; then echo "Nothing to turn off."; exit 0; fi
if [ "$DRY" -eq 1 ]; then echo "Dry run: nothing changed."; exit 0; fi
if [ "$YES" -ne 1 ]; then
  read -r -p "Turn off these $(jq length <<<"$off") flows in $ORG? [y/N] " a
  [[ "$a" =~ ^[Yy]$ ]] || { echo "Cancelled. Nothing changed."; exit 0; }
fi

fails=0
while IFS=$'\t' read -r id name; do
  echo "  turning off $name"
  set_active_version "$id" 0 || fails=$((fails+1))
done < <(jq -r '.[]|[.flowDefinitionId,.developerName]|@tsv' <<<"$off")
print_still_active
echo "To turn them back on: $0 -o $ORG --restore $file"
[ "$fails" -eq 0 ] || die "$fails flow(s) failed to turn off"

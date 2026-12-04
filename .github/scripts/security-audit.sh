#!/usr/bin/env bash
# Runs the security scanners over this repository and writes one Markdown report.
#
#   security-audit.sh pr <base-commit>   only what the checked-out tree adds on top of <base-commit>
#   security-audit.sh full               everything: the whole tree and the whole history
#
# Scanners, each needed on PATH along with git and jq:
#   gitleaks      credentials committed to the repository
#   osv-scanner   dependencies with a published vulnerability (reads the lockfiles)
#   semgrep       risky code patterns
#   zizmor        unsafe GitHub Actions workflows
#
# Environment (all optional):
#   AUDIT_OUT              directory for the report and the raw scanner output (default: a temp
#                          dir). `unscanned.tsv` there lists what semgrep did not finish, as
#                          `path<TAB>rule`, with `*` for a file no rule finished.
#   AUDIT_SCANNERS         which of "secrets deps code workflows" to run (default: all four)
#   AUDIT_ENFORCE          "true" makes high-severity findings from EVERY scanner block the pull
#                          request. A scanner name ("workflows") or a comma-separated list
#                          ("secrets,workflows") enforces only those, which is how one scanner can
#                          be made blocking before the others are trusted. A leaked secret fails a
#                          `pr` run regardless.
#   AUDIT_QUIET            "true" prints the count per scanner and not the findings, for a run
#                          whose log is public. The full report is still written to AUDIT_OUT.
#   AUDIT_HISTORY_SINCE    `full` only: scan history after this commit instead of all of it
#   AUDIT_CODE_TARGETS     `full` only: file listing the paths semgrep scans, one per line
#   AUDIT_GITHUB_TOKEN     token for zizmor, which looks up the actions a workflow references.
#                          It is removed from the environment before any scanner starts and
#                          handed to zizmor alone. Run this from a job whose token is read-only.
#   AUDIT_CODE_RULES       semgrep configuration (default: the registry's `p/default`)
#   AUDIT_PREVIOUS_SARIF   `full` only: the semgrep results the last run published, as SARIF
#   AUDIT_PREVIOUS_REPORT  `full` only: the same, given as the last report this script wrote
#
# A `full` run that is told what the last run reported checks each of those findings against
# what semgrep did not finish this time. One that sits in an unfinished file has not been
# shown to be fixed, unless this run reports that very finding again. It goes to
# `unverified.tsv` and into the report under "Not verified this run", for the caller to keep
# instead of dropping. Given the last results as SARIF the script keeps them itself: it adds
# them to `semgrep.sarif` in AUDIT_OUT, so that publishing that file in place of the last
# one drops no finding the scan could not check. See `unverified_code_findings`.
#
# Every semgrep result of a `full` run carries a fingerprint in `semgrep.sarif`, made from
# the code it matched, which is what tells one published finding from another: see
# `fingerprint_results`.
#
# Exit status: 0 nothing blocks, 1 a blocking finding in a `pr` run, 2 the audit could not be
# completed. A scanner that fails, a workflow or lockfile that cannot be read and a bad
# argument all exit 2: a scan that did not happen must never read as "no findings". The one
# partial result that does not stop the run is semgrep failing to parse or finish a file;
# those files are listed in the report under "Not fully scanned". A `full` run never exits 1:
# it is an inventory, and the caller publishes the report.
#
# The same file lives in `core`, `auris-ios` and `auris-android`; keep the three identical.

set -Eeuo pipefail

die() {
  echo "security-audit: $*" >&2
  exit 2
}
# Anything that fails outside an explicit check is also "could not be completed".
trap 'die "failed at line $LINENO"' ERR

mode=${1:-}
base=${2:-}
case "$mode" in
  pr) [ -n "$base" ] || die "pr mode needs the base commit" ;;
  full) ;;
  *) die "usage: security-audit.sh pr <base-commit> | full" ;;
esac

root=$(git rev-parse --show-toplevel)
cd "$root"
out=${AUDIT_OUT:-$(mktemp -d)}
mkdir -p "$out"
scanners=${AUDIT_SCANNERS:-secrets deps code workflows}
tab=$(printf '\t')
enabled() { case " $scanners " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
# A misspelt name would otherwise switch its scanner off and the run would report 0 findings.
[ -n "${scanners// /}" ] || die "AUDIT_SCANNERS names no scanner"
for name in $scanners; do
  case "$name" in
    secrets | deps | code | workflows) ;;
    *) die "AUDIT_SCANNERS: unknown scanner '$name'" ;;
  esac
done

# A misspelt scanner name here would silently enforce nothing, and a gate that enforces nothing
# looks exactly like a gate that passes. Split on commas -- deleting them would join the names
# into one word -- and accept the two values `enforces()` reads as "nothing": false and empty.
if [ -n "${AUDIT_ENFORCE:-}" ]; then
  IFS=',' read -r -a enforced_names <<< "$AUDIT_ENFORCE"
  for name in "${enforced_names[@]}"; do
    case "$name" in
      secrets | deps | code | workflows) ;;
      # `true` and `false` mean every scanner and none, so they are whole settings, not members
      # of a list: `true,code` would otherwise pass here and then enforce only `code`.
      true | false)
        [ "${#enforced_names[@]}" -eq 1 ] ||
          die "AUDIT_ENFORCE: '$name' cannot be combined with other scanners" ;;
      *) die "AUDIT_ENFORCE: unknown scanner '$name' (use true, false, or a comma-separated scanner list)" ;;
    esac
  done
fi

# Read by earlier versions of this script, as a list of the findings that were open. A caller
# that still passes it expects them to be kept, and they would not be.
[ -z "${AUDIT_PREVIOUS:-}" ] || die "AUDIT_PREVIOUS is no longer read: pass the last results as AUDIT_PREVIOUS_SARIF"

# Out of the environment before anything else runs, so that no scanner but zizmor inherits it.
lookup_token=${AUDIT_GITHUB_TOKEN:-}
unset AUDIT_GITHUB_TOKEN

# A SARIF file with no result, for a scanner that had nothing to scan.
empty_sarif() {
  printf '{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"%s","rules":[]}},"results":[]}]}\n' "$1" > "$2"
}

# A `pr` run compares against the base commit's tree for the two scanners that cannot do it
# themselves (osv-scanner, zizmor). gitleaks takes a commit range and semgrep a baseline commit.
base_tree=""
if [ "$mode" = pr ]; then
  base=$(git rev-parse --verify --quiet "$base^{commit}") || die "base commit not found"
  if enabled deps || enabled workflows; then
    base_tree="$out/base"
    git worktree add --quiet --detach "$base_tree" "$base"
    trap 'git worktree remove --force "$base_tree" 2>/dev/null || true' EXIT
  fi
fi

# Every scanner ends as rows of `key<TAB>severity<TAB>Markdown line`. The key identifies a finding
# without its line number, so a finding that only moved is not new. `severity` is "high" or "-".

# The first line of a result's message, as the report shows it.
jq_message='def message: (.message.text // "") | split("\n")[0] // "" | gsub("\t"; " ") | .[0:240];'

# Rows from a SARIF file, for the scanners whose findings sit at a place in a file. A result
# that states no level of its own has its rule's default level (semgrep writes them that way).
# One that states no line is shown at `file:?`, not at a line made up for it.
#
# `place` is what tells a finding from another of the same rule, in the same file, with the
# same message: normally the text it marks. zizmor marks the whole job, or the whole workflow,
# when the finding is about the job or the workflow itself (a missing `permissions:` block).
# That text changes with every edit inside it, so a pull request that added one step was told
# that the findings were new. Those two are told apart by what they are about instead: the
# job's id, or the workflow. zizmor states it as the path of keys to the place (`jobs`, then
# the id); a result that carries no such path, or a longer one, keeps its text.
sarif_rows() {
  jq -r "$jq_message"'
    def place:
      # `try` around the whole path: a result that states its place in some other shape
      # gives null here and keeps its text, instead of stopping the audit.
      (try .locations[0].logicalLocations[0].properties.symbolic.route.route catch null) as $route
      | if ($route | type) != "array" then null
        elif $route == [] then ["workflow"]
        elif ($route | length) == 2 and $route[0] == { Key: "jobs" }
          and ($route[1] | type) == "object" and ($route[1].Key | type) == "string"
        then ["job", $route[1].Key]
        else null end;
    .runs[]
    | ((.tool.driver.rules // [])
       | map({ key: .id, value: (.defaultConfiguration.level // "warning") }) | from_entries) as $default
    | .results[]
    | (.level // $default[.ruleId] // "warning") as $level
    | (.locations[0].physicalLocation // {}) as $at
    | ($at.artifactLocation.uri // "?") as $file
    | message as $message
    | [ ([.ruleId, $file, $message, (place // ($at.region.snippet.text // ""))] | @json),
        (if $level == "error" then "high" else "-" end),
        "- `\(.ruleId)` at `\($file):\($at.region.startLine // "?")`: \($message)"
      ] | @tsv' "$1"
}

# Two identical findings in one file share a key; number them so that adding a second one to a
# file that already had one still counts as new.
number_repeats() {
  awk -F'\t' 'BEGIN { OFS = "\t" } { n[$1]++; print $1 "#" n[$1], $2, $3 }'
}

# Rows of the second file whose key is absent from the first. The first file is told apart
# by name, not by `NR == FNR`: that test stays true through the second file when the first is
# empty, and every row of a pull request against a clean base would then be dropped.
only_new() {
  awk -F'\t' 'FILENAME == ARGV[1] { seen[$1] = 1; next } !($1 in seen)' "$1" "$2"
}

scan_secrets() {
  local range=HEAD report="$out/gitleaks.sarif" log="$out/gitleaks.log"
  if [ "$mode" = pr ]; then
    # Every commit the pull request adds, including one that a later commit reverts: a
    # credential that was pushed is exposed whether or not it survives to the final tree.
    range="$base..HEAD"
  elif [ -n "${AUDIT_HISTORY_SINCE:-}" ]; then
    git rev-parse --verify --quiet "$AUDIT_HISTORY_SINCE^{commit}" > /dev/null ||
      die "AUDIT_HISTORY_SINCE is not a commit: $AUDIT_HISTORY_SINCE"
    range="$AUDIT_HISTORY_SINCE..HEAD"
  fi
  # --remerge-diff: `git log -p` shows no diff for a merge commit, so what a conflict
  # resolution adds would not be scanned. This shows a merge as the difference between
  # merging its parents mechanically and what was committed, which is exactly that addition.
  gitleaks git --no-banner --no-color --redact --exit-code 0 --log-opts="--remerge-diff $range" \
    --report-format sarif --report-path "$report" . 2> "$log" || {
    cat "$log" >&2
    die "gitleaks failed"
  }
  cat "$log" >&2
  # gitleaks exits 0 when the `git log` it reads from fails, having scanned nothing.
  if grep -q ' ERR ' "$log"; then die "gitleaks reported an error"; fi
  # One row per rule and file. gitleaks reports a value again for every commit that touches
  # its line, and all of those are one leak.
  jq -r '
    [ .runs[].results[]
      | { rule: .ruleId,
          file: (.locations[0].physicalLocation.artifactLocation.uri // "?"),
          commit: (.partialFingerprints.commitSha // "") } ]
    | group_by([.rule, .file])[]
    | [ ([.[0].rule, .[0].file] | @json), "high",
        "- `\(.[0].rule)` in `\(.[0].file)` (\(length) occurrence\(if length == 1 then "" else "s" end), e.g. in commit \(.[0].commit[0:8]))"
      ] | @tsv' "$report" > "$out/secrets.tsv"
}

# One row per package and advisory, so that an upgrade which keeps a known advisory is not new
# but one that brings in another is. An advisory is high at a CVSS score of 7 or more, or when
# it marks the package itself as malicious (`MAL-`); one with no score is listed, not high.
osv_rows() {
  local tree json=$2 log="$2.log" status=0
  tree=$(cd "$1" && pwd -P) # the path osv-scanner prints, with symlinks resolved
  # Twice: the advisories come from osv.dev at scan time, and one dropped connection should
  # not fail a pull request.
  for _ in 1 2; do
    status=0
    osv-scanner scan source --recursive --format json --output-file "$json" "$tree" > "$log" 2>&1 ||
      status=$?
    cat "$log" >&2
    case "$status" in 0 | 1 | 128) break ;; esac
  done
  case "$status" in
    0 | 1) ;;                               # 1: vulnerabilities found
    128) echo '{"results":[]}' > "$json" ;; # no lockfile at all
    *) die "osv-scanner failed with status $status" ;;
  esac
  # A lockfile it cannot parse is logged and left out, and the status stays 0 or 1.
  if grep -q 'Error during extraction' "$log"; then die "osv-scanner left a lockfile out"; fi
  jq -r --arg tree "$tree/" '
    .results[]
    | (.source.path | ltrimstr($tree)) as $lock
    | .packages[]
    | "`\(.package.name)@\(.package.version)` in `\($lock)`" as $package
    | .package.name as $name
    | .groups[]
    | ((.max_severity // "") | if . == "" then 0 else tonumber end) as $score
    | [ ([$lock, $name, .ids[0]] | @json),
        (if $score >= 7 or any(.ids[]; startswith("MAL-")) then "high" else "-" end),
        $package, .ids[0] ] | @tsv' "$json"
}

# One Markdown line per package from its advisory rows, high ones named first.
package_lines() {
  sort -t "$tab" -k2,2r -k4,4 "$1" | awk -F'\t' '
    { n[$3]++
      if ($2 == "high") high[$3]++
      if (n[$3] <= 3) ids[$3] = ids[$3] (n[$3] > 1 ? ", " : "") $4 }
    END {
      for (p in n)
        printf "%s\t%s\t- %s: %d advisor%s%s (%s%s)\n", p, (high[p] ? "high" : "-"), p, n[p],
          (n[p] == 1 ? "y" : "ies"), (high[p] ? ", " high[p] " high severity" : ""),
          ids[p], (n[p] > 3 ? ", ..." : "")
    }'
}

scan_deps() {
  osv_rows "$root" "$out/osv.json" > "$out/deps.all.tsv"
  if [ "$mode" = pr ]; then
    osv_rows "$base_tree" "$out/osv.base.json" > "$out/deps.base.tsv"
    only_new "$out/deps.base.tsv" "$out/deps.all.tsv" > "$out/deps.new.tsv"
    package_lines "$out/deps.new.tsv" > "$out/deps.tsv"
  else
    package_lines "$out/deps.all.tsv" > "$out/deps.tsv"
  fi
}

scan_code() {
  local report="$out/semgrep.sarif" errors="$out/semgrep.json" targets=0 path
  : > "$out/unscanned.lines"
  : > "$out/unscanned.tsv"
  : > "$out/unverified.tsv"
  set -- --metrics=off --quiet --config "${AUDIT_CODE_RULES:-p/default}" \
    --sarif-output "$report" --json-output "$errors"
  if [ "$mode" = pr ]; then
    set -- "$@" --baseline-commit "$base" .
  elif [ -n "${AUDIT_CODE_TARGETS:-}" ]; then
    # A scoped full scan: only the listed files that still exist.
    [ -r "$AUDIT_CODE_TARGETS" ] || die "AUDIT_CODE_TARGETS is not readable: $AUDIT_CODE_TARGETS"
    while IFS= read -r path || [ -n "$path" ]; do
      if [ -f "$path" ]; then
        set -- "$@" "$path"
        targets=$((targets + 1))
      fi
    done < "$AUDIT_CODE_TARGETS"
  else
    set -- "$@" .
  fi
  if [ -n "${AUDIT_CODE_TARGETS:-}" ] && [ "$mode" = full ] && [ "$targets" -eq 0 ]; then
    # With no target semgrep scans the whole repository, which is the opposite of the scope.
    # So it is not run, and that is a scan which did not happen, not one which found
    # nothing: it is recorded as a gap with no path, which keeps every previous finding.
    empty_sarif "Semgrep OSS" "$report"
    echo '{"results":[],"errors":[{"type":"No file of the scope exists"}]}' > "$errors"
  else
    # semgrep prints each finding on stdout as well as writing the report; errors go to stderr.
    semgrep scan "$@" > /dev/null || die "semgrep failed"
  fi
  # semgrep exits 0 when it could not parse a file or gave up on it, and its `--strict` would
  # fail every run here: the registry rules themselves produce such warnings on files this
  # size. So the gaps are reported instead: one line per file, and one per rule that failed.
  jq -r '
    [ .errors[]
      | { kind: (.type | if type == "array" then .[0] else . end),
          path: (.path // "?"), rule: (.rule_id // "") } ] as $all
    | ( $all | map(select(.kind != "Internal matching error")) | group_by(.path)[]
        | "- `\(.[0].path)`: \([.[].kind] | unique | join(", "))" ),
      ( $all | map(select(.kind == "Internal matching error")) | group_by(.rule)[]
        | "- rule `\(.[0].rule)` failed on \(length) file\(if length == 1 then "" else "s" end)" )
  ' "$errors" > "$out/unscanned.lines"
  # The same gaps for whoever publishes the results: `path<TAB>rule`, with `*` for a file
  # that no rule finished. A finding an earlier run reported there cannot be called fixed
  # because this run does not report it. A timeout counts for the whole file: after a few
  # of them semgrep stops running rules on it.
  jq -r '
    .errors[]
    | (.type | if type == "array" then .[0] else . end) as $kind
    | [ (.path // "?"),
        (if $kind == "Internal matching error" and .rule_id != null then .rule_id else "*" end) ]
    | @tsv' "$errors" | sort -u > "$out/unscanned.tsv"
  if [ "$mode" = full ]; then fingerprint_results "$report"; fi
  sarif_rows "$report" | number_repeats > "$out/code.tsv"
  if [ "$mode" = full ]; then unverified_code_findings "$report"; fi
}

# Gives each result of this run a fingerprint, as `partialFingerprints.primaryLocationLineHash`.
#
# GitHub's code scanning decides by that value whether a result is an alert it already has.
# Its upload action works the value out from the source when a result has none, and cannot
# where the source is not checked out; a result is then told apart by its line alone, and a
# finding that moves down a line becomes a new alert. The same value is what lets this
# script tell whether a result the last run published is reported again.
#
# The fingerprint is a hash of the rule, the file and the matched code without the space
# around each of its lines, followed by a number that tells apart several matches of the same code in one
# file: `<hash>_0`, `<hash>_1`, in the order they stand in. It does not change when the
# code moves. A result that states no code gets none, and one that has a fingerprint keeps it.
#
# Counting alone is only right when all the matches are known, and they are not in a file
# semgrep did not finish: of two matches the last run published, a scan that gives up
# early may report the second alone, and counting would make it the first. So when the last
# published results are given (AUDIT_PREVIOUS_SARIF), they are consulted:
#
#   - A result that is the same code at the same place as a previous result takes that
#     result's fingerprint, in any file.
#   - Any other result gets the lowest number that is free. Where the scan did not finish,
#     every number a previous result of that code has counts as taken. The result can then
#     stand for no earlier finding, and every earlier finding that is not reported at its
#     place is kept as it was, at the price of a second alert for a finding that has only
#     moved.
#
# The last run may also have published a result without a fingerprint. A result of this run
# that is exactly that one (rule, file, region and message) is published without one as
# well, so that it stays the alert it is instead of becoming a second one.
fingerprint_results() {
  local file=$1 previous=${AUDIT_PREVIOUS_SARIF:-} index key
  if [ -z "$previous" ]; then
    previous="$out/no-previous.sarif"
    echo '{"version":"2.1.0","runs":[]}' > "$previous"
  fi
  check_previous_sarif "$previous"
  jq -r '
    .runs[0].results // [] | to_entries[]
    | select((.value.partialFingerprints.primaryLocationLineHash // "") == "")
    | (.value.locations[0].physicalLocation // {}) as $at
    | select($at.region.snippet.text != null)
    | [ .key, ([ .value.ruleId, $at.artifactLocation.uri,
                 ($at.region.snippet.text | split("\n") | map(gsub("^\\s+|\\s+$"; "")) | join("\n")) ] | tojson) ] | @tsv' "$file" |
    while IFS="$tab" read -r index key; do
      printf '%s\t%s\n' "$index" "$(printf '%s' "$key" | git hash-object --stdin)"
    done > "$out/hashes.tsv"
  jq --rawfile hashes "$out/hashes.tsv" --rawfile gaps "$out/unscanned.tsv" --slurpfile previous "$previous" '
    def place: .locations[0].physicalLocation // {};
    def fingerprint: .partialFingerprints.primaryLocationLineHash // "";
    def spot: [ place.region.startLine, place.region.startColumn ];
    def exactly: [ (place.region // {} | .startLine, .startColumn, .endLine, .endColumn), .message.text ];
    . as $report
    | [ $gaps | split("\n")[] | select(. != "") | split("\t") ] as $gap
    | any($gap[]; .[0] == "?") as $anywhere
    | ($hashes | split("\n") | map(select(. != "") | split("\t") | { key: .[0], value: .[1] }) | from_entries) as $hash
    # The previous results, by rule and file.
    | ( [ $previous[0].runs[]?.results[]? ]
        | group_by([ .ruleId, (place.artifactLocation.uri // "?") ])
        | map({ key: ([ .[0].ruleId, (.[0] | place.artifactLocation.uri // "?") ] | tojson), value: . })
        | from_entries ) as $before
    | ( [ $report.runs[0].results // [] | to_entries[]
          | select($hash[.key | tostring] != null)
          | .value as $result
          | { index: (.key | tostring), hash: $hash[.key | tostring], rule: $result.ruleId,
              uri: ($result | place.artifactLocation.uri // "?"),
              spot: ($result | spot), exactly: ($result | exactly) }
          | .unfinished = (. as $it | $anywhere or any($gap[]; .[0] == $it.uri and (.[1] == "*" or .[1] == $it.rule)))
          | .matches = ([ .rule, .uri ] | tojson) ]
        | sort_by(.matches, .hash, .spot) ) as $results
    # First the results that are a previous result at its place, then the others, so that
    # none of the others is given a fingerprint one of the first has a claim to.
    | ( reduce $results[] as $it ({ taken: {}, give: {} };
          ($before[$it.matches] // []) as $same
          | ($it.matches + $it.hash) as $code
          | (.taken[$code]
             // (if $it.unfinished then [ $same[] | fingerprint | select(startswith($it.hash + "_")) ] else [] end)) as $taken
          | (first($same[] | select((fingerprint | startswith($it.hash + "_")) and spot == $it.spot) | fingerprint) // null) as $kept
          | .taken[$code] = $taken
          | if $kept and (any($same[]; fingerprint == "" and exactly == $it.exactly) | not)
            then .taken[$code] = ($taken + [ $kept ] | unique) | .give[$it.index] = $kept
            else . end) ) as $first
    | ( reduce $results[] as $it ($first;
          ($before[$it.matches] // []) as $same
          | ($it.matches + $it.hash) as $code
          | if .give[$it.index] or any($same[]; fingerprint == "" and exactly == $it.exactly) then .
            else
              .taken[$code] as $taken
              | first(range(0; ($taken | length) + 1) | "\($it.hash)_\(.)" | select(. as $new | all($taken[]; . != $new))) as $new
              | .taken[$code] = $taken + [ $new ]
              | .give[$it.index] = $new
            end) ).give as $give
    | $report
    | .runs[0].results |= ( (. // []) | to_entries
        | map(if $give[.key | tostring] then .value.partialFingerprints.primaryLocationLineHash = $give[.key | tostring] else . end
              | .value) )
  ' "$file" > "$file.fingerprinted"
  mv "$file.fingerprinted" "$file"
}

# An empty or cut-off file would read as "the last run reported nothing".
check_previous_sarif() {
  [ -r "$1" ] || die "AUDIT_PREVIOUS_SARIF is not readable: $1"
  jq -e '.runs | type == "array"' "$1" > /dev/null 2>&1 || die "AUDIT_PREVIOUS_SARIF is not a SARIF file: $1"
}

# What the last report listed from semgrep, as
# `path<TAB>rule<TAB>line<TAB>Markdown line<TAB>message`. The line is empty for a finding
# that had none.
previous_report_findings() {
  [ -r "$AUDIT_PREVIOUS_REPORT" ] || die "AUDIT_PREVIOUS_REPORT is not readable: $AUDIT_PREVIOUS_REPORT"
  # The two sections of this script's own report that hold semgrep findings. A finding is
  # read back whether or not its place ends in a line, so that one without a line is
  # carried and not lost here. An issue edited on the web comes back with CRLF line ends.
  # The report lists a line once however many findings share it, hence `sort -u`.
  awk '
    { sub(/\r$/, ""); gsub(/\t/, " ") }
    /^### / { inside = ($0 ~ /^### (Risky code patterns|Not verified this run) \(semgrep\)/); next }
    inside && /^- `[^`]+` at `[^`]+`/ {
      rest = $0; sub(/^- `/, "", rest)
      rule = rest; sub(/`.*/, "", rule)
      sub(/^[^`]+` at `/, "", rest)
      place = rest; sub(/`.*/, "", place)
      message = substr(rest, length(place) + 2); sub(/^: /, "", message)
      path = place; line = ""
      if (place ~ /:([0-9]+|\?)$/) {
        line = place; sub(/^.*:/, "", line); sub(/:[^:]*$/, "", path)
        if (line == "?") line = ""
      }
      print path "\t" rule "\t" line "\t" $0 "\t" message
    }' "$AUDIT_PREVIOUS_REPORT" | sort -u
}

# The previous results that sit where semgrep did not finish and that this run does not
# report again, as a SARIF file of their own.
#
# "Again" means the result GitHub would take for the same alert. For a result with a
# fingerprint that is the same rule, file and fingerprint; for one without, GitHub has only
# the place to go by, and it is the same rule, file, region and message with no fingerprint
# either. Only then is the previous one left out, because this run's result keeps that
# alert as it is. A result with a fingerprint and one without are never the same, however
# alike they look. Every other previous result in a gap is kept, with the fingerprint it
# was published with, so that it stays the alert it was.
previous_results_to_keep() {
  check_previous_sarif "$AUDIT_PREVIOUS_SARIF"
  jq --slurpfile previous "$AUDIT_PREVIOUS_SARIF" --rawfile gaps "$out/unscanned.tsv" '
    def place: .locations[0].physicalLocation // {};
    def fingerprint: .partialFingerprints.primaryLocationLineHash // "";
    def alert:
      ( if fingerprint != "" then [ "fingerprint", fingerprint ]
        else [ "place", (place.region // {} | .startLine, .startColumn, .endLine, .endColumn), .message.text ] end
      ) + [ .ruleId, (place.artifactLocation.uri // "?") ] | tojson;
    [ $gaps | split("\n")[] | select(. != "") | split("\t") ] as $gap
    | any($gap[]; .[0] == "?") as $anywhere
    | ([ .runs[].results[] | { key: alert, value: true } ] | from_entries) as $reported
    | [ $previous[0].runs[]?
        | (.tool.driver.rules // []) as $rules
        | (.results // [])[]
        | (place.artifactLocation.uri // "?") as $path
        | .ruleId as $rule
        | select($anywhere or any($gap[]; .[0] == $path and (.[1] == "*" or .[1] == $rule)))
        | select($reported[alert] | not)
        # Only what a result is made of. What GitHub adds when it stores one (the alert it
        # belongs to, positions in lists of the file it was stored in) does not carry over.
        | { rule: (first($rules[] | select(.id == $rule)) // null),
            result: ( { ruleId: $rule, message: { text: (.message.text // "") },
                        locations: [ { physicalLocation:
                          ( { artifactLocation: { uri: $path } }
                            + (if place.region then { region: place.region } else {} end) ) } ] }
                      + (if .level then { level: .level } else {} end)
                      + (if fingerprint != "" then { partialFingerprints: { primaryLocationLineHash: fingerprint } } else {} end) ) } ]
      | unique_by(.result) as $keep
    | { version: "2.1.0",
        runs: [ { tool: { driver: { name: "Semgrep OSS",
                                    rules: ([ $keep[].rule | select(. != null) ] | unique_by(.id)) } },
                  results: [ $keep[].result ] } ] }
  ' "$1"
}

# The previous findings this run can neither confirm nor rule out: in a file semgrep did not
# finish (or from a rule that failed on it), and not reported again. A gap with no path, `?`,
# could be anywhere, so it covers every previous finding. They go to `unverified.tsv`, as
# `path<TAB>rule<TAB>line<TAB>Markdown line<TAB>message`.
#
# "Reported again" has to mean that finding and no other, or a result would let a different
# finding be dropped unchecked.
#
# From SARIF a previous result is reported again when this run has the result GitHub would
# take for the same alert: see `previous_results_to_keep`, and `fingerprint_results` for how
# a result of an unfinished file comes by its fingerprint. Every other one in a gap is added
# to this run's SARIF file, so that the file can replace the last one: nothing the scan
# could not check is dropped from it. A result kept this way stays until a run finishes its
# file, at the place it had when it was last found.
#
# From a report a previous finding is a line of text: its rule, file, line and message. It
# is confirmed only when its line is known and exactly one result of this run has all four.
# Anything less leaves it unverified:
#
#   - a finding or a result without a line;
#   - two results that fit it: the report shows them as one line, so there is no telling
#     how many findings that line stood for;
#   - a finding whose line has moved, until its file is scanned to the end.
unverified_code_findings() {
  local report=$1
  if [ -n "${AUDIT_PREVIOUS_SARIF:-}" ]; then
    previous_results_to_keep "$report" > "$out/kept.sarif"
    # `@tsv` doubles a backslash; the report shows one.
    jq -r "$jq_message"'
      .runs[].results[]
      | (.locations[0].physicalLocation // {}) as $at
      | ($at.artifactLocation.uri // "?") as $file
      | [ $file, .ruleId, ($at.region.startLine // ""),
          "- `\(.ruleId)` at `\($file):\($at.region.startLine // "?")`: \(message)", message ] | @tsv
    ' "$out/kept.sarif" | sed 's/\\\\/\\/g' > "$out/unverified.tsv"
    jq --slurpfile kept "$out/kept.sarif" '
      $kept[0].runs[0] as $kept
      | [ .runs[0].tool.driver.rules[]?.id ] as $known
      | .runs[0].tool.driver.rules =
          (.runs[0].tool.driver.rules // []) + [ $kept.tool.driver.rules[] | select(.id as $id | all($known[]; . != $id)) ]
      | .runs[0].results = (.runs[0].results // []) + $kept.results
    ' "$report" > "$report.merged"
    mv "$report.merged" "$report"
  elif [ -n "${AUDIT_PREVIOUS_REPORT:-}" ]; then
    previous_report_findings > "$out/previous.tsv"
    # `@tsv` doubles a backslash; the report, where a previous message comes from, shows one.
    jq -r "$jq_message"'
      .runs[].results[]
      | (.locations[0].physicalLocation // {}) as $at
      | [($at.artifactLocation.uri // "?"), .ruleId, ($at.region.startLine // ""), message] | @tsv' "$report" |
      sed 's/\\\\/\\/g' > "$out/current.tsv"
    awk -F'\t' '
      stage == "gaps" { if ($1 == "?") anywhere = 1; gap[$1 FS $2] = 1; next }
      stage == "results" { results[$1 FS $2 FS $3 FS $4]++; next }
      anywhere || (($1 FS "*") in gap) || (($1 FS $2) in gap) {
        if ($3 != "" && results[$1 FS $2 FS $3 FS $5] == 1) next
        print
      }
    ' stage=gaps "$out/unscanned.tsv" stage=results "$out/current.tsv" \
      stage=previous "$out/previous.tsv" > "$out/unverified.tsv"
  fi
}

zizmor_rows() {
  local status=0
  # --strict-collection: a workflow zizmor cannot parse is an error, not a file to skip.
  (
    cd "$1"
    if [ -n "$lookup_token" ]; then export GH_TOKEN="$lookup_token"; fi
    zizmor --format sarif --no-exit-codes --strict-collection .
  ) > "$2" || status=$?
  case "$status" in
    0) sarif_rows "$2" | number_repeats ;;
    3) empty_sarif zizmor "$2" ;; # nothing to audit: the tree has no workflow
    *) die "zizmor failed with status $status" ;;
  esac
}

scan_workflows() {
  zizmor_rows "$root" "$out/zizmor.sarif" > "$out/workflows.all.tsv"
  if [ "$mode" = pr ]; then
    zizmor_rows "$base_tree" "$out/zizmor.base.sarif" > "$out/workflows.base.tsv"
    only_new "$out/workflows.base.tsv" "$out/workflows.all.tsv" > "$out/workflows.tsv"
  else
    mv "$out/workflows.all.tsv" "$out/workflows.tsv"
  fi
}

total=0
blocking=0
: > "$out/sections.md"
: > "$out/counts.md"

# Whether a scanner's findings may block the pull request. `false` and "" enforce nothing;
# "true" enforces every scanner; any other value is a comma-separated list of scanner names.
enforces() {
  local scanner=$1 setting="${AUDIT_ENFORCE:-false}"
  [ -n "$setting" ] || return 1
  [ "$setting" = true ] && return 0
  case ",$setting," in
    *",$scanner,"*) return 0 ;;
  esac
  return 1
}

# Appends one scanner's section and adds its counts to the totals.
report() {
  local name=$1 title=$2 rows="$out/$1.tsv" count high
  # The Markdown lines, each once, high severity first.
  cut -f2,3 "$rows" | sort -u | sort -t "$tab" -k1,1r -k2,2 > "$out/$name.lines"
  count=$(wc -l < "$out/$name.lines" | tr -d ' ')
  high=$(grep -c "^high$tab" "$out/$name.lines" || true)
  total=$((total + count))
  # A leaked secret always blocks: it is exposed the moment the pull request is pushed.
  if [ "$name" = secrets ] || enforces "$name"; then
    blocking=$((blocking + high))
  fi
  echo "- $title: $count" >> "$out/counts.md"
  {
    echo "### $title: $count"
    echo
    if [ "$count" -eq 0 ]; then
      echo "None."
    else
      if [ "$high" -gt 0 ]; then
        echo "$high high severity, listed first."
        echo
      fi
      # The rows were written by jq's @tsv, which doubles a backslash.
      cut -f2 "$out/$name.lines" | sed 's/\\\\/\\/g'
    fi
    echo
  } >> "$out/sections.md"
}

# Each scan is its own statement, not the left side of `&&`: bash ignores `set -e` inside a
# function called that way, and a scanner that failed halfway would then report "None."
if enabled secrets; then
  scan_secrets
  report secrets "Leaked secrets (gitleaks)"
fi
if enabled deps; then
  scan_deps
  report deps "Vulnerable dependencies (osv-scanner)"
fi
if enabled code; then
  scan_code
  report code "Risky code patterns (semgrep)"
  unscanned=$(wc -l < "$out/unscanned.lines" | tr -d ' ')
  if [ "$unscanned" -gt 0 ]; then
    echo "- Not fully scanned (semgrep): $unscanned" >> "$out/counts.md"
    {
      echo "### Not fully scanned (semgrep): $unscanned"
      echo
      echo "semgrep could not parse these files completely, or gave up on them. A finding in them may be missing, including one an earlier run reported."
      echo
      sort "$out/unscanned.lines"
      echo
    } >> "$out/sections.md"
  fi
  unverified=$(wc -l < "$out/unverified.tsv" | tr -d ' ')
  if [ "$unverified" -gt 0 ]; then
    echo "- Not verified this run (semgrep): $unverified" >> "$out/counts.md"
    {
      echo "### Not verified this run (semgrep): $unverified"
      echo
      echo "The last run reported these, in a file or from a rule that semgrep did not finish this time, and this run does not report exactly them again. They stay listed until a run reports them again or finishes that file."
      echo
      cut -f4 "$out/unverified.tsv" | sort
      echo
    } >> "$out/sections.md"
  fi
fi
if enabled workflows; then
  scan_workflows
  report workflows "Unsafe workflows (zizmor)"
fi

if [ "$mode" = pr ]; then
  heading="## Security audit: $total new finding$([ "$total" -eq 1 ] || echo s) in this pull request"
else
  heading="## Security audit: $total finding$([ "$total" -eq 1 ] || echo s) at $(git rev-parse --short HEAD)"
fi
{
  echo "$heading"
  echo
  cat "$out/sections.md"
} > "$out/report.md"

shown="$out/report.md"
if [ "${AUDIT_QUIET:-false}" = true ]; then
  shown="$out/shown.md"
  {
    echo "$heading"
    echo
    cat "$out/counts.md"
  } > "$shown"
fi
cat "$shown"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$shown" >> "$GITHUB_STEP_SUMMARY"; fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "findings=$total"
    echo "unscanned=${unscanned:-0}"
    echo "unverified=${unverified:-0}"
  } >> "$GITHUB_OUTPUT"
fi

if [ "$mode" = pr ] && [ "$blocking" -gt 0 ]; then
  echo "::error::Security audit: $blocking blocking finding(s). See the job summary."
  exit 1
fi
if [ "$mode" = pr ] && [ "$total" -gt 0 ]; then
  echo "::warning::Security audit: $total new finding(s), none blocking. See the job summary."
fi

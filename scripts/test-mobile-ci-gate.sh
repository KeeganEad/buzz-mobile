#!/usr/bin/env bash
# Runs the `Mobile` gate's shell from ci.yml against every lane selection and
# lane result, so the required check stays fail-closed.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
gate="$(awk '
  /- name: Check Mobile result/ { found = 1 }
  found && /run: \|/ { body = 1; next }
  body && /^          / { sub(/^          /, ""); print; next }
  body { exit }
' "$root/.github/workflows/ci.yml")"
[ -n "$gate" ] || { echo "Mobile gate script not found in ci.yml" >&2; exit 1; }
grep -q 'CHANGES_RESULT: ${{ needs.changes.result }}' "$root/.github/workflows/ci.yml" \
  || { echo "Mobile gate does not read the selection job's result" >&2; exit 1; }

failures=0
both='["native","release"]' release='["release"]'
run() { # want changes app swift native lanes mobile swift_result
  local want=$1 got=pass
  CHANGES_RESULT=$2 APP=$3 SWIFT=$4 NATIVE=$5 LANES=$6 MOBILE_RESULT=$7 SWIFT_RESULT=$8 \
    bash -c "$gate" >/dev/null 2>&1 || got=fail
  if [ "$got" != "$want" ]; then
    echo "FAIL: changes=$2 app=$3 swift=$4 native=$5 lanes=$6 mobile=$7 swift=$8: got $got, want $want" >&2
    failures=$((failures + 1))
  fi
}
results=(success failure cancelled skipped "")
expected() { [ "$1" = true ] && echo success || echo skipped; }

# app:swift:native, each with the Swift matrix lanes its selection emits.
for sel in true:true:true true:true:false true:false:false false:false:false; do
  IFS=: read -r app swift native <<< "$sel"
  lanes=$release
  [ "$native" = true ] && lanes=$both
  for m in "${results[@]}"; do
    for s in "${results[@]}"; do
      want=fail
      [ "$m" = "$(expected "$app")" ] && [ "$s" = "$(expected "$swift")" ] && want=pass
      run "$want" success "$app" "$swift" "$native" "$lanes" "$m" "$s"
    done
  done
  for c in failure cancelled skipped ""; do
    run fail "$c" "$app" "$swift" "$native" "$lanes" "$(expected "$app")" "$(expected "$swift")"
  done
done
# Native selected without its matrix lane, or the reverse, never passes.
run fail success true true true "$release" success success
run fail success true true false "$both" success success
run fail success true true true "" success success
run fail success true true "" "$both" success success
for sel in false:true:true false:true:false true:false:true false:false:true \
  "::" "true::" "true:true:" ":true:true" "yes:true:true" "true:true:yes"; do
  IFS=: read -r app swift native <<< "$sel"
  for lanes in "$both" "$release"; do
    run fail success "$app" "$swift" "$native" "$lanes" success success
    run fail success "$app" "$swift" "$native" "$lanes" skipped skipped
    run fail success "$app" "$swift" "$native" "$lanes" success skipped
  done
done

[ "$failures" -eq 0 ] || exit 1
echo "Mobile gate: all cases pass"

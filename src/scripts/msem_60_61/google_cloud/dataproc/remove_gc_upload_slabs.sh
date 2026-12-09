#!/bin/bash

set -e

# ----------------------------------------------------------------------------
# Removes the background corrected images that 01_gc_upload.sh uploaded for serial slabs,
# from every scan, after confirmation.
#
# The upload writes each slab under every scan, using the magc slab id (not the serial id):
#   gs://janelia-spark-test/hess_wafer_<wafer>_data/scan_<scan>/slab_<magc id>/...
# so the serial slab ids are converted to magc ids with slab_info.w<wafer>.txt.
#
# NOTE: this only removes the bucket images, the render <stack>_gc stacks for the slabs
#       still refer to them and need to be removed or recreated separately.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

BUCKET="gs://janelia-spark-test"

# ----------------------------------------------------------------------------
# Parse named parameters

ARG_WAFER=""
ARG_SERIAL_SLABS=()
ARG_LAST_SERIAL_SLAB=""
ARG_SLAB_INFO=""
ARG_SKIP_CONFIRM="false"
ARG_PARALLEL="1"

usage() {
  echo "
USAGE: $(basename "$0") --wafer <id> --serial-slab <id> [--serial-slab <id> ...] [options]
       $(basename "$0") --wafer <id> --serial-slab <first id> --last-serial-slab <last id> [options]

  --wafer             wafer id, 60 or 61 (required)
  --serial-slab       serial slab id to remove, repeat to remove more than one slab
  --last-serial-slab  remove the (inclusive) range of slabs from a single --serial-slab
                      to this serial slab id
  --slab-info         slab info file that maps serial ids to magc ids
                      (default: slab_info.w<wafer>.txt in the msem_60_61 script directory)
  --parallel          number of slab directories (one scan of one slab each)
                      to remove at the same time (default: ${ARG_PARALLEL})
  --skip-confirm      remove without asking first
  -h, --help          show this message

Examples:

  # remove serial slabs 360 to 379 of wafer 60 from every scan
  $(basename "$0") --wafer 60 --serial-slab 360 --last-serial-slab 379

  # the same, removing 4 slab directories at a time
  $(basename "$0") --wafer 60 --serial-slab 360 --last-serial-slab 379 --parallel 4

  $(basename "$0") --wafer 61 --serial-slab 70 --serial-slab 75
"
  exit 1
}

if (( $# < 1 )); then
  usage
fi

while [[ $# -gt 0 ]]; do
  case "${1}" in
    --wafer)
      ARG_WAFER="${2:?'--wafer requires a value'}"
      shift 2
      ;;
    --serial-slab)
      ARG_SERIAL_SLABS+=("${2:?'--serial-slab requires a value'}")
      shift 2
      ;;
    --last-serial-slab)
      ARG_LAST_SERIAL_SLAB="${2:?'--last-serial-slab requires a value'}"
      shift 2
      ;;
    --slab-info)
      ARG_SLAB_INFO="${2:?'--slab-info requires a value'}"
      shift 2
      ;;
    --parallel)
      ARG_PARALLEL="${2:?'--parallel requires a value'}"
      shift 2
      ;;
    --skip-confirm)
      ARG_SKIP_CONFIRM="true"
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      printf "\nERROR: unrecognized parameter '%s'\n" "${1}"
      usage
      ;;
  esac
done

# ----------------------------------------------------------------------------
# Check parameters

if [[ "${ARG_WAFER}" != "60" && "${ARG_WAFER}" != "61" ]]; then
  printf "\nERROR: --wafer must be 60 or 61, not '%s'\n" "${ARG_WAFER}"
  usage
fi

if (( ${#ARG_SERIAL_SLABS[@]} == 0 )); then
  printf "\nERROR: at least one --serial-slab is required\n"
  usage
fi

for ID in "${ARG_SERIAL_SLABS[@]}" "${ARG_LAST_SERIAL_SLAB}"; do
  if [[ -n "${ID}" && ! "${ID}" =~ ^[0-9]+$ ]]; then
    printf "\nERROR: '%s' is not a non-negative integer\n" "${ID}"
    usage
  fi
done

if [[ ! "${ARG_PARALLEL}" =~ ^[0-9]+$ ]] || (( 10#${ARG_PARALLEL} < 1 )); then
  printf "\nERROR: --parallel must be a positive integer, not '%s'\n" "${ARG_PARALLEL}"
  usage
fi
ARG_PARALLEL=$(( 10#${ARG_PARALLEL} ))

SERIAL_SLABS=()
if [ -n "${ARG_LAST_SERIAL_SLAB}" ]; then
  if (( ${#ARG_SERIAL_SLABS[@]} != 1 )); then
    printf "\nERROR: --last-serial-slab requires exactly one --serial-slab (the first slab of the range)\n"
    usage
  fi
  # force base 10 so that a zero padded id (e.g. 070) is not treated as octal
  FIRST=$(( 10#${ARG_SERIAL_SLABS[0]} ))
  LAST=$(( 10#${ARG_LAST_SERIAL_SLAB} ))
  if (( LAST < FIRST )); then
    printf "\nERROR: --last-serial-slab %s is less than --serial-slab %s\n" "${LAST}" "${FIRST}"
    usage
  fi
  for (( ID = FIRST; ID <= LAST; ID++ )); do
    SERIAL_SLABS+=("${ID}")
  done
else
  for ID in "${ARG_SERIAL_SLABS[@]}"; do
    SERIAL_SLABS+=("$(( 10#${ID} ))")
  done
fi

SLAB_INFO="${ARG_SLAB_INFO:-${SCRIPT_DIR}/../../slab_info.w${ARG_WAFER}.txt}"
if [ ! -f "${SLAB_INFO}" ]; then
  printf "\nExiting, slab info file %s not found (use --slab-info to specify it)\n\n" "${SLAB_INFO}"
  exit 1
fi

BASE_URL="${BUCKET}/hess_wafer_${ARG_WAFER}_data"

# ----------------------------------------------------------------------------
# Convert serial slab ids to magc slab ids

MAGC_SLABS=()
DESCRIPTIONS=()
for SERIAL_ID in "${SERIAL_SLABS[@]}"; do
  # each region of a slab has its own line, but they all share the slab's magc id
  MAGC_IDS=$(sed -nE "s/.*serial_id=${SERIAL_ID}, magc_id=([0-9]+),.*/\1/p" "${SLAB_INFO}" | sort -un)
  MAGC_COUNT=$(echo "${MAGC_IDS}" | grep -c . || true)
  if (( MAGC_COUNT == 0 )); then
    printf "\nExiting, serial slab %s was not found in %s\n\n" "${SERIAL_ID}" "${SLAB_INFO}"
    exit 1
  elif (( MAGC_COUNT > 1 )); then
    printf "\nExiting, serial slab %s has more than one magc id in %s: %s\n\n" \
           "${SERIAL_ID}" "${SLAB_INFO}" "$(echo "${MAGC_IDS}" | paste -sd ' ' -)"
    exit 1
  fi
  MAGC_SLAB=$(printf 'slab_%04d' "${MAGC_IDS}")
  MAGC_SLABS+=("${MAGC_SLAB}")
  DESCRIPTIONS+=("serial slab ${SERIAL_ID} is ${MAGC_SLAB}")
done

# ----------------------------------------------------------------------------
# Find the slab directories in every scan

printf "\nlisting the slab directories in every scan of %s ...\n" "${BASE_URL}"

# one listing of every scan's slab directories is much cheaper than a wildcard listing per slab
SLAB_PATTERN="/($(IFS='|'; echo "${MAGC_SLABS[*]}"))/\$"
if ! ALL_SLAB_URLS=$(gcloud storage ls "${BASE_URL}/scan_*/"); then
  printf "\nExiting, failed to list the scans in %s\n\n" "${BASE_URL}"
  exit 1
fi
REMOVE_URLS=$(echo "${ALL_SLAB_URLS}" | grep -E "${SLAB_PATTERN}" | sed 's#/$##' | sort || true)

if [ -z "${REMOVE_URLS}" ]; then
  printf "\nExiting, none of the slabs were found in %s (they may have been removed already)\n\n" "${BASE_URL}"
  exit 1
fi

printf "\n"
for (( I = 0; I < ${#MAGC_SLABS[@]}; I++ )); do
  SCAN_COUNT=$(echo "${REMOVE_URLS}" | grep -c "/${MAGC_SLABS[${I}]}\$" || true)
  printf "  %s, found in %d scan(s)\n" "${DESCRIPTIONS[${I}]}" "${SCAN_COUNT}"
done

URL_COUNT=$(echo "${REMOVE_URLS}" | wc -l | tr -d ' ')
SCAN_NAMES=$(echo "${REMOVE_URLS}" | sed -nE 's#.*/(scan_[0-9]+)/slab_[0-9]+$#\1#p' | sort -u)
printf "
%s slab directories in %s scans (%s to %s) will be removed, for example:
  %s

Removing them cannot be undone.
" "${URL_COUNT}" "$(echo "${SCAN_NAMES}" | wc -l | tr -d ' ')" \
  "$(echo "${SCAN_NAMES}" | head -1)" "$(echo "${SCAN_NAMES}" | tail -1)" \
  "$(echo "${REMOVE_URLS}" | head -1)"

# ----------------------------------------------------------------------------
# Confirm and remove

if [ "${ARG_SKIP_CONFIRM}" = "true" ]; then
  printf "\n--skip-confirm was specified, so not asking before removing them\n"
else
  echo
  read -rp "Do you want to remove them? (y/n): " CONFIRM

  if [[ ! ${CONFIRM} =~ ^[Yy]$ ]]; then
    printf "\nnothing was removed\n\n"
    exit 0
  fi
fi

printf "\nremoving %s slab directories, %s at a time (each lists and deletes all of its images) ...\n\n" \
       "${URL_COUNT}" "${ARG_PARALLEL}"

# Removing one slab directory per call shows progress and keeps each call small.
# xargs -P runs up to --parallel calls at once (and works with the macOS bash 3.2,
# unlike wait -n), so the progress lines are printed as each removal finishes and
# may be out of order.
# If the run is interrupted, rerunning the script lists and removes only what is left.
REMOVE_ONE='
  INDEX="$1"
  REMOVE_URL="$2"
  CALL_START=$(date +%s)
  if gcloud storage rm --recursive --no-user-output-enabled "${REMOVE_URL}" < /dev/null; then
    RESULT="removed"
  else
    RESULT="FAILED to remove"
  fi
  NOW=$(date +%s)
  printf "  [%d/%d] %s %s in %ds (%ds total)\n" \
         "${INDEX}" "${URL_COUNT}" "${RESULT}" "${REMOVE_URL}" \
         $(( NOW - CALL_START )) $(( NOW - START_EPOCH ))
  [ "${RESULT}" = "removed" ]
'

export URL_COUNT
START_EPOCH=$(date +%s)
export START_EPOCH

if echo "${REMOVE_URLS}" | awk '{ print NR, $0 }' |
     xargs -n 2 -P "${ARG_PARALLEL}" bash -c "${REMOVE_ONE}" remove_one; then
  printf "
removed %s slab directories from %s

The render _gc stacks for these slabs still refer to the removed images.

" "${URL_COUNT}" "${BASE_URL}"
else
  printf "
Exiting, failed to remove some of the slab directories (see FAILED above),
rerun the script to retry the ones that are left.

"
  exit 1
fi

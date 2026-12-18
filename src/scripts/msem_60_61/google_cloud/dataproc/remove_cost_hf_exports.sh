#!/bin/bash

set -e

# ----------------------------------------------------------------------------
# Removes the cost and heightfields volumes that hot-knife 51_gen_cost_and_heightfields_n5_batch.sh
# wrote for serial slabs, after confirmation, e.g. to clean up after failed runs before starting over.
#
# The volumes are named after the slab's 3D intensity corrected stack (see hot-knife RawStack):
#   gs://janelia-spark-test/hess_wafers_60_61_export/cost_v4/w61_serial_070_to_079/w61_s070_r00_gc_bc_par_cc_aso_3d_s3i
#   gs://janelia-spark-test/hess_wafers_60_61_export/heightfields_v4/w61_serial_070_to_079/w61_s070_r00_gc_bc_par_cc_aso_3d_s3i
#
# Only the volumes directly in each project directory are removed, volumes that move_exports.sh
# moved into an old directory (e.g. cost_v4/old/...) or renamed with a suffix are left alone.
#
# With --type hf_surface, the heightfields surface volumes written by
# 52_export_heightfield_surface_batch.sh (for review) can be removed too.

EXPORT_BASE_URL="gs://janelia-spark-test/hess_wafers_60_61_export"

# keep these in sync with hot-knife RawStack (getCostDataset, getHeightfieldsDataset,
# getHeightfieldsSurfaceDataset, and DEFAULT_IC3D_SUFFIX) and move_exports.sh
IC3D_STACK_SUFFIX="_gc_bc_par_cc_aso_3d_s3i"
DEFAULT_TYPES=("cost" "hf")

groupUrlForType() {
  case "${1}" in
    cost)       echo "${EXPORT_BASE_URL}/cost_v4" ;;
    hf)         echo "${EXPORT_BASE_URL}/heightfields_v4" ;;
    hf_surface) echo "${EXPORT_BASE_URL}/heightfields_v4_surface" ;;
  esac
}

# ----------------------------------------------------------------------------
# Parse named parameters

ARG_WAFER=""
ARG_REGION=""
ARG_SERIAL_SLABS=()
ARG_LAST_SERIAL_SLAB=""
ARG_TYPES=()
ARG_SKIP_CONFIRM="false"
ARG_PARALLEL="1"

usage() {
  echo "
USAGE: $(basename "$0") --wafer <id> --region <region> --serial-slab <id> [--serial-slab <id> ...] [options]
       $(basename "$0") --wafer <id> --region <region> --serial-slab <first id> --last-serial-slab <last id> [options]

  --wafer             wafer id, 60 or 61 (required)
  --region            region of the slabs, r00 or r01 (required)
  --serial-slab       serial slab id to remove, repeat to remove more than one slab
  --last-serial-slab  remove the (inclusive) range of slabs from a single --serial-slab
                      to this serial slab id
  --type              type of volume to remove: cost, hf (heightfields), or hf_surface
                      (heightfields surface), repeat to remove more than one type
                      (default: ${DEFAULT_TYPES[*]})
  --parallel          number of volumes to remove at the same time (default: ${ARG_PARALLEL})
  --skip-confirm      remove without asking first
  -h, --help          show this message

Examples:

  # remove the cost and heightfields volumes of w61 r00 serial slabs 70 to 199
  $(basename "$0") --wafer 61 --region r00 --serial-slab 70 --last-serial-slab 199 --parallel 8

  # remove only the heightfields of two slabs
  $(basename "$0") --wafer 61 --region r00 --serial-slab 70 --serial-slab 75 --type hf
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
    --region)
      ARG_REGION="${2:?'--region requires a value'}"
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
    --type)
      ARG_TYPES+=("${2:?'--type requires a value'}")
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

if [[ ! "${ARG_REGION}" =~ ^r0[01]$ ]]; then
  printf "\nERROR: --region must be r00 or r01, not '%s'\n" "${ARG_REGION}"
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

if (( ${#ARG_TYPES[@]} == 0 )); then
  ARG_TYPES=("${DEFAULT_TYPES[@]}")
fi

TYPES=()
for TYPE in "${ARG_TYPES[@]}"; do
  case "${TYPE}" in
    cost|hf|hf_surface)
      # skip a type that was specified more than once
      if [[ " ${TYPES[*]} " != *" ${TYPE} "* ]]; then
        TYPES+=("${TYPE}")
      fi
      ;;
    *)
      printf "\nERROR: --type must be cost, hf, or hf_surface, not '%s'\n" "${TYPE}"
      usage
      ;;
  esac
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

for ID in "${SERIAL_SLABS[@]}"; do
  if (( ID > 999 )); then
    printf "\nERROR: serial slab ids must be less than 1000, not '%s'\n" "${ID}"
    usage
  fi
done

# e.g. w61_s070_r00_gc_bc_par_cc_aso_3d_s3i
STACKS=()
for ID in "${SERIAL_SLABS[@]}"; do
  STACKS+=("$(printf 'w%s_s%03d_%s%s' "${ARG_WAFER}" "${ID}" "${ARG_REGION}" "${IC3D_STACK_SUFFIX}")")
done

# ----------------------------------------------------------------------------
# Find the volumes

# matches a volume directly in a project directory (not one in old/ or with a suffix)
STACK_PATTERN="/w${ARG_WAFER}_serial_[0-9]{3}_to_[0-9]{3}/($(IFS='|'; echo "${STACKS[*]}"))/\$"

REMOVE_URLS=""
printf "\n"
for TYPE in "${TYPES[@]}"; do

  GROUP_URL=$(groupUrlForType "${TYPE}")
  printf "listing the %s volumes in %s ...\n" "${TYPE}" "${GROUP_URL}"

  # one listing of every project directory is much cheaper than a listing per stack,
  # and it fails when nothing matches (e.g. no projects exist yet), which is not an error here
  ALL_VOLUME_URLS=$(gcloud storage ls "${GROUP_URL}/w${ARG_WAFER}_serial_*/" 2>/dev/null || true)
  TYPE_URLS=$(echo "${ALL_VOLUME_URLS}" | grep -E "${STACK_PATTERN}" | sed 's#/$##' | sort || true)

  printf "  found %d of the %d %s volume(s)\n" \
         "$(echo "${TYPE_URLS}" | grep -c . || true)" "${#STACKS[@]}" "${TYPE}"

  if [ -n "${TYPE_URLS}" ]; then
    REMOVE_URLS=$(printf '%s\n%s' "${REMOVE_URLS}" "${TYPE_URLS}" | grep . || true)
  fi
done

if [ -z "${REMOVE_URLS}" ]; then
  printf "\nExiting, none of the volumes were found (they may have been removed already)\n\n"
  exit 1
fi

URL_COUNT=$(echo "${REMOVE_URLS}" | wc -l | tr -d ' ')
printf "
%s volume(s) for w%s %s serial slabs %s to %s will be removed:
%s

Removing them cannot be undone.
" "${URL_COUNT}" "${ARG_WAFER}" "${ARG_REGION}" "${SERIAL_SLABS[0]}" "${SERIAL_SLABS[${#SERIAL_SLABS[@]}-1]}" \
  "$(echo "${REMOVE_URLS}" | sed 's/^/  /')"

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

printf "\nremoving %s volume(s), %s at a time (each lists and deletes all of its blocks) ...\n\n" \
       "${URL_COUNT}" "${ARG_PARALLEL}"

# Removing one volume per call shows progress and keeps each call small.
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
  printf "\nremoved %s volume(s)\n\n" "${URL_COUNT}"
else
  printf "
Exiting, failed to remove some of the volumes (see FAILED above),
rerun the script to retry the ones that are left.

"
  exit 1
fi

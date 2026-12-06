#!/bin/bash

set -e

RUN_TIME=$(date +"%Y%m%d_%H%M%S")
# write logs under the directory the script is run from, which is usually a run directory
# containing a symbolic link to this script, rather than under the resolved git script directory
LOG_DIR="${PWD}/logs/00_review"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/review_report_${RUN_TIME}.log"

# Review flag sets that occur throughout wafers 60 and 61 and need no attention.
# Every other flag set is reported as "uncommon" with the serial slab and scans that contain it.
# Each entry is one flag set: a comma separated list of ReviewFlag names (see reviewflag.py),
# e.g. "COMPRESSED_LINES,DISTORTION_Y_NONLINEAR_MAYBE".
COMMON_FLAG_SETS=(
  "NOMINAL"
  "DISTORTION_Y_NONLINEAR_MAYBE"
)

usage() {
  echo "
USAGE:
  $0 --wafer-id <id> [slab options] [report options]

Reports the acquisition review flags and resulting ingestion actions for serial slabs.
By default, the scans already excluded from import by 01_msem_to_render.sh are left out.
Uncommon flag sets (any not listed in COMMON_FLAG_SETS in this script) are always
reported with the serial slab and scans that contain them.

SLAB OPTIONS (at least one slab is required unless --report-excluded-scans is specified):
  --serial-slab <id>          serial slab id to report, repeat to report more than one slab
  --last-serial-slab <id>     report the (inclusive) range of slabs from a single --serial-slab
                              to this serial slab id

REPORT OPTIONS:
  --wafer-id <id>             wafer id, e.g. 61 (required)
  --full-report               also report the flag sets of each slab and its scans with
                              all mfovs USE, by default only the scans with at least one
                              non-USE action are reported (review_report.py --problems_only)
  --show-all-scans            list each scan whose mfovs are all USE (implies --full-report)
  --include-excluded-scans    also report the scans that import excludes for the entire wafer
  --report-excluded-scans     also list the scans that import excludes for the entire wafer
                              (loads the full review array, slow)
  --review-strategy <id>      review strategy id (default 0)

EXAMPLES:
  # problems in a range of slabs
  $0 --wafer-id 61 --serial-slab 70 --last-serial-slab 89

  # full report for specific slabs
  $0 --wafer-id 60 --serial-slab 296 --serial-slab 297 --full-report

  # full report listing every scan
  $0 --wafer-id 60 --serial-slab 296 --show-all-scans

  # every scan of one slab, including the ones import excludes
  $0 --wafer-id 61 --serial-slab 0 --include-excluded-scans

  # list the scans that import excludes for the entire wafer
  $0 --wafer-id 61 --report-excluded-scans
"
  exit 1
}

WAFER_ID=""
SERIAL_SLABS=()
LAST_SERIAL_SLAB=""
REVIEW_STRATEGY="0"
PROBLEMS_ONLY="y"
SHOW_ALL_SCANS="n"
INCLUDE_EXCLUDED_SCANS="n"
REPORT_EXCLUDED_SCANS="n"

while (( $# > 0 )); do
  case "${1}" in
    --wafer-id|--serial-slab|--last-serial-slab|--review-strategy)
      if (( $# < 2 )); then
        echo "ERROR: ${1} requires a value"
        usage
      fi
      case "${1}" in
        --wafer-id) WAFER_ID="${2}" ;;
        --serial-slab) SERIAL_SLABS+=("${2}") ;;
        --last-serial-slab) LAST_SERIAL_SLAB="${2}" ;;
        --review-strategy) REVIEW_STRATEGY="${2}" ;;
      esac
      shift 2
      ;;
    --full-report) PROBLEMS_ONLY="n"; shift ;;
    # review_report.py --problems_only hides the all USE scans, so listing them needs a full report
    --show-all-scans) SHOW_ALL_SCANS="y"; PROBLEMS_ONLY="n"; shift ;;
    --include-excluded-scans) INCLUDE_EXCLUDED_SCANS="y"; shift ;;
    --report-excluded-scans) REPORT_EXCLUDED_SCANS="y"; shift ;;
    -h|--help)
      usage
      ;;
    *)
      echo "ERROR: unknown argument '${1}'"
      usage
      ;;
  esac
done

if [[ -z "${WAFER_ID}" ]]; then
  echo "ERROR: --wafer-id is required"
  usage
fi

if [[ -n "${LAST_SERIAL_SLAB}" && ${#SERIAL_SLABS[@]} -ne 1 ]]; then
  echo "ERROR: --last-serial-slab requires exactly one --serial-slab (the first slab of the range)"
  usage
fi

if [[ ${#SERIAL_SLABS[@]} -eq 0 && "${REPORT_EXCLUDED_SCANS}" == "n" ]]; then
  echo "ERROR: specify --serial-slab and/or --report-excluded-scans"
  usage
fi

for ID in "${SERIAL_SLABS[@]}" "${LAST_SERIAL_SLAB}" "${REVIEW_STRATEGY}"; do
  if [[ -n "${ID}" && ! "${ID}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: '${ID}' is not a non-negative integer"
    usage
  fi
done

if [[ -n "${LAST_SERIAL_SLAB}" ]] && (( LAST_SERIAL_SLAB < SERIAL_SLABS[0] )); then
  echo "ERROR: --last-serial-slab ${LAST_SERIAL_SLAB} is less than --serial-slab ${SERIAL_SLABS[0]}"
  usage
fi

# NOTE: review_report.py derives the xlog path from the wafer id, converts the serial
#       slab ids to magc ids using the xlog, and defaults to skipping the scans that
#       01_msem_to_render.sh already excludes for the wafer

source /groups/hess/hesslab/render/bin/source_miniforge3.sh

conda activate janelia_emrp_3_12

EMRP_ROOT="/groups/hess/hesslab/render/git/EM_recon_pipeline"

export PYTHONPATH="${EMRP_ROOT}/src/python"

ARGS="${EMRP_ROOT}/src/python/janelia_emrp/msem/review_report.py"
ARGS="${ARGS} --wafer_id ${WAFER_ID}"
if [[ -n "${LAST_SERIAL_SLAB}" ]]; then
  ARGS="${ARGS} --serial_slab_range ${SERIAL_SLABS[0]} ${LAST_SERIAL_SLAB}"
elif (( ${#SERIAL_SLABS[@]} > 0 )); then
  ARGS="${ARGS} --serial_slab ${SERIAL_SLABS[*]}"
fi
ARGS="${ARGS} --review_strategy ${REVIEW_STRATEGY}"
if [[ "${PROBLEMS_ONLY}" == "y" ]]; then
  ARGS="${ARGS} --problems_only"
fi
if [[ "${SHOW_ALL_SCANS}" == "y" ]]; then
  ARGS="${ARGS} --show_all_scans"
fi
if [[ "${INCLUDE_EXCLUDED_SCANS}" == "y" ]]; then
  # --exclude_scan with no values tells review_report.py to report every scan
  ARGS="${ARGS} --exclude_scan"
fi
if [[ "${REPORT_EXCLUDED_SCANS}" == "y" ]]; then
  ARGS="${ARGS} --report_excluded_scans"
fi
for FLAG_SET in "${COMMON_FLAG_SETS[@]}"; do
  ARGS="${ARGS} --common_flag_set ${FLAG_SET}"
done

echo """
On ${HOSTNAME} at ${RUN_TIME}

Running:
  python ${ARGS}

Saving output to:
  ${LOG_FILE}
""" | tee -a "${LOG_FILE}"

# shellcheck disable=SC2086
python ${ARGS} 2>&1 | tee -a "${LOG_FILE}"

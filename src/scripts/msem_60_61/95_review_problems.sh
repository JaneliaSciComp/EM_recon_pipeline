#!/bin/bash

set -e

RUN_TIME=$(date +"%Y%m%d_%H%M%S")
# write logs under the directory the script is run from, which is usually a run directory
# containing a symbolic link to this script, rather than under the resolved git script directory
LOG_DIR="${PWD}/logs/00_review"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/review_problems_${RUN_TIME}.log"

usage() {
  echo "
USAGE:
  $0 --wafer-id <id> --first-serial-slab <id> [--last-serial-slab <id>] [--full-report]

Highlights the slab scans with non-USE review actions for a range of serial slabs,
ignoring the scans already excluded from import by 01_msem_to_render.sh.
Use this to find problems that were not accounted for during import.

OPTIONS:
  --wafer-id <id>             wafer id, e.g. 61
  --first-serial-slab <id>    first serial slab id of the (inclusive) range to report
  --last-serial-slab <id>     last serial slab id of the (inclusive) range to report,
                              omit to report only the first serial slab
  --full-report               also report the flag sets of each slab and the count of its
                              all-USE scans (omits review_report.py --problems_only)

EXAMPLES:
  $0 --wafer-id 61 --first-serial-slab 70 --last-serial-slab 89
  $0 --wafer-id 61 --first-serial-slab 0 --last-serial-slab 9 --full-report
  $0 --wafer-id 61 --first-serial-slab 0 --full-report
  REVIEW_STRATEGY=0 $0 --wafer-id 60 --first-serial-slab 0 --last-serial-slab 19

ENVIRONMENT:
  REVIEW_STRATEGY  review strategy id (default 0)
"
  exit 1
}

WAFER_ID=""
FIRST_SERIAL_SLAB=""
LAST_SERIAL_SLAB=""
PROBLEMS_ONLY="y"

while (( $# > 0 )); do
  case "${1}" in
    --wafer-id|--first-serial-slab|--last-serial-slab)
      if (( $# < 2 )); then
        echo "ERROR: ${1} requires a value"
        usage
      fi
      case "${1}" in
        --wafer-id) WAFER_ID="${2}" ;;
        --first-serial-slab) FIRST_SERIAL_SLAB="${2}" ;;
        --last-serial-slab) LAST_SERIAL_SLAB="${2}" ;;
      esac
      shift 2
      ;;
    --full-report)
      PROBLEMS_ONLY="n"
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "ERROR: unknown argument '${1}'"
      usage
      ;;
  esac
done

if [[ -z "${WAFER_ID}" || -z "${FIRST_SERIAL_SLAB}" ]]; then
  echo "ERROR: --wafer-id and --first-serial-slab are required"
  usage
fi

if [[ -z "${LAST_SERIAL_SLAB}" ]]; then
  LAST_SERIAL_SLAB="${FIRST_SERIAL_SLAB}"
fi

for SLAB_ID in "${FIRST_SERIAL_SLAB}" "${LAST_SERIAL_SLAB}"; do
  if [[ ! "${SLAB_ID}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: serial slab id '${SLAB_ID}' is not a non-negative integer"
    usage
  fi
done

REVIEW_STRATEGY="${REVIEW_STRATEGY:-0}"

# NOTE: review_report.py derives the xlog path from the wafer id, converts the serial
#       slab ids to magc ids using the xlog, and defaults to skipping the scans that
#       01_msem_to_render.sh already excludes for the wafer

source /groups/hess/hesslab/render/bin/source_miniforge3.sh

conda activate janelia_emrp_3_12

EMRP_ROOT="/groups/hess/hesslab/render/git/EM_recon_pipeline"

export PYTHONPATH="${EMRP_ROOT}/src/python"

ARGS="${EMRP_ROOT}/src/python/janelia_emrp/msem/review_report.py"
ARGS="${ARGS} --wafer_id ${WAFER_ID}"
ARGS="${ARGS} --serial_slab_range ${FIRST_SERIAL_SLAB} ${LAST_SERIAL_SLAB}"
ARGS="${ARGS} --review_strategy ${REVIEW_STRATEGY}"
if [[ "${PROBLEMS_ONLY}" == "y" ]]; then
  ARGS="${ARGS} --problems_only"
fi

echo """
On ${HOSTNAME} at ${RUN_TIME}

Running:
  python ${ARGS}

Saving output to:
  ${LOG_FILE}
""" | tee -a "${LOG_FILE}"

# shellcheck disable=SC2086
python ${ARGS} 2>&1 | tee -a "${LOG_FILE}"

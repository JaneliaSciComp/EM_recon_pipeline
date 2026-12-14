#!/bin/bash

# ----------------------------------------------------------------------------
# Variant of ../load_data_for_02_align_run.sh that aligns the stacks in 3D with render (instead of
# stitching only) for comparison with the SOFIMA results, using the cross layer matches added by
# load_data_for_01_match_runs.sh.
#
# It restores the creep corrected results of that cross match run (the <slab group>_cross_creep
# 01_match dump), runs 02_align/pipe.02.w6n.align-3d.json to create the _gc_bc_par_cc_align stacks,
# and dumps them to the <slab group>_cross 02_align slab group so that the original stitch only
# 02_align dumps are kept.

# These scripts live in the cross subdirectory, but the shared setup (and the paths it derives
# from SCRIPT_DIR, like GOOGLE_CLOUD_DIR) expects the pipeline directory.
SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)

STAGE="02_align"
SLABS_PER_RUN=auto

# Pull --only-stack out of the parameters before setup_load_data_variables.sh parses the rest
# (it can come before, between, or after the other values).
ONLY_STACK_ARG=""
SETUP_ARGS=()
while (( $# > 0 )); do
  case "${1}" in
    --only-stack)
      if [ -z "${2:-}" ]; then
        printf "\nExiting, --only-stack requires a value (e.g. w61_s070_r00)\n\n"
        exit 1
      fi
      ONLY_STACK_ARG="${2}"
      shift 2
      ;;
    *)
      SETUP_ARGS+=("${1}")
      shift
      ;;
  esac
done
set -- ${SETUP_ARGS[@]+"${SETUP_ARGS[@]}"}

USAGE_OPTIONS="[--only-stack <w<wafer>_s<serial>_r<region>>]"
USAGE_DETAILS="  --only-stack  align just this one stack of the run (e.g. w61_s070_r00 for a test run),
                use the same value that was passed to load_data_for_01_match_runs.sh
                (use this instead of --regions, which would change the slab group suffix)

  Examples:
    $(basename "$0") 61 70 C                            # all of the s070 to s074 stacks
    $(basename "$0") 61 70 C --only-stack w61_s070_r00  # just w61_s070_r00"

# shellcheck source=../setup_load_data_variables.sh
source "${SCRIPT_DIR}/setup_load_data_variables.sh"

if [ -n "${REGIONS_ARG}" ] && [ -n "${ONLY_STACK_ARG}" ]; then
  printf "\nExiting, use --only-stack or --regions, not both\n\n"
  exit 1
fi

PIPELINE_JSON="${STAGE}/pipe.02.w6n.align-3d.json"

# These need to match the slab group names used by load_data_for_01_match_runs.sh.
if [ -n "${ONLY_STACK_ARG}" ]; then

  if [[ ! "${ONLY_STACK_ARG}" =~ ^w([0-9]+)_s([0-9]{3})_(r[0-9]{2})$ ]]; then
    printf "\nExiting, --only-stack '%s' is not w<wafer>_s<serial>_r<region> (e.g. w61_s070_r00)\n\n" \
           "${ONLY_STACK_ARG}"
    exit 1
  fi

  ONLY_WAFER="${BASH_REMATCH[1]}"
  ONLY_SERIAL="${BASH_REMATCH[2]}"
  ONLY_REGION="${BASH_REMATCH[3]}"
  ONLY_SERIAL_NUMBER=$(( 10#${ONLY_SERIAL} ))

  if [ "${ONLY_WAFER}" != "${WAFER}" ] ||
     (( ONLY_SERIAL_NUMBER < 10#${FIRST_SERIAL} )) || (( ONLY_SERIAL_NUMBER > 10#${LAST_SERIAL} )) ||
     [[ " ${SLAB_REGIONS[*]} " != *" ${ONLY_REGION} "* ]]; then
    printf "\nExiting, --only-stack %s is not one of the w%s s%s to s%s (%s) stacks of this run\n\n" \
           "${ONLY_STACK_ARG}" "${WAFER}" "${FIRST_SERIAL}" "${LAST_SERIAL}" "${SLAB_REGIONS[*]}"
    exit 1
  fi

  RUN_SLAB_GROUP="s${ONLY_SERIAL}_${ONLY_REGION}_${SLAB_GROUP_SUFFIX}"
  RUN_LABEL="w${WAFER}-s${ONLY_SERIAL}-${ONLY_REGION}"
  RUN_STACK_COUNT=1

  # A single stack is solved as one block (sizeZ 100 covers all of its layers), so only one executor
  # does the block solve and its core count sets the solver thread count.  02_run_pipeline.sh requires
  # at least 2 executors, so use 2 with the maximum 16 cores (one will mostly be idle).
  RUN_EXECUTOR_ARGS="2  16  premium  2"

else

  RUN_SLAB_GROUP="${SLAB_GROUP}"
  RUN_LABEL="w${WAFER}-s${FIRST_SERIAL}-to-s${LAST_SERIAL}"
  RUN_STACK_COUNT="${STACKS_PER_RUN}"

  # each stack is its own block (sizeZ 100), so blocks are solved in parallel on the executors
  RUN_EXECUTOR_ARGS="50  4  premium  50"

fi

# the creep corrected cross match results to restore
CROSS_CREEP_SLAB_GROUP="${RUN_SLAB_GROUP}_cross_creep"

CROSS_SLAB_GROUP="${RUN_SLAB_GROUP}_cross"
RUN_DUMP_DIR="${VM_BASE_DUMP_DIR}/${STAGE}/${PROJECT_GROUP}/${CROSS_SLAB_GROUP}"
RUN_PARMS="--stage ${STAGE} --project ${PROJECT_GROUP} --slab-group ${CROSS_SLAB_GROUP} --pattern bc_par_cc_align"

BATCH_NAME="align3d-${RUN_LABEL}"

echo "
# ----------------------------------------------------------------------------
# Run $(date)

VM ${VM_LABEL}, slab group ${SLAB_GROUP}, project group ${PROJECT_GROUP}

Run file: ${RUN_FILE}

cd ${GOOGLE_CLOUD_DIR}

# -------------------------------------
# Setup VM:

# Typical case (continuing on the VM used for the cross match run): the _par stacks need to be removed
# and the _par_cc stacks kept.  The _par_match collections are renamed to _par_cc_match so they can be left as is.
${RIC_CMD} './remove-collections.sh --db render --method keep --items \"$(itemsForEachStack 2 2 "${RUN_STACK_COUNT}")\"'

# To setup new VM, run:
${RIC_CMD} './db-restore-collections.sh --pattern \"01_match.*${CROSS_CREEP_SLAB_GROUP}/\"'

# Check what is loaded (there should be _gc_bc_par_cc stacks and _gc_bc_par_cc_match collections):
${RIC_CMD} './list-stacks.sh'
${RIC_CMD} './list-match-collections.sh'

# -------------------------------------
# Run pipeline batch job:

# Each stack is solved as a single block by one executor using that executor's cores as solver threads,
# so the solve for a stack can not be spread across executors.  Watch the executor log 'solve: block ..., run N:'
# lines (N goes from 0 to 4) to follow progress.  Batches are stopped by Dataproc after 24 hours (--ttl=24h).
#
# These times are for the stitch only runs (see ../load_data_for_02_align_run.sh), 3D solves take much longer:
#  50 4-core executor runs take ~2.5 hours (2 to 3 for w61-s000-to-s069) and 14 concurrent runs will use 2856 cores (204 cores per run)
#  60 4-core executor runs take ~1.5 hours (1.2 to 2 for w61-s070-to-s179) and 12 concurrent runs will use 2928 cores (244 cores per run)

./02_run_pipeline.sh  ${VM_IP}  ${PIPELINE_JSON}  ${RUN_EXECUTOR_ARGS}  ${BATCH_NAME}  disableDynamic | tee -a \"${RUN_FILE}\"

# If needed, use the following to download the driver log:
./dataproc/download_driver_log.sh --batch-id ${BATCH_NAME}

# -------------------------------------
# After the run completes, save result data:

# The render collection dump takes 30 seconds, dump directory is: ${RUN_DUMP_DIR}/render

# The dump will prompt for confirmation before continuing.
${DUMP_DB_CMD} render ${RUN_PARMS}'

" | tee -a "${RUN_FILE}"

echo "
Appended run information to:
  ${RUN_FILE}
"

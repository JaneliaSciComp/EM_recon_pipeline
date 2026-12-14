#!/bin/bash

# ----------------------------------------------------------------------------
# Variant of ../load_data_for_01_match_runs.sh that adds cross layer matches to completed 01_match
# results, so that the stacks can be aligned in 3D by render (see 02_align/pipe.02.w6n.align-3d.json)
# for comparison with the SOFIMA results.
#
# It restores the original (pre-creep) 01_match dump, removes the patched match pairs, derives the
# cross layer matches and re-patches with pipe.01a.w6n.cross-match-patch.json, and then runs creep
# correction, which has to come after all match derivation and patching.
#
# The results are dumped to <slab group>_cross and <slab group>_cross_creep so that the original
# 01_match dumps are kept.

# These scripts live in the cross subdirectory, but the shared setup (and the paths it derives
# from SCRIPT_DIR, like GOOGLE_CLOUD_DIR) expects the pipeline directory.
SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)

STAGE="01_match"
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
USAGE_DETAILS="  --only-stack  only restore and process this one stack of the run (e.g. w61_s070_r00 for a test run),
                the run's other stacks and match collections are skipped with db-restore-collections.sh
                --exclude-pattern (use this instead of --regions, which would change the slab group
                suffix of the 01_match dump to restore)

  Examples:
    $(basename "$0") 61 70 C                            # all of the s070 to s074 stacks
    $(basename "$0") 61 70 C --only-stack w61_s070_r00  # just w61_s070_r00"

# shellcheck source=../setup_load_data_variables.sh
source "${SCRIPT_DIR}/setup_load_data_variables.sh"

if [ -n "${REGIONS_ARG}" ] && [ -n "${ONLY_STACK_ARG}" ]; then
  printf "\nExiting, use --only-stack or --regions, not both\n\n"
  exit 1
fi

MATCH_PIPELINE_JSON="${STAGE}/pipe.01a.w6n.cross-match-patch.json"
CREEP_PIPELINE_JSON="${STAGE}/pipe.01b.w6n.creep-correct.json"

# The run's stacks (as <serial number> <region> pairs), and the exclude pattern that keeps
# db-restore-collections.sh from loading the others.  db-restore-collections.sh greps the pattern
# against each collection name (e.g. hess_wafers_60_61__w61_s071_r00_gc_bc_par_match), and stack
# metadata for the excluded stacks is removed after the restore.
RUN_STACKS=()
EXCLUDE_PATTERN=""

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

  RUN_STACKS=("${ONLY_SERIAL_NUMBER} ${ONLY_REGION}")

  # skip the project's other slabs (the dump should only have the run's slabs, but the whole
  # project is covered in case it has more) and the kept slab's other regions
  for (( SERIAL_NUMBER = 10#${FIRST_PROJECT}; SERIAL_NUMBER <= 10#${LAST_PROJECT}; SERIAL_NUMBER++ )); do
    if (( SERIAL_NUMBER != ONLY_SERIAL_NUMBER )); then
      EXCLUDE_PATTERN="${EXCLUDE_PATTERN:+${EXCLUDE_PATTERN}|}$(printf "_s%03d_" "${SERIAL_NUMBER}")"
    fi
  done
  for REGION in "${SLAB_REGIONS[@]}"; do
    if [ "${REGION}" != "${ONLY_REGION}" ]; then
      EXCLUDE_PATTERN="${EXCLUDE_PATTERN:+${EXCLUDE_PATTERN}|}_s${ONLY_SERIAL}_${REGION}_"
    fi
  done

  # keep the one stack's dumps (and batch names) apart from those of a later full run of the slab group
  RUN_SLAB_GROUP="s${ONLY_SERIAL}_${ONLY_REGION}_${SLAB_GROUP_SUFFIX}"
  RUN_LABEL="w${WAFER}-s${ONLY_SERIAL}-${ONLY_REGION}"

else

  for (( SERIAL_NUMBER = 10#${FIRST_SERIAL}; SERIAL_NUMBER <= 10#${LAST_SERIAL}; SERIAL_NUMBER++ )); do
    for REGION in "${SELECTED_REGIONS[@]}"; do
      RUN_STACKS+=("${SERIAL_NUMBER} ${REGION}")
    done
  done

  RUN_SLAB_GROUP="${SLAB_GROUP}"
  RUN_LABEL="w${WAFER}-s${FIRST_SERIAL}-to-s${LAST_SERIAL}"

fi

# double quoted because the restore command is printed inside single quotes
EXCLUDE_PATTERN_ARG=""
if [ -n "${EXCLUDE_PATTERN}" ]; then
  EXCLUDE_PATTERN_ARG=" --exclude-pattern \"${EXCLUDE_PATTERN}\""
fi

CROSS_SLAB_GROUP="${RUN_SLAB_GROUP}_cross"
CREEP_SLAB_GROUP="${CROSS_SLAB_GROUP}_creep"

# The negative lookahead keeps the creep corrected _cc stacks out of the match run dump.  The pattern
# is double quoted for the shell in the container because ( and ! are special there, and double rather
# than single quotes are needed since the dump command is already inside single quotes.
RUN_DUMP_DIR="${VM_BASE_DUMP_DIR}/${STAGE}/${PROJECT_GROUP}/${CROSS_SLAB_GROUP}"
RUN_PARMS="--stage ${STAGE} --project ${PROJECT_GROUP} --slab-group ${CROSS_SLAB_GROUP} --pattern \"bc_par(?!_cc)\""

CREEP_DUMP_DIR="${VM_BASE_DUMP_DIR}/${STAGE}/${PROJECT_GROUP}/${CREEP_SLAB_GROUP}"
CREEP_PARMS="--stage ${STAGE} --project ${PROJECT_GROUP} --slab-group ${CREEP_SLAB_GROUP} --pattern bc_par_cc"

BATCH_NAME="cross-${RUN_LABEL}"
CREEP_BATCH_NAME="creep-cross-${RUN_LABEL}"

# the patched pair removal script is in the render repo next to this one
# (see copy_jars_and_pipeline_json.sh for the git directory layout)
REMOVE_PATCHED_SCRIPT="remove-patched-match-pairs.sh"
LOCAL_REMOVE_PATCHED_SCRIPT="/Users/trautmane/projects/git/render/render-ws-with-mongo-db/other/${REMOVE_PATCHED_SCRIPT}"

# One removal command for each of the run's stacks.  Some slabs do not have every region
# (e.g. slab 179 only has r00), and the removal script stops with an error for those.
REMOVE_PATCHED_CMDS=""
for RUN_STACK in "${RUN_STACKS[@]}"; do
  read -r SERIAL_NUMBER REGION <<< "${RUN_STACK}"
  STACK=$(printf "w%s_s%03d_%s_gc_bc_par" "${WAFER}" "${SERIAL_NUMBER}" "${REGION}")
  REMOVE_PATCHED_CMDS="${REMOVE_PATCHED_CMDS}${RIC_CMD} './other/${REMOVE_PATCHED_SCRIPT} --stack ${STACK}'
"
done

echo "
# ----------------------------------------------------------------------------
# Run $(date)

VM ${VM_LABEL}, slab group ${SLAB_GROUP}, project group ${PROJECT_GROUP}

Run file: ${RUN_FILE}

cd ${GOOGLE_CLOUD_DIR}

# -------------------------------------
# Setup VM:

# Start with a VM that has no other ${PROJECT_GROUP} data loaded, then restore the original (pre-creep)
# 01_match results (the _creep dumps are skipped because the pattern ends with the slab group suffix).
${RIC_CMD} './db-restore-collections.sh --pattern \"01_match.*s${FIRST_SERIAL}.*${SLAB_GROUP_SUFFIX}/\"${EXCLUDE_PATTERN_ARG}'

# Check what is loaded (there should be _gc_bc_par stacks and _gc_bc_par_match collections but no _cc ones):
${RIC_CMD} './list-stacks.sh'
${RIC_CMD} './list-match-collections.sh'

# -------------------------------------
# Remove the patched match pairs:

# If the VM image was built before ${REMOVE_PATCHED_SCRIPT} was added to render, copy it into the container first:
./copy_to_container.sh --vm ${VM_LETTER} --file ${LOCAL_REMOVE_PATCHED_SCRIPT} --target-dir /var/www/render/other

# Each command shows the patched pair counts by weight and asks before removing them
# (all of the patched pairs should be same layer pairs).
${REMOVE_PATCHED_CMDS}
# -------------------------------------
# Run cross match and patch pipeline batch job:

./02_run_pipeline.sh  ${VM_IP}  ${MATCH_PIPELINE_JSON}  50  4  premium  50  ${BATCH_NAME}  disableDynamic | tee -a \"${RUN_FILE}\"

# If needed, use the following to download the driver log:
./dataproc/download_driver_log.sh --batch-id ${BATCH_NAME}

# -------------------------------------
# After the cross match run completes, save result data:

# The render collection dump takes 30 seconds, dump directory is: ${RUN_DUMP_DIR}/render
# The match collection dump takes 10 minutes, dump directory is: ${RUN_DUMP_DIR}/match

# Each of the dumps will prompt for confirmation before continuing.
# They are together here in one line so that you can copy and paste the line to run all dumps.
${DUMP_DB_CMD} render ${RUN_PARMS}' && ${DUMP_DB_CMD} match ${RUN_PARMS}'

# -------------------------------------
# Run creep correction pipeline batch job (must come after all match derivation and patching):

#  10 4-core executor runs take 10 to 17 minutes and 26 concurrent runs will use 1144 cores (44 cores per run)
#  25 4-core executor run takes same amount of time as 10 4-core executor run because it serially goes
#                         through each stack and then parallelizes work by z layer

./02_run_pipeline.sh  ${VM_IP}  ${CREEP_PIPELINE_JSON}  10  4  premium  10  ${CREEP_BATCH_NAME}  disableDynamic | tee -a \"${RUN_FILE}\"

# If needed, use the following to download the driver log:
./dataproc/download_driver_log.sh --batch-id ${CREEP_BATCH_NAME}

# -------------------------------------
# After the creep correction run completes, save result data:

# The creep render collection dump takes 30 seconds, dump directory is: ${CREEP_DUMP_DIR}/render
# The creep match collection dump takes 10 minutes, dump directory is: ${CREEP_DUMP_DIR}/match

# Each of the dumps will prompt for confirmation before continuing.
# They are together here in one line so that you can copy and paste the line to run all dumps.
${DUMP_DB_CMD} render ${CREEP_PARMS}' && ${DUMP_DB_CMD} match ${CREEP_PARMS}'

# -------------------------------------
# Then run the 3D alignment (02_align/pipe.02.w6n.align-3d.json) on the _cc stacks,
# restoring the creep corrected results with --pattern \"01_match.*${CREEP_SLAB_GROUP}/\".
" | tee -a "${RUN_FILE}"

echo "
Appended run information to:
  ${RUN_FILE}
"

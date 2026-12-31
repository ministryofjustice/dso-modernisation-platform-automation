#!/bin/bash
#
# Helper script for starting/stopping BIP environment cleanly
#
# To shutdown environment cleanly as per https://me.sap.com/notes/0002390652:
# See usage for more detail

DRYRUN=0
VERBOSE=0
FORCE=0
QUICK_MODE=0
GAP_SECS=0
LBS=
CMS_START_STOP_SEQUENTIAL_WAIT_SECS=
APP_START_STOP_SEQUENTIAL_WAIT_SECS=
WEB_START_STOP_SEQUENTIAL_WAIT_SECS=
EC2_RUN_SCRIPT=$(dirname "$0")/../run_script_on_ec2.sh
STAGE3_WAIT_SECS=600
STAGE1_TIMEOUT_SECS=900
STAGE2_TIMEOUT_SECS=900
STAGE3_TIMEOUT_SECS=$((STAGE3_WAIT_SECS+300))
STAGE4_TIMEOUT_SECS=900
STAGE5_TIMEOUT_SECS=900
STAGE6_TIMEOUT_SECS=900
STAGE7_TIMEOUT_SECS=900
STAGE8_TIMEOUT_SECS=900

usage() {
  echo "Usage $0: <opts> <cmd>

Where <opts>:
  -3 wait_secs              Override default pipeline stage 3 wait time
  -a wait_secs              Start/Stop APP EC2s sequentially and leave wait_secs in between each
  -c wait_secs              Start/Stop CMS EC2s sequentially and leave wait_secs in between each
  -d                        Enable dryrun for maintenance mode commands
  -e <env>                  Set delius-mis environment
  -f                        Force start/stop
  -g <seconds>              The gap to wait between each ccm.sh command
  -l public                 Select LB endpoint(s)
  -q                        Do quick stop in pipeline mode, i.e. only disable AdaptiveJobServer
  -v                        Enable verbose debug
  -w wait_secs              Start/Stop WEB EC2s sequentially and leave wait_secs in between each

Where <cmd>:
  ec2        display                                  - display status of ec2s
  env        aws-account                              - display aws account name
  lb         maintenance-mode    enable|disable|check - enable, disable or check maintenance mode on given LB
  lb         get-target-group    arn|health|name      - get target group ARN, health or name on given LB
  lb         get-json            rules|rule           - debug lb json
  rclone     start|stop                               - start and stop rclone-sync
  pipeline   start|stop|shutdown all|0R12345678       - start and stop services with given stages/steps, use dryrun flag to check, shutdown stops EC2 as well

For pipeline stop and shutdown, below steps are run 0 through to 8
For pipeline start, below steps are run in reverse order 8 through to 0:
  STAGE      STOP          START    DESCRIPTION
  0          enable     or disable  maintenance mode on LB
  R          stop       or start    rclone-sync
  1          stop       or start    on web servers
  2          disable    or enable   all BIP servers barring CMS and FRS
  3          wait 10 minutes
  4          stop       or start    BIP event servers
  5          stop       or start    BIP job servers
  6          stop       or start    BIP processing servers
  7          stop       or start    all other servers
  8          stop       or start    SIA

NOTE: in quick mode, only AdaptiveJobServers are disabled in stage 2, and stages 4-7 are skipped
" >&2
  return 1
}

debug() {
  if ((VERBOSE != 0)); then
    echo "DEBUG: $*" >&2
  fi
}

dryrun_debug() {
  if ((DRYRUN != 0)); then
    echo "DRYRUN: $*" >&2
  elif ((VERBOSE != 0)); then
    echo "DEBUG: $*" >&2
  fi
}

error() {
  echo "$@" >&2
}

set_env_variables() {
  PUBLIC_LB_RULE_MAINTENANCE_PRIORITY=999
  PUBLIC_LB_PORT=443

  if [[ $NDMIS_ENVIRONMENT == dev ]]; then
    AWS_ACCOUNT="delius-mis-development"
    PUBLIC_LB_NAME="dev-mis-alb"
    PUBLIC_LB_BACKEND_TARGET_GROUP="dev-mis-alb-bws-tg"
    PUBLIC_LB_URL="dev.delius-mis.hmpps-development.modernisation-platform.service.justice.gov.uk"
    if [[ -z $LBS ]]; then
      LBS="public"
    fi
  elif [[ $NDMIS_ENVIRONMENT == stage ]]; then
    AWS_ACCOUNT="delius-mis-preproduction"
    PUBLIC_LB_NAME="stage-mis-alb"
    PUBLIC_LB_BACKEND_TARGET_GROUP="stage-mis-alb-bws-tg"
    PUBLIC_LB_URL="stage.delius-mis.hmpps-preproduction.modernisation-platform.service.justice.gov.uk"
    if [[ -z $LBS ]]; then
      LBS="public"
    fi
  elif [[ $NDMIS_ENVIRONMENT == preprod ]]; then
    AWS_ACCOUNT="delius-mis-preproduction"
    PUBLIC_LB_NAME="preprod-mis-alb"
    PUBLIC_LB_BACKEND_TARGET_GROUP="preprod-mis-alb-bws-tg"
    PUBLIC_LB_URL="preprod.delius-mis.hmpps-preproduction.modernisation-platform.service.justice.gov.uk"
    if [[ -z $LBS ]]; then
      LBS="public"
    fi
  elif [[ $NDMIS_ENVIRONMENT == prod ]]; then
    AWS_ACCOUNT="delius-mis-production"
    PUBLIC_LB_NAME="prod-mis-alb"
    PUBLIC_LB_BACKEND_TARGET_GROUP="prod-mis-alb-bws-tg"
    PUBLIC_LB_URL="reporting.probation.service.justice.gov.uk"
    if [[ -z $LBS ]]; then
      LBS="public"
    fi
  else
    error "Unsupported delius-mis-environment value '$NDMIS_ENVIRONMENT'"
    return 1
  fi
}

get_ec2_server_info() {
  # return space separated list of ec2_name:instance_id:running_status
  local json
  local ec2id
  local ec2ids
  local name
  local status

  debug "aws ec2 describe-instances --filters 'Name=tag:delius-environment,Values=$NDMIS_ENVIRONMENT' 'Name=tag:$1,Values=$2'"
  if ! json=$(aws ec2 describe-instances --no-cli-pager --filters "Name=tag:delius-environment,Values=$NDMIS_ENVIRONMENT" "Name=tag:$1,Values=$2"); then
    return 1
  fi
  ec2ids=$(jq -r ".Reservations[].Instances[].InstanceId" <<< "$json")
  (
    for ec2id in $ec2ids; do
      if ! name=$(jq -r ".Reservations[].Instances[] | select(.InstanceId==\"$ec2id\") | .Tags[] | select(.Key==\"Name\") | .Value" <<< "$json"); then
        return 1
      fi
      if ! status=$(jq -r ".Reservations[].Instances[] | select(.InstanceId==\"$ec2id\") | .State.Name" <<< "$json"); then
        return 1
      fi
      if [[ -z $name || -z $status ]]; then
        error "Unable to retrieve name and/or status for $ec2id; name=$name, status=$status"
        return 1
      fi
      echo "$name:$ec2id:$status"
    done
  ) | xargs
}

set_env_ec2_info() {
  if ! CMS_EC2_INFO=$(get_ec2_server_info "server-type" "delius-bip-cms"); then
    return 1
  fi
  if ! APP_EC2_INFO=$(get_ec2_server_info "server-type" "delius-bip-app"); then
    return 1
  fi
  if ! WEB_EC2_INFO=$(get_ec2_server_info "server-type" "delius-bip-web"); then
    return 1
  fi

  if [[ -z $APP_EC2_INFO && -z $CMS_EC2_INFO ]]; then
    error "Error retrieving EC2 info with delius-bip-cms and delius-bip-app tags"
    return 1
  fi

  EXPECTED_WEB_EC2_COUNT=$(echo "$WEB_EC2_INFO" | wc -w | tr -d " ")
}

set_env_lb() {
  if [[ $1 == "public" ]]; then
    LB_NAME=$PUBLIC_LB_NAME
    LB_RULE_MAINTENANCE_PRIORITY=$PUBLIC_LB_RULE_MAINTENANCE_PRIORITY
    LB_PORT=$PUBLIC_LB_PORT
    LB_BACKEND_TARGET_GROUP=$PUBLIC_LB_BACKEND_TARGET_GROUP
    LB_URL=$PUBLIC_LB_URL
  else
    error "Unexpected lb '$1', expected public"
    return 1
  fi
}

lb_get_listener_rules_json() {
  local lbarn
  local listenerarn

  debug "aws elbv2 describe-load-balancers"
  lbarn=$(aws elbv2 describe-load-balancers --no-cli-pager | jq -r '.LoadBalancers[] | select(.LoadBalancerName=="'"$LB_NAME"'").LoadBalancerArn')
  if [[ -z $lbarn ]]; then
    error "Error retrieving load balancer details for $LB_NAME"
    return 1
  fi
  debug "aws elbv2 describe-listeners --load-balancer-arn '$lbarn'"
  listenerarn=$(aws elbv2 describe-listeners --load-balancer-arn "$lbarn" --no-cli-pager | jq -r '.Listeners[] | select(.Port=='"$LB_PORT"').ListenerArn')
  if [[ -z $listenerarn ]]; then
    error "Error retrieving load balancer port $LB_PORT listener for $LB_NAME"
    return 1
  fi
  debug "aws elbv2 describe-rules --listener-arn '$listenerarn'"
  aws elbv2 describe-rules --listener-arn "$listenerarn" --no-cli-pager
}

lb_get_rule_json() {
  local rules_json
  local rules_json1
  local rules_json2
  local rules_json3
  local num_rules

  if ! rules_json1=$(lb_get_listener_rules_json); then
    return 1
  fi
  if ! rules_json2=$(jq '.Rules[] | select(.Actions | length != 0)' <<< "$rules_json1"); then
    debug "$rules_json1"
    error "Error finding rules with actions"
    return 1
  fi
  if ! rules_json3=$(jq -s '.[] | select(.Priority != "'"$LB_RULE_MAINTENANCE_PRIORITY"'")' <<< "$rules_json2"); then
    debug "$rules_json2"
    error "Error finding rules excluding maintenance mode"
    return 1
  fi
  if ! rules_json=$(jq -s '.[] | select([.Conditions[].Values[] == "'"$LB_URL"'"] | any)' <<< "$rules_json3"); then
    debug "$rules_json3"
    error "Error finding rules with conditions matching $LB_URL"
    return 1
  fi
  num_rules=$(jq -s '. | length' <<< "$rules_json")
  if [[ -z $num_rules ]]; then
    debug "$rules_json"
    error "Error counting lb rules for $LB_URL"
    return 1
  fi
  if [[ $num_rules -eq 0 ]]; then
    debug "$rules_json3"
    error "Error finding matching lb rule for $LB_URL"
    return 1
  fi
  if [[ $num_rules -ne 1 ]]; then
    debug "$rules_json"
    error "Error finding unique lb rule for $LB_URL"
    return 1
  fi
  echo "$rules_json"
}

lb_disable_maintenance_mode() {
  local logprefix
  local lbrulejson
  local priority
  local num_priorities
  local rulearn
  local json

  logprefix=$1
  if ! lbrulejson=$(lb_get_rule_json); then
    return 1
  fi
  rulearn=$(jq -r '.RuleArn' <<< "$lbrulejson")
  priority=$(jq -r '.Priority' <<< "$lbrulejson")
  num_priorities=$(wc -l <<< "$priority" | tr -d " ")
  if [[ -z $priority || $num_priorities != "1" ]]; then
    debug "$lbrulejson"
    error "${logprefix}Error detecting weblogic lb rule priority $num_priorities"
    return 1
  fi
  if ((priority > LB_RULE_MAINTENANCE_PRIORITY)); then
    newpriority=$((priority - 1000))
    dryrun_debug "${logprefix}aws elbv2 set-rule-priorities --rule-priorities 'RuleArn=$rulearn,Priority=$newpriority' --no-cli-pager"
    if (( DRYRUN == 0 )); then
      json=$(aws elbv2 set-rule-priorities --rule-priorities "RuleArn=$rulearn,Priority=$newpriority" --no-cli-pager)
      debug "$json"
      echo "${logprefix}maintenance mode disabled"
    fi
  else
    echo "${logprefix}maintenance mode already disabled"
  fi
}

lb_enable_maintenance_mode() {
  local logprefix
  local lbrulejson
  local priority
  local num_priorities
  local rulearn
  local json

  logprefix=$1
  if ! lbrulejson=$(lb_get_rule_json); then
    return 1
  fi
  rulearn=$(jq -r '.RuleArn' <<< "$lbrulejson")
  priority=$(jq -r '.Priority' <<< "$lbrulejson")
  num_priorities=$(wc -l <<< "$priority" | tr -d " ")
  if [[ -z $priority || $num_priorities != "1" ]]; then
    debug "$lbrulejson"
    error "${logprefix}Error detecting weblogic lb rule priority"
    return 1
  fi
  if ((priority < LB_RULE_MAINTENANCE_PRIORITY)); then
    newpriority=$((priority + 1000))
    dryrun_debug "aws elbv2 set-rule-priorities --rule-priorities 'RuleArn=$rulearn,Priority=$newpriority' --no-cli-pager"
    if (( DRYRUN == 0 )); then
      json=$(aws elbv2 set-rule-priorities --rule-priorities "RuleArn=$rulearn,Priority=$newpriority" --no-cli-pager)
      debug "$json"
      echo "${logprefix}maintenance mode enabled"
    fi
  else
    echo "${logprefix}maintenance mode already enabled"
  fi
}

lb_get_maintenance_mode() {
  local lbrulejson
  local priority
  local num_priorities

  if ! lbrulejson=$(lb_get_rule_json); then
    return 1
  fi
  priority=$(jq -r '.Priority' <<< "$lbrulejson")
  num_priorities=$(wc -l <<< "$priority" | tr -d " ")
  if [[ -z $priority || $num_priorities != "1" ]]; then
    debug "$lbrulejson"
    error "Error detecting weblogic lb rule priority"
    return 1
  fi
  if ((priority < LB_RULE_MAINTENANCE_PRIORITY)); then
    echo "disabled"
  else
    echo "enabled"
  fi
}

lb_get_target_group_arn() {
  local lbrulejson
  local targetgrouparns

  if ! lbrulejson=$(lb_get_rule_json); then
    return 1
  fi
  targetgrouparns=$(jq -r '.Actions[] | select(.Type == "forward").TargetGroupArn' <<< "$lbrulejson" | grep "$LB_BACKEND_TARGET_GROUP")
  num_targetgrouparns=$(wc -l <<< "$targetgrouparns" | tr -d " ")
  if [[ -z $targetgrouparns || $num_targetgrouparns != "1" ]]; then
    debug "$lbrulejson"
    error "Error detecting backend target group arn"
    return 1
  fi
  echo "$targetgrouparns"
}

lb_get_target_group_health() {
  local arn
  local json
  local healthy_ec2s

  if ! arn=$(lb_get_target_group_arn); then
    return 1
  fi

  debug "aws elbv2 describe-target-health --target-group-arn '$arn'"
  json=$(aws elbv2 describe-target-health --target-group-arn "$arn" --no-cli-pager)
  healthy_ec2s=$(jq -r '.TargetHealthDescriptions[] | select(.TargetHealth.State == "healthy").Target.Id' <<< "$json")
  if [[ -z $healthy_ec2s ]]; then
    echo 0
  else
    wc -l <<< "$healthy_ec2s" | tr -d " "
  fi
}

lb_get_target_group_name() {
  local arn
  local targetgroup

  if ! arn=$(lb_get_target_group_arn); then
    return 1
  fi
  targetgroup=$(cut -d/ -f2 <<< "$arn" | cut -d- -f1-4)
  if [[ -z $targetgroup ]]; then
    error "Error extracting target group from arn: $arn"
    return 1
  fi
  echo "$targetgroup"
}

lb_wait_for_target_group_health() {
  local healthy_ec2_count
  local i
  local n
  local lb_env
  local logprefix

  logprefix=$1
  lb_env=$2
  expected_healthy_ec2_count=$3

  set_env_lb "$lb_env"
  n=15
  for i in $(seq 1 $n); do
    healthy_ec2_count=$(lb_get_target_group_health)
    if ((healthy_ec2_count == expected_healthy_ec2_count )); then
      return 0
    elif ((DRYRUN != 0)); then
      echo "${logprefix}DRYRUN: skipping waiting for $healthy_ec2_count/$expected_healthy_ec2_count healthy EC2(s)"
      return 0
    fi
    echo "${logprefix}[$i/$n]: waiting for $healthy_ec2_count/$expected_healthy_ec2_count healthy EC2(s)"
    sleep 30
  done
  error "${logprefix}timed out waiting $healthy_ec2_count/$expected_healthy_ec2_count healthy EC2(s)"
  return 1
}

do_env() {
  set -o pipefail

  if [[ $1 == "aws-account" ]]; then
    echo "$AWS_ACCOUNT"
  else
    usage
  fi
}

do_ec2() {
  set -o pipefail

  set_env_ec2_info
  if [[ $1 == "display" ]]; then
    echo "cms:      $CMS_EC2_INFO"
    echo "app:      $APP_EC2_INFO"
    echo "web:      $WEB_EC2_INFO"
    echo "expected: web=$EXPECTED_WEB_EC2_COUNT"
  else
    usage
  fi
}

do_lb() {
  set -o pipefail

  if [[ -z $LBS ]]; then
    error "No LB specified"
    return 1
  fi

  num_lbs=$(wc -w <<< "$LBS" | tr -d " ")
  for LB in $LBS; do
    set_env_lb "$LB"
    if ((num_lbs > 1)); then
      echo -n "$LB: "
    fi

    if [[ $1 == "maintenance-mode" ]]; then
      if [[ $2 == "enable" ]]; then
        lb_enable_maintenance_mode ""
      elif [[ $2 == "disable" ]]; then
        lb_disable_maintenance_mode ""
      elif [[ $2 == "check" ]]; then
        lb_get_maintenance_mode
      else
        usage
        return 1
      fi
    elif [[ $1 == "get-target-group" ]]; then
      if [[ $2 == "arn" ]]; then
        lb_get_target_group_arn
      elif [[ $2 == "health" ]]; then
        lb_get_target_group_health
      elif [[ $2 == "name" ]]; then
        lb_get_target_group_name
      else
        usage
        return 1
      fi
    elif [[ $1 == "get-json" ]]; then
      if [[ $2 == "rules" ]]; then
        lb_get_listener_rules_json
      elif [[ $2 == "rule" ]]; then
        lb_get_rule_json
      else
        usage
        return 1
      fi
    else
      usage
      return 1
    fi
 done
}

pipeline_stage_lb() {
  # enable/disable LB maintenance mode
  local lb_cmd
  local lb_env
  local lb_expected_state
  local lb_ec2_count
  local logprefix

  set -o pipefail

  logprefix=$1
  lb_cmd=$2
  lb_env=$3
  lb_ec2_count=$4

  if [[ $lb_cmd == enable ]]; then
    lb_expected_state=enabled
  elif [[ $lb_cmd == disable ]]; then
    lb_expected_state=disabled
  else
    error "${logprefix}unexpected pipeline_stage_lb parameter $lb_cmd"
    return 1
  fi

  set_env_lb "$lb_env"
  lb_existing_maintenance_mode=$(lb_get_maintenance_mode)
  if [[ $lb_existing_maintenance_mode != "$lb_expected_state" ]]; then
    if [[  $lb_ec2_count != "-1" ]]; then
      lb_wait_for_target_group_health "$logprefix" "$lb_env" "$lb_ec2_count"
    fi
    if ((DRYRUN == 0)); then
      echo "${logprefix}running:  $lb_cmd lb maintenance mode"
      if [[ $lb_cmd == enable ]]; then
        lb_enable_maintenance_mode "${logprefix}"
      else
        lb_disable_maintenance_mode "${logprefix}"
      fi
    else
      echo "${logprefix}DRYRUN:   $lb_cmd lb maintenance mode"
    fi
  else
    echo "${logprefix}skipping: lb maintenance mode already $lb_expected_state"
  fi
}

pipeline_stage_ec2_start() {
  local ec2
  local ec2name
  local ec2id
  local ec2status
  local ec2s
  local ec2update
  local ec2wait
  local i
  local n
  local logprefix
  local sequential_wait_secs

  set -o pipefail

  logprefix="$1"
  sequential_wait_secs="$2"
  export TIMEOUT_SECS=$3
  ec2s=$4
  ec2wait=

  if ((VERBOSE == 0)); then
    export SHOW_PROGRESS=0
  else
    export SHOW_PROGRESS=1
  fi
  if [[ -z $sequential_wait_secs ]]; then
    # start in parallel
    for ec2 in $ec2s; do
      ec2name=$(cut -d: -f1 <<< "$ec2")
      ec2id=$(cut -d: -f2 <<< "$ec2")
      ec2status=$(cut -d: -f3 <<< "$ec2")
      if [[ $ec2status != 'running' ]]; then
        if ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  aws ec2 start-instances --instance-ids $ec2id"
          aws ec2 start-instances --instance-ids "$ec2id" >/dev/null
          ec2wait="$ec2wait $ec2"
        else
          echo "${logprefix}${ec2name}: DRYRUN:   aws ec2 start-instances --instance-ids $ec2id"
        fi
      else
        debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
        output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
        if [[ $output == active ]]; then
          echo "${logprefix}${ec2name}: skipping: sapbobj service already active"
        elif ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  systemctl start sapbobj"
          debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl start sapbobj' 'sudo systemctl start sapbobj'"
          $EC2_RUN_SCRIPT shell "$ec2id" "systemctl start sapbobj" "sudo systemctl start sapbobj" "${logprefix}${ec2name}: " || true
        else
          echo "${logprefix}${ec2name}: DRYRUN:   systemctl start sapbobj"
        fi
      fi
    done
    n=15
    for i in $(seq 1 $n); do
      if [[ -z $ec2wait ]]; then
        return 0
      fi
      echo "${logprefix}[$i/$n]: waiting for active sapbobj service on $ec2wait"
      sleep 60
      ec2s="$ec2wait"
      ec2wait=
      for ec2 in $ec2s; do
        ec2update="$ec2"
        ec2name=$(cut -d: -f1 <<< "$ec2update")
        ec2id=$(cut -d: -f2 <<< "$ec2update")
        ec2status=$(cut -d: -f3 <<< "$ec2update")

        if [[ $ec2status != "running" ]]; then
          if ec2update=$(get_ec2_server_info "Name" "$ec2name"); then
            ec2status=$(cut -d: -f3 <<< "$ec2update")
          else
            ec2update="$ec2"
          fi
        fi
        if [[ $ec2status == "running" ]]; then
          # check sapbobj status
          debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
          output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
          if [[ $output != "active" ]]; then
            ec2wait="$ec2wait $ec2update"
          else
            echo "${logprefix}${ec2name}: complete: sapbobj service is active"
          fi
        else
          ec2wait="$ec2wait $ec2"
        fi
      done
    done
    error "${logprefix}timed out waiting for EC2/sapbobj to start: $ec2wait"
    return 1
  else
    # start sequentially
    ec2_exitcode=0
    for ec2 in $ec2s; do
      ec2update="$ec2"
      ec2name=$(cut -d: -f1 <<< "$ec2update")
      ec2id=$(cut -d: -f2 <<< "$ec2update")
      ec2status=$(cut -d: -f3 <<< "$ec2update")
      if [[ $ec2status != 'running' ]]; then
        if ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  aws ec2 start-instances --instance-ids $ec2id"
          aws ec2 start-instances --instance-ids "$ec2id" >/dev/null

          n=30
          for i in $(seq 1 $n); do
            echo "${logprefix}${ec2name}: [$i/$n]: waiting for running status on $ec2id $ec2status"
            sleep 30
            if ec2update=$(get_ec2_server_info "Name" "$ec2name"); then
              ec2status=$(cut -d: -f3 <<< "$ec2update")
            else
              ec2update="$ec2"
            fi
            if [[ $ec2status == "running" ]]; then
              break
            fi
          done
        else
          echo "${logprefix}${ec2name}: DRYRUN:   aws ec2 start-instances --instance-ids $ec2id"
        fi
      fi
      if [[ $ec2status == 'running' ]]; then
        debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
        output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
        if [[ $output == active ]]; then
          echo "${logprefix}${ec2name}: skipping: sapbobj service already active"
        elif ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  systemctl start sapbobj"
          debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl start sapbobj' 'sudo systemctl start sapbobj'"
          $EC2_RUN_SCRIPT shell "$ec2id" "systemctl start sapbobj" "sudo systemctl start sapbobj" "${logprefix}${ec2name}: " || true

          n=30
          for i in $(seq 1 $n); do
            echo "${logprefix}${ec2name}: [$i/$n]: waiting for active sapbobj service"
            sleep 30
            # check sapbobj status
            debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
            output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
            if [[ $output == "active" ]]; then
              echo "${logprefix}${ec2name}: complete: sapbobj service is active"
              break
            fi
          done
          if [[ $output != "active" ]]; then
            error "${logprefix}${ec2name}: timed out waiting for sapbobj to start [$output]"
            ec2_exitcode=1
          fi
        else
          echo "${logprefix}${ec2name}: DRYRUN:   systemctl start sapbobj"
        fi
      elif ((DRYRUN == 0 )); then
        error "${logprefix}${ec2name}: timed out waiting for EC2 to start: $ec2id $ec2status"
        ec2_exitcode=1
      fi
      echo "${logprefix}${ec2name}: waiting ${sequential_wait_secs}s between EC2s"
      sleep "$sequential_wait_secs"
    done
    return $ec2_exitcode
  fi
}

pipeline_stage_ec2_stop_or_shutdown() {
  local logprefix
  local ec2
  local ec2name
  local ec2id
  local ec2status
  local ec2s
  local ec2update
  local ec2wait
  local i
  local n
  local stop_or_shutdown
  local sequential_wait_secs

  set -o pipefail

  logprefix="$1"
  stop_or_shutdown=$2
  sequential_wait_secs="$3"
  export TIMEOUT_SECS=$4
  ec2s=$5
  ec2wait=

  if ((VERBOSE == 0)); then
    export SHOW_PROGRESS=0
  else
    export SHOW_PROGRESS=1
  fi

  if [[ -z $sequential_wait_secs ]]; then
    for ec2 in $ec2s; do
      ec2name=$(cut -d: -f1 <<< "$ec2")
      ec2id=$(cut -d: -f2 <<< "$ec2")
      ec2status=$(cut -d: -f3 <<< "$ec2")
      if [[ $ec2status == "running" ]]; then
        debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
        output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
        if [[ $output == "active" ]]; then
          if ((DRYRUN == 0 )); then
            echo "${logprefix}${ec2name}: running:  systemctl stop sapbobj"
            debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl stop sapbobj' 'sudo systemctl stop sapbobj'"
            $EC2_RUN_SCRIPT shell "$ec2id" "systemctl stop sapbobj" "sudo systemctl stop sapbobj" "${logprefix}${ec2name}: " || true
            waitec2="$waitec2 $ec2"
          else
            echo "${logprefix}${ec2name}: DRYRUN:   systemctl stop sapbobj"
          fi
        elif [[ $output == "inactive" ]]; then
          echo "${logprefix}${ec2name}: skipping: sapbobj service already stopped"
        else
          echo "${logprefix}${ec2name}: skipping: sapbobj service state unknown: $output"
        fi
      elif [[ $stop_or_shutdown == "stop" ]]; then
        echo "${logprefix}${ec2name}: skipping: cannot stop sapbobj service as EC2 in $ec2status state"
      fi
    done

    if [[ -n $ec2wait ]]; then
      echo "${logprefix}[$i/$n]: waiting for systemctl stop on $ec2wait"
      sleep 60
    fi

    if [[ $stop_or_shutdown == "stop" ]]; then
      return 0
    fi

    ec2wait=
    for ec2 in $ec2s; do
      ec2name=$(cut -d: -f1 <<< "$ec2")
      ec2id=$(cut -d: -f2 <<< "$ec2")
      ec2status=$(cut -d: -f3 <<< "$ec2")
      if [[ $ec2status != "stopped" ]]; then
        if ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  aws ec2 stop-instances --instance-ids $ec2id"
          aws ec2 "stop-instances" --instance-ids "$ec2id" >/dev/null
          ec2wait="$ec2wait $ec2"
        else
          echo "${logprefix}${ec2name}: DRYRUN:   aws ec2 stop-instances --instance-ids $ec2id"
        fi
      else
        echo "${logprefix}${ec2name}: skipping: EC2 already stopped"
      fi
    done

    n=90
    for i in $(seq 1 $n); do
      if [[ -z $ec2wait ]]; then
        return 0
      fi
      echo "${logprefix}[$i/$n]: Waiting for $ec2wait"
      sleep 10
      ec2s="$ec2wait"
      ec2wait=
      for ec2 in $ec2s; do
        ec2update="$ec2"
        ec2name=$(cut -d: -f1 <<< "$ec2update")
        ec2id=$(cut -d: -f2 <<< "$ec2update")
        ec2status=$(cut -d: -f3 <<< "$ec2update")
        if [[ $ec2status != "stopped" ]]; then
          if ec2update=$(get_ec2_server_info "Name" "$ec2name"); then
            ec2status=$(cut -d: -f3 <<< "$ec2update")
          else
            ec2update="$ec2"
          fi
        fi
        if [[ $ec2status != "stopped" ]]; then
          ec2wait="$ec2wait $ec2update"
        else
          echo "${logprefix}${ec2name}: complete: EC2 is stopped"
        fi
      done
    done
    error "${logprefix}timed out waiting for EC2 to stop: $ec2wait"
    return 1
  else
    ec2_exitcode=0
    for ec2 in $ec2s; do
      ec2name=$(cut -d: -f1 <<< "$ec2")
      ec2id=$(cut -d: -f2 <<< "$ec2")
      ec2status=$(cut -d: -f3 <<< "$ec2")
      if [[ $ec2status == "running" ]]; then
        debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
        output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
        if [[ $output == "active" ]]; then
          if ((DRYRUN == 0 )); then
            echo "${logprefix}${ec2name}: running:  systemctl stop sapbobj"
            debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl stop sapbobj' 'sudo systemctl stop sapbobj'"
            $EC2_RUN_SCRIPT shell "$ec2id" "systemctl stop sapbobj" "sudo systemctl stop sapbobj" "${logprefix}${ec2name}: " || true

            n=30
            for i in $(seq 1 $n); do
              echo "${logprefix}${ec2name}: [$i/$n]: waiting for inactive sapbobj service"
              sleep 30
              # check sapbobj status
              debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl is-active sapbobj' 'sudo systemctl is-active sapbobj'"
              output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active sapbobj" "sudo systemctl is-active sapbobj" 2>/dev/null || true)
              if [[ $output == "inactive" ]]; then
                echo "${logprefix}${ec2name}: complete: sapbobj service is $output"
                break
              fi
            done
            if [[ $output != "inactive" ]]; then
              error "${logprefix}${ec2name}: timed out waiting for sapbobj to stop [$output]"
              ec2_exitcode=1
            fi
            echo "${logprefix}${ec2name}: waiting ${sequential_wait_secs}s between EC2s"
            sleep "$sequential_wait_secs"
          else
            echo "${logprefix}${ec2name}: DRYRUN:   systemctl stop sapbobj"
          fi
        elif [[ $output == "inactive" ]]; then
          echo "${logprefix}${ec2name}: skipping: sapbobj service already stopped"
        else
          echo "${logprefix}${ec2name}: skipping: sapbobj service state unknown: $output"
        fi

        if [[ $stop_or_shutdown == "shutdown" ]]; then
          if ((DRYRUN == 0 )); then
            echo "${logprefix}${ec2name}: running:  aws ec2 stop-instances --instance-ids $ec2id"
            aws ec2 "stop-instances" --instance-ids "$ec2id" >/dev/null

            n=90
            ec2update="$ec2"
            for i in $(seq 1 $n); do
              echo "${logprefix}${ec2name}: [$i/$n]: Waiting for EC2 to stop $ec2id $ec2status"
              sleep 10
              if ec2update=$(get_ec2_server_info "Name" "$ec2name"); then
                ec2status=$(cut -d: -f3 <<< "$ec2update")
              else
                ec2update="$ec2"
              fi
              if [[ $ec2status == "stopped" ]]; then
                echo "${logprefix}${ec2name}: complete: EC2 is stopped"
                break
              fi
            done
            if [[ $ec2status != "stopped" ]]; then
              error "${logprefix}${ec2update}: timed out waiting for EC2 to stop"
              ec2_exitcode=1
            fi
          fi
        fi
      else
        echo "${logprefix}${ec2name}: skipping: EC2 not running [$ec2status]"
      fi
    done
    return $ec2_exitcode
  fi
}

pipeline_stage_bip() {
  local logprefix
  local ec2
  local ec2name
  local ec2id
  local ec2status
  local opts
  local stage
  local waitsecs

  set -o pipefail

  logprefix="$1"
  bipcmd=$2
  stage=$3
  export TIMEOUT_SECS=$4
  ec2=$(echo "$5" | cut -d\  -f1)
  waitsecs=$6

  if ((VERBOSE == 0)); then
    export SHOW_PROGRESS=0
  else
    export SHOW_PROGRESS=1
  fi

  ec2name=$(cut -d: -f1 <<< "$ec2")
  ec2id=$(cut -d: -f2 <<< "$ec2")
  ec2status=$(cut -d: -f3 <<< "$ec2")
  logprefix="${logprefix}${ec2name}: "
  if [[ $ec2status == "running" ]]; then
    opts=
    if ((VERBOSE != 0)); then
      opts="$opts -v"
    fi
    if ((DRYRUN != 0)); then
      opts="$opts -d"
    fi
    if ((QUICK_MODE == 1)); then
      opts="$opts -q"
    fi
    if ((GAP_SECS != 0)); then
      opts="$opts -g $GAP_SECS"
    fi
    if [[ -n $waitsecs ]]; then
      opts="$opts -3 $waitsecs"
      echo "${logprefix}running:  bip_control.sh $opts pipeline $bipcmd $stage (waits for up to ${waitsecs}s)"
    else
      echo "${logprefix}running:  bip_control.sh $opts pipeline $bipcmd $stage"
    fi
    debug "${logprefix}run_script_on_ec2.sh shell '$ec2id' 'bip_control.sh pipeline $bipcmd $stage' 'sudo su bobj -c \"/home/bobj/bip_control.sh $opts pipeline $bipcmd $stage\"'"
    $EC2_RUN_SCRIPT shell "$ec2id" "bip_control.sh pipeline $bipcmd" "sudo su bobj -c '/home/bobj/bip_control.sh $opts pipeline $bipcmd $stage'" "$logprefix"
  else
    echo "${logprefix}skipping: cannot run bip_control.sh as EC2 state is $ec2status"
  fi
}

do_pipeline() {
  set -o pipefail

  if ! set_env_ec2_info; then
    return 1
  fi

  failed=0
  stage1_exitcode=0
  stage2_exitcode=0
  stage3_exitcode=0
  stage4_exitcode=0
  stage5_exitcode=0
  stage6_exitcode=0
  stage7_exitcode=0

  if [[ $1 == "start" ]]; then
    if [[ $2 == "all" || $2 == *8* ]]; then
      if ! pipeline_stage_ec2_start "STAGE 8: " "$CMS_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$CMS_EC2_INFO"; then
        # retry once
        if ! pipeline_stage_ec2_start "STAGE 8: " "$CMS_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$CMS_EC2_INFO"; then
          return 1
        fi
      fi
      if [[ -n $APP_EC2_INFO ]]; then
        if ! pipeline_stage_ec2_start "STAGE 8: " "$APP_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$APP_EC2_INFO"; then
          # retry once
          if ! pipeline_stage_ec2_start "STAGE 8: " "$APP_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$APP_EC2_INFO"; then
            return 1
          fi
        fi
      fi
      if ! set_env_ec2_info; then
        return 1
      fi
    fi
    if [[ $2 == "all" || $2 == *7* ]]; then
      pipeline_stage_bip "STAGE 7: " start 7 "$STAGE7_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage7_exitcode=$?
      if [[ $stage7_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage7_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *6* ]]; then
      pipeline_stage_bip "STAGE 6: " start 6 "$STAGE6_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage6_exitcode=$?
      if [[ $stage6_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage6_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *5* ]]; then
      pipeline_stage_bip "STAGE 5: " start 5 "$STAGE5_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage5_exitcode=$?
      if [[ $stage5_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage5_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *4* ]]; then
      pipeline_stage_bip "STAGE 4: " start 4 "$STAGE4_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage4_exitcode=$?
      if [[ $stage4_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage4_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *3* ]]; then
      pipeline_stage_bip "STAGE 3: " start 3 "$STAGE3_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage3_exitcode=$?
      if [[ $stage3_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage3_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *2* ]]; then
      pipeline_stage_bip "STAGE 2: " start 2 "$STAGE2_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage2_exitcode=$?
      if [[ $stage2_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage2_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *1* ]]; then
      if ! pipeline_stage_ec2_start "STAGE 1: " "$WEB_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE1_TIMEOUT_SECS" "$WEB_EC2_INFO"; then
        # retry once
        pipeline_stage_ec2_start "STAGE 1: " "$WEB_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE1_TIMEOUT_SECS" "$WEB_EC2_INFO" || stage1_exitcode=$?
        if [[ $stage1_exitcode != 0 && $FORCE != 1 ]]; then
          return $stage1_exitcode
        fi
      fi
      if ! set_env_ec2_info; then
        stage1_exitcode=1
        if [[ $FORCE != 1 ]]; then
          return 1
        fi
      fi
    fi
    [[ $stage7_exitcode != 0 ]] && echo "STAGE 7: FAILED" && failed=1
    [[ $stage6_exitcode != 0 ]] && echo "STAGE 6: FAILED" && failed=1
    [[ $stage5_exitcode != 0 ]] && echo "STAGE 5: FAILED" && failed=1
    [[ $stage4_exitcode != 0 ]] && echo "STAGE 4: FAILED" && failed=1
    [[ $stage3_exitcode != 0 ]] && echo "STAGE 3: FAILED" && failed=1
    [[ $stage2_exitcode != 0 ]] && echo "STAGE 2: FAILED" && failed=1
    [[ $stage1_exitcode != 0 ]] && echo "STAGE 1: FAILED" && failed=1
    if [[ $failed == 1 ]]; then
      echo "SKIPPING STAGE 0 as some stages have failed"
      return 1
    fi
    if [[ $2 == "all" || $2 == *R* ]]; then
      do_startstop_service "STAGE R: " "start" "rclone-sync.timer" "$CMS_EC2_INFO"
    fi
    if [[ $2 == "all" || $2 == *0* ]]; then
      pipeline_stage_lb "STAGE 0: public-lb web:   " disable public "$EXPECTED_WEB_EC2_COUNT"
    fi
  elif [[ $1 == "stop" || $1 == "shutdown" ]]; then
    if [[ $2 == "all" || $2 == *0* ]]; then
      pipeline_stage_lb "STAGE 0: public-lb web:    " enable  public  -1
    fi
    if [[ $2 == "all" || $2 == *R* ]]; then
      do_startstop_service "STAGE R: " "stop" "rclone-sync.timer" "$CMS_EC2_INFO"
      wait_service_stopped "STAGE R: " "rclone-sync" 10 60 "$CMS_EC2_INFO"
    fi
    if [[ $2 == "all" || $2 == *1* ]]; then
      pipeline_stage_ec2_stop_or_shutdown "STAGE 1: " "$1" "$WEB_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE1_TIMEOUT_SECS"  "$WEB_EC2_INFO" || stage1_exitcode=$?
      if [[ $stage1_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage1_exitcode
      fi
      if ! set_env_ec2_info; then
        stage1_exitcode=1
        if [[ $FORCE != 1 ]]; then
          return 1
        fi
      fi
    fi
    if [[ $2 == "all" || $2 == *2* ]]; then
      pipeline_stage_bip "STAGE 2: " stop 2 "$STAGE2_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage2_exitcode=$?
      if [[ $stage2_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage2_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *3* ]]; then
      pipeline_stage_bip "STAGE 3: " stop 3 "$STAGE3_TIMEOUT_SECS" "$CMS_EC2_INFO" "$STAGE3_WAIT_SECS" || stage3_exitcode=$?
      if [[ $stage3_exitcode != 0 && $FORCE != 1 ]]; then
        return $stage3_exitcode
      fi
    fi
    if [[ $2 == "all" || $2 == *4* ]]; then
      if ((QUICK_MODE == 1)); then
        echo "STAGE 4: skipping in quick mode"
      else
        pipeline_stage_bip "STAGE 4: " stop 4 "$STAGE4_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage4_exitcode=$?
        if [[ $stage4_exitcode != 0 && $FORCE != 1 ]]; then
          return $stage4_exitcode
        fi
      fi
    fi
    if [[ $2 == "all" || $2 == *5* ]]; then
      if ((QUICK_MODE == 1)); then
        echo "STAGE 5: skipping in quick mode"
      else
        pipeline_stage_bip "STAGE 5: " stop 5 "$STAGE5_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage5_exitcode=$?
        if [[ $stage5_exitcode != 0 && $FORCE != 1 ]]; then
          return $stage5_exitcode
        fi
      fi
    fi
    if [[ $2 == "all" || $2 == *6* ]]; then
      if ((QUICK_MODE == 1)); then
        echo "STAGE 6: skipping in quick mode"
      else
        pipeline_stage_bip "STAGE 6: " stop 6 "$STAGE6_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage6_exitcode=$?
        if [[ $stage6_exitcode != 0 && $FORCE != 1 ]]; then
          return $stage6_exitcode
        fi
      fi
    fi
    if [[ $2 == "all" || $2 == *7* ]]; then
      if ((QUICK_MODE == 1)); then
        echo "STAGE 7: skipping in quick mode"
      else
        pipeline_stage_bip "STAGE 7: " stop 7 "$STAGE7_TIMEOUT_SECS" "$CMS_EC2_INFO" || stage7_exitcode=$?
        if [[ $stage7_exitcode != 0 && $FORCE != 1 ]]; then
          return $stage7_exitcode
        fi
      fi
    fi

    failed=0
    [[ $stage1_exitcode != 0 ]] && echo "STAGE 1: FAILED" && failed=1
    [[ $stage2_exitcode != 0 ]] && echo "STAGE 2: FAILED" && failed=1
    [[ $stage3_exitcode != 0 ]] && echo "STAGE 3: FAILED" && failed=1
    [[ $stage4_exitcode != 0 ]] && echo "STAGE 4: FAILED" && failed=1
    [[ $stage5_exitcode != 0 ]] && echo "STAGE 5: FAILED" && failed=1
    [[ $stage6_exitcode != 0 ]] && echo "STAGE 6: FAILED" && failed=1
    [[ $stage7_exitcode != 0 ]] && echo "STAGE 7: FAILED" && failed=1

    if [[ $2 == "all" || $2 == *8* ]]; then
      if [[ -n $APP_EC2_INFO ]]; then
        if ! pipeline_stage_ec2_stop_or_shutdown "STAGE 8: " "$1" "$APP_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$APP_EC2_INFO"; then
          return 1
        fi
      fi
      if ! pipeline_stage_ec2_stop_or_shutdown "STAGE 8: " "$1" "$CMS_START_STOP_SEQUENTIAL_WAIT_SECS" "$STAGE8_TIMEOUT_SECS" "$CMS_EC2_INFO"; then
        return 1
      fi
      if ! set_env_ec2_info; then
        return 1
      fi
    fi

    if [[ $failed == 1 ]]; then
      return 1
    fi

  else
    usage
  fi
}

wait_service_stopped() {
  set -o pipefail

  local i

  logprefix="$1"
  service="$2"
  sleep_interval=$3
  num_sleeps=$4
  ec2s=$5

  for ec2 in $ec2s; do
    ec2name=$(cut -d: -f1 <<< "$ec2")
    ec2id=$(cut -d: -f2 <<< "$ec2")
    ec2status=$(cut -d: -f3 <<< "$ec2")

    if [[ $ec2status != 'running' ]]; then
      error "${logprefix}${ec2name}: cannot wait for $service stopped as EC2 instance $ec2status"
      return 1
    else
      for ((i=0; i<num_sleeps; i=i+1)); do
        output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active $service" "sudo systemctl is-active $service" 2>/dev/null || true)
        if [[ $output != "inactive" ]]; then
          echo "${logprefix}${ec2name}: [$((i+1))/$num_sleeps] waiting for $service to become inactive [$output]"
          sleep "$sleep_interval"
        else
          echo "${logprefix}${ec2name}: $service is inactive"
          break
        fi
      done
      if [[ $i -eq $num_sleeps ]]; then
        echo "${logprefix}${ec2name}: timed out waiting for $service to become inactive"
      fi
    fi
  done
}

do_startstop_service() {
  set -o pipefail

  logprefix="$1"
  start_or_stop=$2
  service="$3"
  ec2s=$4

  for ec2 in $ec2s; do
    ec2name=$(cut -d: -f1 <<< "$ec2")
    ec2id=$(cut -d: -f2 <<< "$ec2")
    ec2status=$(cut -d: -f3 <<< "$ec2")

    if [[ $ec2status != 'running' ]]; then
      error "${logprefix}${ec2name}: cannot $start_or_stop as EC2 instance $ec2status"
      return 1
    elif [[ $start_or_stop == "start" ]]; then
      output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active $service" "sudo systemctl is-active $service" 2>/dev/null || true)
      if [[ $output == "active" ]]; then
        echo "${logprefix}${ec2name}: skipping: $service is already active"
      elif ((DRYRUN == 0)); then
        echo "${logprefix}${ec2name}: running:  systemctl start $service"
        debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl start $service' 'sudo systemctl start $service'"
        $EC2_RUN_SCRIPT shell "$ec2id" "systemctl start $service" "sudo systemctl start $service" "${logprefix}${ec2name}: " || true
      else
        echo "${logprefix}${ec2name}: DRYRUN:   systemctl start $service"
      fi
    elif [[ $start_or_stop == "stop" ]]; then
      output=$($EC2_RUN_SCRIPT shell "$ec2id" "systemctl is-active $service" "sudo systemctl is-active $service" 2>/dev/null || true)
      if [[ $output == "active" ]]; then
        if ((DRYRUN == 0 )); then
          echo "${logprefix}${ec2name}: running:  systemctl stop $service"
          debug "${logprefix}${ec2name}: run_script_on_ec2.sh shell '$ec2id' 'systemctl stop $service' 'sudo systemctl stop $service'"
          $EC2_RUN_SCRIPT shell "$ec2id" "systemctl stop $service" "sudo systemctl stop $service" "${logprefix}${ec2name}: " || true
          waitec2="$waitec2 $ec2"
        else
          echo "${logprefix}${ec2name}: DRYRUN:   systemctl stop $service"
        fi
      elif [[ $output == "inactive" ]]; then
        echo "${logprefix}${ec2name}: skipping: $service is already stopped"
      else
        echo "${logprefix}${ec2name}: skipping: $service state unknown: $output"
      fi
    else
      usage
    fi
  done
}

do_rclone() {
  if ! set_env_ec2_info; then
    return 1
  fi
  do_startstop_service "rclone-sync: " "$1" "rclone-sync.timer" "$CMS_EC2_INFO"
  if [[ "$1" == "stop" ]]; then
    # wait up to 10 minutes to ensure rclone-sync cleanly stopped
    wait_service_stopped "rclone-sync: " "rclone-sync" 10 60 "$CMS_EC2_INFO"
  fi
}

main() {
  set -o pipefail
  while getopts "3:a:c:de:fg:l:qvw:" opt; do
      case $opt in
          3)
              STAGE3_WAIT_SECS=${OPTARG}
              ;;
          a)
              APP_START_STOP_SEQUENTIAL_WAIT_SECS=${OPTARG}
              ;;
          c)
              CMS_START_STOP_SEQUENTIAL_WAIT_SECS=${OPTARG}
              ;;
          d)
              DRYRUN=1
              ;;
          e)
              NDMIS_ENVIRONMENT=${OPTARG}
              ;;
          f)
              FORCE=1
              ;;
          g)
              GAP_SECS=${OPTARG}
              ;;
          l)
              LBS=${OPTARG}
              ;;
          q)
              QUICK_MODE=1
              ;;
          v)
              VERBOSE=1
              ;;
          w)
              WEB_START_STOP_SEQUENTIAL_WAIT_SECS=${OPTARG}
              ;;
          :)
              error "Error: option ${OPTARG} requires an argument"
              exit 1
              ;;
          ?)
              error "Invalid option: ${OPTARG}"
              exit 1
              ;;
      esac
  done

  shift $((OPTIND-1))

  if [[ -z $1 ]]; then
    usage
    exit 2
  fi

  if [[ -z $NDMIS_ENVIRONMENT ]]; then
    error "Please specify environment"
    usage
    exit 2
  fi

  if ! set_env_variables; then
    exit 1
  fi

  if [[ $1 == "env" ]]; then
    shift
    do_env "$@"
  elif [[ $1 == "ec2" ]]; then
    shift
    do_ec2 "$@"
  elif [[ $1 == "lb" ]]; then
    shift
    do_lb "$@"
  elif [[ $1 == "pipeline" ]]; then
    shift
    do_pipeline "$@"
  elif [[ $1 == "rclone" ]]; then
    shift
    do_rclone "$@"
  else
    usage
    exit 1
  fi
}

main "$@"

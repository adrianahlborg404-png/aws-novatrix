#!/bin/bash
# =============================================================
# last.sh - Novatrix AB, AWS v47
# Visar att gruppen skalar ut av sig sjalv nar lasten okar:
#   1. Lagger CPU-last pa webbservrarna i MINUTER minuter (via SSM)
#   2. Foljer snitt-CPU, antal servrar och friska servrar i ALB
#      var 30:e sekund tills Auto Scaling har skalat ut
#   3. Visar Auto Scalings egen logg over vad den gjorde och varfor
#
#   bash last.sh            # 8 minuters last
#   bash last.sh 10
#
# Lasten ar syntetisk (CPU-loopar), sa att testet blir forutsagbart.
# Nar lasten slutar skalar gruppen in igen efter cirka 15 minuter.
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/novatrix.env
source "../parametrar/novatrix.env"

MINUTER="${1:-8}"
ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-webb" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
ASG=$(ut AsgName); TG=$(ut TargetGroupArn)

asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
cpu() {  # snitt-CPU i gruppen senaste minuten
  aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions "Name=AutoScalingGroupName,Value=$ASG" --statistics Average --period 60 \
    --start-time "$(date -u -d '-3 min' +%Y-%m-%dT%H:%M:%SZ)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --query 'sort_by(Datapoints,&Timestamp)[-1].Average' --output text | awk '{ if ($1=="None") print "-"; else printf "%.0f%%", $1 }'
}
friska() { aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text; }

FORE=$(asg DesiredCapacity)
IDS=$(asg "Instances[?LifecycleState=='InService'].InstanceId")
echo "Novatrix v47 - belastningstest, $(date '+%Y-%m-%d %H:%M')"
echo "Grupp $ASG: $FORE servrar ($IDS), mal for snitt-CPU $CPU_MAL %, max $ASG_MAX servrar"
echo ""
echo "==> Startar $MINUTER minuters CPU-last pa servrarna (SSM Run Command)"
read -r -a ID_LISTA <<<"$IDS"
SEK=$((MINUTER * 60))
aws ssm send-command --instance-ids "${ID_LISTA[@]}" --document-name AWS-RunShellScript \
  --comment "Novatrix belastningstest $MINUTER min" \
  --parameters "$(jq -cn --arg c "timeout ${SEK}s bash -c 'for c in \$(seq \$(nproc)); do yes > /dev/null & done; wait' || true" '{commands:[$c]}')" \
  --query Command.CommandId --output text | sed 's/^/    kommando-id /'

echo ""
echo "==> Foljer gruppen var 30:e sekund"
printf "    %-8s %-9s %-9s %-14s %s\n" TID SNITT-CPU ONSKADE "I TJANST" "FRISKA I ALB"
SKALAT=0
for _ in $(seq 1 $(( (MINUTER + 8) * 2 ))); do
  D=$(asg DesiredCapacity); I=$(asg "length(Instances[?LifecycleState=='InService'])")
  printf "    %-8s %-9s %-9s %-14s %s\n" "$(date +%H:%M:%S)" "$(cpu)" "$D" "$I" "$(friska)"
  if [ "$D" -gt "$FORE" ] && [ "$I" -ge "$D" ] && [ "$(friska)" -ge "$D" ]; then SKALAT=1; break; fi
  sleep 30
done

echo ""
if [ "$SKALAT" = 1 ]; then
  echo "==> Utskalat: $FORE -> $(asg DesiredCapacity) servrar, alla friska bakom load balancern"
else
  echo "==> Ingen utskalning inom tiden. Kontrollera larmen i CloudWatch (TargetTracking-...-AlarmHigh)."
fi
echo ""
echo "==> Auto Scalings logg (senaste aktiviteterna)"
aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" --max-items 4 \
  --query 'Activities[].[StartTime,StatusCode,Description,Cause]' --output text \
  | sed -e 's/^/    /' -e 's/\t/\n      /g'
echo ""
echo "    Lasten slutar efter $MINUTER minuter. Gruppen skalar in till $FORE igen efter cirka 15 minuter"
echo "    under malet. Folj i konsolen: EC2 -> Auto Scaling groups -> $ASG -> Activity."

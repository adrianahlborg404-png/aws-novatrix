#!/bin/bash
# =============================================================
# verify.sh - Novatrix AB, AWS v48
# Visar att overvakningen fungerar:
#   1. Stacken: status och drift
#   2. CloudWatch-agenten kor pa varje server och skickar minne och disk
#   3. Loggarna kommer fram centralt och gar att soka i
#   4. Larmen finns och e-postprenumerationen ar bekraftad
#   5. Canaryn (Lambda) ser sajten utifran
#   6. Dashboarden finns
#
#   bash verify.sh
#   bash verify.sh --testlarm   # skickar dessutom ett testlarm till e-posten
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/novatrix.env
source "../parametrar/novatrix.env"
STACK="$PREFIX-overvakning"
TESTLARM=0; [ "${1:-}" = "--testlarm" ] && TESTLARM=1

ut() { aws cloudformation describe-stacks --stack-name "$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text 2>/dev/null; }
TOPIC=$(ut "$STACK" AlarmTopicArn)
[ -n "$TOPIC" ] && [ "$TOPIC" != "None" ] || { echo "Stacken $STACK saknas. Kor deploy.sh forst."; exit 1; }
ASG=$(ut "$PREFIX-webb" AsgName); CANARY=$(ut "$STACK" CanaryFunction)

OK=0; FEL=0
resultat() {
  local s="OK"
  if [ "$2" = "$3" ]; then OK=$((OK+1)); else s="FEL"; FEL=$((FEL+1)); fi
  printf "  %-54s forvantat %-15s fick %-15s [%s]\n" "$1" "$2" "$3" "$s"
}
pa_server() {  # instans-id kommando -> utskrift (SSM Run Command)
  local id
  id=$(aws ssm send-command --instance-ids "$1" --document-name AWS-RunShellScript \
    --parameters "$(jq -cn --arg c "$2" '{commands:[$c]}')" --query Command.CommandId --output text) || return 1
  aws ssm wait command-executed --command-id "$id" --instance-id "$1" 2>/dev/null
  aws ssm get-command-invocation --command-id "$id" --instance-id "$1" \
    --query StandardOutputContent --output text | tr -d '\r' | sed '/^$/d'
}
logsfraga() {  # minuter loggrupp fraga -> resultat som rader "falt=varde ..."
  local id s
  id=$(aws logs start-query --log-group-names "$2" --start-time $(( $(date +%s) - $1 * 60 )) \
    --end-time "$(date +%s)" --query-string "$3" --query queryId --output text)
  for _ in $(seq 1 30); do
    s=$(aws logs get-query-results --query-id "$id" --query status --output text)
    [ "$s" = Complete ] && break; sleep 2
  done
  aws logs get-query-results --query-id "$id" --output json \
    | jq -r '.results[] | map(select(.field != "@ptr") | "\(.field)=\(.value)") | join("  ")'
}

echo "Novatrix v48 - verifiering av overvakningen, $(date '+%Y-%m-%d %H:%M')"
read -r -a SERVRAR <<<"$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text)"
echo "Grupp $ASG: ${SERVRAR[*]}"

# ---------- 1. Stacken ----------
echo ""
echo "==> 1/6 Stacken $STACK"
resultat "Status klar (*_COMPLETE)" JA "$([[ "$(aws cloudformation describe-stacks --stack-name "$STACK" \
  --query 'Stacks[0].StackStatus' --output text)" =~ _COMPLETE$ ]] && echo JA || echo NEJ)"
ID=$(aws cloudformation detect-stack-drift --stack-name "$STACK" --query StackDriftDetectionId --output text)
for _ in $(seq 1 40); do
  [ "$(aws cloudformation describe-stack-drift-detection-status --stack-drift-detection-id "$ID" \
    --query DetectionStatus --output text)" != DETECTION_IN_PROGRESS ] && break; sleep 3
done
resultat "Drift (andrat utanfor koden)" IN_SYNC "$(aws cloudformation describe-stack-drift-detection-status \
  --stack-drift-detection-id "$ID" --query StackDriftStatus --output text)"

# ---------- 2. Agenten ----------
echo ""
echo "==> 2/6 CloudWatch-agenten pa varje server"
for id in "${SERVRAR[@]}"; do
  resultat "$id: agenten kor" running "$(pa_server "$id" \
    "/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a status | jq -r .status")"
  for m in mem_used_percent disk_used_percent; do
    resultat "$id: $m i CloudWatch" JA "$([ "$(aws cloudwatch list-metrics --namespace CWAgent \
      --metric-name "$m" --dimensions "Name=InstanceId,Value=$id" --query 'length(Metrics)' --output text)" -gt 0 ] \
      && echo JA || echo NEJ)"
  done
done
SNITT=$(aws cloudwatch get-metric-statistics --namespace CWAgent --metric-name mem_used_percent \
  --dimensions "Name=AutoScalingGroupName,Value=$ASG" --statistics Average --period 300 \
  --start-time "$(date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --query 'sort_by(Datapoints,&Timestamp)[-1].Average' --output text)
resultat "Minne for hela gruppen (aggregerat) finns" JA "$([ "$SNITT" != None ] && echo JA || echo NEJ)"
[ "$SNITT" != None ] && printf "    Snitt-minne i gruppen just nu: %.0f %%\n" "$SNITT"

# ---------- 3. Loggarna ----------
echo ""
echo "==> 3/6 Central loggning i CloudWatch Logs"
for g in apache-access apache-error cloud-init; do
  N=$(aws logs describe-log-streams --log-group-name "/$PREFIX/webb/$g" --query 'length(logStreams)' --output text 2>/dev/null)
  resultat "/$PREFIX/webb/$g: en logstrom per server" "${#SERVRAR[@]}+" "$([ "${N:-0}" -ge "${#SERVRAR[@]}" ] && echo "${#SERVRAR[@]}+" || echo "$N")"
done
echo "    Kor en backup pa ${SERVRAR[0]} och letar upp den i den centrala loggen..."
pa_server "${SERVRAR[0]}" "systemctl start novatrix-backup.service; tail -1 /var/log/novatrix-backup.log" | sed 's/^/      /'
HITTAD=""
for _ in $(seq 1 12); do
  sleep 10
  HITTAD=$(logsfraga 15 "/$PREFIX/webb/backup" 'filter @message like /Backup klar/ | stats count() as n' | sed 's/n=//')
  [ "${HITTAD:-0}" -gt 0 ] && break
done
resultat "Backupen syns i /$PREFIX/webb/backup" JA "$([ "${HITTAD:-0}" -gt 0 ] && echo JA || echo NEJ)"
echo "    Logs Insights: anrop per server senaste 30 min (utan health checks):"
logsfraga 30 "/$PREFIX/webb/apache-access" \
  'filter @message not like /ELB-HealthChecker/ | stats count() as anrop by @logStream | sort anrop desc' | sed 's/^/      /'
FRISKKOLL=$(logsfraga 10 "/$PREFIX/webb/apache-access" 'filter @message like /ELB-HealthChecker/ | stats count() as n' \
  | sed 's/n=//')
resultat "Health checks fran ALB syns i loggarna (10 min)" JA "$([ "${FRISKKOLL:-0}" -gt 0 ] && echo JA || echo NEJ)"

# ---------- 4. Larmen ----------
echo ""
echo "==> 4/6 Larm och avisering"
LARM=$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" \
  --query "MetricAlarms[?contains(AlarmActions[0], '$PREFIX-larm')].[AlarmName,StateValue]" --output text)
resultat "Larm som skickar till SNS-amnet $PREFIX-larm" 9 "$(grep -c . <<<"$LARM")"
awk '{printf "      %-28s %s\n", $1, $2}' <<<"$LARM"
resultat "E-postprenumerationen ar bekraftad" JA "$(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC" \
  --query 'Subscriptions[0].SubscriptionArn' --output text | grep -q '^arn:' && echo JA || echo NEJ)"

# ---------- 5. Canaryn ----------
echo ""
echo "==> 5/6 Canary (Lambda) testar sajten utifran"
SVAR=$(mktemp); trap 'rm -f "$SVAR"' EXIT
aws lambda invoke --function-name "$CANARY" "$SVAR" >/dev/null
echo "    Svar: $(cat "$SVAR")"
resultat "Canaryn ser sajten som uppe" 1 "$(jq -r .uppe "$SVAR")"
resultat "Schemat kor canaryn var 5:e minut" "rate(5 minutes)" "$(aws events describe-rule \
  --name "$PREFIX-canary-schema" --query ScheduleExpression --output text)"

# ---------- 6. Dashboarden ----------
echo ""
echo "==> 6/6 Dashboard"
resultat "Dashboard $PREFIX-drift finns" JA "$(aws cloudwatch get-dashboard --dashboard-name "$PREFIX-drift" >/dev/null 2>&1 && echo JA || echo NEJ)"
echo "    $(ut "$STACK" DashboardUrl)"

if [ "$TESTLARM" = 1 ]; then
  echo ""
  echo "==> Testlarm: satter $PREFIX-sajten-nere i ALARM tillfalligt (larmet aterstalls vid nasta matning)"
  aws cloudwatch set-alarm-state --alarm-name "$PREFIX-sajten-nere" --state-value ALARM \
    --state-reason "Test fran verify.sh: kontroll att larm-mejlet kommer fram"
  echo "    Kolla inkorgen for $LARM_EPOST om nagon minut."
fi

echo ""
echo "==> Sammanfattning: ${OK} OK, ${FEL} FEL"

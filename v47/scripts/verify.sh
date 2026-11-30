#!/bin/bash
# =============================================================
# verify.sh - Novatrix AB, AWS v47
# Visar att den skalbara losningen blev som avsett:
#   1. Stackarna: status, drift och beroenden
#   2. Load balancern: tva zoner, listener, health check, friska servrar
#   3. Trafiken: WordPress via ALB, fordelning over servrar och zoner,
#      servrarna gar inte att na direkt
#   4. Auto Scaling: min/max, zoner, ELB-health check, skalningspolicy
#   5. Inuti varje server (via SSM, utan SSH): EFS, databas och backup
#
#   bash verify.sh
# Last och fel testas separat: bash last.sh och bash fel.sh
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")" || exit 1

PARAMFIL="../parametrar/novatrix.env"
if [ "${1:-}" = "-p" ]; then PARAMFIL="$2"; shift 2; fi
# shellcheck source=../parametrar/novatrix.env
source "$PARAMFIL"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text 2>/dev/null; }
ALB_DNS=$(ut webb AlbDnsName)
[ -n "$ALB_DNS" ] && [ "$ALB_DNS" != "None" ] || { echo "Stacken $PREFIX-webb saknas. Kor deploy.sh forst."; exit 1; }
ASG=$(ut webb AsgName);        TG=$(ut webb TargetGroupArn)
LT=$(ut webb LaunchTemplateId); BUCKET=$(ut data BackupBucket)
DB_HOST=$(ut data DbEndpoint);  DB_PORT=$(ut natverk DbPort)
ALB_ARN=$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text)

# ---------- hjalpfunktioner ----------
OK=0; FEL=0
resultat() {  # beskrivning forvantat faktiskt
  local s="OK"
  if [ "$2" = "$3" ]; then OK=$((OK+1)); else s="FEL"; FEL=$((FEL+1)); fi
  printf "  %-52s forvantat %-11s fick %-11s [%s]\n" "$1" "$2" "$3" "$s"
}
tcp() {  # host port -> TILLATET/BLOCKERAT/STANGD
  local out rc
  out=$(timeout 4 bash -c "</dev/tcp/$1/$2" 2>&1); rc=$?
  if [ $rc -eq 0 ]; then echo TILLATET; elif [ $rc -eq 124 ]; then echo BLOCKERAT
  elif [[ $out == *refused* ]]; then echo STANGD; else echo BLOCKERAT; fi
}
drift() {  # stack -> IN_SYNC eller DRIFTED
  local id s=""
  id=$(aws cloudformation detect-stack-drift --stack-name "$1" --query StackDriftDetectionId --output text)
  for _ in $(seq 1 40); do
    s=$(aws cloudformation describe-stack-drift-detection-status --stack-drift-detection-id "$id" \
      --query DetectionStatus --output text)
    [ "$s" != DETECTION_IN_PROGRESS ] && break; sleep 3
  done
  aws cloudformation describe-stack-drift-detection-status --stack-drift-detection-id "$id" \
    --query StackDriftStatus --output text
}
pa_server() {  # instans-id kommando -> utskrift (via SSM Run Command, ingen SSH)
  local id
  id=$(aws ssm send-command --instance-ids "$1" --document-name AWS-RunShellScript \
    --parameters "$(jq -cn --arg c "$2" '{commands:[$c]}')" --query Command.CommandId --output text) || return 1
  aws ssm wait command-executed --command-id "$id" --instance-id "$1" 2>/dev/null
  aws ssm get-command-invocation --command-id "$id" --instance-id "$1" \
    --query StandardOutputContent --output text | tr -d '\r' | sed '/^$/d'
}

echo "Novatrix v47 - verifiering av miljon $PREFIX, $(date '+%Y-%m-%d %H:%M')"
echo "Load balancer: http://$ALB_DNS"

# ---------- 1. Stackarna ----------
echo ""
echo "==> 1/5 Stackarna i CloudFormation"
for lager in natverk data webb; do
  STATUS=$(aws cloudformation describe-stacks --stack-name "$PREFIX-$lager" --query 'Stacks[0].StackStatus' --output text)
  resultat "Stack $PREFIX-$lager, status klar (*_COMPLETE)" JA "$([[ "$STATUS" =~ ^(CREATE|UPDATE)_COMPLETE$ ]] && echo JA || echo "$STATUS")"
done
echo "    Driftkontroll (fore last- och feltester, da andras antalet servrar)..."
for lager in natverk data webb; do
  D=$(drift "$PREFIX-$lager")
  resultat "Drift i $PREFIX-$lager (andrat utanfor koden)" IN_SYNC "$D"
  [ "$D" = DRIFTED ] && aws cloudformation describe-stack-resource-drifts --stack-name "$PREFIX-$lager" \
    --stack-resource-drift-status-filters MODIFIED DELETED \
    --query 'StackResourceDrifts[].[LogicalResourceId,PropertyDifferences[0].PropertyPath]' --output text | sed 's/^/      /'
done

# ---------- 2. Load balancern ----------
echo ""
echo "==> 2/5 Application Load Balancer"
resultat "Status"                                        active "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[0].State.Code' --output text)"
resultat "Antal zoner"                                   2 "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'length(LoadBalancers[0].AvailabilityZones)' --output text)"
resultat "Listener HTTP:80 skickar till target group"    JA "$([ "$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query "Listeners[?Port==\`80\`].DefaultActions[0].TargetGroupArn | [0]" --output text)" = "$TG" ] && echo JA || echo NEJ)"
resultat "Health check (sokvag, intervall, granser)"     "/,10s,2/2" "$(aws elbv2 describe-target-groups --target-group-arns "$TG" \
  --query 'TargetGroups[0].[HealthCheckPath,HealthCheckIntervalSeconds,HealthyThresholdCount,UnhealthyThresholdCount]' \
  --output text | awk '{printf "%s,%ss,%s/%s", $1, $2, $3, $4}')"
DESIRED=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].DesiredCapacity' --output text)
FRISKA=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text)
read -r -a FRISKA_IDS <<<"$FRISKA"
resultat "Friska servrar bakom ALB (= desired $DESIRED)"  "$DESIRED" "${#FRISKA_IDS[@]}"
ZONER=$(aws ec2 describe-instances --instance-ids "${FRISKA_IDS[@]}" \
  --query 'Reservations[].Instances[].Placement.AvailabilityZone' --output text | tr '\t' '\n' | sort -u | xargs)
resultat "Zoner med friska servrar ($ZONER)"             2 "$(wc -w <<<"$ZONER" | tr -d ' ')"

# ---------- 3. Trafiken ----------
echo ""
echo "==> 3/5 Trafik genom load balancern"
SIDA=$(curl -sL --max-time 10 "http://$ALB_DNS/")
resultat "WordPress via ALB svarar med 200"              200 "$(curl -sL -o /dev/null -w '%{http_code}' --max-time 10 "http://$ALB_DNS/")"
resultat "Sidan ar WordPress och inget databasfel"       JA "$(grep -qE 'wp-(content|includes|admin)' <<<"$SIDA" \
  && ! grep -q 'Error establishing a database connection' <<<"$SIDA" && echo JA || echo NEJ)"
echo "    20 anrop till /server.txt (vilken server svarade?):"
SVAR=$(for _ in $(seq 1 20); do curl -s --max-time 5 "http://$ALB_DNS/server.txt"; done)
sort <<<"$SVAR" | uniq -c | sed 's/^/      /'
resultat "Olika servrar som svarade"                     "$DESIRED" "$(awk '{print $1}' <<<"$SVAR" | sort -u | grep -c '^i-')"
resultat "Olika zoner som svarade"                       2 "$(awk '{print $2}' <<<"$SVAR" | sort -u | grep -c 'eu-north')"
ETT_ID="${FRISKA_IDS[0]}"
PUBLIK=$(aws ec2 describe-instances --instance-ids "$ETT_ID" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
resultat "HTTP direkt till en webbserver (forbi ALB)"    BLOCKERAT "$(tcp "$PUBLIK" 80)"
resultat "SSH direkt till en webbserver"                 BLOCKERAT "$(tcp "$PUBLIK" 22)"

# ---------- 4. Auto Scaling ----------
echo ""
echo "==> 4/5 Auto Scaling-gruppen $ASG"
asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
resultat "Min / max"                                     "$ASG_MIN/$ASG_MAX" "$(asg MinSize)/$(asg MaxSize)"
resultat "Health check-typ (ELB = load balancerns)"      ELB "$(asg HealthCheckType)"
resultat "Antal zoner (subnat)"                          2 "$(asg VPCZoneIdentifier | tr ',' '\n' | grep -c subnet)"
resultat "Skalningspolicy: mal for snitt-CPU (%)"        "$CPU_MAL" "$(aws autoscaling describe-policies --auto-scaling-group-name "$ASG" \
  --query 'ScalingPolicies[0].TargetTrackingConfiguration.TargetValue' --output text | cut -d. -f1)"
SENASTE=$(aws ec2 describe-launch-templates --launch-template-ids "$LT" --query 'LaunchTemplates[0].LatestVersionNumber' --output text)
resultat "Servrarna anvander senaste launch template"    "v$SENASTE" "v$(aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0].Instances[].LaunchTemplate.Version' --output text \
  | tr '\t' '\n' | sort -u | xargs)"

# ---------- 5. Inuti servrarna ----------
echo ""
echo "==> 5/5 Inuti varje server (SSM Run Command, ingen SSH)"
for id in "${FRISKA_IDS[@]}"; do
  RAD=$(pa_server "$id" "mountpoint -q /var/www/html/wp-content && echo EFS || echo INGEN-EFS; \
    /usr/local/bin/novatrix-mysql mysql -N -e 'SHOW TABLES' wordpress | wc -l; \
    timeout 4 bash -c '</dev/tcp/$DB_HOST/$DB_PORT' && echo DB-OK || echo DB-NEJ" | xargs)
  resultat "$id: EFS monterad, databas nas"            "EFS DB-OK" "$(awk '{print $1, $3}' <<<"$RAD")"
done
echo "    Kor en backup pa en server..."
pa_server "${FRISKA_IDS[0]}" "systemctl start novatrix-backup.service; tail -1 /var/log/novatrix-backup.log" | sed 's/^/    /'
IDAG="backup/wordpress-$(date -u +%Y%m%d).sql.gz"
resultat "Dagens backup i S3 (${IDAG#backup/})"              JA "$(aws s3api head-object --bucket "$BUCKET" --key "$IDAG" >/dev/null 2>&1 && echo JA || echo NEJ)"

echo ""
echo "==> Sammanfattning: ${OK} OK, ${FEL} FEL"
echo "    Nasta steg: bash last.sh (utskalning) och bash fel.sh (en server kraschar)"

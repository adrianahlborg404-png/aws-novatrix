#!/bin/bash
# =============================================================
# deploy.sh - Novatrix AB, AWS v48
# Lagger overvakningsstacken <prefix>-overvakning ovanpa v47:
# CloudWatch-agent pa alla webbservrar (via SSM), loggrupper, larm
# till e-post, dashboard, sparade loggfragor och Lambda-canary.
#
#   cd ../../v47/scripts && bash deploy.sh <DIN-IP>   # forst v47
#   cd ../../v48/scripts && bash deploy.sh            # sedan v48
#
# Stacken blir klar forst nar agenten kor pa alla servrar (2-4 min).
# =============================================================
set -euo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")"

PARAMFIL="../parametrar/novatrix.env"
if [ "${1:-}" = "-p" ]; then PARAMFIL="$2"; shift 2; fi
# shellcheck source=../parametrar/novatrix.env
source "$PARAMFIL"
STACK="$PREFIX-overvakning"
MALL="../cloudformation/overvakning.yaml"

echo "==> 1/3 Kontrollerar att v47-miljon $PREFIX finns"
STATUS=$(aws cloudformation describe-stacks --stack-name "$PREFIX-webb" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo SAKNAS)
[[ "$STATUS" =~ ^(CREATE|UPDATE)_COMPLETE$ ]] || {
  echo "    $PREFIX-webb: $STATUS. Kor forst: cd ../../v47/scripts && bash deploy.sh <DIN-IP>"; exit 1; }
echo "    $PREFIX-webb: $STATUS"

echo "==> 2/3 Validerar mallen"
aws cloudformation validate-template --template-body "file://$MALL" >/dev/null && echo "    overvakning.yaml OK"

echo "==> 3/3 Overvakningsstacken $STACK (vantar tills agenten kor pa alla servrar)"
aws cloudformation deploy \
  --stack-name "$STACK" \
  --template-file "$MALL" \
  --parameter-overrides "Prefix=$PREFIX" "AlarmEmail=$LARM_EPOST" "LogDays=$LOGG_DAGAR" \
    "CpuLimit=$CPU_GRANS" "MemLimit=$MINNE_GRANS" "DiskLimit=$DISK_GRANS" \
  --capabilities CAPABILITY_NAMED_IAM \
  --tags Projekt=novatrix "Miljo=$PREFIX" \
  --no-fail-on-empty-changeset

ut() { aws cloudformation describe-stacks --stack-name "$STACK" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
PREN=$(aws sns list-subscriptions-by-topic --topic-arn "$(ut AlarmTopicArn)" \
  --query 'Subscriptions[0].SubscriptionArn' --output text)

echo ""
echo "    Klart. Overvakningen ar uppe."
echo "    Dashboard: $(ut DashboardUrl)"
if [ "$PREN" = "PendingConfirmation" ]; then
  echo "    VIKTIGT: oppna mejlet fran AWS Notifications till $LARM_EPOST"
  echo "             och klicka 'Confirm subscription', annars kommer inga larm fram."
fi
echo ""
echo "    Verifiera: bash verify.sh"
echo "    Testa larm-mejlet: bash verify.sh --testlarm"
echo "    Loggfragor: bash loggar.sh"

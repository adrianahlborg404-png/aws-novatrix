#!/bin/bash
# =============================================================
# teardown.sh - Novatrix AB, AWS v47
# Tar bort hela miljon i omvand ordning: webb -> data -> natverk.
# Finns overvakningsstacken fran v48 tas den bort forst, eftersom
# den laser exports fran webb- och datastacken.
#
#   bash teardown.sh
#   bash teardown.sh -p ../parametrar/novatrix-test.env
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")" || exit 1

PARAMFIL="../parametrar/novatrix.env"
if [ "${1:-}" = "-p" ]; then PARAMFIL="$2"; shift 2; fi
# shellcheck source=../parametrar/novatrix.env
source "$PARAMFIL"
echo "Miljo: $PREFIX"

ta_bort() {  # stack
  if aws cloudformation describe-stacks --stack-name "$1" >/dev/null 2>&1; then
    aws cloudformation delete-stack --stack-name "$1"
    if aws cloudformation wait stack-delete-complete --stack-name "$1"; then
      echo "    borttagen"
    else
      echo "    FEL: se describe-stack-events for $1"
    fi
  else
    echo "    finns inte"
  fi
}

echo "==> 1/5 Overvakningsstacken $PREFIX-overvakning (v48), om den finns"
ta_bort "$PREFIX-overvakning"

echo "==> 2/5 Tommer backup-bucketen"
BUCKET=$(aws cloudformation describe-stacks --stack-name "$PREFIX-data" \
  --query "Stacks[0].Outputs[?OutputKey=='BackupBucket'].OutputValue" --output text 2>/dev/null || true)
if [ -n "$BUCKET" ] && [ "$BUCKET" != "None" ]; then
  aws s3 rm "s3://${BUCKET}" --recursive --only-show-errors && echo "    tommd"
fi

echo "==> 3/5 Webbstacken $PREFIX-webb (ALB, Auto Scaling, servrar, roll, key pair)"
ta_bort "$PREFIX-webb"
rm -f "${PREFIX}-key.pem"

echo "==> 4/5 Datastacken $PREFIX-data (RDS, EFS, S3, hemligheter), 5-10 min"
ta_bort "$PREFIX-data"

echo "==> 5/5 Natverksstacken $PREFIX-natverk"
ta_bort "$PREFIX-natverk"

KVAR=0
for lager in natverk data webb overvakning; do
  aws cloudformation describe-stacks --stack-name "$PREFIX-$lager" >/dev/null 2>&1 && KVAR=$((KVAR+1))
done
echo "==> Klart. Kvar av miljon $PREFIX: $KVAR stackar"

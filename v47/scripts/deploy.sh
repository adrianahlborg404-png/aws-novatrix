#!/bin/bash
# =============================================================
# deploy.sh - Novatrix AB, AWS v47
# Bygger den skalbara WordPress-losningen fran repot, tre stackar:
#   1. <prefix>-natverk  VPC, webbsubnat i tva zoner, NACL, SG, flow logs
#   2. <prefix>-data     RDS, Secrets Manager, EFS, S3-backup
#   3. <prefix>-webb     ALB, Auto Scaling-grupp, launch template, bastion
#
#   bash deploy.sh <DIN-PUBLIKA-IP>
#   bash deploy.sh -p ../parametrar/novatrix-test.env <DIN-PUBLIKA-IP>
#   FELSOK=1 bash deploy.sh <IP>     # ingen rollback vid fel
#
# Samma kommando uppdaterar en befintlig miljo. Andras launch templaten
# byts webbservrarna ut en i taget (rolling update) utan driftstopp.
# Forsta gangen tar det 15-25 minuter.
# =============================================================
set -euo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")"

PARAMFIL="../parametrar/novatrix.env"
if [ "${1:-}" = "-p" ]; then PARAMFIL="$2"; shift 2; fi
# shellcheck source=../parametrar/novatrix.env
source "$PARAMFIL"
MALLAR="../cloudformation"
TAGGAR=(Projekt=novatrix "Miljo=$PREFIX")
ROLLBACK=()
[ "${FELSOK:-0}" = 1 ] && ROLLBACK=(--disable-rollback)
echo "Miljo: $PREFIX (parametrar fran $PARAMFIL)"

# En stack som misslyckades redan forsta gangen star kvar i ROLLBACK_COMPLETE
# och gar inte att uppdatera. Den ar tom, sa den tas bort innan nytt forsok.
stada() {
  local s
  s=$(aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)
  if [ "$s" = ROLLBACK_COMPLETE ]; then
    echo "    $1 misslyckades forra gangen (ROLLBACK_COMPLETE), tar bort den forst"
    aws cloudformation delete-stack --stack-name "$1"
    aws cloudformation wait stack-delete-complete --stack-name "$1"
  fi
}

echo "==> 1/6 Validerar mallarna"
for lager in natverk data webb; do
  aws cloudformation validate-template --template-body "file://$MALLAR/$lager.yaml" >/dev/null
  echo "    $lager.yaml OK"
done

echo "==> 2/6 Min IP (den enda som far SSH:a till bastion)"
NUVARANDE=$(aws cloudformation describe-stacks --stack-name "$PREFIX-natverk" \
  --query "Stacks[0].Parameters[?ParameterKey=='MyIp'].ParameterValue" --output text 2>/dev/null || true)
if [ -n "${1:-}" ]; then
  MIN_IP="$1";                KALLA="angiven"
elif [[ "$NUVARANDE" =~ ^[0-9.]+/32$ ]]; then
  MIN_IP="${NUVARANDE%/32}";  KALLA="samma som forut i stacken"
else
  MIN_IP=$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]'); KALLA="CloudShells IP, ingen IP angavs"
fi
[[ "$MIN_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "    Ogiltig IP: $MIN_IP"; exit 1; }
echo "    $MIN_IP/32 ($KALLA)"

echo "==> 3/6 Natverksstacken $PREFIX-natverk"
stada "$PREFIX-natverk"
aws cloudformation deploy "${ROLLBACK[@]}" \
  --stack-name "$PREFIX-natverk" \
  --template-file "$MALLAR/natverk.yaml" \
  --parameter-overrides "Prefix=$PREFIX" "MyIp=$MIN_IP/32" "VpcCidr=$VPC_CIDR" \
  --capabilities CAPABILITY_IAM \
  --tags "${TAGGAR[@]}" \
  --no-fail-on-empty-changeset

echo "==> 4/6 Datastacken $PREFIX-data (forsta gangen 10-15 min, RDS tar langst tid)"
stada "$PREFIX-data"
aws cloudformation deploy "${ROLLBACK[@]}" \
  --stack-name "$PREFIX-data" \
  --template-file "$MALLAR/data.yaml" \
  --parameter-overrides "Prefix=$PREFIX" "DbInstanceClass=$DB_KLASS" "DbStorageGb=$DB_LAGRING_GB" \
    "RdsBackupDays=$RDS_BACKUP_DAGAR" "S3BackupDays=$S3_BACKUP_DAGAR" \
  --tags "${TAGGAR[@]}" \
  --no-fail-on-empty-changeset

echo "==> 5/6 Webbstacken $PREFIX-webb (ALB + Auto Scaling, vantar tills alla servrar signalerat, 5-10 min)"
stada "$PREFIX-webb"
aws cloudformation deploy "${ROLLBACK[@]}" \
  --stack-name "$PREFIX-webb" \
  --template-file "$MALLAR/webb.yaml" \
  --parameter-overrides "Prefix=$PREFIX" "InstanceType=$INSTANSTYP" \
    "AsgMin=$ASG_MIN" "AsgMax=$ASG_MAX" "CpuTarget=$CPU_MAL" \
  --capabilities CAPABILITY_NAMED_IAM \
  --tags "${TAGGAR[@]}" \
  --no-fail-on-empty-changeset

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-webb" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }

echo "==> 6/6 Privata nyckeln fran SSM Parameter Store"
KEY_FIL="$(pwd)/${PREFIX}-key.pem"
rm -f "$KEY_FIL"
aws ssm get-parameter --name "/ec2/keypair/$(ut KeyPairId)" --with-decryption \
  --query Parameter.Value --output text > "$KEY_FIL"
chmod 400 "$KEY_FIL"
echo "    sparad som ${PREFIX}-key.pem (lagg den INTE i GitHub)"

TG=$(ut TargetGroupArn)
echo "    Vantar tills load balancern ser alla servrar som friska..."
for _ in $(seq 1 30); do
  FRISKA=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  [ "$FRISKA" -ge "$ASG_MIN" ] && break
  sleep 10
done

echo ""
echo "    Klart. Alla tre stackarna ar skapade fran repot."
echo "    WordPress: $(ut WebUrl)   ($FRISKA friska servrar bakom load balancern)"
echo "    Forsta gangen: valj sprak, sajtens namn och ett admin-konto."
echo "    Bastion:   $(ut BastionPublicIp) (SSH bara fran $MIN_IP)"
echo ""
echo "    Webbservrarna styrs utan SSH via SSM, t.ex.:"
echo "      aws ssm start-session --target <instans-id>"
echo ""
echo "    Verifiera:      bash verify.sh"
echo "    Belastning:     bash last.sh      (CPU-last, visar utskalning)"
echo "    Fel:            bash fel.sh       (en server kraschar, visar att sajten lever)"
echo "    Riv ner:        bash teardown.sh"

#!/bin/bash
# =============================================================
# teardown.sh - Novatrix AB, AWS v48
# Tar bort overvakningsstacken (agentens association, loggrupper,
# larm, dashboard, canary). Sedan, om inget annat anges, hela v47-
# miljon under den.
#
#   bash teardown.sh               # overvakning + hela v47
#   bash teardown.sh --behall-v47  # bara overvakningen
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"   # CloudShell gar pa UTC, skriv ut svensk tid
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/novatrix.env
source "../parametrar/novatrix.env"
STACK="$PREFIX-overvakning"

echo "==> Overvakningsstacken $STACK"
if aws cloudformation describe-stacks --stack-name "$STACK" >/dev/null 2>&1; then
  aws cloudformation delete-stack --stack-name "$STACK"
  if aws cloudformation wait stack-delete-complete --stack-name "$STACK"; then
    echo "    borttagen (loggrupper, larm, dashboard och canary med den)"
  else
    echo "    FEL: se describe-stack-events for $STACK"
  fi
else
  echo "    finns inte"
fi

if [ "${1:-}" = "--behall-v47" ]; then
  echo "==> v47-miljon behalls (--behall-v47)"
else
  echo "==> v47-miljon"
  bash ../../v47/scripts/teardown.sh
fi

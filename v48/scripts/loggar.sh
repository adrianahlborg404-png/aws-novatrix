#!/bin/bash
# =============================================================
# loggar.sh - Novatrix AB, AWS v48
# Kor de sparade fragorna i CloudWatch Logs Insights och skriver ut
# svaren. Samma fragor finns i konsolen under Logs Insights -> Saved.
#
#   bash loggar.sh          # senaste 60 minuterna
#   bash loggar.sh 180
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/novatrix.env
source "../parametrar/novatrix.env"
MIN="${1:-60}"

fraga() {  # rubrik loggrupper(kommaseparerade) fraga
  local id s grupper
  IFS=',' read -r -a grupper <<<"$2"
  echo ""
  echo "==> $1 (senaste $MIN min)"
  id=$(aws logs start-query --log-group-names "${grupper[@]}" --start-time $(( $(date +%s) - MIN * 60 )) \
    --end-time "$(date +%s)" --query-string "$3" --query queryId --output text)
  for _ in $(seq 1 30); do
    s=$(aws logs get-query-results --query-id "$id" --query status --output text)
    [ "$s" = Complete ] && break; sleep 2
  done
  aws logs get-query-results --query-id "$id" --output json \
    | jq -r '.results[] | map(select(.field != "@ptr") | "\(.field)=\(.value)") | join("  ")' | sed 's/^/    /'
}

for q in $(aws logs describe-query-definitions --query-definition-name-prefix "$PREFIX/" \
             --query 'queryDefinitions[].queryDefinitionId' --output text); do
  NAMN=$(aws logs describe-query-definitions --query-definition-name-prefix "$PREFIX/" \
    --query "queryDefinitions[?queryDefinitionId=='$q'].name | [0]" --output text)
  GRUPPER=$(aws logs describe-query-definitions --query-definition-name-prefix "$PREFIX/" \
    --query "queryDefinitions[?queryDefinitionId=='$q'].logGroupNames | [0]" --output text | tr '\t' ',')
  FRAGA=$(aws logs describe-query-definitions --query-definition-name-prefix "$PREFIX/" \
    --query "queryDefinitions[?queryDefinitionId=='$q'].queryString | [0]" --output text)
  fraga "$NAMN" "$GRUPPER" "$FRAGA"
done

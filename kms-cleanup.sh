#!/usr/bin/env bash
#
# Limpeza: remove o(s) material(is) importado(s) e agenda a exclusão da KMS key.
# Uso: ./kms_cleanup.sh <KEY_ID>
#
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
KEY_ID="${1:?Uso: ./kms_cleanup.sh <KEY_ID>}"

echo "=== Materiais associados à key (current e non-current) ==="
aws kms list-key-rotations --region "$REGION" --key-id "$KEY_ID" \
  --include-key-material ALL_KEY_MATERIAL --output table || \
  echo "(sem histórico de rotação — só existe o material current)"

echo
echo "Se quiser remover um material NON-CURRENT específico (sem afetar o current),"
echo "pegue o KeyMaterialId acima e rode:"
echo "  aws kms delete-imported-key-material --region $REGION --key-id $KEY_ID --key-material-id <ID>"
echo

echo "=== Removendo o material CURRENT importado ==="
aws kms delete-imported-key-material --region "$REGION" --key-id "$KEY_ID"
echo "Material removido. A key voltou para o estado PendingImport (inutilizável até reimportar)."

echo
echo "=== Agendando a exclusão definitiva da key (mínimo 7 dias) ==="
aws kms schedule-key-deletion \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --pending-window-in-days 7

echo
echo "Limpeza concluída. A key será excluída definitivamente em até 7 dias,"
echo "a menos que você cancele com 'aws kms cancel-key-deletion --key-id $KEY_ID'."
#!/usr/bin/env bash
#
# Bônus: rotação ON-DEMAND de uma KMS key com material importado (EXTERNAL).
# Uso: ./kms_rotate_bonus.sh <KEY_ID>
#
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
KEY_ID="${1:?Uso: ./kms_rotate_bonus.sh <KEY_ID>}"
WORKDIR="./kms-lab-files"
cd "$WORKDIR"

echo "=== Confirmando que rotação AUTOMÁTICA não é possível nesta key ==="
if aws kms enable-key-rotation --region "$REGION" --key-id "$KEY_ID" 2>&1 | grep -q "UnsupportedOperationException"; then
  echo "Confirmado: AWS rejeita rotação automática para origin EXTERNAL, como esperado."
fi

echo
echo "=== Gerando um SEGUNDO material de chave para rotação ==="
aws kms get-parameters-for-import \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --wrapping-algorithm RSAES_OAEP_SHA_256 \
  --wrapping-key-spec RSA_2048 \
  --query '{PublicKey:PublicKey,ImportToken:ImportToken}' \
  --output json > import_params_v2.json

jq -r '.PublicKey' import_params_v2.json | base64 --decode > wrapping_key_v2.der
jq -r '.ImportToken' import_params_v2.json | base64 --decode > import_token_v2.bin
openssl rsa -pubin -inform DER -in wrapping_key_v2.der -outform PEM -out wrapping_key_v2.pem

openssl rand -out key_material_v2.bin 32

openssl pkeyutl -encrypt \
  -in key_material_v2.bin \
  -out wrapped_key_material_v2.bin \
  -pubin -inkey wrapping_key_v2.pem \
  -pkeyopt rsa_padding_mode:oaep \
  -pkeyopt rsa_oaep_md:sha256

shred -u key_material_v2.bin 2>/dev/null || rm -f key_material_v2.bin

echo
echo "=== Importando o segundo material (associado à mesma key, NÃO substitui o primeiro ainda) ==="
aws kms import-key-material \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --encrypted-key-material fileb://wrapped_key_material_v2.bin \
  --import-token fileb://import_token_v2.bin \
  --expiration-model KEY_MATERIAL_DOES_NOT_EXPIRE \
  --import-type NEW_KEY_MATERIAL

echo
echo "=== Listando os materiais associados à key ==="
aws kms list-key-rotations --region "$REGION" --key-id "$KEY_ID" --include-key-material ALL_KEY_MATERIAL --output table || \
  echo "(nenhuma rotação executada ainda — normal antes do rotate-key-on-demand)"

echo
echo "=== Executando a rotação on-demand (torna o material v2 o ativo) ==="
aws kms rotate-key-on-demand --region "$REGION" --key-id "$KEY_ID"

echo
echo "=== Rotação concluída. Verificando histórico ==="
aws kms list-key-rotations --region "$REGION" --key-id "$KEY_ID" --include-key-material ALL_KEY_MATERIAL --output table

echo
echo "Note: dados cifrados com o material antigo continuam decifráveis normalmente —"
echo "o KMS identifica qual material usar pelo identificador embutido no ciphertext."
#!/usr/bin/env bash
#
# Laboratório: Bring Your Own Key (BYOK) no AWS KMS
# Importa material de chave próprio e usa a key via envelope encryption.
#
# Requer: aws cli configurado, openssl, jq
#
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
WORKDIR="./kms-lab-files"
KEY_ALIAS="alias/lab-byok-key"
DESCRICAO="Lab BYOK - key com material importado"

mkdir -p "$WORKDIR"
cd "$WORKDIR"

echo "=== 1. Criando a KMS key com origin EXTERNAL (PendingImport) ==="
KEY_ID=$(aws kms create-key \
  --region "$REGION" \
  --origin EXTERNAL \
  --key-usage ENCRYPT_DECRYPT \
  --key-spec SYMMETRIC_DEFAULT \
  --description "$DESCRICAO" \
  --query 'KeyMetadata.KeyId' --output text)

echo "KeyId criado: $KEY_ID"

aws kms create-alias \
  --region "$REGION" \
  --alias-name "$KEY_ALIAS" \
  --target-key-id "$KEY_ID" 2>/dev/null || echo "(alias já existe, seguindo)"

echo
echo "=== 2. Pedindo parâmetros de importação (wrapping key + import token) ==="
aws kms get-parameters-for-import \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --wrapping-algorithm RSAES_OAEP_SHA_256 \
  --wrapping-key-spec RSA_2048 \
  --query '{PublicKey:PublicKey,ImportToken:ImportToken}' \
  --output json > import_params.json

jq -r '.PublicKey' import_params.json | base64 --decode > wrapping_key.der
jq -r '.ImportToken' import_params.json | base64 --decode > import_token.bin

# Converte a chave pública DER pra PEM (formato que o openssl usa pra wrap)
openssl rsa -pubin -inform DER -in wrapping_key.der -outform PEM -out wrapping_key.pem

echo "Parâmetros de importação salvos (válidos por 24h)."

echo
echo "=== 3. Gerando seu próprio material de chave (256 bits) ==="
openssl rand -out key_material.bin 32
echo "Material gerado: key_material.bin (32 bytes / 256 bits)"

echo
echo "=== 4. Envelopando (wrapping) o material com a chave pública da AWS ==="
openssl pkeyutl -encrypt \
  -in key_material.bin \
  -out wrapped_key_material.bin \
  -pubin -inkey wrapping_key.pem \
  -pkeyopt rsa_padding_mode:oaep \
  -pkeyopt rsa_oaep_md:sha256

echo "Material envelopado: wrapped_key_material.bin"

echo
echo "=== 5. Importando o material para a KMS key ==="
aws kms import-key-material \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --encrypted-key-material fileb://wrapped_key_material.bin \
  --import-token fileb://import_token.bin \
  --expiration-model KEY_MATERIAL_DOES_NOT_EXPIRE

echo "Importado. Verificando estado da key:"
aws kms describe-key --region "$REGION" --key-id "$KEY_ID" \
  --query 'KeyMetadata.{Estado:KeyState,Origem:Origin}' --output table

# Descarta o material em texto claro local por segurança
shred -u key_material.bin 2>/dev/null || rm -f key_material.bin

echo
echo "=== 6. Envelope encryption: criptografando um arquivo de teste ==="
echo "Este é um arquivo confidencial de teste, protegido por uma chave BYOK." > dado_original.txt

# Gera uma data key: uma cópia em texto claro (uso imediato) e outra cifrada pela CMK (armazenamento)
aws kms generate-data-key \
  --region "$REGION" \
  --key-id "$KEY_ID" \
  --key-spec AES_256 \
  --query '{Plaintext:Plaintext,CiphertextBlob:CiphertextBlob}' \
  --output json > data_key.json

jq -r '.Plaintext' data_key.json | base64 --decode > data_key_plain.bin
jq -r '.CiphertextBlob' data_key.json | base64 --decode > data_key_encrypted.bin

# Criptografa o arquivo localmente com a data key (AES-256-CBC via openssl)
openssl enc -aes-256-cbc -pbkdf2 \
  -in dado_original.txt \
  -out dado_original.enc \
  -pass file:data_key_plain.bin

echo "Arquivo criptografado: dado_original.enc"
echo "Data key cifrada guardada em: data_key_encrypted.bin (isso é o que você armazenaria junto do arquivo)"

# Descarta a data key em texto claro — nunca deveria ficar em disco em produção
shred -u data_key_plain.bin 2>/dev/null || rm -f data_key_plain.bin

echo
echo "=== 7. Descriptografando (simulando recuperar o arquivo depois) ==="

# Pede pro KMS decifrar a data key usando a CMK importada
aws kms decrypt \
  --region "$REGION" \
  --ciphertext-blob fileb://data_key_encrypted.bin \
  --query 'Plaintext' --output text | base64 --decode > data_key_plain_recovered.bin

openssl enc -aes-256-cbc -pbkdf2 -d \
  -in dado_original.enc \
  -out dado_recuperado.txt \
  -pass file:data_key_plain_recovered.bin

echo "Conteúdo recuperado:"
cat dado_recuperado.txt

shred -u data_key_plain_recovered.bin 2>/dev/null || rm -f data_key_plain_recovered.bin

echo
echo "=== Laboratório principal concluído. KeyId: $KEY_ID ==="
echo "Arquivos gerados em: $(pwd)"
echo
echo "Para o bônus de rotação on-demand, rode: ./kms_rotate_bonus.sh $KEY_ID"
echo "Para limpar tudo (deletar material + agendar exclusão da key), rode: ./kms_cleanup.sh $KEY_ID"
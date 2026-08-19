# Laboratório: Bring Your Own Key (BYOK) no AWS KMS - Filipe Almeida

## Objetivo

Criar uma KMS key com material de chave **importado por você** (origem `EXTERNAL`),
e usá-la para criptografar/descriptografar dados via *envelope encryption* — o
mesmo padrão usado por S3, EBS, RDS etc. por trás dos panos.

Isso simula um cenário real de compliance: uma empresa que precisa manter posse
e controle total do material criptográfico (gerado em um HSM próprio ou
localmente), em vez de deixar a AWS gerar a chave por ela.

## Pré-requisitos

- AWS CLI configurado (`aws configure`) com permissões de KMS
  (`kms:CreateKey`, `kms:GetParametersForImport`, `kms:ImportKeyMaterial`,
  `kms:Encrypt`, `kms:Decrypt`, `kms:GenerateDataKey`, `kms:ScheduleKeyDeletion`)
- OpenSSL instalado (já vem no Linux/Mac por padrão)
- `jq` instalado (facilita parsear JSON — o script instala se faltar)

## O fluxo, passo a passo

### 1. Criar a KMS key "vazia" (origem EXTERNAL)

Você cria a key normalmente, mas com `--origin EXTERNAL`. Nesse momento ela
**não tem material de chave nenhum** — está no estado `PendingImport`. Não dá
pra usar pra nada ainda.

### 2. Pedir os parâmetros de importação

`get-parameters-for-import` retorna dois itens, ambos com validade de 24h:

- **Chave pública de wrapping** (RSA): você vai usar ela pra criptografar
  (envelopar) seu material de chave antes de mandar pra AWS. Isso garante que
  seu material nunca trafega em texto claro.
- **Import token**: um token opaco que prova que essa importação é legítima e
  está vinculada àquela KMS key específica.

### 3. Gerar seu material de chave localmente

256 bits de material aleatório via `openssl rand`. Esse é o "seu" segredo —
em um cenário real de produção, isso viria de um HSM on-premises, não do seu
laptop.

### 4. Envelopar (wrap) o material com a chave pública da AWS

Usamos RSAES_OAEP_SHA_256 (o algoritmo padrão) pra criptografar o material
local com a chave pública recebida no passo 2. Só a AWS consegue descriptografar
isso, porque só ela tem a chave privada correspondente.

### 5. Importar o material wrapped

`import-key-material` manda o material envelopado + o import token. A partir
daqui a key sai do estado `PendingImport` e vira `Enabled` — pronta pra uso.

Aqui você também define o `ExpirationModel`:
- `KEY_MATERIAL_EXPIRES`: o material expira em X horas/dias e a key fica
  inutilizável até você reimportar
- `KEY_MATERIAL_DOES_NOT_EXPIRE`: fica valendo indefinidamente

No script usamos `KEY_MATERIAL_DOES_NOT_EXPIRE` pra simplificar, mas vale
testar o outro modo — é um detalhe que cai em prova.

### 6. Usar a key — envelope encryption

Em vez de chamar `kms:Encrypt` direto no arquivo (o que só funciona até 4KB),
fazemos o padrão real:

1. `generate-data-key` → o KMS retorna uma **data key** em dois formatos: em
   texto claro (pra usar agora) e criptografada pela CMK (pra guardar junto
   do arquivo)
2. Criptografamos o arquivo localmente com a data key em texto claro (AES-256-GCM
   via OpenSSL) — rápido, sem limite de tamanho
3. Descartamos a data key em texto claro da memória
4. Guardamos só o arquivo cifrado + a data key criptografada

Isso é literalmente o que o S3 faz com SSE-KMS.

### 7. Descriptografar

1. Pegamos a data key criptografada e mandamos pro KMS via `kms:decrypt`
2. O KMS usa a CMK (que só existe por causa do seu material importado) pra
   devolver a data key em texto claro
3. Usamos ela pra descriptografar o arquivo localmente

### 8. Bônus — rotação on-demand (o que discutimos antes)

Como vimos, CMKs `EXTERNAL` não suportam rotação automática, mas suportam
rotação **on-demand** desde jun/2025: você importa um *segundo* material pra
mesma key e chama `rotate-key-on-demand`.

Ponto crítico: o `import-key-material` do segundo material **precisa** da flag
`--import-type NEW_KEY_MATERIAL`. Sem ela, o padrão é `EXISTING_KEY_MATERIAL`
— a AWS assume que você está reimportando o material *original* (pra renovar
expiração, por exemplo) e rejeita qualquer material diferente com
`IncorrectKeyMaterialException`.

Com a flag correta, o novo material fica em estado `PENDING_ROTATION` até o
`rotate-key-on-demand` promovê-lo a `current`. O material anterior não some —
vira `non-current`: continua decifrando dados antigos, mas não é mais usado
pra novas operações de encrypt.

Não existe "des-rotacionar" um material `non-current` de volta a `current`
diretamente — pra isso, seria preciso reimportá-lo como `NEW_KEY_MATERIAL`
de novo e rodar `rotate-key-on-demand` outra vez.

### 9. Limpeza

- `delete-imported-key-material`: remove o material **current** por padrão; a
  key volta pra `PendingImport`. Pra remover um material **non-current**
  específico sem afetar o current, use `--key-material-id <ID>` (obtido via
  `list-key-rotations --include-key-material ALL_KEY_MATERIAL`)
- `schedule-key-deletion`: agenda a exclusão definitiva da key (mínimo 7 dias
  de espera, é proposital — evita exclusão acidental)

## Pontos que caem em prova (Security Specialty)

- Rotação automática **não existe** para `EXTERNAL` origin — só on-demand
  (desde 2025) ou manual (nova CMK)
- O material importado nunca é gerado nem retido pela AWS além do que você
  mandou — se você deletar o material, a AWS **não tem cópia**
- Perda do material importado = dados permanentemente inacessíveis (a menos
  que você reimporte o mesmo material)
- O import token e a chave de wrapping expiram em 24h — se demorar demais
  entre os passos 2 e 5, precisa pedir novos
- `EXTERNAL` origin não é compatível com **rotação automática nem com
  key stores customizados (CloudHSM)** ao mesmo tempo — são mutuamente exclusivos
  com certas features
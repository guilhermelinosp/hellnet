# Redpanda: backup, restore e bootstrap do Schema Registry

Os schemas ficam no tópico interno `_schemas` do próprio Redpanda. Recriar o cluster apaga tudo. Este documento
descreve o procedimento real (o que os scripts fazem e o que foi testado), não uma intenção.

## Ferramentas

| Arquivo | Função | Altera o cluster? |
|---|---|---|
| `tools/redpanda-schemas-backup.sh <dir-novo>` | Exporta o registry. Recusa diretório existente e não vazio. | Não |
| `tools/redpanda-schemas-restore.sh <dir-do-backup>` | Restaura em modo `IMPORT`, com IDs e versões originais, e verifica. | Só o registry |
| `tools/redpanda-acl.sh` | Usuários SASL, superuser, autorização, ACLs e configs do cluster. `REDPANDA_LEAN=1` desliga o balanceamento contínuo. | Sim |
| `tools/redpanda-topics.sh` | Cria os tópicos `br.com.hellnet.<subject>` e liga a validação de schema. | Sim |

Variáveis: `KUBE_CONTEXT` (padrão `admin@hellnet`), `NS` (padrão `tools`), `POD` (padrão `redpanda-0`).

## Ordem de bootstrap (validada; os alvos `make` são o caminho reproduzível)

A ordem não é arbitrária. Dependências verificadas no teste:

1. **Redpanda sobe** (pod `Ready`).
2. **`make redpanda-acl`** (modo enxuto por padrão; `REDPANDA_LEAN=0` para o padrão do Redpanda). Os scripts seguintes usam `rpk` com as credenciais do `admin`, que só existe depois deste passo. Rodar os tópicos antes falha com `rpk topic list falhou` (verificado).
3. **`tools/redpanda-schemas-restore.sh <backup>`**. Não exige autenticação. Precisa vir antes dos tópicos, porque os tópicos são derivados dos subjects vivos.
4. **`tools/redpanda-topics.sh`**. Cria os tópicos e liga a validação; no fim confere que os quatro tópicos de schema estão com `validation=true`.
5. **Bateria de testes** (abaixo).

Sem subjects `fast.*` vivos, o script de tópicos recusa, em vez de terminar sem fazer nada.

## Backup

```
tools/redpanda-schemas-backup.sh ~/talos-backup/redpanda-schemas-$(date +%Y%m%d-%H%M%S)
```

Garantias:
- Qualquer HTTP diferente de 200 aborta. A única exceção é 404 em configuração por subject não definida (`40408`) e no endpoint `referencedby` de subjects soft-deleted (`40401`); esses corpos são gravados como estão.
- Cada JSON é validado. Contagens de versões são conferidas contra os arquivos exportados.
- Gera `MANIFEST.sha256` com SHA-256 de cada arquivo.
- Não há mais dump do `_schemas` via `rpk`: ele retornou vazio, então não é fonte utilizável.

Conteúdo: configuração global, modo, tipos, subjects vivos e soft-deleted, versões (ID, schema, tipo, referências), configuração explícita por subject, IDs globais.

Guarde o backup fora de `scratchpad` (ele pode ser limpo) e restrinja a permissão (`chmod -R go-rwx`).

## Restore

Pré-condições: registry vazio (sem subjects). O script recusa caso contrário, para não misturar estados.

O que o script faz, nesta ordem:
1. Verifica `MANIFEST.sha256` (integridade). Falha antes de qualquer escrita.
2. Confere que o registry está vazio.
3. Põe o registry em modo `IMPORT` (registra com o ID e a versão originais, sem checagem de compatibilidade).
4. Registra cada versão de cada subject vivo, em ordem; confere o ID e a versão de cada resposta.
5. Reaplica configuração por subject e a global.
6. Verifica: lista de subjects vivos, versões, configuração e schema de cada ID vivo, todos iguais ao backup.
7. **Só então** volta o modo ao do backup (`READWRITE`).

Se qualquer etapa falhar, o script sai com erro e **o registry fica em `IMPORT`** (a mensagem avisa). Recuperação: recriar o Redpanda (dados descartáveis) e rodar o procedimento de novo, do zero. Não existe "continuar" a partir de um restore parcial, porque o registry não permite esvaziar subjects.

Soft-deleted não são restaurados: ficam arquivados no backup.

## Inventário: subjects, tópicos e dependências

Subjects vivos em produção (backup de 17/11/2026):

| Subject | Versões (IDs) | Tópico | Validação | Grupo de consumo em produção |
|---|---|---|---|---|
| `fast.order.requested.v1` | v1=16, v2=21 | `br.com.hellnet.fast.order.requested.v1` (`.dlq` sem validação) | sim | `br.com.hellnet.fast.order.requested.v1` |
| `fast.order.accepted.v1` | v1=13, v2=18 | `br.com.hellnet.fast.order.accepted.v1` (`.dlq` sem validação) | sim | `br.com.hellnet.fast.order.accepted.v1` |
| `fast.order.cancelled.v1` | v1=14, v2=19 | `br.com.hellnet.fast.order.cancelled.v1` | sim | nenhum |
| `fast.order.completed.v1` | v1=15, v2=20 | `br.com.hellnet.fast.order.completed.v1` | sim | nenhum |

Regra de nomes: tópico = `br.com.hellnet.` + subject. Subject e namespace Avro não têm o prefixo.

Soft-deleted em produção (arquivados, não restaurados): `br.com.hellnet.fast.order.{accepted,cancelled,completed,requested}.v1`, IDs 9 a 12, modelo antigo (`FastOrder*V1`, namespace `br.com.hellnet.fast.events.order.v1`), só com a versão 1.

Pontos conhecidos:
- Nenhum schema usa `references`; não há ordem de restore entre schemas além das versões de cada subject.
- O ID 17 não aparece em nenhum arquivo do backup. Não há evidência de por que está ausente.
- O v2 de `requested` renomeia o record Avro (com alias). Ele só entra sob `IMPORT`; em `BACKWARD` normal seria recusado.

## Bateria de testes (ambiente isolado `redpanda-test`)

| Caso | Esperado | Resultado |
|---|---|---|
| Restore com backup íntegro | verificação OK | OK; IDs 13 a 21 idênticos |
| Config global e por subject | `BACKWARD` | OK |
| Modo final | `READWRITE` | OK |
| Tópicos e validação | 4 com validação; 2 `.dlq` sem | OK |
| Avro com ID original 21 em `requested` | aceito | aceito |
| Avro com ID original 18 em `accepted` | aceito | aceito |
| JSON puro em `requested` e `accepted` | recusado (`INVALID_RECORD`) | recusado |
| JSON puro no `.dlq` | aceito | aceito |
| `fast-listeners` em `forbidden.test` | negado | negado (`TOPIC_AUTHORIZATION_FAILED`) |
| `fast-sockets` em `requested` | negado | negado (`TOPIC_AUTHORIZATION_FAILED`) |
| Senha errada | falha de auth | falha (`SASL_AUTHENTICATION_FAILED`) |
| Consumo com grupo permitido | lido; lag 0 | lido; lag 0 |
| Consumo com grupo não autorizado | negado | negado (`GROUP_AUTHORIZATION_FAILED`) |
| Backup com arquivo alterado | recusado antes de escrever | recusado (SHA-256); modo inalterado |
| Registry não vazio | recusado | recusado; modo inalterado |
| Schema inválido no meio do restore | sai com erro; modo `IMPORT` | erro HTTP 422; modo `IMPORT` |
| Topicos antes da ACL | falha | falha: `rpk topic list falhou` |

## Riscos e limites

- Se o registry for recriado sem o restore, IDs novos são alocados. Produtores que já codificaram mensagens com IDs antigos precisam do restore antes de voltar a produzir.
- Um restore parcial deixa o registry em `IMPORT` e com subjects parciais: a recuperação é recriar o Redpanda.
- A configuração do cluster (`kafka_enable_authorization`, `storage_min_free_bytes`, balanceamento) não fica no manifest: é aplicada pelo `redpanda-acl.sh`. Um Redpanda recriado sem esse passo ficaria sem autorização.
- Recriar o Redpanda apaga as mensagens dos tópicos. Aceito neste homelab de estudos.

## Cópia secundária no Cloudflare R2

Cópia independente do disco local, no bucket `backup` (remote rclone `r2`), em prefixo dedicado:

```
r2:backup/homelab/schema-registry/<nome-do-backup>/
```

Atual: `r2:backup/homelab/schema-registry/redpanda-v4-20261117-121308/` (78 arquivos: 77 do backup + `MANIFEST.sha256`).

Criar uma nova cópia (nunca use `sync`, que apaga no destino; o prefixo não pode existir):

```
rclone copy <dir-do-backup> r2:backup/homelab/schema-registry/<nome-do-backup> --checksum
rclone check <dir-do-backup> r2:backup/homelab/schema-registry/<nome-do-backup> --one-way --checksum
```

Verificar uma cópia recuperada do R2 (em diretório novo, vazio):

```
rclone copy r2:backup/homelab/schema-registry/<nome-do-backup> <dir-novo> --checksum
cd <dir-novo> && shasum -a 256 -c MANIFEST.sha256
```

Restaurar a partir da cópia secundária (mesmo procedimento do restore local; o script confere o `MANIFEST.sha256` antes de escrever):

1. Baixar e verificar, como acima, para um diretório novo.
2. Garantir que o registry está vazio (cluster recriado). Se não estiver, o script recusa.
3. Seguir a ordem de bootstrap: `make redpanda-acl`, depois `make redpanda-schemas-restore DIR=<dir-novo>`, depois `make redpanda-topics`.

Validado: a cópia do R2 foi baixada em diretório novo, teve os 77 arquivos conferidos pelo SHA-256 e é idêntica, byte a byte, ao original. O restore sobre ela passou da verificação de integridade e foi recusado corretamente em um registry não vazio, sem alterar o modo.

Credenciais: o acesso ao R2 vem da configuração do rclone (`r2`), fora do repositório. Nenhum segredo é gravado nos backups nem nesta documentação.

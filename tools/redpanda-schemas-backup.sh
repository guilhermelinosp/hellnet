#!/usr/bin/env bash
# Exporta o Schema Registry do Redpanda (somente leitura). Nao altera nada no cluster.
# Conteudo: configuracao global, modo, subjects vivos e soft-deleted, todas as versoes (com ID, schema, tipo e
# referencias), configuracao explicita por subject, IDs globais e um MANIFEST com SHA-256 de cada arquivo.
#
# Falhas sao fatais: qualquer HTTP diferente de 200 (ou 404 esperado para config nao definida), qualquer JSON
# invalido ou qualquer contagem inconsistente aborta a exportacao. Diretorio existente e nao vazio e recusado:
# backups anteriores nunca sao sobrescritos.
#   tools/redpanda-schemas-backup.sh <diretorio-de-saida-novo>
set -euo pipefail
OUT="${1:?uso: $0 <diretorio-de-saida-novo>}"
CTX="${KUBE_CONTEXT:-admin@hellnet}"
NS="${NS:-tools}"
POD="${POD:-redpanda-0}"
K="kubectl --context $CTX -n $NS"
REG="http://localhost:8081"

die() { echo "ERRO: $*" >&2; exit 1; }

if [ -d "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
  die "diretorio $OUT ja existe e nao esta vazio; escolha outro (backups nao sao sobrescritos)"
fi
mkdir -p "$OUT/subjects" "$OUT/ids"
chmod 700 "$OUT"

# fetch <caminho> <arquivo-saida> [aceita-404: 0|1]
# Grava o corpo apenas se o HTTP for 200 (ou 404 quando permitido). Qualquer outra coisa aborta.
fetch() {
  local p=$1 out=$2 allow404=${3:-0} raw body code
  raw=$($K exec "$POD" -c redpanda -- curl -s -m 15 -w '\n%{http_code}' "$REG$p") \
    || die "falha ao executar curl no pod para $p"
  code=${raw##*$'\n'}
  body=${raw%$'\n'*}
  if [ "$code" = 200 ] || { [ "$allow404" = 1 ] && [ "$code" = 404 ]; }; then
    printf '%s' "$body" > "$out"
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out" 2>/dev/null \
      || die "resposta nao e JSON valido para $p"
    return 0
  fi
  die "HTTP $code em $p: $(printf '%s' "$body" | head -c 200)"
}

enc() { python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }

fetch /config "$OUT/config-global.json"
fetch /mode "$OUT/mode.json"
fetch /schemas/types "$OUT/types.json"
fetch "/subjects?deleted=true" "$OUT/subjects-all.json"
fetch /subjects "$OUT/subjects-live.json"

subjects=$(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))))' "$OUT/subjects-all.json")
for s in $subjects; do
  e=$(enc "$s")
  d="$OUT/subjects/$s"; mkdir -p "$d"
  fetch "/subjects/$e/versions?deleted=true" "$d/versions.json"
  fetch "/config/$e?defaultToGlobal=false" "$d/config.json" 1
  fetch "/mode/$e" "$d/mode.json" 1
  for v in $(python3 -c 'import json,sys; print(" ".join(str(x) for x in json.load(open(sys.argv[1]))))' "$d/versions.json"); do
    fetch "/subjects/$e/versions/$v?deleted=true&referencedBy=true" "$d/v$v.json"
    # 404 e resposta valida para subjects soft-deleted (40401); o corpo e gravado como esta
    fetch "/subjects/$e/versions/$v/referencedby" "$d/v$v.referencedby.json" 1
  done
done

# IDs globais referenciados pelas versoes exportadas
ids=$(python3 - "$OUT" <<'PY'
import glob, json, sys
ids = set()
for f in glob.glob(sys.argv[1] + "/subjects/*/v[0-9]*.json"):
    if "referencedby" in f: continue
    ids.add(json.load(open(f))["id"])
print(" ".join(str(i) for i in sorted(ids)))
PY
)
for i in $ids; do
  fetch "/schemas/ids/$i/subjects" "$OUT/ids/$i.subjects.json"
  fetch "/schemas/ids/$i" "$OUT/ids/$i.json"
done

# Consistencia: cada subject exportado tem as versoes listadas; cada versao exportada tem ID
python3 - "$OUT" <<'PY' || die "inconsistencia na exportacao (contagens ou IDs)"
import glob, json, os, sys
out = sys.argv[1]
all_subjects = json.load(open(os.path.join(out, "subjects-all.json")))
for s in all_subjects:
    d = os.path.join(out, "subjects", s)
    if not os.path.isdir(d):
        sys.exit(f"subject sem diretorio: {s}")
    versions = json.load(open(os.path.join(d, "versions.json")))
    files = sorted(f for f in glob.glob(os.path.join(d, "v[0-9]*.json")) if "referencedby" not in f)
    if len(files) != len(versions):
        sys.exit(f"{s}: {len(versions)} versoes listadas, {len(files)} exportadas")
live = set(json.load(open(os.path.join(out, "subjects-live.json"))))
if not live <= set(all_subjects):
    sys.exit("subjects vivos fora da lista completa")
PY

# MANIFEST: SHA-256 de cada arquivo exportado, para verificar integridade da copia
(cd "$OUT" && find . -type f ! -name MANIFEST.sha256 -print0 | sort -z | xargs -0 shasum -a 256 > MANIFEST.sha256)

echo "exportacao concluida e validada em $OUT"
echo "subjects vivos: $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))))' "$OUT/subjects-live.json")"
echo "subjects total (inclui soft-deleted): $(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$OUT/subjects-all.json")"
echo "IDs: $ids"
echo "arquivos: $(find "$OUT" -type f ! -name MANIFEST.sha256 | wc -l | tr -d ' ') (+ MANIFEST.sha256)"

#!/usr/bin/env bash
#
# Deploy do Busca Foto para o servidor (via SSH, sem senha).
#
# Como o servidor funciona (por isso o script faz o que faz):
#   - O site é um clone git deste repositório; o deploy é um `git pull --ff-only`.
#   - public/build é VERSIONADO: o build do front (npm run build) é feito aqui
#     no Mac e commitado. O servidor não roda npm.
#   - O servidor NÃO tem composer: se composer.json/lock mudar, o deploy aborta.
#   - NÃO rodar `config:cache`/`route:cache`: o código usa env() direto
#     (RekognitionController) e as rotas têm closures — cachear quebraria o site.
#
# Uso:
#   scripts/deploy.sh --dry-run        mostra o que seria feito, sem alterar nada
#   scripts/deploy.sh                  deploy do que já está commitado e pushado
#   scripts/deploy.sh --commit-build   roda o build, commita public/build ("build"),
#                                      dá push e faz o deploy
#
# Variáveis opcionais:
#   DEPLOY_HOST (padrão: profvitor, alias do ~/.ssh/config)
#   DEPLOY_SITE_URL (padrão: https://buscafoto.com.br)
#   DEPLOY_APP_DIR (padrão no servidor: ~/buscafoto.com.br/buscafoto)
#   DEPLOY_COMMIT_TRAILER (linha extra no fim da mensagem do commit de build)

set -euo pipefail

HOST="${DEPLOY_HOST:-profvitor}"
SITE_URL="${DEPLOY_SITE_URL:-https://buscafoto.com.br}"
DRY_RUN=0
COMMIT_BUILD=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --commit-build) COMMIT_BUILD=1 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "Argumento desconhecido: $arg (use --help)"; exit 2 ;;
  esac
done

cd "$(git rev-parse --show-toplevel)"

problems=0
problem() {
  echo "✗ $1"
  problems=1
  # Em dry-run seguimos adiante só para mostrar o estado do servidor.
  [ "$DRY_RUN" = 1 ] || exit 1
}

echo "== Checagens locais =="

branch=$(git branch --show-current)
[ "$branch" = "main" ] && echo "✓ branch main" || problem "você está na branch '$branch'; o deploy sai da main"

dirty=$(git status --porcelain --untracked-files=no -- . ':!*.DS_Store')
if [ -z "$dirty" ]; then
  echo "✓ nenhuma alteração pendente"
else
  problem "há alterações não commitadas (commite antes do deploy):"$'\n'"$dirty"
fi

# --- build do front (public/build é versionado) ---
if [ "$DRY_RUN" = 0 ]; then
  echo "== Build do front =="
  npm run build --silent
  if [ -n "$(git status --porcelain -- public/build)" ]; then
    if [ "$COMMIT_BUILD" = 1 ]; then
      git add -A public/build
      if [ -n "${DEPLOY_COMMIT_TRAILER:-}" ]; then
        git commit -q -m "build" -m "$DEPLOY_COMMIT_TRAILER"
      else
        git commit -q -m "build"
      fi
      echo "✓ build commitado"
    else
      problem "public/build mudou após o build. Rode com --commit-build (ou commite public/build) e tente de novo"
    fi
  else
    echo "✓ public/build já está atualizado"
  fi
fi

git fetch -q origin main
local_sha=$(git rev-parse HEAD)
remote_sha=$(git rev-parse origin/main)
if [ "$local_sha" = "$remote_sha" ]; then
  echo "✓ local e origin/main iguais (${local_sha:0:7})"
elif git merge-base --is-ancestor "$remote_sha" "$local_sha"; then
  if [ "$DRY_RUN" = 1 ]; then
    problem "há commits locais ainda não enviados ao GitHub (git push antes do deploy)"
  else
    git push -q origin main
    echo "✓ push feito (${local_sha:0:7})"
  fi
else
  problem "seu main local está atrás/divergente do origin/main (git pull antes)"
fi

# --- parte remota ---
echo "== Servidor ($HOST) =="

read -r -d '' REMOTE_SCRIPT <<'EOS' || true
set -euo pipefail
APP_DIR="${APP_DIR:-$HOME/buscafoto.com.br/buscafoto}"
cd "$APP_DIR"

branch=$(git branch --show-current)
[ "$branch" = "main" ] || { echo "ERRO: servidor está na branch '$branch', esperado main"; exit 1; }

dirty=$(git status --porcelain --untracked-files=no)
if [ -n "$dirty" ]; then
  echo "ERRO: há alterações não commitadas no servidor (edição direta?):"
  echo "$dirty"
  exit 1
fi

old=$(git rev-parse HEAD)
git fetch --quiet origin main
new=$(git rev-parse origin/main)

if [ "$old" = "$new" ]; then
  echo "Servidor já está na versão ${new:0:7}. Nada a fazer."
  echo "DEPLOY_OLD=$old"
  exit 0
fi

echo "Versão no servidor: ${old:0:7} -> ${new:0:7}"
git --no-pager diff --stat "$old" "$new" | tail -30

changed=$(git diff --name-only "$old" "$new")
if echo "$changed" | grep -qE '^composer\.(json|lock)$'; then
  echo "ERRO: composer.json/composer.lock mudou. O servidor não tem composer; atualize o vendor manualmente."
  exit 1
fi

migrate=0
echo "$changed" | grep -q '^database/migrations/' && migrate=1
echo "Migrations novas: $([ $migrate = 1 ] && echo sim || echo não)"

if [ "${DRY_RUN:-0}" = 1 ]; then
  echo "[dry-run] nada foi alterado no servidor."
  exit 0
fi

# Restos de builds antigos (não versionados) podem colidir com os arquivos novos.
git clean -fdq public/build
git merge --ff-only origin/main
if [ $migrate = 1 ]; then php artisan migrate --force; fi
php artisan view:clear
echo "DEPLOY_OLD=$old"
echo "DEPLOY_NEW=$new"
EOS

remote_out=$(printf '%s\n' "$REMOTE_SCRIPT" | ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" "DRY_RUN=$DRY_RUN APP_DIR=${DEPLOY_APP_DIR:-} bash -s" 2>&1) || {
  echo "$remote_out"
  echo "✗ falha no servidor"
  exit 1
}
echo "$remote_out" | grep -v '^DEPLOY_'

if [ "$DRY_RUN" = 1 ]; then
  [ "$problems" = 0 ] && echo "== Dry-run OK: pronto para deploy ==" || echo "== Dry-run terminou com pendências locais (veja ✗ acima) =="
  exit "$problems"
fi

old_sha=$(echo "$remote_out" | sed -n 's/^DEPLOY_OLD=//p')

# --- smoke test ---
echo "== Teste pós-deploy =="
smoke_fail=0
check_url() {
  local url="$1" expect_type="${2:-}" code type
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$url" || true)
  type=$(curl -sI --max-time 20 "$url" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-type"{print $2}' || true)
  if [ "$code" = 200 ] && { [ -z "$expect_type" ] || [[ "$type" == *"$expect_type"* ]]; }; then
    echo "✓ $url ($code)"
  else
    echo "✗ $url (status $code, content-type '$type')"
    smoke_fail=1
  fi
}

check_url "$SITE_URL/"
check_url "$SITE_URL/login"
html=$(curl -s --max-time 20 "$SITE_URL/" || true)
for css in $(grep -oE 'https?://[^"]+/build/assets/[^"]+\.css' <<<"$html" | sort -u); do
  check_url "$css" "text/css"
done

if [ "$smoke_fail" = 1 ]; then
  echo
  echo "✗ O deploy foi aplicado, mas o teste falhou. Para voltar à versão anterior:"
  echo "  ssh $HOST 'cd ~/buscafoto.com.br/buscafoto && git reset --hard $old_sha && php artisan view:clear'"
  exit 1
fi

echo "== Deploy concluído =="

#!/usr/bin/env bash
#
# Vision.AI — instalador.
#
#   Instalação completa (servidor principal):
#     curl -fsSL .../install.sh | bash
#     curl -fsSL .../install.sh | bash -s V1.0.0.0
#
#   O administrador é perguntado no terminal na primeira instalação. Para uma
#   instalação sem perguntas (automação):
#     curl -fsSL .../install.sh | bash -s -- --admin-user admin \
#         --admin-email ti@empresa.com --admin-password 'senha-forte'
#   Sem terminal e sem --admin-password, a senha é gerada e mostrada no fim.
#
#   Nó só de inferência (ex.: NVIDIA GB10 / DGX Spark), que se junta a um
#   servidor principal já instalado:
#     curl -fsSL .../install.sh | bash -s -- --role inference \
#         --manager <ip-do-servidor> --token <token> [V1.0.0.0]
#   Máquina sem placa NVIDIA: acrescente --cpu.
#
#   O token e o comando pronto saem do servidor principal:
#     ./deploy/scripts/add-inference-node.sh token
#
#   Atualizar: o mesmo comando da instalação. O .env.production existente (com
#   os segredos) é mantido; só a versão das imagens muda.
#
set -e

REPO="bortolottic/vision.ai.installer"
PACKAGE_NAME="vision-ai"
VERSION="latest"
ROLE="full"
MANAGER=""
TOKEN=""
SO_CPU=""

while [ $# -gt 0 ]; do
  case "$1" in
    --role)    ROLE="$2"; shift 2 ;;
    --manager) MANAGER="$2"; shift 2 ;;
    --token)   TOKEN="$2"; shift 2 ;;
    --cpu)     SO_CPU="--cpu"; shift ;;
    # Repassados ao deploy/scripts/bootstrap-admin.sh pelo ambiente. Só valem
    # numa instalação nova: com dados, o administrador já existe.
    --admin-user)     export VISION_ADMIN_NAME="$2"; shift 2 ;;
    --admin-email)    export VISION_ADMIN_EMAIL="$2"; shift 2 ;;
    --admin-password) export VISION_ADMIN_PASSWORD="$2"; shift 2 ;;
    -*)        echo "Opção desconhecida: $1"; exit 1 ;;
    *)         VERSION="$1"; shift ;;
  esac
done

case "$ROLE" in
  full|inference) ;;
  *) echo "Erro: --role deve ser 'full' ou 'inference'."; exit 1 ;;
esac
if [ "$ROLE" = "inference" ] && { [ -z "$MANAGER" ] || [ -z "$TOKEN" ]; }; then
  echo "Erro: o nó de inferência precisa de --manager e --token."
  echo "      No servidor principal: ./deploy/scripts/add-inference-node.sh token"
  exit 1
fi

TMP_DIR="/tmp/${PACKAGE_NAME}"
mkdir -p "$TMP_DIR"
cd "$TMP_DIR"

echo "======================================"
echo " Vision.AI Installer"
if [ "$ROLE" = "full" ]; then echo " Modo: completo"; else echo " Modo: só inferência"; fi
echo "======================================"

# Detecta a última versão
if [ "$VERSION" = "latest" ]; then
  echo "Detectando última versão..."
  VERSION=$(curl -s https://api.github.com/repos/$REPO/releases/latest \
    | grep tag_name \
    | cut -d '"' -f4 || true)
  if [ -z "$VERSION" ]; then
    echo "Erro: não foi possível descobrir a última versão (GitHub inacessível?)."
    echo "      Informe a versão: ... | bash -s -- v1.0.0"
    exit 1
  fi
fi

echo "Versão: $VERSION"

PACKAGE_FILE="${PACKAGE_NAME}-${VERSION}.tar.gz"
DOWNLOAD_URL="https://github.com/${REPO}/releases/download/${VERSION}/${PACKAGE_FILE}"

echo "Baixando pacote..."
if command -v curl >/dev/null 2>&1; then
  # -f: sem ele, uma versão inexistente baixa a página de erro e a falha só
  # aparece adiante, como "not in gzip format".
  curl -fL "$DOWNLOAD_URL" -o package.tar.gz || {
    echo "Erro: não foi possível baixar ${DOWNLOAD_URL}"
    echo "      Versões: https://github.com/${REPO}/releases"
    exit 1
  }
elif command -v wget >/dev/null 2>&1; then
  wget "$DOWNLOAD_URL" -O package.tar.gz
else
  echo "Erro: curl ou wget não encontrado."
  exit 1
fi

# O pacote traz um .env.production de fábrica. Descompactar por cima de uma
# instalação existente apagaria os segredos dela, que só existem nesse arquivo.
# Vale o da pasta; se o /tmp foi limpo (boot), a cópia que o deploy guarda.
ENV_ATUAL="${PACKAGE_NAME}/.env.production"
ENV_COPIA="${HOME:-/root}/.vision-ai/${PACKAGE_NAME}.env.production"
ENV_ANTERIOR=""
if [ "$ROLE" = "full" ]; then
  for CANDIDATO in "$ENV_ATUAL" "$ENV_COPIA"; do
    if [ -f "$CANDIDATO" ]; then
      ENV_ANTERIOR="${TMP_DIR}/env.production.anterior"
      (umask 077; cat "$CANDIDATO" > "$ENV_ANTERIOR")
      echo "Configuração existente encontrada: ${CANDIDATO}"
      break
    fi
  done
  # Dados sem a configuração deles: seguir geraria segredos novos, e a
  # plataforma não abriria mais o banco nem as senhas das câmeras.
  if [ -z "$ENV_ANTERIOR" ] && docker volume inspect "${PACKAGE_NAME}_db_data" >/dev/null 2>&1; then
    echo "Erro: já existe um banco do Vision.AI nesta máquina, mas o .env.production"
    echo "      dele não foi encontrado em:"
    echo "        ${TMP_DIR}/${ENV_ATUAL}"
    echo "        ${ENV_COPIA}"
    echo "      Restaure o seu backup num desses caminhos e rode de novo. Nada foi alterado."
    exit 1
  fi
fi

echo "Descompactando..."
tar -xzf package.tar.gz

if [ -n "$ENV_ANTERIOR" ]; then
  # O arquivo novo serve de molde (variáveis e comentários novos); os valores
  # são os da instalação. Só IMAGE_TAG vem do pacote: é a versão nova.
  awk '
    FNR == 1 { arquivo++ }
    { sub(/\r$/, "") }
    arquivo == 1 {
      if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        nome = substr($0, 1, index($0, "=") - 1)
        if (!(nome in valor)) ordem[++n] = nome
        v = substr($0, index($0, "=") + 1)
        # Valor com espaço e sem aspas abortava o deploy (o arquivo é lido
        # como shell). Versões antigas traziam um assim: ganha aspas aqui.
        if (v !~ /^["\047]/) {
          sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
          if (v ~ /[ \t]/ && v !~ /["$`\\]/) v = "\"" v "\""
        }
        # A v1.0.1 saiu com uma conta inexistente: vale a do pacote novo.
        if (nome == "DOCKERHUB_USERNAME" && v == "bortolottic") next
        valor[nome] = nome "=" v
      }
      next
    }
    {
      if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        nome = substr($0, 1, index($0, "=") - 1)
        visto[nome] = 1
        if (nome != "IMAGE_TAG" && nome in valor) { print valor[nome]; next }
      }
      print
    }
    END {
      for (i = 1; i <= n; i++) if (!(ordem[i] in visto)) print valor[ordem[i]]
    }
  ' "$ENV_ANTERIOR" "$ENV_ATUAL" > "${ENV_ATUAL}.novo"
  chmod 600 "${ENV_ATUAL}.novo"
  mv "${ENV_ATUAL}.novo" "$ENV_ATUAL"
  echo "Configuração mantida (cópia da anterior em ${ENV_ANTERIOR})."
fi

cd ${PACKAGE_NAME}

chmod +x deploy_production.sh deploy/deploy.sh deploy/scripts/*.sh 2>/dev/null || true

if [ "$ROLE" = "inference" ]; then
  # Nó de inferência não sobe stack: ele entra no Swarm do servidor principal,
  # e é o deploy de lá que coloca o infer-node aqui.
  echo "Preparando o nó de inferência..."
  if [ ! -f deploy/scripts/join-inference-node.sh ]; then
    echo "Erro: a versão ${VERSION} não tem o modo só inferência (a partir da v1.0.1)."
    exit 1
  fi
  # shellcheck disable=SC2086
  bash deploy/scripts/join-inference-node.sh "$MANAGER" "$TOKEN" $SO_CPU
  exit 0
fi

echo "Executando deploy..."
# Via bash: deploy_production.sh dá source no deploy/deploy.sh, que usa arrays e
# `set -o pipefail` — recursos de bash que o /bin/sh (dash) do Ubuntu não tem.
bash deploy_production.sh

echo "======================================"
echo " Deploy finalizado com sucesso"
echo "======================================"

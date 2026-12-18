#!/usr/bin/env bash
#
# Install-GlpiAgent (Linux) - Instala o GLPI Agent com TAG por empresa.
#
# Uso:
#   sudo ./install-glpi-agent.sh              (pergunta a TAG durante a execucao)
#   sudo ./install-glpi-agent.sh -t "EMPRESA_X"   (TAG direta, p/ automacao)
#
# Sempre instala a ultima versao do GLPI Agent (consulta a ultima release no
# GitHub); se a consulta falhar, usa a URL de fallback.
#
# Variaveis de ambiente opcionais:
#   GLPI_INSTALLER_URL  fixa um instalador/versao especifico
#   GLPI_SERVER         URL do servidor GLPI
#   GLPI_NO_SSL_CHECK   1 = desativa validacao do certificado SSL
#   GLPI_NONINTERACTIVE 1 = nunca faz perguntas (exige -t)
#   GLPI_AUTO_INSTALL_DEPS 0 = so verifica requisitos, sem instalar pacotes
#
# Observacao: com sudo, as variaveis precisam ser preservadas:
#   sudo GLPI_SERVER=https://... ./install-glpi-agent.sh -t TAG

set -Eeuo pipefail

# ---- Padroes embutidos (script autocontido) ----
RELEASE_PAGE_URL='https://github.com/glpi-project/glpi-agent/releases/latest'
RELEASE_DL_BASE='https://github.com/glpi-project/glpi-agent/releases/download'
RELEASE_API_URL='https://api.github.com/repos/glpi-project/glpi-agent/releases/latest'
DEFAULT_INSTALLER_URL='https://github.com/glpi-project/glpi-agent/releases/download/1.22/glpi-agent-1.22-linux-installer.pl'
DEFAULT_SERVER='https://help.spkr.com.br/front/inventory.php'
DEFAULT_NO_SSL_CHECK='0'
# ------------------------------------------------

CONF_DIR='/etc/glpi-agent'
TAG_OVERRIDE_FILE="${CONF_DIR}/conf.d/99-spkr-tag.cfg"
LOG_DIR='/var/log/spkr/glpi-agent-install'
SERVICE='glpi-agent'

log()  { printf '%s\n' "$*"; }
warn() { printf 'AVISO: %s\n' "$*" >&2; }
die()  { printf 'ERRO: %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

TAG=''
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--tag)  [ $# -ge 2 ] || die 'Informe o valor da TAG.'; TAG="$2"; shift 2 ;;
        --tag=*)   TAG="${1#--tag=}"; shift ;;
        -h|--help) usage 0 ;;
        *)         warn "Argumento desconhecido: $1"; usage 1 ;;
    esac
done

# Sessao interativa: precisa de terminal em stdin e stdout
# Usa /dev/tty para perguntas (funciona tambem com "curl ... | sudo bash").
# Sem terminal (cron, RMM, Ansible) ou com GLPI_NONINTERACTIVE=1: nao pergunta.
INTERACTIVE=0
if [ "${GLPI_NONINTERACTIVE:-0}" != '1' ] && (: </dev/tty) 2>/dev/null; then INTERACTIVE=1; fi

ask() { # ask "pergunta" -> resposta em REPLY (maiusculas, sem espacos)
    local answer
    read -r -p "$1 " answer </dev/tty || answer=''
    REPLY="$(printf '%s' "$answer" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]')"
}

# Requer root
[ "$(id -u)" -eq 0 ] || die 'Execute como root (sudo).'

# ---- Requisitos: verifica e instala o que estiver faltando ----
REQUIRED_CMDS=(curl perl)          # comandos necessarios
REQUIRED_PERL_MODULES=()           # modulos Perl necessarios (ex.: JSON::PP)
AUTO_INSTALL_DEPS="${GLPI_AUTO_INSTALL_DEPS:-1}"   # 0 = apenas verifica e falha

detect_pkg_manager() {
    local m
    for m in dnf yum apt-get zypper; do
        command -v "$m" >/dev/null 2>&1 && { printf '%s' "$m"; return 0; }
    done
    return 1
}

perl_module_pkg() { # nome do pacote que fornece o modulo Perl, por gerenciador
    local mod="$1" mgr="$2" base
    case "$mgr" in
        apt-get) base="$(printf '%s' "${mod//::/-}" | tr '[:upper:]' '[:lower:]')"; printf 'lib%s-perl' "$base" ;;
        *)       printf 'perl-%s' "${mod//::/-}" ;;
    esac
}

ensure_requirements() {
    local mgr='' missing_pkgs=() item
    mgr="$(detect_pkg_manager || true)"

    for item in "${REQUIRED_CMDS[@]}"; do
        command -v "$item" >/dev/null 2>&1 || missing_pkgs+=("$item")
    done
    if command -v perl >/dev/null 2>&1; then
        for item in "${REQUIRED_PERL_MODULES[@]}"; do
            perl -M"$item" -e1 >/dev/null 2>&1 || missing_pkgs+=("$(perl_module_pkg "$item" "${mgr:-dnf}")")
        done
    fi

    [ "${#missing_pkgs[@]}" -eq 0 ] && return 0
    log "Requisitos ausentes: ${missing_pkgs[*]}"

    [ "$AUTO_INSTALL_DEPS" = '1' ] || die "Instale manualmente: ${missing_pkgs[*]} (GLPI_AUTO_INSTALL_DEPS=0)."
    [ -n "$mgr" ] || die "Gerenciador de pacotes nao identificado. Instale manualmente: ${missing_pkgs[*]}"

    log "Instalando requisitos via ${mgr}..."
    case "$mgr" in
        dnf|yum)  "$mgr" -y install "${missing_pkgs[@]}" ;;
        apt-get)  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing_pkgs[@]}" ;;
        zypper)   zypper -n install "${missing_pkgs[@]}" ;;
    esac || die "Falha ao instalar requisitos: ${missing_pkgs[*]}"

    # Revalida apos a instalacao
    for item in "${REQUIRED_CMDS[@]}"; do
        command -v "$item" >/dev/null 2>&1 || die "Requisito ainda ausente apos instalacao: $item"
    done
    for item in "${REQUIRED_PERL_MODULES[@]}"; do
        perl -M"$item" -e1 >/dev/null 2>&1 || die "Modulo Perl ainda ausente apos instalacao: $item"
    done
}

ensure_requirements

# TAG obrigatoria
TAG_RE='^[A-Za-z0-9_. -]+$'
if [ -z "$TAG" ]; then
    [ "$INTERACTIVE" -eq 1 ] || die 'TAG obrigatoria e sem terminal para perguntar (use -t).'
    while :; do
        read -r -p 'Informe a TAG da empresa: ' TAG </dev/tty || die 'Entrada cancelada.'
        TAG="$(printf '%s' "$TAG" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        if [ -z "$TAG" ]; then warn 'A TAG nao pode ser vazia.'
        elif [[ ! "$TAG" =~ $TAG_RE ]]; then warn 'TAG contem caracteres invalidos (permitido: letras, numeros, _ - . e espaco).'
        else break; fi
    done
fi
[[ "$TAG" =~ $TAG_RE ]] || die 'TAG contem caracteres invalidos.'

SERVER="${GLPI_SERVER:-$DEFAULT_SERVER}"
NO_SSL_CHECK=0
[ "${GLPI_NO_SSL_CHECK:-$DEFAULT_NO_SSL_CHECK}" = '1' ] && NO_SSL_CHECK=1
[ -n "$SERVER" ] || die 'Parametro obrigatorio ausente: GLPI_SERVER'

# ---- Descoberta da ultima versao ----
INSTALLER_URL="${GLPI_INSTALLER_URL:-}"
USED_FALLBACK=0
if [ -z "$INSTALLER_URL" ]; then
    # 1) Redirect de /releases/latest (sem JSON, sem limite de API); 2) API via grep
    latest_url=''
    if final="$(curl -fsSL --max-time 30 -A 'SPKR-GlpiAgentInstaller' -o /dev/null -w '%{url_effective}' "$RELEASE_PAGE_URL" 2>/dev/null)" &&
       [[ "$final" =~ /releases/tag/([0-9][0-9.]*)$ ]]; then
        latest_url="${RELEASE_DL_BASE}/${BASH_REMATCH[1]}/glpi-agent-${BASH_REMATCH[1]}-linux-installer.pl"
    elif api="$(curl -fsSL --max-time 30 -A 'SPKR-GlpiAgentInstaller' "$RELEASE_API_URL" 2>/dev/null)"; then
        latest_url="$(printf '%s' "$api" | grep -oE '"browser_download_url": *"[^"]*/glpi-agent-[0-9.]+-linux-installer\.pl"' |
            head -n1 | sed -E 's/.*"(https:[^"]*)"$/\1/')"
    fi
    if [ -n "$latest_url" ] && curl -fsSLI --max-time 30 -o /dev/null "$latest_url" 2>/dev/null; then
        INSTALLER_URL="$latest_url"
        log "Ultima versao encontrada: ${INSTALLER_URL##*/}"
    else
        warn 'Nao foi possivel consultar a ultima versao. Usando fallback.'
        INSTALLER_URL="$DEFAULT_INSTALLER_URL"
        USED_FALLBACK=1
    fi
fi
[[ "$INSTALLER_URL" =~ ^https:// ]] || die 'URL do instalador deve usar HTTPS.'

LATEST_VERSION=''
if [[ "$INSTALLER_URL" =~ glpi-agent-([0-9][0-9.]*)-linux-installer\.pl ]]; then
    LATEST_VERSION="${BASH_REMATCH[1]}"
fi

# Compara versoes: retorna 0 se $1 >= $2
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]; }

# ---- Deteccao de instalacao existente ----
get_installed_version() {
    command -v glpi-agent >/dev/null 2>&1 || return 0
    glpi-agent --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true
}

get_current_tag() { # ultima ocorrencia de "tag" na configuracao (conf.d sobrescreve)
    local files=()
    [ -f "${CONF_DIR}/agent.cfg" ] && files+=("${CONF_DIR}/agent.cfg")
    if [ -d "${CONF_DIR}/conf.d" ]; then
        while IFS= read -r f; do files+=("$f"); done < <(find "${CONF_DIR}/conf.d" -maxdepth 1 -name '*.cfg' | sort)
    fi
    [ "${#files[@]}" -gt 0 ] || return 0
    grep -hE '^[[:space:]]*tag[[:space:]]*=' "${files[@]}" 2>/dev/null |
        tail -n1 | sed -E 's/^[[:space:]]*tag[[:space:]]*=[[:space:]]*//; s/[[:space:]]+$//; s/^"(.*)"$/\1/' || true
}

INSTALLED_VERSION="$(get_installed_version)"
DO_INSTALL=1
TAG_CHANGE_ONLY=0
CURRENT_TAG=''

if [ -n "$INSTALLED_VERSION" ]; then
    CURRENT_TAG="$(get_current_tag)"
    log "Agente ja instalado: versao ${INSTALLED_VERSION}, TAG atual: '${CURRENT_TAG}'."

    if [ -n "$CURRENT_TAG" ] && [ "$CURRENT_TAG" != "$TAG" ]; then
        warn "A TAG atual ('${CURRENT_TAG}') e diferente da informada ('${TAG}')."
        answer='M'
        if [ "$INTERACTIVE" -eq 1 ]; then
            while :; do
                ask "Deseja [A]lterar para '${TAG}' ou [M]anter '${CURRENT_TAG}'? (A/M)"
                [ "$REPLY" = 'A' ] || [ "$REPLY" = 'M' ] && { answer="$REPLY"; break; }
            done
        else
            warn 'Sessao nao interativa: mantendo a TAG atual.'
        fi
        if [ "$answer" = 'M' ]; then TAG="$CURRENT_TAG"; log "TAG mantida: '${TAG}'."
        else log "TAG sera alterada para '${TAG}'."; fi
    fi

    if [ -n "$LATEST_VERSION" ] && version_ge "$INSTALLED_VERSION" "$LATEST_VERSION"; then
        DO_INSTALL=0
        if [ "$USED_FALLBACK" -eq 1 ]; then
            warn "Nao foi possivel confirmar a ultima versao; a instalada (${INSTALLED_VERSION}) e igual/superior ao fallback (${LATEST_VERSION}). Instalacao ignorada, mas pode haver versao mais nova."
        else
            log "Versao instalada ja e a mais recente (${INSTALLED_VERSION}). Instalacao ignorada."
        fi
        [ "$CURRENT_TAG" != "$TAG" ] && TAG_CHANGE_ONLY=1
    else
        log 'Versao desatualizada: o agente sera atualizado.'
    fi
fi

# ---- Pre-cadastro no GLPI (interativo) ----
if [ "$DO_INSTALL" -eq 1 ] && [ "$INTERACTIVE" -eq 1 ]; then
    while :; do
        ask 'Esta maquina ja existe no GLPI? (S/N)'
        [ "$REPLY" = 'S' ] || [ "$REPLY" = 'N' ] && break
    done

    if [ "$REPLY" = 'S' ]; then
        hw_serial="$(cat /sys/class/dmi/id/product_serial 2>/dev/null | tr -d '\n' || true)"
        hw_uuid="$(cat /sys/class/dmi/id/product_uuid 2>/dev/null | tr -d '\n' || true)"
        generic_re='^(To Be Filled By O\.E\.M\.|System Serial Number|Default string|None|Not Specified|Not Applicable|0|123456789|SerialNumber|Chassis Serial Number)$'

        log ''
        log 'Cadastre/confira no GLPI estes valores para que a regra de vinculo funcione:'
        log "  Nome:   $(hostname)"
        log "  Serial: ${hw_serial}"
        log "  UUID:   ${hw_uuid}"
        log ''
        if [ -z "$hw_serial" ] || [[ "$hw_serial" =~ $generic_re ]]; then
            warn 'Serial ausente ou generico: nao use como criterio de vinculo.'
        fi
        if [ -z "$hw_uuid" ] || [[ "${hw_uuid^^}" =~ ^(0{8}-0{4}-0{4}-0{4}-0{12}|F{8}-F{4}-F{4}-F{4}-F{12})$ ]]; then
            warn 'UUID ausente ou invalido: nao use como criterio de vinculo.'
        fi

        while :; do
            ask 'Cadastro concluido no GLPI. Continuar com a instalacao? (S/N)'
            [ "$REPLY" = 'S' ] || [ "$REPLY" = 'N' ] && break
        done
        if [ "$REPLY" = 'N' ]; then log 'Instalacao cancelada pelo tecnico.'; exit 0; fi
    fi
fi

# ---- Execucao ----
mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"
STAMP="$(date +%Y%m%d%H%M%S)"
LOG_PATH="${LOG_DIR}/install-${STAMP}.log"
CFG_DUMP="${LOG_DIR}/glpi-agent-config-${STAMP}.txt"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
INSTALLER_PATH="${WORK_DIR}/glpi-agent-installer.pl"

restart_service() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable "$SERVICE" >/dev/null 2>&1 || true
        systemctl restart "$SERVICE" 2>/dev/null || systemctl start "$SERVICE" 2>/dev/null || true
    fi
}

if [ "$DO_INSTALL" -eq 1 ]; then
    log 'Baixando instalador...'
    curl -fsSL --max-time 300 -A 'SPKR-GlpiAgentInstaller' -o "$INSTALLER_PATH" "$INSTALLER_URL" ||
        die "Falha ao baixar o instalador: ${INSTALLER_URL}"

    args=(--install --silent --type=all --runnow
          "--server=${SERVER}" "--tag=${TAG}" "--logfile=${LOG_PATH}")
    [ "$NO_SSL_CHECK" -eq 1 ] && args+=(--no-ssl-check)

    log "Instalando GLPI Agent (TAG: ${TAG})..."
    if ! perl "$INSTALLER_PATH" "${args[@]}"; then
        die "Instalador retornou erro. Log: ${LOG_PATH}"
    fi
    # Garante que um override antigo de TAG nao sobreponha a TAG informada
    [ -f "$TAG_OVERRIDE_FILE" ] && rm -f "$TAG_OVERRIDE_FILE"
elif [ "$TAG_CHANGE_ONLY" -eq 1 ]; then
    log "Aplicando nova TAG na configuracao: '${TAG}'..."
    mkdir -p "${CONF_DIR}/conf.d"
    printf 'tag = %s\n' "$TAG" > "$TAG_OVERRIDE_FILE"
    chmod 644 "$TAG_OVERRIDE_FILE"
    restart_service
fi

# Garante servico ativo
SVC_STATUS='desconhecido'
if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        systemctl start "$SERVICE" 2>/dev/null || true
    fi
    SVC_STATUS="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
fi

# Verificacao pos-instalacao: exporta e confere a configuracao
if [ -d "$CONF_DIR" ]; then
    umask 077
    {
        for f in "${CONF_DIR}/agent.cfg" "${CONF_DIR}"/conf.d/*.cfg; do
            [ -f "$f" ] || continue
            printf '### %s\n' "$f"
            grep -vE '^[[:space:]]*(#|$)' "$f" || true
            printf '\n'
        done
    } > "$CFG_DUMP"
    chmod 600 "$CFG_DUMP"

    log '--- Configuracao efetiva (resumo) ---'
    log "  server: $(grep -hE '^[[:space:]]*server[[:space:]]*=' "${CONF_DIR}/agent.cfg" "${CONF_DIR}"/conf.d/*.cfg 2>/dev/null | tail -n1 | sed -E 's/^[^=]*=[[:space:]]*//')"
    FINAL_TAG="$(get_current_tag)"
    log "  tag:    ${FINAL_TAG}"
    if [ "$FINAL_TAG" != "$TAG" ]; then
        warn "TAG na configuracao ('${FINAL_TAG}') difere da esperada ('${TAG}')."
    fi
else
    warn "Diretorio ${CONF_DIR} nao encontrado apos a instalacao."
fi

log "Concluido. Servico: ${SVC_STATUS}. Log: ${LOG_PATH}. Config: ${CFG_DUMP}"

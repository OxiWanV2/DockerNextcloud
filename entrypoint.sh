#!/bin/bash
# Démarrage de Nextcloud sous Pterodactyl / Wings - AzurHOSTS
set -Eeuo pipefail
umask 027

export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

readonly BASE_DIR="/home/container"
readonly NC_DIR="$BASE_DIR/nextcloud"
readonly CONFIG_FILE="$NC_DIR/config/config.php"
readonly DATA_DIR="$BASE_DIR/nextcloud-data"        # nouvelles installations uniquement
readonly BACKUP_DIR="$BASE_DIR/sauvegardes-maj"
readonly CREDENTIALS="$BASE_DIR/identifiants-admin.txt"
readonly INSTALL_MARKER="$BASE_DIR/.installation-en-cours"
readonly LOG_NGINX="$BASE_DIR/nginx.log"
readonly LOG_FPM="$BASE_DIR/php-fpm.log"
readonly MIN_PASSWORD=10    # minimum imposé par défaut par Nextcloud
readonly LOG_MAX_BYTES=$((10 * 1024 * 1024))
readonly TEMPLATES="/opt/nextcloud"
export NC_TMP_DIR="$BASE_DIR/.tmp"

PHP="php84" PHP_FPM="php-fpm84"
NGINX_PID="" FPM_PID="" CRON_PID=""

info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[✓] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

valid_user() { [[ "$1" =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]; }

trap 'warn "Erreur inattendue (entrypoint.sh, ligne $LINENO)."' ERR

# --- Arrêt -------------------------------------------------------------------

wait_exit() { # pid, secondes
    local i
    for ((i = 0; i < $2 * 5; i++)); do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.2
    done
    return 1
}

stop_process() { # pid, signal, délai en secondes
    [[ -n "$1" ]] || return 0
    kill -s "$2" "$1" 2>/dev/null || return 0
    wait_exit "$1" "$3" || kill -KILL "$1" 2>/dev/null || true
}

shutdown() { # code de sortie
    trap '' INT TERM QUIT
    trap - ERR
    info "Arrêt de Nextcloud..."
    stop_process "$CRON_PID" TERM 5
    stop_process "$NGINX_PID" QUIT 10
    stop_process "$FPM_PID" QUIT 10
    ok "Nextcloud arrêté."
    exit "$1"
}

# Bash attend la fin de la commande en cours : un arrêt demandé pendant une
# mise à jour ne l'interrompt pas.
trap 'shutdown 0' INT TERM QUIT
trap '' HUP    # fermer la console ne doit pas arrêter le serveur

# --- Variables du panel ------------------------------------------------------

# Écrites dans la configuration de nginx et PHP-FPM : le format est vérifié.
export SERVER_PORT="${SERVER_PORT:-}"
export SERVER_IP="${SERVER_IP:-localhost}"
DEFAULT_ADMIN_USER="${ADMIN_USER:-admin}"    # sans console uniquement
UPLOAD_LIMIT="${UPLOAD_LIMIT:-10G}"
SERVER_MEMORY="${SERVER_MEMORY:-0}"

[[ "$SERVER_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && ((SERVER_PORT <= 65535)) \
    || die "SERVER_PORT invalide : '$SERVER_PORT'."
[[ "$UPLOAD_LIMIT" =~ ^[1-9][0-9]{0,5}[MG]$ ]] \
    || die "UPLOAD_LIMIT invalide : '$UPLOAD_LIMIT' (exemples : 512M, 10G)."
valid_user "$DEFAULT_ADMIN_USER" \
    || die "ADMIN_USER invalide : lettres, chiffres et _ . @ - uniquement."
[[ "$SERVER_MEMORY" =~ ^[0-9]{1,9}$ ]] || SERVER_MEMORY=0

DEBUG_MODE=false
if [[ "${DEBUG:-0}" =~ ^(1|true)$ ]] || grep -qs '^DEBUG=true' "$BASE_DIR/.data"; then
    DEBUG_MODE=true
fi

# --- Outils ------------------------------------------------------------------

occ() { "$PHP" "$NC_DIR/occ" --no-warnings --no-ansi "$@"; }

# Masque la sortie, sauf en cas d'échec ou en mode DEBUG.
quiet() {
    local output
    if $DEBUG_MODE; then
        "$@"
    elif ! output=$("$@" 2>&1); then
        printf '%s\n' "$output" >&2
        return 1
    fi
}

# Signale toutes les 15 s qu'une étape longue avance encore.
with_progress() { # libellé, commande...
    local label="$1" start=$SECONDS ticker code=0
    shift
    (
        trap - ERR
        warned=false
        while sleep 15; do
            info "$label en cours depuis $((SECONDS - start)) s, ne redémarrez pas le serveur."
            if ! $warned && ((SECONDS - start >= 300)); then
                warn "C'est anormalement long : le stockage du serveur est peut-être bloqué. Contactez le support."
                warned=true
            fi
        done
    ) &
    ticker=$!
    "$@" || code=$?
    kill "$ticker" 2>/dev/null || true
    wait "$ticker" 2>/dev/null || true
    return "$code"
}

# Nextcloud 28 à 30 ne fonctionne pas avec PHP 8.4.
select_php() {
    local major
    major=$(sed -nE 's/^\$OC_Version = (\[|array\()([0-9]+),.*/\2/p' "$NC_DIR/version.php")
    [[ "$major" =~ ^[0-9]+$ ]] || die "Version de Nextcloud illisible dans nextcloud/version.php."
    if ((major <= 30)); then
        PHP="php83" PHP_FPM="php-fpm83"
        warn "Nextcloud $major ne reçoit plus de correctifs de sécurité. Mettez-le à jour : NEXTCLOUD_VERSION=$((major + 1)), puis réinstallez."
    fi
}

config_value() { # clé de config.php
    "$PHP" -r '$CONFIG = []; include $argv[1]; echo $CONFIG[$argv[2]] ?? "";' "$CONFIG_FILE" "$1"
}

status_value() { # clé de "occ status"
    "$PHP" -r '$v = json_decode($argv[1], true)[$argv[2]] ?? ""; echo is_bool($v) ? var_export($v, true) : $v;' \
        "$NC_STATUS" "$1"
}

read_status() {
    local output
    output=$(occ status --output=json 2>&1) || true
    NC_STATUS=$(grep -m1 '^{' <<<"$output") || {
        printf '%s\n' "$output" >&2
        die "Nextcloud ne répond pas. Vérifiez le message ci-dessus."
    }
}

rotate_logs() {
    local file rotated=false
    for file in "$LOG_NGINX" "$LOG_FPM"; do
        if [[ -f "$file" ]] && (($(stat -c %s "$file") > LOG_MAX_BYTES)); then
            mv -f "$file" "$file.1"
            rotated=true
        fi
    done
    if $rotated && [[ -n "$NGINX_PID" ]]; then
        kill -USR1 "$NGINX_PID" "$FPM_PID" 2>/dev/null || true
    fi
}

# --- Première installation ---------------------------------------------------

# DATA_DIR était vide avant l'installation (vérifié dans first_install) : tout ce
# qu'il contient vient de la tentative ratée.
clean_failed_install() {
    rm -rf -- "$DATA_DIR"
    rm -f "$CONFIG_FILE" "$CREDENTIALS" "$INSTALL_MARKER"
}

# Demande le compte admin dans la console. Échoue si elle est fermée.
ask_admin() {
    echo ""
    echo "╔══════════════════════════════════════╗"
    echo "║     Configuration de Nextcloud       ║"
    echo "╚══════════════════════════════════════╝"
    echo ""
    while true; do
        echo "  Nom d'utilisateur admin :"
        IFS= read -r ADMIN_USER || return 1
        ADMIN_USER="${ADMIN_USER%$'\r'}"
        valid_user "$ADMIN_USER" && break
        warn "Nom invalide : lettres, chiffres et _ . @ - uniquement."
    done
    while true; do
        echo "  Mot de passe admin ($MIN_PASSWORD caractères minimum) :"
        IFS= read -rs ADMIN_PASS || return 1
        ADMIN_PASS="${ADMIN_PASS%$'\r'}"
        ((${#ADMIN_PASS} >= MIN_PASSWORD)) && break
        warn "Mot de passe trop court."
    done
    echo ""
}

generate_admin() {
    ADMIN_USER="${DEFAULT_ADMIN_USER}"
    ADMIN_PASS=$("$PHP" -r 'echo bin2hex(random_bytes(16));')
    (umask 077 && cat >"$CREDENTIALS" <<TXT
Compte administrateur Nextcloud
Utilisateur  : $ADMIN_USER
Mot de passe : $ADMIN_PASS

Changez ce mot de passe dès la première connexion, puis supprimez ce fichier.
TXT
    )
}

# SQLite force environ 1200 écritures immédiates pendant l'installation, ce qui
# prend des minutes sur un HDD. Elles sont regroupées ici, sans risque : tant que
# INSTALL_MARKER existe, une installation coupée est reprise à zéro.
occ_fast() { LD_PRELOAD="/usr/lib/libeatmydata.so ${LD_PRELOAD:-}" occ "$@"; }

run_install() {
    # Le mot de passe passe par stdin pour ne pas apparaître dans la liste des processus.
    quiet occ_fast maintenance:install --database sqlite --database-name nextcloud \
        --admin-user "$ADMIN_USER" --data-dir "$DATA_DIR" <<<"$ADMIN_PASS" || return 1
    quiet occ_fast maintenance:repair --include-expensive \
        || warn "Migration des types de fichiers incomplète."
    quiet occ_fast db:add-missing-indices --no-interaction \
        || warn "Certains index de la base n'ont pas pu être ajoutés."
    sync "$CONFIG_FILE" "$DATA_DIR"/nextcloud.db*
}

# nextcloud/data (ancien emplacement) peut contenir un journal créé par occ : seuls
# une base ou un dossier utilisateur comptent comme des données.
has_data() {
    [[ -n "$(find "$DATA_DIR" -mindepth 1 2>/dev/null | head -n 1)" ]] \
        || [[ -n "$(find "$NC_DIR/data" -mindepth 1 \( -type d -o -name '*.db' \) 2>/dev/null | head -n 1)" ]]
}

first_install() {
    local start

    if [[ -f "$INSTALL_MARKER" ]]; then
        info "Une installation précédente a été interrompue, reprise à zéro."
        clean_failed_install
    elif has_data; then
        die "Des données existent déjà, mais config/config.php est absent ou incomplet : rien n'a été modifié. Restaurez config.php ou, si ce serveur n'a jamais fonctionné, supprimez les dossiers nextcloud et nextcloud-data puis relancez l'installation."
    fi

    # Sans console (docker run -d), le mot de passe est généré.
    if [[ ! -t 0 ]] || ! ask_admin; then
        generate_admin
    fi

    mkdir -p "$DATA_DIR"
    chmod 0750 "$DATA_DIR"
    : >"$INSTALL_MARKER"
    sync "$INSTALL_MARKER"

    start=$SECONDS
    info "Installation de Nextcloud..."
    # En arrière-plan pour que le bouton Stop agisse tout de suite : le prochain
    # démarrage reprendra l'installation à zéro.
    with_progress "Installation" run_install &
    if ! wait $!; then
        clean_failed_install
        die "Échec de l'installation."
    fi
    unset ADMIN_PASS
    rm -f "$INSTALL_MARKER"
    ok "Nextcloud installé en $((SECONDS - start)) s."
}

# --- Mise à jour de la base --------------------------------------------------

backup_before_upgrade() {
    local target data_dir
    target="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$target"
    chmod 0700 "$BACKUP_DIR" "$target"
    cp -p "$CONFIG_FILE" "$target/" || return 1

    if [[ "$(config_value dbtype)" == sqlite* ]]; then
        data_dir=$(config_value datadirectory)
        cp -p "$data_dir/$(config_value dbname)".db* "$target/" || return 1
    else
        warn "Base externe : pensez à la sauvegarder vous-même, seul config.php est copié."
    fi
    ok "Sauvegarde créée : ${target#"$BASE_DIR"/}"

    # Seules les deux dernières sauvegardes sont conservées.
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*-[0-9]*' | sort -r | tail -n +3 \
        | while IFS= read -r old; do rm -rf -- "$old"; done
}

upgrade() {
    info "Mise à jour de la base vers Nextcloud $(status_value versionstring)..."
    backup_before_upgrade \
        || die "Sauvegarde impossible (espace disque ?), mise à jour annulée. Libérez de l'espace puis redémarrez."
    with_progress "Mise à jour" quiet occ upgrade --no-interaction \
        || die "Échec de la mise à jour. La sauvegarde se trouve dans ${BACKUP_DIR#"$BASE_DIR"/}/."
    with_progress "Ajout des index" quiet occ db:add-missing-indices --no-interaction \
        || warn "Certains index de la base n'ont pas pu être ajoutés."
    ok "Mise à jour terminée."
}

# --- Configuration -----------------------------------------------------------

apply_nextcloud_config() {
    local json="/tmp/nextcloud-config.json"
    "$PHP" "$TEMPLATES/system-config.php" "$CONFIG_FILE" >"$json" \
        || die "Impossible de générer la configuration de Nextcloud."
    quiet occ config:import "$json" \
        || die "Impossible d'appliquer la configuration de Nextcloud."
    rm -f "$json"
}

render_templates() {
    local children=10 name

    # Environ 100 Mo par processus PHP, après 256 Mo réservés au reste.
    if ((SERVER_MEMORY > 0)); then
        children=$(((SERVER_MEMORY - 256) / 100))
        ((children >= 2)) || children=2
        ((children <= 20)) || children=20
    fi

    for name in nginx.conf php-fpm.conf; do
        sed -e "s|@PORT@|$SERVER_PORT|g" \
            -e "s|@UPLOAD_LIMIT@|$UPLOAD_LIMIT|g" \
            -e "s|@TMP_DIR@|$NC_TMP_DIR|g" \
            -e "s|@LOG_NGINX@|$LOG_NGINX|g" \
            -e "s|@LOG_FPM@|$LOG_FPM|g" \
            -e "s|@MAX_CHILDREN@|$children|g" \
            -e "s|@START_SERVERS@|$((children < 2 ? children : 2))|g" \
            -e "s|@MAX_SPARE@|$((children < 3 ? children : 3))|g" \
            "$TEMPLATES/$name" >"/tmp/$name"
    done
}

# --- Services ----------------------------------------------------------------

# Tâches de fond de Nextcloud toutes les 5 minutes, comme recommandé.
cron_loop() {
    local child="" delay=60
    trap '[[ -z "$child" ]] || kill "$child" 2>/dev/null; exit 0' TERM
    trap - ERR
    while true; do
        sleep "$delay" & child=$!
        wait "$child" || true
        "$PHP" -f "$NC_DIR/cron.php" >/dev/null 2>>"$LOG_FPM" & child=$!
        wait "$child" || true
        rotate_logs || true
        delay=300
    done
}

wait_fpm() {
    local i
    for ((i = 0; i < 50; i++)); do
        [[ ! -S /tmp/php-fpm.sock ]] || return 0
        kill -0 "$FPM_PID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

wait_ready() {
    local i
    for ((i = 0; i < 60; i++)); do
        kill -0 "$FPM_PID" 2>/dev/null && kill -0 "$NGINX_PID" 2>/dev/null || return 1
        curl -fsS -m 10 -o /dev/null "http://127.0.0.1:$SERVER_PORT/status.php" 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

start_services() {
    quiet "$PHP_FPM" -t -y /tmp/php-fpm.conf || die "Configuration PHP-FPM invalide."
    quiet nginx -t -e stderr -c /tmp/nginx.conf || die "Configuration nginx invalide."

    rm -f /tmp/php-fpm.sock
    "$PHP_FPM" -F -y /tmp/php-fpm.conf </dev/null >>"$LOG_FPM" 2>&1 & FPM_PID=$!
    if wait_fpm; then
        nginx -e "$LOG_NGINX" -c /tmp/nginx.conf -g 'daemon off;' </dev/null & NGINX_PID=$!
    fi

    if [[ -z "$NGINX_PID" ]] || ! wait_ready; then
        warn "Nextcloud ne répond pas. Dernières lignes des journaux :"
        tail -qn 15 "$LOG_FPM" "$LOG_NGINX" >&2 || true
        shutdown 1
    fi

    cron_loop & CRON_PID=$!
}

# --- Démarrage ---------------------------------------------------------------

[[ ! -e "$BASE_DIR/nextcloud.ancien" ]] \
    || die "La dernière mise à jour des fichiers a été interrompue. Relancez l'installation depuis le panel pour la terminer."
[[ -f "$NC_DIR/occ" ]] \
    || die "Fichiers de Nextcloud introuvables. Relancez l'installation depuis le panel."

rm -rf -- "$NC_TMP_DIR"
mkdir -p "$NC_TMP_DIR"
rotate_logs

select_php
read_status
NEW_INSTALL=false
if [[ "$(status_value installed)" != true || -f "$INSTALL_MARKER" ]]; then
    NEW_INSTALL=true
    first_install
    read_status
elif [[ "$(status_value needsDbUpgrade)" == true ]]; then
    upgrade
    read_status
fi

info "Application de la configuration..."
apply_nextcloud_config
render_templates
start_services

echo ""
echo "  Nextcloud $(status_value versionstring) - AzurHOSTS"
echo ""
echo "  Nextcloud démarré sur le port : ${SERVER_PORT}"
echo ""
[[ "$(status_value maintenance)" != true ]] \
    || warn "Le mode maintenance est actif : le site reste inaccessible aux utilisateurs."
[[ ! -f "$CREDENTIALS" ]] \
    || warn "Identifiants admin dans le fichier ${CREDENTIALS##*/} : changez le mot de passe, puis supprimez ce fichier."
if $NEW_INSTALL && [[ ! -f "$CREDENTIALS" ]]; then
    warn "Changez le mot de passe admin dans Nextcloud : le panel garde les saisies de la console dans son journal d'activité."
fi

# Si nginx ou PHP-FPM s'arrête, le conteneur s'arrête aussi et Wings détecte le crash.
wait -n "$NGINX_PID" "$FPM_PID" || true
warn "nginx ou PHP-FPM s'est arrêté de manière inattendue."
shutdown 1

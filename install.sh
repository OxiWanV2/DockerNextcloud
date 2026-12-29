#!/bin/bash
# Installation et mise à jour des fichiers de Nextcloud (Pterodactyl) - AzurHOSTS
#
# - Premier lancement : télécharge, vérifie la signature et extrait Nextcloud.
# - Réinstallation : remplace le code et conserve config, données et applications.
#   La base est mise à jour au démarrage suivant.
set -Eeuo pipefail

readonly SERVER_DIR="/mnt/server"
readonly CURRENT="$SERVER_DIR/nextcloud"
readonly OLD="$SERVER_DIR/nextcloud.ancien"
readonly RELEASES="https://download.nextcloud.com/server/releases"
# Clé officielle : https://nextcloud.com/nextcloud.asc
readonly KEY_FPR="28806A878AE423A28372792ED75899B9A724937A"
readonly MIN_MAJOR=28    # première version compatible avec PHP 8.3

info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[✓] %s\n' "$*"; }
die()  { printf '[!] %s\n' "$*" >&2; exit 1; }

STAGE=""
cleanup() {
    # Ne contient que des fichiers téléchargés, jamais de données du serveur.
    [[ -z "$STAGE" ]] || rm -rf -- "$STAGE"
}
trap cleanup EXIT
trap 'printf "[!] Erreur inattendue (install.sh, ligne %s).\n" "$LINENO" >&2' ERR

# N'installe que ce qui manque : sur une Debian en fin de vie, comme
# ghcr.io/pterodactyl/installers:debian, une partie des paquets a disparu.
install_tools() {
    local tool packages=() log="/tmp/apt.log"
    for tool in bzip2 curl gpgv; do
        command -v "$tool" >/dev/null || packages+=("$tool")
    done
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
    ((${#packages[@]} > 0)) || return 0

    export DEBIAN_FRONTEND=noninteractive
    if ! { apt-get update -qq && apt-get install -y -qq --no-install-recommends "${packages[@]}"; } >"$log" 2>&1; then
        tail -n 5 "$log" >&2
        die "Impossible d'installer : ${packages[*]}. Utilisez debian:trixie-slim comme conteneur d'installation de l'egg."
    fi
}

fetch() { # url, destination
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --retry 3 --retry-delay 3 --connect-timeout 20 -o "$2" "$1"
}

# --reflink=never : la copie côté serveur peut se bloquer sur un volume NFS 4.2.
copy() { cp -a --reflink=never -- "$1" "$2"; }

is_configured() { grep -Eqs "'installed'[[:space:]]*=>[[:space:]]*true" "$1/config/config.php"; }

# Déplace vers le nouveau code ce que l'archive ne fournit pas (données,
# dossiers ajoutés), puis supprime l'ancien code. Peut être relancé sans risque.
finish_swap() {
    local entry name
    shopt -s nullglob dotglob
    for entry in "$OLD"/*/; do
        entry="${entry%/}"
        name="${entry##*/}"
        case "$name" in ocm-provider | ocs-provider) continue ;; esac    # retirés par Nextcloud
        if [[ "$name" == data && -d "$CURRENT/data" ]]; then
            rmdir "$CURRENT/data" 2>/dev/null \
                || die "nextcloud/data et nextcloud.ancien/data existent tous les deux. Fusionnez-les à la main, rien n'a été supprimé."
        fi
        [[ -e "$CURRENT/$name" ]] || mv -T -- "$entry" "$CURRENT/$name"
    done
    shopt -u nullglob dotglob
    [[ ! -e "$OLD/data" ]] || die "Les données n'ont pas pu être déplacées depuis nextcloud.ancien/data."
    rm -rf -- "$OLD"
}

# --- Version demandée --------------------------------------------------------

VERSION="${NEXTCLOUD_VERSION:-latest}"
case "$VERSION" in
    latest) ARCHIVE="latest.tar.bz2" ;;
    *)
        if [[ "$VERSION" =~ ^[0-9]{2}$ ]]; then
            ARCHIVE="latest-$VERSION.tar.bz2"
        elif [[ "$VERSION" =~ ^[0-9]{2}\.[0-9]{1,2}\.[0-9]{1,2}$ ]]; then
            ARCHIVE="nextcloud-$VERSION.tar.bz2"
        else
            die "NEXTCLOUD_VERSION invalide : '$VERSION' (exemples : latest, 35, 35.0.4)."
        fi
        ((${VERSION%%.*} >= MIN_MAJOR)) || die "Nextcloud $MIN_MAJOR minimum : les versions plus anciennes ne sont pas compatibles avec PHP 8.3."
        ;;
esac

# --- Reprise d'une mise à jour interrompue -----------------------------------

mkdir -p "$SERVER_DIR"
if [[ -d "$OLD" ]]; then
    info "Reprise de la mise à jour interrompue..."
    if [[ -d "$CURRENT" ]]; then
        finish_swap
    else
        mv -T -- "$OLD" "$CURRENT"
    fi
fi

if [[ -d "$CURRENT" ]] && ! is_configured "$CURRENT"; then
    if [[ -n "$(find "$CURRENT/data" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
        die "nextcloud/data contient des fichiers, mais config/config.php est absent ou incomplet. Restaurez-le ou déplacez les données : rien n'a été modifié."
    fi
fi

# --- Téléchargement et vérification ------------------------------------------

info "Préparation..."
install_tools

# Dans le dossier du serveur : le /tmp de Wings est trop petit pour l'archive.
STAGE=$(mktemp -d "$SERVER_DIR/.installation.XXXXXX")

info "Téléchargement de Nextcloud ($VERSION)..."
fetch "$RELEASES/$ARCHIVE" "$STAGE/nextcloud.tar.bz2" \
    || die "Téléchargement impossible. Vérifiez que la version '$VERSION' existe."
fetch "$RELEASES/$ARCHIVE.asc" "$STAGE/nextcloud.tar.bz2.asc" \
    || die "Signature introuvable, installation annulée."

info "Vérification de la signature..."
fetch "https://nextcloud.com/nextcloud.asc" "$STAGE/key.asc" \
    || fetch "https://keys.openpgp.org/vks/v1/by-fingerprint/$KEY_FPR" "$STAGE/key.asc" \
    || die "Clé de signature de Nextcloud inaccessible."
# gpgv attend une clé binaire : on retire l'enveloppe texte autour du base64.
sed -e '1,/^[[:space:]]*$/d' -e '/^[=-]/,$d' "$STAGE/key.asc" | base64 -d >"$STAGE/key.gpg" \
    || die "Clé de signature illisible."
SIGNATURE=$(gpgv --keyring "$STAGE/key.gpg" --status-fd 1 "$STAGE/nextcloud.tar.bz2.asc" "$STAGE/nextcloud.tar.bz2" 2>/dev/null) \
    || die "Signature invalide : archive corrompue ou modifiée, installation annulée."
grep -Eq "^\[GNUPG:\] VALIDSIG .*$KEY_FPR\$" <<<"$SIGNATURE" \
    || die "Archive signée par une clé inconnue, installation annulée."
ok "Signature officielle valide."

info "Extraction..."
tar -xjf "$STAGE/nextcloud.tar.bz2" -C "$STAGE" --no-same-owner
rm -f "$STAGE/nextcloud.tar.bz2"
NEW="$STAGE/nextcloud"
[[ -f "$NEW/occ" && -f "$NEW/version.php" ]] || die "Archive incomplète."

NEW_VERSION=$(sed -nE 's/^\$OC_Version = (\[|array\()([0-9, ]+)(\]|\));.*/\2/p' "$NEW/version.php" | tr -d ' ' | tr ',' '.')
[[ "$NEW_VERSION" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "Version de l'archive illisible."

# --- Mise en place -----------------------------------------------------------

if [[ -d "$CURRENT" ]] && is_configured "$CURRENT"; then
    INSTALLED=$(sed -nE "s/^[[:space:]]*'version'[[:space:]]*=>[[:space:]]*'([0-9.]+)',.*/\1/p" "$CURRENT/config/config.php" | head -n1)
    [[ "$INSTALLED" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "Version installée illisible dans config/config.php, rien n'a été modifié."

    if [[ "$(printf '%s\n' "$INSTALLED" "$NEW_VERSION" | sort -V | head -n1)" != "$INSTALLED" ]]; then
        die "Nextcloud $INSTALLED est installé : revenir à $NEW_VERSION est impossible. Rien n'a été modifié."
    fi
    NEXT_MAJOR=$((${INSTALLED%%.*} + 1))
    if ((${NEW_VERSION%%.*} > NEXT_MAJOR)); then
        die "Nextcloud se met à jour une version majeure à la fois. Réglez NEXTCLOUD_VERSION sur $NEXT_MAJOR, réinstallez, démarrez le serveur, puis recommencez. Rien n'a été modifié."
    fi

    info "Mise à jour des fichiers : $INSTALLED -> $NEW_VERSION"
    shopt -s nullglob
    for file in "$CURRENT"/config/*; do
        [[ "${file##*/}" == config.sample.php ]] || copy "$file" "$NEW/config/"
    done
    for parent in apps themes; do
        for dir in "$CURRENT/$parent"/*/; do
            dir="${dir%/}"
            [[ -e "$NEW/$parent/${dir##*/}" ]] || copy "$dir" "$NEW/$parent/"
        done
    done
    shopt -u nullglob

    mv -T -- "$CURRENT" "$OLD"
    mv -T -- "$NEW" "$CURRENT"
    finish_swap
    ok "Fichiers mis à jour. Démarrez le serveur pour mettre à jour la base."
else
    # Jamais configuré et sans données : seul du code est remplacé.
    rm -rf -- "$CURRENT"
    mv -T -- "$NEW" "$CURRENT"
    ok "Nextcloud $NEW_VERSION est prêt. Démarrez le serveur pour finaliser l'installation."
fi

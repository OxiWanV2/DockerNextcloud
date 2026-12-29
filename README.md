# Nextcloud pour Pterodactyl

Image Docker et egg Pterodactyl pour héberger Nextcloud, basés sur Alpine Linux 3.25, PHP 8.4 et Nginx. Proposé par [AzurHOSTS](https://azurhosts.com).

- Image : `ghcr.io/oxiwanv2/dockernextcloud:latest`
- Nextcloud 28 et plus récent. PHP 8.4 est utilisé à partir de Nextcloud 31, PHP 8.3 avant

## Installation sur Pterodactyl

1. Dans l'administration du panel : **Nests > Import Egg**, puis choisir `egg-nextcloud.json`.
2. Créer un serveur avec cet egg (1 Go de RAM minimum conseillé) et le démarrer.
3. Dans la console, saisir le nom et le mot de passe du compte administrateur (10 caractères minimum). L'installation prend de quelques secondes à quelques minutes selon le disque.
4. Se connecter à Nextcloud et changer ce mot de passe : Pterodactyl enregistre en clair les saisies de la console dans le journal d'activité du serveur.

Si l'egg existe déjà dans le panel, mettre `debian:trixie-slim` comme conteneur du script d'installation. L'ancien `ghcr.io/pterodactyl/installers:debian` est une Debian 11 en fin de vie, dont certains paquets (`unzip`, `gnupg`) ne sont plus téléchargeables.

## Variables

| Variable | Défaut | Description |
|----------|--------|-------------|
| `NEXTCLOUD_VERSION` | `latest` | `latest`, une version majeure (`35`) ou une version précise (`35.0.4`) |
| `TRUSTED_DOMAIN` | - | Domaines donnant accès à Nextcloud, séparés par des virgules. `*.example.com` est accepté, `*` seul est refusé |
| `TRUSTED_PROXIES` | - | IP ou CIDR du reverse proxy, séparés par des virgules |
| `UPLOAD_LIMIT` | `10G` | Taille maximale d'un fichier envoyé |
| `DEBUG` | `0` | `1` affiche le détail des commandes au démarrage |

`SERVER_PORT`, `SERVER_IP` et `SERVER_MEMORY` sont fournis par Pterodactyl. Le nombre de processus PHP est calculé à partir de la mémoire du serveur.

Un domaine retiré de `TRUSTED_DOMAIN` est retiré de Nextcloud au démarrage suivant. Ceux ajoutés à la main dans `config.php` sont conservés et affichés dans la console.

## HTTPS derrière un reverse proxy

1. Mettre le domaine dans `TRUSTED_DOMAIN` et l'IP du proxy, vue par le conteneur, dans `TRUSTED_PROXIES`.
2. Le proxy doit envoyer les en-têtes `Host`, `X-Forwarded-For` et `X-Forwarded-Proto`.

Sans `TRUSTED_PROXIES`, Nextcloud génère des liens en `http://` et voit tous les visiteurs avec l'IP du proxy, ce qui fausse la protection contre la force brute.

## Mettre à jour Nextcloud

Régler `NEXTCLOUD_VERSION`, lancer **Settings > Reinstall Server**, puis démarrer le serveur.

- La configuration, les données, les thèmes et les applications tierces sont conservés.
- La base SQLite et `config.php` sont copiés dans `sauvegardes-maj/` avant la mise à jour de la base (2 dernières copies gardées).
- Nextcloud n'accepte qu'une version majeure à la fois, et aucun retour en arrière. Dans ces cas, le script s'arrête sans rien modifier.

## Fichiers du serveur

| Chemin | Contenu |
|--------|---------|
| `nextcloud/` | Code et configuration (`config/config.php`) |
| `nextcloud-data/` | Base SQLite et fichiers des utilisateurs (`nextcloud/data/` sur les anciens serveurs) |
| `sauvegardes-maj/` | Copies faites avant chaque mise à jour |
| `nginx.log`, `php-fpm.log`, `nextcloud.log` | Journaux, limités à 10 Mo avec une archive |

## Utilisation sans Pterodactyl

Sans console (`docker run -d`), le compte s'appelle `admin`, ou la valeur de `ADMIN_USER`, et son mot de passe est généré dans `identifiants-admin.txt`.

Le script d'installation remplit d'abord le volume, puis l'image démarre Nextcloud :

```bash
docker volume create nextcloud
docker run --rm -v nextcloud:/mnt/server -v ./install.sh:/install.sh:ro \
  debian:trixie-slim bash -c 'bash /install.sh && chown -R 1000:1000 /mnt/server'

docker run -d --name nextcloud --restart unless-stopped \
  --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  -p 8080:8080 -e SERVER_PORT=8080 -e TRUSTED_DOMAIN=cloud.example.com \
  -v nextcloud:/home/container \
  ghcr.io/oxiwanv2/dockernextcloud:latest

docker exec nextcloud cat identifiants-admin.txt
```

## Développement

```bash
docker build -t dockernextcloud .
```

Après une modification de `install.sh`, le recopier dans l'egg :

```bash
jq --indent 4 --rawfile s install.sh '.scripts.installation.script = $s' egg-nextcloud.json > egg.tmp && mv egg.tmp egg-nextcloud.json
```

| Fichier | Rôle |
|---------|------|
| `egg-nextcloud.json` | Egg à importer dans le panel |
| `install.sh` | Script d'installation et de mise à jour, exécuté par le panel |
| `entrypoint.sh` | Démarrage, supervision et arrêt des services |
| `conf/` | Modèles Nginx et PHP-FPM, réglages PHP, configuration Nextcloud, contournement NFS (`nocopy.c`) |

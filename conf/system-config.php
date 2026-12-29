<?php

/**
 * Produit le JSON attendu par "occ config:import" à partir des variables du
 * panel. Avertissements sur stderr. - AzurHOSTS
 *
 * Usage : php system-config.php /chemin/vers/config.php
 */

declare(strict_types=1);

function warn(string $message): void {
	fwrite(STDERR, '[!] ' . $message . PHP_EOL);
}

/** @return list<string> */
function envList(string $name): array {
	$items = preg_split('/[\s,;]+/', (string)getenv($name), -1, PREG_SPLIT_NO_EMPTY);
	return array_values(array_unique($items));
}

/** Accepte un nom d'hôte, "*.domaine", une IPv4 ou "[IPv6]", avec port facultatif. */
function cleanDomain(string $value): ?string {
	$value = preg_replace('#^https?://#i', '', $value);
	$value = strtolower(explode('/', $value, 2)[0]);

	if (preg_match('/^\[([0-9a-f:.]+)\](?::\d{1,5})?$/', $value, $m)) {
		return filter_var($m[1], FILTER_VALIDATE_IP, FILTER_FLAG_IPV6) ? $value : null;
	}
	$label = '[a-z0-9](?:[a-z0-9-]*[a-z0-9])?';
	return preg_match("/^(?:\\*\\.$label\\.)?$label(?:\\.$label)*(?::\\d{1,5})?$/", $value) ? $value : null;
}

/** Accepte une IP ou un CIDR. Un /0 ferait confiance à tout Internet. */
function isProxy(string $value): bool {
	[$ip, $mask] = array_pad(explode('/', $value, 2), 2, null);
	if (!filter_var($ip, FILTER_VALIDATE_IP)) {
		return false;
	}
	$max = str_contains($ip, ':') ? 128 : 32;
	return $mask === null || (ctype_digit($mask) && (int)$mask >= 1 && (int)$mask <= $max);
}

$CONFIG = [];
include $argv[1];

$domains = [];
foreach ([getenv('SERVER_IP') ?: 'localhost', ...envList('TRUSTED_DOMAIN')] as $entry) {
	$domain = cleanDomain($entry);
	if ($domain === null) {
		warn("TRUSTED_DOMAIN : valeur ignorée (invalide ou trop large) : $entry");
	} else {
		$domains[] = $domain;
	}
}
$domains = array_values(array_unique($domains));

// Les domaines absents du panel mais présents dans config.php sont conservés :
// ils ont pu être ajoutés à la main. "egg_trusted_domains" retient ceux que l'egg
// a posés, pour pouvoir les retirer quand ils disparaissent de TRUSTED_DOMAIN.
$ip = strtolower(getenv('SERVER_IP') ?: 'localhost');
$port = getenv('SERVER_PORT');
$known = [...$domains, ...(array)($CONFIG['egg_trusted_domains'] ?? []), "$ip:$port", 'localhost', "localhost:$port"];
$manual = array_values(array_filter(
	(array)($CONFIG['trusted_domains'] ?? []),
	fn ($domain) => is_string($domain) && !in_array(strtolower($domain), $known, true),
));
if ($manual !== []) {
	fwrite(STDERR, '[*] Domaines conservés depuis config.php : ' . implode(', ', $manual) . PHP_EOL);
}
if (in_array('*', $manual, true)) {
	warn('« * » accepte n\'importe quel domaine, ce qui est risqué. Mettez vos domaines dans TRUSTED_DOMAIN, puis retirez « * » de config.php.');
}

$proxies = [];
foreach (envList('TRUSTED_PROXIES') as $entry) {
	if (isProxy($entry)) {
		$proxies[] = $entry;
	} else {
		warn("TRUSTED_PROXIES : valeur ignorée (IP ou CIDR attendu) : $entry");
	}
}

$system = [
	'trusted_domains' => [...$domains, ...$manual],
	'egg_trusted_domains' => $domains,
	'memcache.local' => '\\OC\\Memcache\\APCu',
	'log_type' => 'file',
	'logfile' => '/home/container/nextcloud.log',
	'tempdirectory' => getenv('NC_TMP_DIR'),
];

// Variable vide : un réglage déjà présent dans config.php est conservé, mais signalé.
if ($proxies !== []) {
	$system['trusted_proxies'] = $proxies;
} elseif (!empty($CONFIG['trusted_proxies'])) {
	warn('TRUSTED_PROXIES est vide, valeurs de config.php conservées : ' . implode(', ', (array)$CONFIG['trusted_proxies']));
}

// Valeurs forcées par l'ancienne image : elles cassaient l'accès en HTTPS via un proxy.
if (($CONFIG['overwriteprotocol'] ?? null) === 'http') {
	$system['overwriteprotocol'] = null;
}
if (($CONFIG['overwritecondaddr'] ?? null) === '') {
	$system['overwritecondaddr'] = null;
}

// Valeurs par défaut, sans écraser les choix de l'utilisateur.
$system += array_diff_key([
	'default_language' => 'fr',
	'default_locale' => 'fr_BE',
	'default_phone_region' => 'BE',
	'maintenance_window_start' => 1,
	'log_rotate_size' => 10 * 1024 * 1024,
], $CONFIG);

echo json_encode([
	'system' => $system,
	'apps' => ['core' => ['backgroundjobs_mode' => 'cron']],
], JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES);

<?php
// Points Moodle's application cache (MUC) at Redis. Sessions use Redis
// through config.php; this adds a Redis cache store and makes it the
// default for application caches. Idempotent: it updates the store if the
// connection settings change. With read-only sessions, session caches go
// there too: Moodle refuses a session that holds them inside itself.
//
// Usage: php redis-cache.php <code-dir>          (set up or update)
//        php redis-cache.php <code-dir> remove   (back to Moodle's default store)
// Reads MOODLE_REDIS_HOST, MOODLE_REDIS_PORT and MOODLE_REDIS_PASSWORD.

define('CLI_SCRIPT', true);
require(rtrim($argv[1], '/') . '/config.php');
require_once($CFG->libdir . '/clilib.php');
if (file_exists($CFG->dirroot . '/cache/locallib.php')) {
    require_once($CFG->dirroot . '/cache/locallib.php');
}

$name = 'redis_cache';
// The store's name up to the December 2026 releases. Sites that still have
// it move to the new name: definitions mapped to it by hand follow it.
$oldname = 'oksigenia_redis';
$writer = cache_config_writer::instance();

/**
 * Deletes a store this script created, unless something it does not manage
 * still uses it (a definition mapped to it by hand).
 */
function delete_store(cache_config_writer $writer, string $store): void {
    if (!isset($writer->get_all_stores()[$store])) {
        return;
    }
    try {
        $writer->delete_store_instance($store);
    } catch (Throwable $e) {
        mtrace("[moodle] the Redis cache store $store stays defined: " . $e->getMessage());
    }
}

if (($argv[2] ?? '') === 'remove') {
    $writer->set_mode_mappings([
        cache_store::MODE_APPLICATION => ['default_application'],
        cache_store::MODE_SESSION => ['default_session'],
        cache_store::MODE_REQUEST => ['default_request'],
    ]);
    delete_store($writer, $name);
    delete_store($writer, $oldname);
    mtrace("[moodle] application cache back on Moodle's default store (MOODLE_REDIS_HOST is not set)");
    exit(0);
}

$host = getenv('MOODLE_REDIS_HOST');
$port = getenv('MOODLE_REDIS_PORT') ?: '6379';
$config = [
    'server' => "$host:$port",
    'prefix' => 'mdl_muc_',
    'password' => (string) getenv('MOODLE_REDIS_PASSWORD'),
    'serializer' => defined('Redis::SERIALIZER_IGBINARY') ? Redis::SERIALIZER_IGBINARY : Redis::SERIALIZER_PHP,
    'compressor' => 0,
    'connectiontimeout' => 3,
    'readtimeout' => 3,
    'encryption' => false,
    'cafile' => '',
    'clustermode' => false,
];

$stores = $writer->get_all_stores();
if (isset($stores[$name])) {
    $writer->edit_store_instance($name, 'redis', $config);
} else {
    $writer->add_store_instance($name, 'redis', $config);
}
$writer->set_mode_mappings([
    cache_store::MODE_APPLICATION => [$name],
    cache_store::MODE_SESSION => [empty($CFG->enable_read_only_sessions) ? 'default_session' : $name],
    cache_store::MODE_REQUEST => ['default_request'],
]);

if (isset($stores[$oldname])) {
    $mappings = [];
    foreach ($writer->get_definition_mappings() as $mapping) {
        $mappings[$mapping['definition']][(int) $mapping['sort']] = $mapping['store'];
    }
    foreach ($mappings as $definition => $list) {
        if (!in_array($oldname, $list, true)) {
            continue;
        }
        krsort($list); // Moodle tries the highest sort first.
        $list = array_values(array_unique(array_map(fn($s) => $s === $oldname ? $name : $s, $list)));
        try {
            $writer->set_definition_mappings($definition, $list);
        } catch (Throwable $e) {
            // A definition that no longer exists: the old store stays.
            mtrace("[moodle] could not move the cache definition $definition to $name: " . $e->getMessage());
        }
    }
    delete_store($writer, $oldname);
}
mtrace("[moodle] application cache stored in Redis at $host:$port");

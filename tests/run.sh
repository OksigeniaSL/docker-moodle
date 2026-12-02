#!/bin/bash
# End-to-end tests for the image. Used by CI and locally.
#
#   tests/run.sh install-mariadb   IMAGE=oksigenia/moodle:5.2
#   tests/run.sh install-pgsql     IMAGE=...
#   tests/run.sh access            IMAGE=...
#   tests/run.sh upgrade           IMAGE_OLD=... IMAGE=...
#   tests/run.sh keep-removed      IMAGE_OLD=... IMAGE=...
#   tests/run.sh bitnami           IMAGE=... BITNAMI_IMAGE=bitnamilegacy/moodle:5.0.2
#   tests/run.sh bitnami-fresh     IMAGE=...
#   tests/run.sh upgrade-failure   IMAGE=...
#   tests/run.sh addons            IMAGE=...
#
# Each scenario runs in its own Compose project and removes it, volumes
# included, when it finishes. KEEP=1 leaves it running for debugging.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCENARIO="${1:?scenario}"
export IMAGE="${IMAGE:-}"
export MOODLE_IMAGE="${IMAGE}"
PROJECT="moodletest-${SCENARIO}-$$"
WAIT_INSTALL="${WAIT_INSTALL:-1200}"

log()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; dump_logs; exit 1; }

compose() { docker compose -p "${PROJECT}" -f "${COMPOSE_FILE}" "$@"; }

dump_logs() {
    [ -n "${COMPOSE_FILE:-}" ] || return 0
    printf '\n--- container logs (last 150 lines) ---\n' >&2
    compose logs --no-color --tail=150 >&2 || true
}

cleanup() {
    if [ -n "${KEEP:-}" ]; then
        log "KEEP set: project ${PROJECT} left running"
        return
    fi
    [ -n "${COMPOSE_FILE:-}" ] && compose down -v --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Wait until the moodle service reports healthy.
wait_healthy() {
    local id state health status deadline=$(( $(date +%s) + WAIT_INSTALL ))
    while :; do
        id="$(compose ps -a -q moodle)"
        [ -n "${id}" ] || fail "no moodle container"
        state="$(docker inspect -f '{{.State.Status}}' "${id}")"
        health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${id}")"
        case "${state}" in
            exited|dead) fail "moodle container stopped (exit code $(docker inspect -f '{{.State.ExitCode}}' "${id}"))" ;;
        esac
        log_has 'stays up without retrying' && fail "moodle is waiting after an error"
        [ "${health}" = healthy ] && return 0
        status="${state}/${health}"
        [ "$(date +%s)" -lt "${deadline}" ] || fail "moodle not healthy after ${WAIT_INSTALL}s (status: ${status})"
        sleep 10
    done
}

# HTTP status of a path, requested from inside the container.
http_status() {
    compose exec -T moodle curl -s -o /dev/null -w '%{http_code}' "http://localhost:8080$1"
}

http_body() {
    compose exec -T moodle curl -s "http://localhost:8080$1"
}

# True if the page contains the text. The body is read in full first: with
# pipefail, `curl | grep -q` fails whenever grep stops reading early.
page_has() {
    local body
    body="$(http_body "$1")"
    grep -qF -- "$2" <<< "${body}"
}

# True if the moodle service's log contains the text, read in full first
# for the same reason.
log_has() {
    local logs
    logs="$(compose logs --no-color moodle 2>/dev/null)"
    grep -qF -- "$1" <<< "${logs}"
}

expect_status() {
    local got
    got="$(http_status "$1")"
    [ "${got}" = "$2" ] || fail "GET $1 returned ${got}, expected $2"
    echo "GET $1 -> ${got}"
}

cli() { compose exec -T moodle moodle-cli "$@"; }

# PHP evaluated inside Moodle, as www-data (never as root: Moodle would
# leave root-owned cache files behind).
moodle_eval() {
    compose exec -T -u www-data -w /var/www/moodle moodle \
        php -r "define('CLI_SCRIPT', true); require 'config.php'; $1"
}

# shellcheck disable=SC2016  # PHP code, expanded by PHP
moodle_release() { moodle_eval 'echo $CFG->release;'; }

plugin_version() { moodle_eval "echo get_config('$1', 'version');"; }

# The cron loop ran, and often enough: Moodle records the start of each run
# and the time between the last two, and warns when that exceeds two minutes.
expect_cron() {
    local deadline=$(( $(date +%s) + 300 )) last interval
    while :; do
        last="$(moodle_eval "echo (int) get_config('tool_task', 'lastcronstart');" || echo 0)"
        interval="$(moodle_eval "echo (int) get_config('tool_task', 'lastcroninterval');" || echo 0)"
        if [ "${last}" -gt 0 ] && [ "${interval}" -gt 0 ]; then
            [ "${interval}" -le 120 ] || fail "cron runs every ${interval}s; Moodle warns above 120s"
            echo "cron ran at ${last}, every ${interval}s"
            return 0
        fi
        [ "$(date +%s)" -lt "${deadline}" ] || fail "cron has not run twice"
        sleep 10
    done
}

# Moodle's own router check (5.2+): API routes, a 404, and the shims, which
# include a nonexistent *.php URL that must reach r.php.
expect_router() {
    local result
    # shellcheck disable=SC2016 # PHP code, expanded by PHP
    result="$(moodle_eval 'if (!class_exists(\core\check\environment\router::class)) { echo "n/a"; exit; }
        $r = (new \core\check\environment\router())->get_result(); echo $r->get_status(), " ", strip_tags($r->get_summary());')"
    case "${result}" in
        n/a) echo "router check not in this Moodle version" ;;
        ok*) echo "Moodle router check: ${result}" ;;
        *) fail "Moodle router check: ${result}" ;;
    esac
}

# Moodle's own check that PHP cannot write config.php.
expect_config_readonly() {
    local result
    # shellcheck disable=SC2016 # PHP code, expanded by PHP
    result="$(moodle_eval 'foreach (["\\core\\check\\environment\\configrw", "\\core\\check\\security\\configrw"] as $c) {
        if (class_exists($c)) { echo (new $c())->get_result()->get_status(); exit; } } echo "n/a";')"
    case "${result}" in
        ok|n/a) echo "config.php not writable by PHP: ${result}" ;;
        *) fail "Moodle's check says PHP can write config.php (${result})" ;;
    esac
}

# The JSON of the web services (what the Moodle app fetches) comes
# compressed from the origin, not only behind a compressing proxy.
expect_json_compressed() {
    local headers
    headers="$(compose exec -T moodle curl -s -o /dev/null -D - -H 'Accept-Encoding: gzip' \
        -H 'Content-Type: application/json' -X POST \
        'http://localhost:8080/lib/ajax/service-nologin.php?info=tool_mobile_get_public_config' \
        --data '[{"index":0,"methodname":"tool_mobile_get_public_config","args":{}}]')"
    grep -qi '^content-type: application/json' <<< "${headers}" || fail "the web service did not answer JSON: ${headers}"
    grep -qi '^content-encoding: gzip' <<< "${headers}" || fail "the web service JSON is not compressed: ${headers}"
    echo "web service JSON is compressed"
}

expect_nonroot() {
    local users
    users="$(compose exec -T moodle ps -eo user=,comm= | awk '$2 ~ /apache2|php/ {print $1}' | sort -u | tr '\n' ' ')"
    [ "${users}" = "www-data " ] || fail "Apache/PHP processes run as: ${users}"
    echo "Apache and PHP run as www-data"
}

basic_checks() {
    wait_healthy
    expect_status /login/index.php 200
    # New sites have forcelogin on, so the front page may send guests to the login page.
    local front
    front="$(http_status /)"
    case "${front}" in 200|303) echo "GET / -> ${front}" ;; *) fail "GET / returned ${front}" ;; esac
    [ "$(http_body /_oksigenia/health)" = OK ] || fail "health endpoint is not OK"
    expect_router
    expect_json_compressed
    expect_nonroot
    expect_config_readonly
    expect_cron
    echo "Moodle $(moodle_release)"
}

# The maintenance page: filled in at start-up and shown in CLI maintenance mode,
# with the health check still OK. A maintenance message or the site's own
# template go first.
expect_maintenance_page() {
    local template=/var/www/moodledata/climaintenance.template.html own='<p>Our own page</p>'
    log "Maintenance page"
    # shellcheck disable=SC2016  # PHP code, expanded by PHP
    moodle_eval '$c = get_site(); $c->fullname = "Site & <b>co</b>"; $DB->update_record("course", $c); set_config("brandcolor", "#123456", "theme_boost");'
    compose restart moodle
    wait_healthy
    [ "$(compose exec -T moodle stat -c %U "${template}")" = www-data ] || fail "the template does not belong to www-data"
    cli maintenance --enable >/dev/null
    expect_status /login/index.php 503
    page_has /login/index.php 'Site &amp; co</div>' || fail "the page does not have the site's name"
    page_has /login/index.php '--accent: #123456;' || fail "the page does not have the brand colour"
    page_has /login/index.php 'Volvemos enseguida' || fail "the page is not ours"
    ! page_has /login/index.php '{{' || fail "the page has unfilled placeholders"
    [ "$(http_body /_oksigenia/health)" = OK ] || fail "the health endpoint does not accept the maintenance mode"
    compose exec -T moodle moodle-healthcheck || fail "the health check does not accept the maintenance mode"
    cli maintenance --disable >/dev/null
    expect_status /login/index.php 200
    echo "the page is shown in maintenance mode, and the container stays healthy"

    cli cfg --name=maintenance_message --set='Back on Monday' >/dev/null
    cli maintenance --enable >/dev/null
    page_has /login/index.php 'Back on Monday' || fail "the maintenance message does not go first"
    ! page_has /login/index.php 'Volvemos enseguida' || fail "the page replaced the maintenance message"
    cli maintenance --disable >/dev/null
    cli cfg --name=maintenance_message --unset >/dev/null
    echo "the site's maintenance message goes first"

    compose exec -T -u www-data moodle sh -c "printf '%s\n' '${own}' > ${template}"
    compose restart moodle
    wait_healthy
    [ "$(compose exec -T moodle cat "${template}")" = "${own}" ] || fail "the site's own template was replaced"
    echo "the site's own template stays"
}

add_test_plugin() {
    local dir="$1" name="${3:-oksitest}"
    compose cp "${HERE}/fixtures/local_${name}" "moodle:${dir}/local/${name}"
    # As if an administrator had copied it by hand: owned by $2, not group-writable.
    compose exec -T -u 0 moodle sh -c "chown -R '$2' '${dir}/local/${name}' && chmod -R u=rwX,go=rX '${dir}/local/${name}'"
}

case "${SCENARIO}" in
    addons)
        log "Which add-ons are carried over, on synthetic trees (${IMAGE:?})"
        docker run --rm -v "${HERE}/addons.sh:/addons.sh:ro" --entrypoint bash "${IMAGE}" /addons.sh
        ;;

    install-mariadb|install-pgsql)
        COMPOSE_FILE="${HERE}/compose/${SCENARIO#install-}.yaml"
        log "Clean install (${SCENARIO#install-}) with ${IMAGE:?}"
        compose up -d
        basic_checks
        log "Restart keeps the site and hands root-owned caches back to www-data"
        compose exec -T -u 0 moodle sh -c 'mkdir -p /var/www/moodledata/cache/oksitest && touch /var/www/moodledata/cache/oksitest/by-root'
        compose restart moodle
        wait_healthy
        expect_status /login/index.php 200
        owner="$(compose exec -T moodle stat -c %U /var/www/moodledata/cache/oksitest/by-root)"
        [ "${owner}" = www-data ] || fail "root-owned cache file still belongs to ${owner}"
        echo "root-owned cache file now belongs to www-data"
        expect_maintenance_page
        log "A language pack added to a site in use is usable at once (MOODLE_EXTRA_LANGS=es)"
        # A site in use has its language list cached already.
        # shellcheck disable=SC2016 # PHP code, expanded by PHP
        moodle_eval 'get_string_manager()->get_list_of_translations();' >/dev/null
        MOODLE_EXTRA_LANGS=es compose up -d moodle
        wait_healthy
        # shellcheck disable=SC2016 # PHP code, expanded by PHP
        langs="$(moodle_eval 'echo implode(",", array_keys(get_string_manager()->get_list_of_translations()));')"
        [[ ",${langs}," == *",es,"* ]] || fail "Moodle does not list the new language pack: ${langs}"
        echo "Moodle lists the languages: ${langs}"
        ;;

    bitnami-fresh)
        # A new site from a Compose file written for bitnami/moodle: Bitnami's
        # variables and /bitnami volumes, no MOODLE_URL, our image from the start.
        COMPOSE_FILE="${HERE}/compose/bitnami.yaml"
        log "New install with Bitnami variables and volumes (${IMAGE:?})"
        compose up -d
        basic_checks
        ;;

    upgrade-failure)
        # A failed upgrade must not turn into a restart loop that replaces the
        # good backup with backups of a half-upgraded database.
        COMPOSE_FILE="${HERE}/compose/mariadb.yaml"
        log "Install, then add a plugin whose install fails (${IMAGE:?})"
        compose up -d
        wait_healthy
        dir="$(compose exec -T moodle sh -c 'test -d /var/www/moodle/public && echo /var/www/moodle/public || echo /var/www/moodle')"
        add_test_plugin "${dir}" www-data:www-data oksifail
        compose restart moodle
        deadline=$(( $(date +%s) + 600 ))
        until log_has 'stays up without retrying'; do
            [ "$(date +%s)" -lt "${deadline}" ] || fail "the failing upgrade did not stop the start-up"
            sleep 5
        done
        log_has 'the database upgrade failed' || fail "the upgrade failure was not reported"
        [ "$(docker inspect -f '{{.State.Status}}' "$(compose ps -a -q moodle)")" = running ] \
            || fail "after the failure the container should wait, not exit"
        count_backups() { compose run --rm --no-deps --entrypoint sh moodle -c 'ls /var/www/moodledata/oksigenia/backups | wc -l'; }
        first="$(count_backups)"
        log "Restart: it must stop at once, without a new backup"
        compose restart moodle
        sleep 25
        recent="$(compose logs --since 30s moodle)"
        grep -q 'a previous upgrade failed' <<< "${recent}" || fail "the restart did not report the failed upgrade"
        [ "$(count_backups)" = "${first}" ] || fail "a new backup was taken after the failed upgrade"
        echo "no new backup after the failed upgrade (${first} kept)"
        log "Fix the cause and retry with MOODLE_RETRY_UPGRADE=yes"
        compose run --rm --no-deps --entrypoint sh moodle -c "rm -rf ${dir}/local/oksifail"
        MOODLE_RETRY_UPGRADE=yes compose up -d moodle
        wait_healthy
        expect_status /login/index.php 200
        ;;

    access)
        COMPOSE_FILE="${HERE}/compose/mariadb.yaml"
        log "Oksigenia Access off by default (${IMAGE:?})"
        compose up -d
        wait_healthy
        # A page guests can open (the site home is off by default from 5.2)
        # and that renders the footer, where the panel goes.
        cli cfg --name=forcelogin --set=0 >/dev/null
        page=/course/index.php
        expect_status "${page}" 200
        page_has "${page}" '<oksigenia-access-panel' && fail "Access is active although OKSIGENIA_ACCESS is off"
        log "OKSIGENIA_ACCESS=on installs and enables it"
        OKSIGENIA_ACCESS=on compose up -d moodle
        wait_healthy
        [ -n "$(plugin_version local_oksigeniaaccess)" ] || fail "Access is not installed"
        page_has "${page}" '<oksigenia-access-panel' || fail "Access panel not rendered"
        log "A newer Access already installed is kept, never downgraded"
        # As on a site that got a newer Access from a newer image, then runs an older one.
        dir="$(compose exec -T moodle sh -c 'test -d /var/www/moodle/public && echo /var/www/moodle/public || echo /var/www/moodle')"
        # shellcheck disable=SC2016 # a sed expression, not shell
        compose exec -T -u www-data moodle sed -i \
            -e 's/^\([[:space:]]*\$plugin->version[[:space:]]*=[[:space:]]*\)[0-9.]*;/\12099010100;/' \
            -e "s/^\([[:space:]]*\$plugin->release[[:space:]]*=[[:space:]]*\)'[^']*'/\1'9.9.9'/" \
            "${dir}/local/oksigeniaaccess/version.php"
        cli upgrade --non-interactive >/dev/null
        [ "$(plugin_version local_oksigeniaaccess)" = 2099010100 ] || fail "the newer Access was not installed"
        OKSIGENIA_ACCESS=on compose up -d --force-recreate moodle
        wait_healthy
        [ "$(plugin_version local_oksigeniaaccess)" = 2099010100 ] || fail "Access was downgraded"
        log_has 'Keeping the installed Oksigenia Access' || fail "the image did not say it kept the newer Access"
        echo "a newer Access is kept"
        log "OKSIGENIA_ACCESS=off again disables it without uninstalling"
        OKSIGENIA_ACCESS=off compose up -d moodle
        wait_healthy
        page_has "${page}" '<oksigenia-access-panel' && fail "Access still active after OKSIGENIA_ACCESS=off"
        echo "Access: off by default, on and off by variable"
        ;;

    upgrade)
        COMPOSE_FILE="${HERE}/compose/mariadb.yaml"
        log "Install with the previous image ${IMAGE_OLD:?}"
        IMAGE="${IMAGE_OLD}" compose up -d
        wait_healthy
        old="$(moodle_release)"
        dir="$(compose exec -T moodle sh -c 'test -d /var/www/moodle/public && echo /var/www/moodle/public || echo /var/www/moodle')"
        add_test_plugin "${dir}" www-data:www-data
        cli upgrade --non-interactive >/dev/null
        [ -n "$(plugin_version local_oksitest)" ] || fail "test plugin not installed"
        log "Close the site (CLI maintenance mode), then switch to ${IMAGE:?}"
        cli maintenance --enable >/dev/null
        compose up -d moodle
        wait_healthy
        log_has 'The site stays in maintenance mode, as it was before the upgrade' \
            || fail "the upgrade did not report keeping the maintenance mode"
        [ "$(http_status /login/index.php)" = 503 ] || fail "the upgrade opened a site that was in maintenance mode"
        echo "the site stays in maintenance mode after the upgrade, and the container is healthy"
        cli maintenance --disable >/dev/null
        log_has 'Building the CSS of theme boost' || fail "the theme CSS was not built after the upgrade"
        basic_checks
        new="$(moodle_release)"
        [ "${old}" != "${new}" ] || fail "release did not change (${new})"
        [ -n "$(plugin_version local_oksitest)" ] || fail "test plugin lost in the upgrade"
        echo "Upgraded ${old} -> ${new}, add-on kept"
        ;;

    keep-removed)
        # Moodle 5.0 removed Chat from core; moodlehq publishes it separately.
        chat_url=https://github.com/moodlehq/moodle-mod_chat/archive/0d29fa11d2c12da5083d3fd21877d91def048fad.tar.gz
        chat_sha=5f44d59de7e0c4f20f24ac35616f9dcc66267714533e5c23f0c9bd61acaab572
        COMPOSE_FILE="${HERE}/compose/mariadb.yaml"
        log "Install with ${IMAGE_OLD:?} and add a Chat activity"
        IMAGE="${IMAGE_OLD}" compose up -d
        wait_healthy
        if [ -z "$(plugin_version mod_chat)" ]; then
            echo "${IMAGE_OLD} has no Chat in core: nothing to test"
            log "PASS: ${SCENARIO}"
            exit 0
        fi
        # shellcheck disable=SC2016 # PHP code, expanded by PHP
        result="$(moodle_eval 'require_once($CFG->dirroot . "/course/lib.php"); \core\session\manager::set_user(get_admin());
            $course = create_course((object) ["fullname" => "Chat", "shortname" => "chat", "category" => 1]);
            create_module((object) ["modulename" => "chat", "course" => $course->id, "section" => 0, "visible" => 1,
                "name" => "Chat", "introeditor" => ["text" => "", "format" => FORMAT_HTML, "itemid" => file_get_unused_draft_itemid()],
                "chattime" => time(), "schedule" => 0, "keepdays" => 0, "studentlogs" => 0]); echo "ok";' 2>&1)" || true
        [ "${result}" = ok ] || fail "could not add a Chat activity: ${result}"
        log "Switch to ${IMAGE:?}: it must stop before Moodle uninstalls Chat"
        compose up -d moodle
        deadline=$(( $(date +%s) + 300 ))
        until log_has 'mod_chat (1 activities)'; do
            [ "$(date +%s)" -lt "${deadline}" ] || fail "the image did not stop for the Chat activity"
            sleep 5
        done
        log_has 'stays up without retrying' || fail "the container is not waiting"
        log "Put moodlehq's Chat in place of the core one, as the message says"
        compose exec -T -u www-data moodle sh -c "set -e; cd \"\$(mktemp -d)\"
            curl -fsSL -o chat.tgz '${chat_url}'; echo '${chat_sha}  chat.tgz' | sha256sum -c - >/dev/null
            tar -xzf chat.tgz; rm -rf /var/www/moodle/mod/chat; mv moodle-mod_chat-* /var/www/moodle/mod/chat"
        compose up -d --force-recreate moodle
        basic_checks
        log_has 'Keeping add-on mod_chat' || fail "Chat was not carried over as an add-on"
        [ "$(plugin_version mod_chat)" = 2024110500 ] || fail "Chat is at version $(plugin_version mod_chat), expected 2024110500"
        # shellcheck disable=SC2016 # PHP code, expanded by PHP
        [ "$(moodle_eval 'echo $DB->count_records("chat"), " ", $DB->count_records("course_modules",
            ["module" => $DB->get_field("modules", "id", ["name" => "chat"])]);')" = "1 1" ] \
            || fail "the Chat activity was lost"
        echo "Chat kept as an add-on on $(moodle_release), its activity intact"
        ;;

    bitnami)
        COMPOSE_FILE="${HERE}/compose/bitnami.yaml"
        log "Install with ${BITNAMI_IMAGE:?}"
        export MOODLE_IMAGE="${BITNAMI_IMAGE}"
        compose up -d
        deadline=$(( $(date +%s) + WAIT_INSTALL ))
        until log_has 'Moodle setup finished'; do
            [ "$(date +%s)" -lt "${deadline}" ] || fail "bitnami/moodle did not finish its setup"
            sleep 10
        done
        sleep 15
        # shellcheck disable=SC2016
        old="$(compose exec -T moodle sh -c 'cat /bitnami/moodle/public/version.php /bitnami/moodle/version.php 2>/dev/null | grep -m1 "^\$release"' || true)"
        echo "Bitnami site: ${old}"
        add_test_plugin /bitnami/moodle daemon:root
        compose exec -T -u daemon moodle \
            php /opt/bitnami/moodle/admin/cli/upgrade.php --non-interactive >/dev/null
        log "Swap the image for ${IMAGE:?}, nothing else"
        export MOODLE_IMAGE="${IMAGE}"
        compose up -d moodle
        basic_checks
        [ -n "$(plugin_version local_oksitest)" ] || fail "test plugin lost in the migration"
        compose exec -T moodle sh -c \
            'test -f /bitnami/moodle/public/local/oksitest/version.php || test -f /bitnami/moodle/local/oksitest/version.php' \
            || fail "test plugin code missing"
        # shellcheck disable=SC2016 # PHP code, expanded by PHP
        leftover="$(moodle_eval 'foreach (core_plugin_manager::instance()->get_plugins() as $t => $ps) { foreach ($ps as $n => $p) {
            if ($p->get_status() === core_plugin_manager::PLUGIN_STATUS_DELETE) { echo "{$t}_{$n} "; } } }')"
        case " ${leftover}" in
            *" block_"*|*" mod_"*) fail "unused removed plugins left registered: ${leftover}" ;;
        esac
        echo "Removed standard plugins still registered: ${leftover:-none}"
        # The self-signed certificate for Bitnami's port 8443 is a server
        # certificate, not a CA one (Apache warns about those).
        cert="$(compose exec -T moodle openssl x509 -in /bitnami/moodledata/oksigenia/tls/tls.crt -noout -text)"
        grep -q 'CA:FALSE' <<< "${cert}" || fail "the self-signed certificate is not marked CA:FALSE"
        echo "Migrated from ${BITNAMI_IMAGE} to $(moodle_release), add-on kept"
        ;;

    *)
        echo "unknown scenario: ${SCENARIO}" >&2
        exit 2
        ;;
esac

log "PASS: ${SCENARIO}"

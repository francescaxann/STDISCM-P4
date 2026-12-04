#!/usr/bin/env bash
# P4 video demo helper. Prints every command before running it, pauses between steps.
# Usage: ./demo.sh <prep|cert|reset|status|v1|v2|v3|v4|v5|v6|v7|v8|v9>
set -u
cd "$(dirname "$0")"

SITE="https://localhost:8443"
B="$(tput bold 2>/dev/null || true)"; D="$(tput dim 2>/dev/null || true)"; R="$(tput sgr0 2>/dev/null || true)"

run()   { echo; echo "${B}\$ $*${R}"; "$@"; }
note()  { echo; echo "${D}# $*${R}"; }
pause() { echo; read -r -p "${D}  -> $1   [Enter]${R}" _; }

wait_site() {
  printf "%s" "${D}waiting for $SITE ${R}"
  for _ in $(seq 1 60); do
    if curl -sk -o /dev/null "$SITE/login"; then echo "${D}ready${R}"; return 0; fi
    printf "."; sleep 1
  done
  echo; echo "Site not reachable after 60s. Check: docker compose logs view-node"; exit 1
}

wait_healthy() {  # $1 = container name (db-primary / db-replica)
  printf "%s" "${D}waiting for $1 to be healthy ${R}"
  for _ in $(seq 1 90); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = "healthy" ] && { echo "${D}ok${R}"; return 0; }
    printf "."; sleep 1
  done
  echo; echo "$1 not healthy after 90s"; exit 1
}

sql_primary() { run docker compose exec -T db-primary psql -U postgres -d enrollment -c "$1"; }
sql_replica() { run docker compose exec -T db-replica psql -U postgres -d enrollment -c "$1"; }

stop_start() {  # $1 = service, $2 = what to show while it is down
  pause "Show the app working normally"
  run docker compose stop "$1"
  pause "$2"
  run docker compose start "$1"
  sleep 3
  pause "Refresh: the feature is back"
}

case "${1:-}" in
  prep)  # one-time, before recording: fresh build + both test suites + clean data
    run docker compose down -v
    run docker compose build base-node
    run docker compose up -d --build
    wait_site
    run ./smoke_test.sh && run ./fault_test.sh
    note "Tests done. Resetting data so the recording starts clean."
    "$0" reset
    ;;

  cert)  # trust the self-signed cert on this Mac (asks for your password)
    run docker compose cp view-node:/app/view-node/certs/server.crt ./enrollment-local.crt
    run sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ./enrollment-local.crt
    note "Quit and reopen Chrome, then open $SITE"
    ;;

  reset)  # fresh database, no rebuild (use between takes)
    run docker compose down -v
    run docker compose up -d
    wait_healthy db-primary; wait_healthy db-replica; wait_site
    note "Clean state: student has previous grades CS100 A, MATH101 B+ (past, closed courses); CS101 3 slots, CS201 2, NET301 1"
    ;;

  status)
    run docker compose ps --format "table {{.Service}}\t{{.Status}}\t{{.Ports}}"
    note "Each node has its own IP on the private network:"
    docker inspect -f '{{.Name}}  {{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' $(docker compose ps -q) | sed 's#^/##' | sort -t' ' -k3
    ;;

  v1)
    "$0" status
    pause "Browser: log in as student, open Courses, then Grades, then Receipts"
    pause "Click Logout, then press Back and refresh: you land on Sign in"
    ;;

  v2)
    pause "Student: open Courses. All three courses show with their open slots"
    ;;

  v3)
    sql_primary "SELECT code, slots_available FROM courses ORDER BY id;"
    pause "Student: Enroll in CS101 -> 'Enrolled successfully' (slots 3 -> 2)"
    pause "Click Enroll on CS101 again -> 'Already enrolled'"
    pause "Enroll in NET301 (last slot) -> it disappears from the list"
    sql_primary "SELECT code, slots_available FROM courses ORDER BY id;"
    ;;

  v4)
    pause "Student: open Grades -> previous grades CS100 A, MATH101 B+ (and any new grades)"
    ;;

  v5)
    pause "Faculty (Incognito): log in, open Grades, pick 'student', course 3, grade A -> 'Grade saved'"
    pause "Same form, course 2 -> 'Student is not enrolled in this course'"
    pause "Student window: refresh Grades -> NET301 A appears"
    ;;

  v6)
    note "auth-node: existing sessions keep working, new logins fail"
    pause "Incognito: click Logout (so we can try a fresh login while auth is down)"
    run docker compose stop auth-node
    pause "Student window: refresh Courses/Grades (still works). Incognito: log in as faculty -> 'Authentication service unavailable'"
    run docker compose start auth-node
    sleep 3
    pause "Incognito: log in as faculty again -> works"
    note "course-node"
    stop_start course-node "Courses shows 'Unavailable'. Grades and Receipts still work"
    note "grade-node"
    stop_start grade-node "Grades shows 'Unavailable'. Courses and enroll still work"
    note "audit-node"
    stop_start audit-node "Receipts shows 'Unavailable'. Enroll in CS201 still says 'Enrolled successfully'"
    ;;

  v7)
    note "The replica is a live copy of the primary"
    sql_replica "SELECT pg_is_in_recovery() AS is_replica;"
    sql_replica "SELECT c.code, g.grade FROM grades g JOIN courses c ON c.id = g.course_id ORDER BY c.id;"
    note "Replica down: nothing visible breaks"
    pause "Show Courses and Grades working"
    run docker compose stop db-replica
    pause "Refresh Courses and Grades: still work (reads fall back to the primary)"
    run docker compose start db-replica
    wait_healthy db-replica
    note "Primary down: reads still work from the replica, writes stop"
    run docker compose stop db-primary
    pause "Courses and Grades still load (give each page ~5 s). Enroll in CS101 -> 'Course service unavailable'"
    echo
    read -r -p "Show failover now (promote the replica)? This must be the LAST thing you record. [y/N] " ans
    if [ "$ans" = "y" ] || [ "$ans" = "Y" ]; then
      run docker compose exec -T db-replica psql -U postgres -c "SELECT pg_promote();"
      sleep 3
      note "The replica is now the primary: not in recovery any more, and it accepts writes"
      sql_replica "SELECT pg_is_in_recovery() AS is_replica;"
      sql_replica "INSERT INTO audit_log(event_type, details) VALUES ('FAILOVER', 'write on promoted replica') RETURNING id, event_type;"
      note "App writes can time out while the nodes reconnect to the new primary; the terminal proof above is the reliable demo."
      note "Do NOT start db-primary now. Run ./demo.sh reset before the next take."
    else
      run docker compose start db-primary
      wait_healthy db-primary
      sleep 2
      pause "Enroll in CS101 again -> 'Already enrolled' (the database is reachable again)"
    fi
    ;;

  v8)
    sql_primary "SELECT id, course_id, status, details FROM receipts ORDER BY id;"
    note "Receipts above were created automatically by course-node on each enrollment (gRPC)"
    pause "Student: open Receipts. Create one (course 1, any details)"
    pause "Update its status/details -> 'Receipt updated'"
    pause "Delete it -> 'Receipt deleted'"
    stop_start audit-node "Receipts shows 'Unavailable'; Courses and Grades still work"
    ;;

  v9)
    Q="SELECT client_addr, state, count(*) AS connections FROM pg_stat_activity WHERE datname = 'enrollment' AND client_addr IS NOT NULL GROUP BY 1, 2 ORDER BY 1;"
    note "172.28.0.20 auth, .21 course, .22 grade, .23 audit"
    sql_primary "$Q"
    pause "Click around the site: Courses, Grades, Receipts, a few refreshes"
    sql_primary "$Q"
    note "Same small set of connections, reused, not one per request"
    ;;

  *)
    echo "Usage: ./demo.sh <prep|cert|reset|status|v1|v2|v3|v4|v5|v6|v7|v8|v9>"
    exit 1
    ;;
esac

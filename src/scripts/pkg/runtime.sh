# Sourced by package scripts and the project-local native lifecycle check.
# All production callers supply a fixed absolute /Applications path.
@@lower@@_processes() {
    /bin/ps -ww -axo pid=,uid=,comm= | /usr/bin/awk -v executable="$1/Contents/MacOS/@@stem@@Agent" '
        { pid=$1; uid=$2; sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "");
          if ($0 == executable) print pid, uid }'
}
@@lower@@_stop() {
    app=$1
    limit=${2:-20}
    # TERM targets only the installed executable, never other builds/name matches.
    # The GUI handles TERM through the same cleanup path as a normal exit.
    for pid in $(@@lower@@_processes "$app" | /usr/bin/awk '{print $1}'); do
        if @@lower@@_processes "$app" | /usr/bin/awk -v pid="$pid" '$1 == pid { found=1 } END { exit !found }'; then
            /bin/kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    elapsed=0
    while [ -n "$(@@lower@@_processes "$app")" ]; do
        if [ "$elapsed" -ge "$limit" ]; then
            echo '@@name@@ did not stop; refusing to replace a running client.' >&2
            return 1
        fi
        /bin/sleep 1
        elapsed=$((elapsed + 1))
    done
}

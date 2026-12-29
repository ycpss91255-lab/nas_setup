load ../../onboard/test/helper
common_teardown() { [ -z "${T:-}" ] || rm -rf "$T"; }

make_socket() {
    rm -f "$1"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' "$1"
    chown root:docker "$1"; chmod 660 "$1"
}
socket_systemctl() {
    stub systemctl 'case "$*" in *"-p Listen"*) [ -n "${FAKE_NO_LISTEN:-}" ] || echo "/run/docker.sock (Stream)" ;; *"-p DropInPaths"*) echo "${FAKE_DROPIN_PATHS:-}" ;; daemon-reload) exit "${FAKE_RELOAD_RC:-0}" ;; esac; exit 0'
}

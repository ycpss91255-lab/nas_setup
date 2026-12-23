load ../../onboard/test/helper

make_socket() {
    rm -f "$1"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' "$1"
    chown root:docker "$1"; chmod 660 "$1"
}
socket_systemctl() {
    stub systemctl 'case "$*" in *"-p Listen"*) echo "/run/docker.sock (Stream)" ;; esac; exit 0'
}

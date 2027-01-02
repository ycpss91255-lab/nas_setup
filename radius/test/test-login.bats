#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    cd "$T"
    mkdir test
    cp "$BATS_TEST_DIRNAME/../test-login.sh" .
    echo 'FROM scratch' > test/Dockerfile
    echo ca > ca.pem
    unset RADIUS_TOOLS_IMAGE
    export PATH="$PWD:$PATH"
    cat > docker <<'EOF'
#!/usr/bin/env bash
case "$1" in
    image) [ "$2" = inspect ] && [ -f "$3" ] ;;
    build) echo "$4" >> builds; touch "$4" ;;
    run)
        cat >/dev/null
        while [ "$1" != --entrypoint ]; do shift || exit 1; done
        echo "$3" >> runs
        [ -f "$3" ] ;;
    *) exit 1 ;;
esac
EOF
    chmod +x docker
}

teardown() { rm -rf "$T"; }

login() {
    bash test-login.sh --server 192.0.2.1 --user alice <<< $'secret\npassword'
}

@test "本機已有測試映像檔就直接用" {
    touch "nas-setup-radius-tools:$(cksum < test/Dockerfile | cut -d' ' -f1)"
    login
    [ ! -e builds ]
}

@test "沒有映像檔只建立一次，Dockerfile 內容改了就換 tag" {
    login
    login
    [ "$(wc -l < builds)" -eq 1 ]
    echo 'ENV VERSION=2' >> test/Dockerfile
    login
    [ "$(wc -l < builds)" -eq 2 ]
    [ "$(sort -u builds | wc -l)" -eq 2 ]
}

@test "指定 RADIUS_TOOLS_IMAGE 也只在本機沒有時建立" {
    export RADIUS_TOOLS_IMAGE=custom:tools
    login
    login
    [ "$(cat builds)" = custom:tools ]
    [ "$(cat runs)" = $'custom:tools\ncustom:tools' ]
}

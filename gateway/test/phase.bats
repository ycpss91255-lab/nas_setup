@test "第二階段假路由器、順序、離線與監控" {
    cd "$BATS_TEST_TMPDIR"
    PYTHONPATH="$BATS_TEST_DIRNAME/.." python3 "$BATS_TEST_DIRNAME/phase.py"
}

@test "切換與回復預覽不用密碼" {
    cd "$BATS_TEST_DIRNAME/.."
    sed 's|^NAS_CACERT=.*|NAS_CACERT=/etc/hosts|' cutover.conf.example > "$BATS_TEST_TMPDIR/conf"
    for action in cutover rollback; do
        ./cutover.sh --config "$BATS_TEST_TMPDIR/conf" "$action" --dry-run
    done
    install -m 600 corp-nets.csv.example "$BATS_TEST_TMPDIR/nets.csv"
    sed "s|^CORP_NETS_FILE=.*|CORP_NETS_FILE=$BATS_TEST_TMPDIR/nets.csv|" corp-routes.conf.example > "$BATS_TEST_TMPDIR/routes"
    ./corp-routes.sh --config "$BATS_TEST_TMPDIR/routes" sync --dry-run | grep -F 198.51.100.0/24
}

@test "切換交易與還原" {
    PYTHONPATH="$BATS_TEST_DIRNAME/.." python3 "$BATS_TEST_DIRNAME/transaction.py"
}

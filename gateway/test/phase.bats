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
    ./corp-routes.sh --config corp-routes.conf.example sync --dry-run
}

@test "切換交易與還原" {
    PYTHONPATH="$BATS_TEST_DIRNAME/.." python3 "$BATS_TEST_DIRNAME/transaction.py"
}

@test "跳板機切換與還原" {
    cd "$BATS_TEST_TMPDIR"
    PYTHONPATH="$BATS_TEST_DIRNAME/.." python3 "$BATS_TEST_DIRNAME/jump_gateway_test.py"
}

@test "預覽不用權限或密碼" {
    cd "$BATS_TEST_DIRNAME/.."
    ./jump-gateway.sh --config jump-gateway.conf.example apply --dry-run
}

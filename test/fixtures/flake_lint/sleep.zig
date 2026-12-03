test "z" {
    std.Thread.sleep(100 * std.time.ns_per_ms);
    const p = "/tmp/fixed";
    std.Thread.sleep(1); // flake-ok: backoff under test
}

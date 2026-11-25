// CANARY: REQ=REQ-SONNY-6331; FEATURE="Unified server password policy"; ASPECT=ExecutorRegression; STATUS=IMPL; TEST=tests/test_sonny6331_password_policy.zig; OWNER=security; UPDATED=2026-11-11
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const Harness = @import("support/auth_procedure_harness.zig").Harness;
const original = "Correct Horse Battery Staple";

fn create(h: *Harness) !void {
    var result = try h.run("CREATE USER policy_user SET PASSWORD '" ++ original ++ "' ROLE user", .Admin, "operator");
    defer result.deinit(h.arena.allocator());
    _ = try geode.user_management.authenticate("policy_user", original);
}

test "SONNY-6331 CREATE USER and procedure enforce the documented passphrase policy" {
    var h = try Harness.init();
    defer h.deinit();
    try testing.expectError(error.PasswordTooShort, h.run("CREATE USER weak_user SET PASSWORD 'Alice123!' ROLE user", .Admin, "operator"));
    try testing.expect(geode.user_management.getUser("weak_user") == null);
    try testing.expectError(error.PasswordNotPassphrase, h.run("CALL geode.auth.user_create('weak_user', 'Supercalifragilistic123', '', 'user')", .Admin, "operator"));
    try testing.expectError(error.PasswordMissingUppercase, h.run("CREATE USER weak_user SET PASSWORD 'correct horse battery staple' ROLE user", .Admin, "operator"));
    try create(&h);
}

test "SONNY-6331 ALTER USER and reset reject weak passwords without changing authentication" {
    var h = try Harness.init();
    defer h.deinit();
    try create(&h);
    try testing.expectError(error.PasswordTooShort, h.run("ALTER USER policy_user SET PASSWORD 'short'", .Admin, "operator"));
    _ = try geode.user_management.authenticate("policy_user", original);
    try testing.expectError(error.PasswordTooShort, h.run("CALL geode.auth.user_reset_password('policy_user', '')", .Admin, "operator"));
    _ = try geode.user_management.authenticate("policy_user", original);
    var changed = try h.run("ALTER USER policy_user SET PASSWORD 'Different Horse Battery Staple'", .Admin, "operator");
    defer changed.deinit(h.arena.allocator());
    _ = try geode.user_management.authenticate("policy_user", "Different Horse Battery Staple");
}

test "SONNY-6331 password-change procedure uses the same policy" {
    var h = try Harness.init();
    defer h.deinit();
    try create(&h);
    try testing.expectError(error.PasswordTooShort, h.run("CALL geode.auth.user_change_password('policy_user', '" ++ original ++ "', '')", .Admin, "policy_user"));
    _ = try geode.user_management.authenticate("policy_user", original);
    try testing.expectError(error.PasswordMissingLowercase, h.run("CALL geode.auth.user_change_password('policy_user', '" ++ original ++ "', 'UPPERCASE HORSE BATTERY STAPLE')", .Admin, "policy_user"));
    var changed = try h.run("CALL geode.auth.user_change_password('policy_user', '" ++ original ++ "', 'Different Horse Battery Staple')", .Admin, "policy_user");
    defer changed.deinit(h.arena.allocator());
    _ = try geode.user_management.authenticate("policy_user", "Different Horse Battery Staple");
}

test "SONNY-6331 policy diagnostics describe configured limits without echoing the candidate" {
    var policy = geode.auth.PasswordPolicy.geodeSecure();
    policy.min_length = 40;
    const short = policy.validate("Secret Candidate") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, short.message(), "40") != null);
    try testing.expect(std.mem.indexOf(u8, short.message(), "Secret Candidate") == null);
    policy.min_length = 20;
    policy.min_words = 5;
    const words = policy.validate(original) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, words.message(), "5 words") != null);
}

test "SONNY-6331 generated credentials satisfy both default and strengthened policy" {
    var policy = geode.auth.PasswordPolicy.geodeSecure();
    const first = try policy.generate(testing.allocator);
    defer testing.allocator.free(first);
    const second = try policy.generate(testing.allocator);
    defer testing.allocator.free(second);
    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expect(policy.validate(first) == null);
    try testing.expect(policy.validate(second) == null);
    policy.min_length = 200;
    policy.min_words = 6;
    const strengthened = try policy.generate(testing.allocator);
    defer testing.allocator.free(strengthened);
    try testing.expect(policy.validate(strengthened) == null);
    try testing.expect(strengthened.len >= 200);
    policy.min_length = 20;
    policy.min_words = 128;
    const many_words = try policy.generate(testing.allocator);
    defer testing.allocator.free(many_words);
    try testing.expect(policy.validate(many_words) == null);
}

test "SONNY-6331 rejection owns its diagnostic across later validations and copies" {
    var policy = geode.auth.PasswordPolicy.geodeSecure();
    policy.min_length = 40;
    const original_failure = policy.validate("Private Candidate") orelse return error.TestUnexpectedResult;
    const copied_failure = original_failure;
    policy.min_length = 60;
    _ = policy.validate("Another Private Candidate");
    try testing.expectEqualStrings("Password too short (minimum 40 characters)", copied_failure.message());
    try testing.expect(std.mem.indexOf(u8, copied_failure.message(), "Private") == null);
}

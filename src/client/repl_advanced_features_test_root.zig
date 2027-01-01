//! Root of the REPL advanced-feature tests, one directory up from them: the
//! pager they test imports `../output_text.zig`.
test {
    _ = @import("repl/test_repl_advanced_features.zig");
}

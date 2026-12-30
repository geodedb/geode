//! Load evaluator tests with the same graph types as their RLS bridge.
pub const graph_store = @import("graph_store.zig");
pub const value_types = @import("value_types.zig");

test {
    _ = @import("eval.zig");
}

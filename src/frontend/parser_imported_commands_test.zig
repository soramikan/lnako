const std = @import("std");
const ast = @import("ast.zig");
const parser_mod = @import("parser.zig");

test "取り込み先の公開関数を条件の既知名として解決する" {
    const imported_commands = [_][]const u8{ "判定", "ライブラリ__判定" };
    const cases = [_]struct { source: []const u8, negated: bool, name: []const u8 }{
        .{ .source = "A=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", .negated = false, .name = "判定" },
        .{ .source = "A=3\nもしAが判定でなければ「T」と表示。違えば「F」と表示\n", .negated = true, .name = "判定" },
        .{ .source = "A=3\nもし(Aが判定)ならば「T」と表示。違えば「F」と表示\n", .negated = false, .name = "判定" },
        .{ .source = "A=3\nもしAがライブラリ__判定ならば「T」と表示。違えば「F」と表示\n", .negated = false, .name = "ライブラリ__判定" },
        .{ .source = "A=3\nもし判定(A)ならば「T」と表示。違えば「F」と表示\n", .negated = false, .name = "判定" },
    };
    for (cases) |case| {
        var result = try parser_mod.parseWithMode(std.testing.allocator, case.source, "imported-command.nako3", .{ .imported_commands = &imported_commands });
        defer result.deinit();
        try std.testing.expect(result.succeeded());
        const if_statement = findIf(result.root.?) orelse return error.MissingIfStatement;
        const condition = if_statement.children[0];
        const call = if (case.negated) condition.children[0] else condition;
        if (case.negated) {
            try std.testing.expectEqual(ast.Kind.unary_operator, condition.kind);
            try std.testing.expectEqualStrings("not", condition.operator);
        }
        try std.testing.expectEqual(ast.Kind.function_call, call.kind);
        try std.testing.expectEqualStrings(case.name, call.name);
        try std.testing.expectEqual(@as(usize, 1), call.children.len);
        try std.testing.expectEqualStrings("A", call.children[0].value);
    }
}

test "取り込み先の公開関数を「もし」省略の条件文として解決する" {
    const imported_commands = [_][]const u8{"判定"};
    var result = try parser_mod.parseWithMode(std.testing.allocator, "A=3\nAが判定ならば「T」と表示。違えば「F」と表示\n", "imported-command-implicit.nako3", .{ .imported_commands = &imported_commands });
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const if_statement = findIf(result.root.?) orelse return error.MissingIfStatement;
    const condition = if_statement.children[0];
    try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
    try std.testing.expectEqualStrings("判定", condition.name);
}

test "取り込み先の公開関数が無ければAがBを等価比較として保つ" {
    var result = try parser_mod.parse(std.testing.allocator, "A=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", "imported-command-eq.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const if_statement = findIf(result.root.?) orelse return error.MissingIfStatement;
    const condition = if_statement.children[0];
    try std.testing.expectEqual(ast.Kind.binary_operator, condition.kind);
    try std.testing.expectEqualStrings("eq", condition.operator);
}

fn findIf(root: *ast.Node) ?*ast.Node {
    for (root.children) |child| if (child.kind == .if_statement) return child;
    return null;
}

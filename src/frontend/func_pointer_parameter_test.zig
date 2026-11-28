//! `{関数}`仮引数（Issue #303）の構文解析テスト。
//! 既存のparser_test.zigが80KBを超えるため、追加分をこのファイルへ分離する。

const std = @import("std");
const ast = @import("ast.zig");
const diagnostic = @import("diagnostic.zig");
const parser_mod = @import("parser.zig");

const parse = parser_mod.parse;

test "仮引数の『{関数}』指定を初出の引数へ記録する" {
    // 公式`preDefineFunc`は`{関数}`直後の仮引数名を`func_pointer`として
    // 記録し、助詞候補の区切りを挟んでも次の名前へ掛ける。
    const cases = [_][]const u8{
        "●呼出({関数}Fを|Fで)\nF(3)で戻る\nここまで。\n",
        "●呼出({関数}|Fを|Fで)\nF(3)で戻る\nここまで。\n",
        "●呼出({関数},Fを|Fで)\nF(3)で戻る\nここまで。\n",
    };
    for (cases) |source| {
        var result = try parse(std.testing.allocator, source, "func-pointer-arg.nako3");
        defer result.deinit();
        try std.testing.expect(result.succeeded());
        const function = try firstFunctionDefinition(result.root.?);
        try std.testing.expectEqual(@as(usize, 1), function.arguments.len);
        try std.testing.expectEqualStrings("F", function.arguments[0].name);
        try std.testing.expectEqualStrings("を|で", function.arguments[0].josi);
        try std.testing.expect(function.arguments[0].function_pointer);
    }
}

test "仮引数の『{関数}』は同じ名前の初出にだけ掛かる" {
    // 公式は名前ごとに初出のトークンだけを関数参照として登録するため、
    // 2回目の出現に付けた`{関数}`は効かない。
    var result = try parse(std.testing.allocator, "●呼出(Fを|{関数}Fで)\nF(3)で戻る\nここまで。\n", "func-pointer-second.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const function = try firstFunctionDefinition(result.root.?);
    try std.testing.expectEqual(@as(usize, 1), function.arguments.len);
    try std.testing.expectEqualStrings("F", function.arguments[0].name);
    try std.testing.expect(!function.arguments[0].function_pointer);
}

test "引数定義の連続する『||』を演算子名として受理しない" {
    // cnako 3.7.24は`||`トークンを仮引数名として登録するが、これは
    // 演算子の取り違えであり仕様として受理しない（既知のcnako側の癖）。
    var result = try parse(std.testing.allocator, "●試験(Aに||Bを|Aへ)\n[A,B]で戻る\nここまで。\n", "arg-twopipes.nako3");
    defer result.deinit();
    try std.testing.expect(!result.succeeded());
    try std.testing.expectEqual(diagnostic.Code.expected_token, result.diagnostics[0].code);
    try std.testing.expectEqualStrings("引数名が必要です", result.diagnostics[0].message);
}

fn firstFunctionDefinition(root: *ast.Node) !*ast.Node {
    for (root.children) |child| if (child.kind == .function_definition) return child;
    return error.MissingFunctionDefinition;
}

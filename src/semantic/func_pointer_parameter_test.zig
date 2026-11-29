//! `{関数}`仮引数（Issue #303）の意味解析テスト。
//! 既存のanalyzer_test.zigが80KBを超えるため、追加分をこのファイルへ分離する。

const std = @import("std");
const ast = @import("../frontend/ast.zig");
const diagnostic = @import("../frontend/diagnostic.zig");
const parser = @import("../frontend/parser.zig");
const analyzer = @import("analyzer.zig");

const function_source =
    "●(Xを)倍算とは\n" ++
    "(X*2)で戻る\n" ++
    "ここまで\n" ++
    "●呼出({関数}Fを|Fで)とは\n" ++
    "F(3)で戻る\n" ++
    "ここまで\n";

test "『{関数}』仮引数は裸の関数名を関数参照として印付ける" {
    var parsed = try parser.parse(std.testing.allocator, function_source ++ "倍算を呼出して表示\n", "func-pointer.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer.nako3");
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    const symbol = try functionSymbol(&program, "呼出");
    try std.testing.expectEqual(@as(usize, 1), symbol.parameter_function_pointer.len);
    try std.testing.expect(symbol.parameter_function_pointer[0]);
    try std.testing.expectEqualStrings("F", symbol.parameter_names[0]);
    const flagged = try singleFlaggedArgument(std.testing.allocator, parsed.root.?);
    try std.testing.expectEqualStrings("倍算", flagged.node.value);
    try std.testing.expect(!flagged.value_reference);
}

test "『{関数}』仮引数の裸の動的命令名は配送先とフォールバックへ束縛する" {
    const source = function_source ++ "外部倍算を呼出して表示\n";
    var parsed = try parser.parse(std.testing.allocator, source, "func-pointer-dynamic.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyzeModules(std.testing.allocator, &.{.{
        .name = "main",
        .path = "func-pointer-dynamic.nako3",
        .root = parsed.root.?,
        .dynamic_command_aliases = &.{
            .{ .source_namespace = "外部倍算", .dispatch_namespace = "先発__外部倍算", .exact = true },
            .{ .source_namespace = "外部倍算", .dispatch_namespace = "後発__外部倍算", .import_position = 1, .exact = true },
        },
    }});
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    const flagged = try singleFlaggedArgument(std.testing.allocator, parsed.root.?);
    try std.testing.expectEqual(ast.Kind.word, flagged.node.kind);
    try std.testing.expect(!flagged.value_reference);
    for (program.bindings) |binding| {
        if (binding.node != flagged.node) continue;
        try std.testing.expectEqual(analyzer.BindingKind.builtin, binding.kind);
        try std.testing.expect(binding.dynamic_builtin);
        try std.testing.expect(binding.symbol == null);
        try std.testing.expectEqualStrings("後発__外部倍算", binding.resolved_name);
        try std.testing.expectEqual(@as(usize, 1), binding.fallback_names.len);
        try std.testing.expectEqualStrings("先発__外部倍算", binding.fallback_names[0]);
        return;
    }
    return error.MissingDynamicFunctionBinding;
}

test "マーカーなしの仮引数は関数参照メタデータを持たない" {
    var parsed = try parser.parse(std.testing.allocator, "●呼出(Fを)\nF(3)で戻る\nここまで\n呼出(1)\n", "plain-parameter.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "plain-parameter.nako3");
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    const symbol = try functionSymbol(&program, "呼出");
    try std.testing.expectEqual(@as(usize, 0), symbol.parameter_function_pointer.len);
    try std.testing.expectEqual(@as(usize, 0), symbol.parameter_names.len);
}

test "同名関数の再定義は仮引数の関数参照メタデータを引き継がない" {
    // 公式は同名関数の後勝ち定義をfunclistへ上書きする。シンボルIDを共有
    // するlnakoも、2回目の定義がマーカーなしなら参照渡し情報を消す。
    const source =
        "●呼出({関数}Fを)とは\n" ++
        "F(3)で戻る\n" ++
        "ここまで\n" ++
        "●呼出(Xを)とは\n" ++
        "Xで戻る\n" ++
        "ここまで\n" ++
        "3を呼出して表示\n";
    var parsed = try parser.parse(std.testing.allocator, source, "func-pointer-duplicate.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-duplicate.nako3");
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    const symbol = try functionSymbol(&program, "呼出");
    try std.testing.expectEqual(@as(usize, 0), symbol.parameter_function_pointer.len);
    try std.testing.expectEqual(@as(usize, 0), symbol.parameter_names.len);
}

test "『{関数}』仮引数のC風呼出しは呼出し先が変数なら値を読む" {
    const source = function_source ++ "G={関数}倍算\nG(1)を呼出して表示\n";
    var parsed = try parser.parse(std.testing.allocator, source, "func-pointer-variable.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-variable.nako3");
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    const flagged = try singleFlaggedArgument(std.testing.allocator, parsed.root.?);
    try std.testing.expectEqualStrings("G", flagged.node.name);
    try std.testing.expect(flagged.value_reference);
    var reference = false;
    for (program.bindings) |binding| {
        if (binding.node == flagged.node and binding.kind == .reference and std.mem.endsWith(u8, binding.resolved_name, "G")) reference = true;
    }
    try std.testing.expect(reference);
}

test "『{関数}』仮引数の裸の変数は関数参照として拒否する" {
    const source = function_source ++ "G={関数}倍算\nGを呼出して表示\n";
    var parsed = try parser.parse(std.testing.allocator, source, "func-pointer-variable-bare.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-variable-bare.nako3");
    defer program.deinit();
    try std.testing.expect(!program.succeeded());
    try std.testing.expectEqual(diagnostic.Code.invalid_function_pointer, program.diagnostics[0].code);
}

test "『{関数}』仮引数のC風呼出しは実引数式を解決しない" {
    // 公式は関数参照へ置換した呼出しのblocksを評価しないため、
    // 未定義の内側呼出しや副作用を診断・実行しない。
    const source = function_source ++ "倍算(ない関数())を呼出して表示\n";
    var parsed = try parser.parse(std.testing.allocator, source, "func-pointer-discard.nako3");
    defer parsed.deinit();
    try std.testing.expect(parsed.succeeded());
    var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-discard.nako3");
    defer program.deinit();
    try std.testing.expect(program.succeeded());
}

test "『{関数}』仮引数のC風呼出しでも既知関数の引数個数は検査する" {
    const cases = [_]struct { source: []const u8, line: usize }{
        .{ .source = function_source ++ "倍算(倍算())を呼出して表示\n", .line = 6 },
        .{ .source = function_source ++ "倍算(INT())を呼出して表示\n", .line = 6 },
    };
    for (cases) |case| {
        var parsed = try parser.parse(std.testing.allocator, case.source, "func-pointer-arity.nako3");
        defer parsed.deinit();
        try std.testing.expect(parsed.succeeded());
        var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-arity.nako3");
        defer program.deinit();
        try std.testing.expect(!program.succeeded());
        try std.testing.expectEqual(diagnostic.Code.invalid_argument_count, program.diagnostics[0].code);
        try std.testing.expectEqual(case.line, program.diagnostics[0].span.line);
    }
}

test "『{関数}』仮引数の助詞呼出しは関数参照以外を拒否する" {
    const cases = [_]struct { source: []const u8, line: usize }{
        .{ .source = function_source ++ "{関数}倍算で呼出して表示\n", .line = 6 },
        .{ .source = "●呼出({関数}Fを|Fで)とは\nF(3)で戻る\nここまで\nX=1\nXを呼出して表示\n", .line = 4 },
    };
    for (cases) |case| {
        var parsed = try parser.parse(std.testing.allocator, case.source, "func-pointer-invalid.nako3");
        defer parsed.deinit();
        try std.testing.expect(parsed.succeeded());
        var program = try analyzer.analyze(std.testing.allocator, parsed.root.?, "func-pointer-invalid.nako3");
        defer program.deinit();
        try std.testing.expect(!program.succeeded());
        try std.testing.expectEqual(diagnostic.Code.invalid_function_pointer, program.diagnostics[0].code);
        try std.testing.expectEqual(case.line, program.diagnostics[0].span.line);
        try std.testing.expectEqualStrings("関数『呼出』の引数『F』には関数オブジェクトが必要です。", program.diagnostics[0].message);
    }
}

const FlaggedArgument = struct { node: *ast.Node, value_reference: bool };

fn singleFlaggedArgument(allocator: std.mem.Allocator, root: *ast.Node) !FlaggedArgument {
    var found: std.ArrayList(FlaggedArgument) = .empty;
    defer found.deinit(allocator);
    try collectFlaggedArguments(allocator, root, &found);
    if (found.items.len != 1) return error.UnexpectedFunctionPointerArgumentCount;
    return found.items[0];
}

fn collectFlaggedArguments(allocator: std.mem.Allocator, node: *ast.Node, output: *std.ArrayList(FlaggedArgument)) !void {
    if (node.function_pointer_argument)
        try output.append(allocator, .{ .node = node, .value_reference = node.function_pointer_value });
    for (node.children) |child| try collectFlaggedArguments(allocator, child, output);
}

fn functionSymbol(program: *const analyzer.Program, name: []const u8) !analyzer.Symbol {
    for (program.bindings) |binding| {
        if (binding.node.kind == .function_definition and std.mem.eql(u8, binding.name, name) and binding.symbol != null)
            return program.symbols[binding.symbol.?];
    }
    return error.MissingFunctionSymbol;
}

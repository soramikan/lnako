const std = @import("std");
const ast = @import("ast.zig");
const diagnostic = @import("diagnostic.zig");
const parser_mod = @import("parser.zig");

const parse = parser_mod.parse;

/// 最初に見つかった指定種別のノードを返す（深さ優先）。
fn findFirst(node: *ast.Node, kind: ast.Kind) ?*ast.Node {
    if (node.kind == kind) return node;
    for (node.children) |child| {
        if (findFirst(child, kind)) |found| return found;
    }
    return null;
}

/// 先頭の子が指定種別である入れ子blockを返す（範囲オブジェクト展開や
/// 連文のまとめを、ルートのblockと区別して取り出す）。
fn findNestedBlock(root: *ast.Node, first_kind: ast.Kind) ?*ast.Node {
    for (root.children) |child| {
        if (child.kind == .block and child.children.len >= 2 and child.children[0].kind == first_kind)
            return child;
    }
    return null;
}

fn expectCall(node: *ast.Node, name: []const u8) !*ast.Node {
    try std.testing.expectEqual(ast.Kind.function_call, node.kind);
    try std.testing.expectEqualStrings(name, node.name);
    return node;
}

fn expectBinary(node: *ast.Node, operator: []const u8, josi: []const u8) !*ast.Node {
    try std.testing.expectEqual(ast.Kind.binary_operator, node.kind);
    try std.testing.expectEqualStrings(operator, node.operator);
    try std.testing.expectEqualStrings(josi, node.josi);
    return node;
}

test "助詞呼出しの演算結果を回数にする" {
    // Issue #301: `Aの要素数-1回`は公式`yCall`が`yGetArgOperator`で
    // `要素数(A)-1`を回数にする。以前は『Aの』がループ引数として
    // 一括消費され、未解決の単語になっていた。
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nAの要素数-1回\n「x」を表示\nここまで\n", "loop-count-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .repeat_times) orelse return error.MissingRepeatTimes;
    const count = try expectBinary(repeat.children[0], "-", "");
    const call = try expectCall(count.children[0], "要素数");
    try std.testing.expectEqual(@as(usize, 1), call.children.len);
    try std.testing.expectEqual(ast.Kind.word, call.children[0].kind);
    try std.testing.expectEqualStrings("A", call.children[0].value);
    try std.testing.expectEqualStrings("の", call.children[0].josi);
}

test "範囲繰り返しの終了値に助詞呼出しの演算結果を使う" {
    // Issue #301: 公式`yCallFunc`は`要素数`の助詞スロット『の』だけを
    // 取り出し、ループ変数『Iを』と開始値『0から』はスタックへ残す。
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIを0からAの要素数-1まで繰り返す\nIを表示\nここまで\n", "loop-range-end-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqual(@as(usize, 4), repeat.children.len);
    try std.testing.expectEqual(ast.Kind.number, repeat.children[0].kind);
    try std.testing.expectEqualStrings("0", repeat.children[0].value);
    try std.testing.expectEqualStrings("から", repeat.children[0].josi);
    const to = try expectBinary(repeat.children[1], "-", "まで");
    const call = try expectCall(to.children[0], "要素数");
    try std.testing.expectEqual(@as(usize, 1), call.children.len);
    try std.testing.expectEqualStrings("A", call.children[0].value);
    try std.testing.expectEqualStrings("の", call.children[0].josi);
    try std.testing.expectEqual(ast.Kind.nop, repeat.children[2].kind);
}

test "演算なしの助詞呼出しを範囲繰り返しの終了値にする" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIを0からAの要素数まで繰り返す\nIを表示\nここまで\n", "loop-range-end-bare.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    const call = try expectCall(repeat.children[1], "要素数");
    try std.testing.expectEqualStrings("まで", call.josi);
    try std.testing.expectEqual(@as(usize, 1), call.children.len);
    try std.testing.expectEqualStrings("A", call.children[0].value);
}

test "範囲繰り返しの開始値と終了値の助詞呼出しをそれぞれ保持する" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIをAの要素数-2からAの要素数+1まで繰り返す\nIを表示\nここまで\n", "loop-range-start-end-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    const from = try expectBinary(repeat.children[0], "-", "から");
    _ = try expectCall(from.children[0], "要素数");
    const to = try expectBinary(repeat.children[1], "+", "まで");
    _ = try expectCall(to.children[0], "要素数");
}

test "増減繰返の増分に助詞呼出しの演算結果を使う" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIを1から7までAの要素数-1ずつ増繰返す\nIを表示\nここまで\n", "loop-range-inc-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqual(ast.LoopDirection.up, repeat.loop_direction);
    const increment = try expectBinary(repeat.children[2], "-", "ずつ");
    _ = try expectCall(increment.children[0], "要素数");
}

test "範囲オブジェクトの境界に助詞呼出しの演算結果を使う" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIで1からAの要素数-1までの範囲を繰り返す\nIを表示\nここまで\n", "loop-range-object-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    // 範囲オブジェクトは一度だけ評価するため、一時変数への代入文と
    // 先頭/末尾参照のfor文へ展開される。
    const sequence = findNestedBlock(result.root.?, .assignment) orelse return error.MissingBlock;
    const assign = sequence.children[0];
    try std.testing.expectEqual(ast.Kind.assignment, assign.kind);
    const range = try expectCall(assign.children[0], "範囲");
    try std.testing.expectEqual(@as(usize, 2), range.children.len);
    try std.testing.expectEqualStrings("1", range.children[0].value);
    try std.testing.expectEqualStrings("から", range.children[0].josi);
    const to = try expectBinary(range.children[1], "-", "までの");
    _ = try expectCall(to.children[0], "要素数");
    const repeat = sequence.children[1];
    try std.testing.expectEqual(ast.Kind.for_statement, repeat.kind);
    try std.testing.expectEqualStrings("I", repeat.name);
}

test "条件繰り返しの条件に助詞呼出しの演算結果を使う" {
    var result = try parse(std.testing.allocator, "N=0\nNの絶対値+1<3の間\nN=N+1\nここまで\n", "loop-while-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const loop = findFirst(result.root.?, .while_statement) orelse return error.MissingWhile;
    const condition = try expectBinary(loop.children[0], "lt", "の");
    const sum = try expectBinary(condition.children[0], "+", "の");
    const call = try expectCall(sum.children[0], "絶対値");
    try std.testing.expectEqualStrings("N", call.children[0].value);
}

test "反復対象の助詞呼出しに続く演算を一つの式にする" {
    // Issue #301: `「a,b」を「,」で区切 & 「x」を反復`。区切の助詞
    // スロット『を』『で』に一致する2引数だけを取り出し、`&`の演算結果を
    // 反復対象にする。
    var result = try parse(std.testing.allocator, "「a,b」を「,」で区切 & 「x」を反復\n対象を表示\nここまで\n", "loop-foreach-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const loop = findFirst(result.root.?, .foreach_statement) orelse return error.MissingForeach;
    const collection = try expectBinary(loop.children[0], "&", "を");
    const split = try expectCall(collection.children[0], "区切");
    try std.testing.expectEqual(@as(usize, 2), split.children.len);
    try std.testing.expectEqualStrings("a,b", split.children[0].value);
    try std.testing.expectEqualStrings("を", split.children[0].josi);
    try std.testing.expectEqualStrings(",", split.children[1].value);
    try std.testing.expectEqualStrings("で", split.children[1].josi);
    try std.testing.expectEqual(ast.Kind.string, collection.children[1].kind);
    try std.testing.expectEqualStrings("x", collection.children[1].value);
}

test "先行する連文のあとの範囲繰り返しでも助詞呼出しの演算を保つ" {
    var result = try parse(std.testing.allocator, "「前」と表示してIを0からAの要素数-1まで繰り返す\nIを表示\nここまで\n", "loop-sequence-range-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const sequence = findNestedBlock(result.root.?, .function_call) orelse return error.MissingBlock;
    try std.testing.expectEqual(@as(usize, 2), sequence.children.len);
    const display = try expectCall(sequence.children[0], "表示");
    try std.testing.expectEqualStrings("して", display.josi);
    const repeat = sequence.children[1];
    try std.testing.expectEqual(ast.Kind.for_statement, repeat.kind);
    try std.testing.expectEqualStrings("I", repeat.name);
    const to = try expectBinary(repeat.children[1], "-", "まで");
    _ = try expectCall(to.children[0], "要素数");
}

test "助詞なしの回数呼出しは公式同様に命令文と回数へ分かれる" {
    // 公式`yCallFunc`は助詞なしの`要素数`を呼出し文として返すため、
    // `Aの要素数回`は『要素数(A)』と『回』の2文になる。既存の出力互換を
    // 壊さないよう、この形は従来どおり分けたままにする。
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nAの要素数回\n「x」を表示\nここまで\n", "loop-count-bare.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const root = result.root.?;
    try std.testing.expectEqual(ast.Kind.function_call, root.children[2].kind);
    try std.testing.expectEqualStrings("要素数", root.children[2].name);
    try std.testing.expectEqual(ast.Kind.repeat_times, root.children[3].kind);
}

test "C風呼出しの演算は従来どおり式として評価する" {
    // `要素数(A)-1回`は公式3.7.24ではC風呼出しが文として確定する癖があるが、
    // lnakoは現行維持対象として`要素数(A)-1`を回数にする。
    var result = try parse(std.testing.allocator, "A=[10,20,30]\n要素数(A)-1回\n「x」を表示\nここまで\n", "loop-count-c-op.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .repeat_times) orelse return error.MissingRepeatTimes;
    const count = try expectBinary(repeat.children[0], "-", "");
    const call = try expectCall(count.children[0], "要素数");
    try std.testing.expect(call.is_c_style_call);
}

test "反復の前に連文で積んだ呼出しを失わない" {
    // R2: `「前」と表示してVで「a,b」を「,」で区切&「x」を反復`。公式は
    // 先に「前」を表示し、その結果を残したまま反復へ入る。
    var result = try parse(
        std.testing.allocator,
        "「前」と表示してVで「a,b」を「,」で区切&「x」を反復\nVを表示\nここまで\n",
        "foreach-sequence.nako3",
    );
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const sequence = findNestedBlock(result.root.?, .function_call) orelse return error.MissingBlock;
    try std.testing.expectEqual(@as(usize, 2), sequence.children.len);
    const display = try expectCall(sequence.children[0], "表示");
    try std.testing.expectEqualStrings("して", display.josi);
    const loop = sequence.children[1];
    try std.testing.expectEqual(ast.Kind.foreach_statement, loop.kind);
    try std.testing.expectEqualStrings("V", loop.name);
    const collection = try expectBinary(loop.children[0], "&", "を");
    const split = try expectCall(collection.children[0], "区切");
    try std.testing.expectEqual(@as(usize, 2), split.children.len);
}

test "可変長引数の助詞呼出しを範囲繰り返しの終了値にする" {
    // R2: `Iで0から1と2を合計-1まで繰り返す`。`合計`の可変長スロット
    // 『と|を|の』に一致する引数だけを取り出し、ループ引数は外側へ残す。
    var result = try parse(
        std.testing.allocator,
        "A=[10,20,30]\nIで0から1と2を合計-1まで繰り返す\nIを表示\nここまで\n",
        "loop-variable-josi.nako3",
    );
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqual(ast.Kind.number, repeat.children[0].kind);
    const to = try expectBinary(repeat.children[1], "-", "まで");
    const call = try expectCall(to.children[0], "合計");
    try std.testing.expectEqual(@as(usize, 2), call.children.len);
    try std.testing.expectEqualStrings("と", call.children[0].josi);
    try std.testing.expectEqualStrings("を", call.children[1].josi);
}

test "ループヘッダーの長い演算連鎖は入れ子上限で拒否する" {
    // R3: `Aの要素数`へ`+1の絶対値`を連ねた新経路は左深いASTを作る。
    // 既存の再帰下降上限（max_parse_nesting_depth）を超える前に診断し、
    // 解析器・意味解析のスタック枯渇を防ぐ。
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "A=[10,20,30]\nAの要素数");
    const depth = parser_mod.max_parse_nesting_depth / 2 + 8;
    var index: usize = 0;
    while (index < depth) : (index += 1) {
        try source.appendSlice(std.testing.allocator, "+1の絶対値");
    }
    try source.appendSlice(std.testing.allocator, "+1回\n「x」を表示\nここまで\n");
    var result = try parse(std.testing.allocator, source.items, "loop-long-chain.nako3");
    defer result.deinit();
    try std.testing.expect(!result.succeeded());
    try std.testing.expectEqual(diagnostic.Code.nesting_too_deep, result.diagnostics[0].code);
}

test "ループヘッダーの短い演算連鎖は従来どおり受理する" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "A=[10,20,30]\nAの要素数");
    var index: usize = 0;
    while (index < 100) : (index += 1) {
        try source.appendSlice(std.testing.allocator, "+1の絶対値");
    }
    try source.appendSlice(std.testing.allocator, "+1回\n「x」を表示\nここまで\n");
    var result = try parse(std.testing.allocator, source.items, "loop-short-chain.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    try std.testing.expect(findFirst(result.root.?, .repeat_times) != null);
}

test "ループヘッダーの長い算術演算結果も入れ子上限で拒否する" {
    // 優先順位により左辺・右辺へ組み立てた長い演算をどちらも検査する。
    for ([_][]const u8{ "+1", "*1" }) |operator| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        try source.appendSlice(std.testing.allocator, "A=[10,20,30]\nAの要素数+1");
        for (0..1800) |_| try source.appendSlice(std.testing.allocator, operator);
        try source.appendSlice(std.testing.allocator, "回\n「x」を表示\nここまで\n");
        var result = try parse(std.testing.allocator, source.items, "loop-long-arithmetic.nako3");
        defer result.deinit();
        try std.testing.expect(!result.succeeded());
        try std.testing.expectEqual(diagnostic.Code.nesting_too_deep, result.diagnostics[0].code);
    }
}

test "既存の長い回数式は新経路の深さ検査で拒否しない" {
    // R5: `1+1+...回`は既存の式解析経路で組み立てた回数式であり、基点も
    // 受理する。新規のループ引数組み立て経路を通っていないため、1024の
    // 深さ検査を適用せず従来どおり受理する（全体の2048検査は維持）。
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "1");
    var index: usize = 0;
    while (index < 1100) : (index += 1) {
        try source.appendSlice(std.testing.allocator, "+1");
    }
    try source.appendSlice(std.testing.allocator, "回\n  1を表示\n  抜ける\nここまで\n");
    var result = try parse(std.testing.allocator, source.items, "loop-canonical-1100.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    try std.testing.expect(findFirst(result.root.?, .repeat_times) != null);
}

test "範囲繰り返しの終了値で助詞呼出しを連鎖させても開始値を保持する" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIを0からAの要素数の絶対値まで繰り返す\nIを表示\nここまで\n", "loop-range-chained-call.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqualStrings("0", repeat.children[0].value);
    const absolute = try expectCall(repeat.children[1], "絶対値");
    try std.testing.expectEqual(@as(usize, 1), absolute.children.len);
    const count = try expectCall(absolute.children[0], "要素数");
    try std.testing.expectEqual(@as(usize, 1), count.children.len);
    try std.testing.expectEqualStrings("A", count.children[0].value);
}

test "終了値の呼出しで実引数を省略しても開始値を保持する" {
    var result = try parse(std.testing.allocator, "それは[10,20,30]\nIを0から要素数まで繰り返す\nIを表示\nここまで\n", "loop-range-implicit-argument.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqualStrings("0", repeat.children[0].value);
    const count = try expectCall(repeat.children[1], "要素数");
    try std.testing.expectEqual(@as(usize, 0), count.children.len);
}

test "範囲オブジェクトの既存の長い境界式を受理する" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.append(std.testing.allocator, '1');
    for (0..1100) |_| try source.appendSlice(std.testing.allocator, "+1");
    try source.appendSlice(std.testing.allocator, "から1102の範囲を繰り返す\n1を表示\nここまで\n");
    var result = try parse(std.testing.allocator, source.items, "loop-long-range-boundary.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const range = try expectCall(findFirst(result.root.?, .function_call) orelse return error.MissingRange, "範囲");
    try std.testing.expectEqual(@as(usize, 2), range.children.len);
    _ = try expectBinary(range.children[0], "+", "から");
    try std.testing.expectEqualStrings("1102", range.children[1].value);
    try std.testing.expect(findFirst(result.root.?, .for_statement) != null);
}

test "2万件の可変長引数を順序どおりに取り出す" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "Iで0から");
    for (0..20000) |index| try source.print(std.testing.allocator, "{d}{s}", .{ index, if (index == 19999) "を" else "と" });
    try source.appendSlice(std.testing.allocator, "合計-1まで繰り返す\nIを表示\n抜ける\nここまで\n");
    var result = try parse(std.testing.allocator, source.items, "loop-long-variadic-argument-list.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqualStrings("0", repeat.children[0].value);
    const to = try expectBinary(repeat.children[1], "-", "まで");
    const sum = try expectCall(to.children[0], "合計");
    try std.testing.expectEqual(@as(usize, 20000), sum.children.len);
    for (sum.children, 0..) |argument, index| {
        try std.testing.expectEqual(@as(f64, @floatFromInt(index)), argument.number_value.?);
    }
}

test "閉じ括弧に助詞があるC風呼出しを範囲繰り返しの終了値に使う" {
    for ([_][]const u8{ "INT(4)", "INT(INT(4))" }) |c_call| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "A=[10,20,30]\nIをAの要素数-1から{s}まで繰り返す\nIを表示\nここまで\n", .{c_call});
        defer std.testing.allocator.free(source);
        var result = try parse(std.testing.allocator, source, "loop-range-c-style-end.nako3");
        defer result.deinit();
        try std.testing.expect(result.succeeded());
        const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
        const from = try expectBinary(repeat.children[0], "-", "から");
        _ = try expectCall(from.children[0], "要素数");
        const to = try expectCall(repeat.children[1], "INT");
        try std.testing.expect(to.is_c_style_call);
        try std.testing.expectEqualStrings("まで", to.josi);
    }
}

test "C風呼出しに続く添字の助詞をループヘッダーの先読みで保持する" {
    var result = try parse(std.testing.allocator, "A=[10,20,30]\nIをAの要素数-1から配列複製(A)[2]まで繰り返す\nIを表示\nここまで\n", "loop-range-c-style-index-end.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    _ = try expectBinary(repeat.children[0], "-", "から");
    const to = repeat.children[1];
    try std.testing.expectEqual(ast.Kind.array_value_reference, to.kind);
    try std.testing.expectEqualStrings("まで", to.josi);
    _ = try expectCall(to.children[0], "配列複製");
}

test "仮引数のない命令を助詞呼出しの連鎖に積んでもループ引数を保持する" {
    var result = try parse(std.testing.allocator, "Iを0から空配列の要素数まで繰り返す\nIを表示\nここまで\n", "loop-range-zero-arity-call.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    try std.testing.expectEqualStrings("I", repeat.name);
    try std.testing.expectEqualStrings("0", repeat.children[0].value);
    const count = try expectCall(repeat.children[1], "要素数");
    try std.testing.expectEqual(@as(usize, 1), count.children.len);
    const array = try expectCall(count.children[0], "空配列");
    try std.testing.expectEqual(@as(usize, 0), array.children.len);
}

test "多重関数値呼出しの助詞をループヘッダーの先読みで保持する" {
    const source = "●Gとは\nそれは関数\nそれは4\nここまで\nここまで\nA=[10,20,30]\nIをAの要素数-1からG()()まで繰り返す\nIを表示\nここまで\n";
    var result = try parse(std.testing.allocator, source, "loop-range-call-value-end.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const repeat = findFirst(result.root.?, .for_statement) orelse return error.MissingFor;
    _ = try expectBinary(repeat.children[0], "-", "から");
    try std.testing.expectEqual(ast.Kind.call_value, repeat.children[1].kind);
    try std.testing.expectEqualStrings("まで", repeat.children[1].josi);
}

test "同名の仮引数に組み込み命令の助詞スロットを適用しない" {
    const source = "●(要素数を)確認とは\n3を要素数の配列逆順を反復\nそれを表示\nここまで\nここまで\n";
    var result = try parse(std.testing.allocator, source, "loop-same-name-parameter.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    const loop = findFirst(result.root.?, .foreach_statement) orelse return error.MissingForeach;
    const reverse = try expectCall(loop.children[0], "配列逆順");
    const parameter = try expectCall(reverse.children[0], "要素数");
    try std.testing.expectEqual(@as(usize, 1), parameter.children.len);
    try std.testing.expectEqualStrings("3", parameter.children[0].value);
}

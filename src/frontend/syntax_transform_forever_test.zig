const std = @import("std");
const ast = @import("ast.zig");
const lexer_mod = @import("lexer.zig");
const parser_mod = @import("parser.zig");
const syntax_transform = @import("syntax_transform.zig");
const token_mod = @import("token.zig");

const TokenKind = token_mod.Kind;
const Token = token_mod.Token;

fn countWhileKeywords(tokens: []const Token) usize {
    var count: usize = 0;
    for (tokens) |token| {
        if (token.kind == .keyword_repeat_while) count += 1;
    }
    return count;
}

fn expectEternalAlias(source: []const u8) !void {
    var stream = try lexer_mod.tokenize(std.testing.allocator, source);
    defer stream.deinit();
    try syntax_transform.apply(&stream);
    try std.testing.expect(stream.tokens.len >= 2);
    try std.testing.expectEqual(TokenKind.identifier, stream.tokens[0].kind);
    try std.testing.expectEqualStrings("永遠", stream.tokens[0].value);
    try std.testing.expectEqualStrings("に", stream.tokens[0].josi);
    try std.testing.expectEqual(TokenKind.keyword_repeat_while, stream.tokens[1].kind);
    try std.testing.expectEqualStrings("間", stream.tokens[1].value);
    try std.testing.expectEqualStrings("の", stream.tokens[1].josi);
}

fn expectNoEternalAlias(source: []const u8) !void {
    var stream = try lexer_mod.tokenize(std.testing.allocator, source);
    defer stream.deinit();
    try syntax_transform.apply(&stream);
    try std.testing.expectEqual(@as(usize, 0), countWhileKeywords(stream.tokens));
}

test "永遠に繰り返すの受理する語間の区切りを永遠の間へ変換する" {
    for ([_][]const u8{
        "永遠に繰り返す\n",
        "永遠に繰返す\n",
        "永遠に繰り返し\n",
        "永遠に、繰り返す\n",
        "永遠に,繰り返す\n",
        "永遠に 繰り返す\n",
        "永遠に　繰り返す\n",
        "永遠に\t繰り返す\n",
        "永遠に・繰り返す\n",
        "永遠に└繰り返す\n",
        "永遠に‰繰り返す\n",
    }) |source| {
        try expectEternalAlias(source);
    }
}

test "永遠に繰り返すの語間でコメント・継続行・拒否された区切りを飛び越えない" {
    // 公式は`/* */`を読み飛ばしても`preDefineFunc`の隣接判定を通さず、
    // 継続行`_`+改行を含む形も拒否する。`｜`と`⎿`は公式が受理しない。
    for ([_][]const u8{
        "永遠に/* c */繰り返す\n",
        "永遠に /* c */ 繰り返す\n",
        "永遠に _\n繰り返す\n",
        "永遠に｜繰り返す\n",
        "永遠に⎿繰り返す\n",
        "永遠に 、 繰り返す\n",
        "永遠に, ,繰り返す\n",
    }) |source| {
        try expectNoEternalAlias(source);
    }
}

test "永遠に実行するなど繰返以外の語と裸の繰り返しは変換しない" {
    for ([_][]const u8{
        "永遠に実行する\n",
        "永遠にループする\n",
        "永遠に\n",
        "永遠に\n繰り返す\n",
        "永劫に繰り返す\n",
        "繰り返す\n",
    }) |source| {
        try expectNoEternalAlias(source);
    }
}

test "文字列とコメント中の永遠に繰り返すは変換しない" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "「永遠に繰り返す」と表示\n# 永遠に繰り返す\n3を表示\n");
    defer stream.deinit();
    try syntax_transform.apply(&stream);
    var found_string = false;
    for (stream.tokens) |token| {
        try std.testing.expect(token.kind != .keyword_repeat_while);
        if (token.kind == .string and std.mem.eql(u8, token.value, "永遠に繰り返す")) found_string = true;
    }
    try std.testing.expect(found_string);
}

test "文字列リテラルの繰返は永遠の置換対象にしない" {
    // 公式`preDefineFunc`は直後トークンの型を見ずに値を書き換えるため
    // `永遠に「繰返」`の文字列まで『間』にしてしまう。lnakoは語トークンだけを
    // 対象にして文字列の内容を変更しない。
    var stream = try lexer_mod.tokenize(std.testing.allocator, "永遠に「繰返」と表示\n");
    defer stream.deinit();
    try syntax_transform.apply(&stream);
    var found_string = false;
    for (stream.tokens) |token| {
        try std.testing.expect(token.kind != .keyword_repeat_while);
        if (token.kind == .string and std.mem.eql(u8, token.value, "繰返")) found_string = true;
    }
    try std.testing.expect(found_string);
}

test "既存の永遠の間と間、繰り返すの字句を変更しない" {
    var canonical = try lexer_mod.tokenize(std.testing.allocator, "永遠の間\n");
    defer canonical.deinit();
    try syntax_transform.apply(&canonical);
    try std.testing.expectEqualStrings("の", canonical.tokens[0].josi);
    try std.testing.expectEqual(TokenKind.keyword_repeat_while, canonical.tokens[1].kind);
    try std.testing.expectEqualStrings("間", canonical.tokens[1].value);
    try std.testing.expectEqualStrings("", canonical.tokens[1].josi);

    var with_repeat = try lexer_mod.tokenize(std.testing.allocator, "永遠の間、繰り返す\n");
    defer with_repeat.deinit();
    try syntax_transform.apply(&with_repeat);
    try std.testing.expectEqual(TokenKind.keyword_repeat_while, with_repeat.tokens[1].kind);
    try std.testing.expectEqualStrings("", with_repeat.tokens[1].josi);
    try std.testing.expectEqual(TokenKind.comma, with_repeat.tokens[2].kind);
    try std.testing.expectEqual(TokenKind.keyword_repeat, with_repeat.tokens[3].kind);
}

test "永遠に繰り返すの受理する行末形を条件ループへ解析する" {
    for ([_][]const u8{
        "永遠に繰り返す\n1を表示\nここまで\n",
        "永遠に、繰り返す\n1を表示\nここまで\n",
        "永遠に 繰り返す\n1を表示\nここまで\n",
        "永遠に繰り返す、\n1を表示\nここまで\n",
        "永遠に繰り返す、、、\n1を表示\nここまで\n",
        "永遠に繰り返す ここから\n1を表示\nここまで\n",
        "永遠に繰り返す、ここから\n1を表示\nここまで\n",
        "永遠に繰り返す、繰り返す\n1を表示\nここまで\n",
        "永遠に繰り返す、繰り返す、\n1を表示\nここまで\n",
        "永遠に繰り返す:\n1を表示\n",
        "永遠に繰り返す、:\n1を表示\n",
        "!DNCL2\n永遠に繰り返す:\n  1を表示\n",
        "💡インデント構文\n永遠に繰り返す\n  1を表示\n",
    }) |source| {
        var result = try parser_mod.parse(std.testing.allocator, source, "永遠受理.nako3");
        defer result.deinit();
        try std.testing.expect(result.succeeded());
        var loop_count: usize = 0;
        for (result.root.?.children) |node| {
            if (node.kind == .while_statement) loop_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), loop_count);
    }
}

test "永遠に繰り返すの直後に同じ行の文を置く形を拒否する" {
    // 公式`yWhile`は『間』の直後に改行・『ここから』・追加の『繰返』・
    // 行末読点・行末コロン以外を拒否する。別表記だけを対象に同じ境界を守る。
    for ([_][]const u8{
        "永遠に繰り返す、抜ける\n",
        "永遠に繰り返す、1を表示\n",
        "永遠に繰り返す 1を表示\n",
        "永遠に繰り返す、N=N+1\nここまで\n",
        "永遠に繰り返す 増繰返す\n抜ける\nここまで\n",
        "永遠に繰り返す 減繰返す\n抜ける\nここまで\n",
        "永遠に繰り返す 繰り返す、、\n抜ける\nここまで\n",
        "永遠に繰り返す、ここから、1を表示\n",
        "永遠に/* c */繰り返す\n1を表示\nここまで\n",
        "永遠に _\n繰り返す\n1を表示\nここまで\n",
        "永遠に 、 繰り返す\n1を表示\nここまで\n",
    }) |source| {
        var result = try parser_mod.parse(std.testing.allocator, source, "永遠拒否.nako3");
        defer result.deinit();
        try std.testing.expect(!result.succeeded());
    }
}

test "既存の永遠の間のインライン本文は変更しない" {
    var result = try parser_mod.parse(std.testing.allocator, "永遠の間、抜ける\n「後」と表示\n", "既存永遠.nako3");
    defer result.deinit();
    try std.testing.expect(result.succeeded());
    try std.testing.expectEqual(ast.Kind.while_statement, result.root.?.children[0].kind);
}

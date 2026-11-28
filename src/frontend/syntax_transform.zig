const std = @import("std");
const lexer_mod = @import("lexer.zig");
const source_mod = @import("source.zig");
const token_mod = @import("token.zig");

pub const Error = lexer_mod.Error || error{ ExplicitEndInIndentMode, UnterminatedStringTemplate };
const Kind = token_mod.Kind;
const Token = token_mod.Token;

/// 公式パイプラインと同じく convertDNCL2 → convertDNCL → インデント構文 →
/// インラインインデントの順に変換を適用する。各モードは独立して有効化され得る。
pub fn apply(stream: *lexer_mod.TokenStream) Error!void {
    const allocator = stream.arena.allocator();
    var tokens: std.ArrayList(Token) = .empty;
    for (stream.tokens) |token| {
        if (token.kind != .eof) try tokens.append(allocator, token);
    }
    const eof = stream.tokens[stream.tokens.len - 1];

    // 公式の字句後処理`preDefineFunc`はDNCL変換より前に『永遠に繰り返す』を
    // 『永遠の間』へ置換する(nadesiko3 #1686)。ここでも同じ順序で適用する。
    transformEternalRepeat(stream.source.text, tokens.items);
    if (stream.mode.dncl2) try transformDncl(&tokens, allocator, true);
    if (stream.mode.dncl) try transformDncl(&tokens, allocator, false);
    try expandStringTemplates(stream, &tokens, allocator);
    try expandAssignmentJosi(&tokens, allocator);
    if (stream.mode.indent) try transformExplicitIndent(&tokens, allocator);
    try removeCollectionEols(&tokens, allocator);
    try transformInlineIndent(&tokens, allocator);
    try tokens.append(allocator, eof);
    stream.tokens = try tokens.toOwnedSlice(allocator);
}

/// 公式`NakoLexer.preDefineFunc`の『永遠に繰り返す→永遠の間』置換を再現する。
/// 対象は語『永遠』に助詞『に』が付き、直後の語が『繰返』のときだけ。
/// 公式は後続語の値を『間』へ、助詞を『の』へ書き換えるため、ここでも
/// 『永遠』側の助詞『に』はそのまま残す（`永遠の間`とは字句が異なるが
/// 構文解析結果は同じになる）。
///
/// lnakoの字句解析はコメントや継続行(`_`+改行)を捨てるため、トークンの
/// 隣接だけでは公式が拒否する`永遠に /* comment */ 繰り返す`や
/// `永遠に _<改行>繰り返す`まで受理してしまう。元の字句間が公式の空白・
/// 中黒・行番号指令だけのとき（＝字句を飛び越えていないとき）に限る。
/// また公式の`yWhile`は『間』の直後に改行・『ここから』・追加の『繰返』・
/// 行末の読点・行末コロンだけを許すため、同じ行に文が続く形は置換しない。
/// 置換しなければ従来どおり未解決語として拒否される（`永遠の間`の既存挙動は
/// この関数の対象外なので変更しない）。
fn transformEternalRepeat(source: []const u8, tokens: []Token) void {
    var index: usize = 0;
    while (index + 1 < tokens.len) : (index += 1) {
        const eternal = tokens[index];
        if (!isWordToken(eternal) or !std.mem.eql(u8, eternal.value, "永遠") or
            !std.mem.eql(u8, eternal.josi, "に")) continue;
        const repeat = &tokens[index + 1];
        if (!isWordToken(repeat.*) or !std.mem.eql(u8, repeat.value, "繰返")) continue;
        if (!isEternalRepeatSeparator(source, eternal.span.end, repeat.span.start)) continue;
        if (!isEternalRepeatHeaderEnd(tokens, index + 2)) continue;
        repeat.kind = .keyword_repeat_while;
        repeat.value = "間";
        repeat.josi = "の";
        index += 1;
    }
}

/// 『永遠』の助詞と『繰返』の間にある字句が、公式が読み飛ばす区切りだけか。
/// 半角/全角空白・タブ・中黒・罫線・行番号指令(`‰`)を許可し、ブロック
/// コメント・継続行(`_`+改行)・公式が字句エラーにする文字は許可しない。
fn isEternalRepeatSeparator(source: []const u8, start: usize, end: usize) bool {
    if (start > end) return false;
    var offset = start;
    while (offset < end) {
        const decoded = source_mod.decodeAt(source, offset) catch return false;
        const allowed = switch (decoded.codepoint) {
            ' ', '\t', 0x3000, 0x30FB, 0x2514, 0x2030 => true,
            else => false,
        };
        if (!allowed) return false;
        offset += decoded.len;
    }
    return true;
}

/// 『永遠に繰り返す』の直後が公式`yWhile`の受理する行末形か。
/// 読点の後に、改行/ファイル末尾/『ここから』/追加の『繰返』1つ/
/// 行末コロンだけを許す。追加の繰り返し語は公式`this.check('繰返')`と
/// 同じく値『繰返』だけを認め、`増繰返`・`減繰返`は読み飛ばさない。
/// その直後の読点も公式と同じく最大1個に限る。
fn isEternalRepeatHeaderEnd(tokens: []const Token, start: usize) bool {
    var index = start;
    while (index < tokens.len and tokens[index].kind == .comma) : (index += 1) {}
    if (index < tokens.len and tokens[index].kind == .keyword_repeat and
        std.mem.eql(u8, tokens[index].value, "繰返"))
    {
        index += 1;
        if (index < tokens.len and tokens[index].kind == .comma) index += 1;
    }
    if (index < tokens.len and tokens[index].kind == .keyword_here_from) {
        index += 1;
        while (index < tokens.len and tokens[index].kind == .comma) : (index += 1) {}
    }
    return isEternalRepeatLineEnd(tokens, index);
}

/// `index`が行末（改行・ファイル末尾）か、行末コロンか。
fn isEternalRepeatLineEnd(tokens: []const Token, index: usize) bool {
    if (index >= tokens.len) return true;
    if (tokens[index].kind == .eol) return true;
    if (tokens[index].kind != .colon) return false;
    return index + 1 >= tokens.len or tokens[index + 1].kind == .eol;
}

fn expandStringTemplates(stream: *lexer_mod.TokenStream, tokens: *std.ArrayList(Token), allocator: std.mem.Allocator) Error!void {
    // トークン列を1回だけ走査し、テンプレートだけを展開した新しい列を作る。
    // 元の列へreplaceRangeすると、テンプレート1件ごとにO(N)のmemmoveが走る。
    var output: std.ArrayList(Token) = .empty;
    // 展開後のトークンは元の列と同じ順序で並ぶため、位置計算は単調カーソルで足りる。
    var position: PositionCursor = .{};
    for (tokens.items) |token| {
        if (token.kind != .string_template) {
            try output.append(allocator, token);
            continue;
        }

        const source_base = @intFromPtr(stream.source.text.ptr);
        const value_base = @intFromPtr(token.value.ptr);
        if (value_base < source_base or value_base > source_base + stream.source.text.len) return error.UnterminatedStringTemplate;
        const content_start = value_base - source_base;
        try output.append(allocator, synthetic(.left_paren, "(", token));

        var cursor: usize = 0;
        while (findTemplateOpen(token.value, cursor)) |open| {
            try output.append(allocator, templateStringToken(token.value[cursor..open.index], token));
            try output.append(allocator, synthetic(.bit_and, "&", token));
            try output.append(allocator, synthetic(.left_paren, "(", token));

            const expression_start = open.index + open.len;
            const close = findTemplateClose(token.value, expression_start) orelse return error.UnterminatedStringTemplate;
            var nested = try lexer_mod.tokenizeFragment(allocator, token.value[expression_start..close.index]);
            defer nested.deinit();
            for (nested.tokens) |nested_token| {
                if (nested_token.kind == .eof) continue;
                try output.append(allocator, try cloneTemplateExpressionToken(
                    stream,
                    nested,
                    nested_token,
                    content_start + expression_start,
                    token.indent,
                    &position,
                    allocator,
                ));
            }
            try output.append(allocator, synthetic(.right_paren, ")", token));
            try output.append(allocator, synthetic(.bit_and, "&", token));
            cursor = close.index + close.len;
        }
        try output.append(allocator, templateStringToken(token.value[cursor..], token));
        var close = synthetic(.right_paren, ")", token);
        close.josi = token.josi;
        close.raw_josi = token.raw_josi;
        close.span = token.span;
        try output.append(allocator, close);
    }
    tokens.* = output;
}

const TemplateDelimiter = struct { index: usize, len: usize };

fn findTemplateOpen(value: []const u8, start: usize) ?TemplateDelimiter {
    const ascii = std.mem.indexOfPos(u8, value, start, "{");
    const fullwidth = std.mem.indexOfPos(u8, value, start, "｛");
    if (ascii == null and fullwidth == null) return null;
    if (fullwidth == null or (ascii != null and ascii.? < fullwidth.?)) return .{ .index = ascii.?, .len = 1 };
    return .{ .index = fullwidth.?, .len = "｛".len };
}

fn findTemplateClose(value: []const u8, start: usize) ?TemplateDelimiter {
    const ascii = std.mem.indexOfPos(u8, value, start, "}");
    const fullwidth = std.mem.indexOfPos(u8, value, start, "｝");
    if (ascii == null and fullwidth == null) return null;
    if (fullwidth == null or (ascii != null and ascii.? < fullwidth.?)) return .{ .index = ascii.?, .len = 1 };
    return .{ .index = fullwidth.?, .len = "｝".len };
}

fn templateStringToken(value: []const u8, anchor: Token) Token {
    var token = synthetic(.string, value, anchor);
    token.value = value;
    return token;
}

fn cloneTemplateExpressionToken(
    stream: *lexer_mod.TokenStream,
    nested: lexer_mod.TokenStream,
    source: Token,
    expression_start: usize,
    indent: usize,
    position: *PositionCursor,
    allocator: std.mem.Allocator,
) !Token {
    var result = source;
    result.lexeme = try allocator.dupe(u8, source.lexeme);
    result.value = try allocator.dupe(u8, source.value);
    result.josi = try allocator.dupe(u8, source.josi);
    result.raw_josi = try allocator.dupe(u8, source.raw_josi);
    result.indent = indent;
    result.span.start = expression_start + nested.source.sourceOffset(source.span.start);
    result.span.end = expression_start + nested.source.sourceOffset(source.span.end);
    result.span.source_start = stream.source.sourceOffset(result.span.start);
    result.span.source_end = stream.source.sourceOffset(result.span.end);
    const at = position.at(stream.source.text, result.span.start);
    result.span.line = at.line;
    result.span.column = at.column;
    return result;
}

/// ソース上の(行, 桁)を単調カーソルで求める。テンプレート展開はトークン順に
/// 進むため、各問い合わせは前回位置からの前進走査で済み、全体でO(n)になる。
/// 後退する問い合わせ（通常は起きない）だけはソース先頭から数え直す。
const PositionCursor = struct {
    offset: usize = 0,
    line: usize = 0,
    column: usize = 1,

    fn at(self: *PositionCursor, source: []const u8, target: usize) struct { line: usize, column: usize } {
        if (target < self.offset) {
            self.offset = 0;
            self.line = 0;
            self.column = 1;
        }
        while (self.offset < @min(target, source.len)) {
            const sequence_length = std.unicode.utf8ByteSequenceLength(source[self.offset]) catch 1;
            if (source[self.offset] == '\n') {
                self.line += 1;
                self.column = 1;
            } else self.column += 1;
            self.offset += @min(sequence_length, source.len - self.offset);
        }
        return .{ .line = self.line, .column = self.column };
    }
};

fn expandAssignmentJosi(tokens: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    // 1回の走査で 'は' の直後へ合成 '=' を挿入した列を作る。元の列へ
    // insertすると、1件ごとにO(N)のmemmoveが走りO(N²)になる。
    var output: std.ArrayList(Token) = .empty;
    for (tokens.items) |token_const| {
        var token = token_const;
        if (!std.mem.eql(u8, token.josi, "は")) {
            try output.append(allocator, token);
            continue;
        }
        var equal = synthetic(.equal, "=", token);
        const josi_length = token.raw_josi.len;
        if (josi_length <= token.span.end - token.span.start) {
            const assignment_offset = token.span.end - josi_length;
            equal.span.start = assignment_offset;
            equal.span.end = token.span.end;
            equal.span.source_start = if (josi_length <= token.span.source_end - token.span.source_start) token.span.source_end - josi_length else token.span.source_start;
            equal.span.source_end = token.span.source_end;
            token.span.end = assignment_offset;
            token.span.source_end = equal.span.source_start;
        }
        token.josi = "";
        token.raw_josi = "";
        try output.append(allocator, token);
        try output.append(allocator, equal);
    }
    tokens.* = output;
}

/// 公式 nako_from_dncl.mts / nako_from_dncl2.mts の行単位変換を再現する。
/// 行分割は `{`/`}` のネスト中はeolで分割しない公式の splitTokens と同じ規則。
fn transformDncl(tokens: *std.ArrayList(Token), allocator: std.mem.Allocator, comptime is_v2: bool) !void {
    var lines: std.ArrayList(std.ArrayList(Token)) = .empty;
    defer {
        for (lines.items) |*line| line.deinit(allocator);
        lines.deinit(allocator);
    }
    try splitTokenLines(tokens.items, &lines, allocator);
    for (lines.items) |*line| {
        if (line.items.len <= 1) continue;
        if (is_v2) try transformDncl2Line(line, allocator) else try transformDncl1Line(line, allocator);
    }
    tokens.clearRetainingCapacity();
    for (lines.items) |line| {
        var index: usize = 0;
        // DNCL(v1)は行頭の連続する'|'をコメント（＝削除対象）として扱う
        if (!is_v2) while (index < line.items.len and line.items[index].kind == .pipe) : (index += 1) {};
        try tokens.appendSlice(allocator, line.items[index..]);
    }
    applyDnclSimpleReplacements(tokens.items, is_v2);
}

/// 公式 splitTokens と同じく、eolで分割するが `{`/`}` のネスト中は分割しない。
/// `}` が `{` より多い場合は負になり得る点も公式の挙動に合わせる。
fn splitTokenLines(tokens: []const Token, lines: *std.ArrayList(std.ArrayList(Token)), allocator: std.mem.Allocator) !void {
    var line: std.ArrayList(Token) = .empty;
    var kakko: isize = 0;
    for (tokens) |token| {
        try line.append(allocator, token);
        switch (token.kind) {
            .left_brace => kakko += 1,
            .right_brace => kakko -= 1,
            .eol => if (kakko == 0) {
                try lines.append(allocator, line);
                line = .empty;
            },
            else => {},
        }
    }
    if (line.items.len > 0) try lines.append(allocator, line);
}

/// 公式の `type:value` パターン表記に対応するマッチャー。
const Matcher = union(enum) {
    /// `word:値` … lnakoでは公式の'word'に相当する語由来kindをまとめて判定する
    word: []const u8,
    /// `word`（値不問）
    word_any,
    /// `word:そう` … lnakoでは「そう」が値「それ」へ正規化されるため字句で判定する
    sou,
    /// `*`（ワイルドカード）
    any,
    /// 特定のkind（値不問）
    kind: Kind,
    /// `kind:値`
    kind_value: KindValue,
    /// 候補のいずれかに一致
    alt: []const Matcher,
};

const KindValue = struct { kind: Kind, value: []const u8 };

/// 公式でtype 'word'として生成されるトークンに対応するkindかどうか。
/// `もし`/`違えば`/`ここまで`等は公式でも専用typeなのでwordには含めない。
fn isWordToken(token: Token) bool {
    return switch (token.kind) {
        .identifier,
        .keyword_repeat,
        .keyword_repeat_while,
        .keyword_repeat_count,
        .keyword_after_test,
        .keyword_foreach,
        .keyword_break,
        .keyword_continue,
        .keyword_return,
        .keyword_let,
        .keyword_const,
        .keyword_import,
        .keyword_error_guard,
        .keyword_error,
        .keyword_async,
        .keyword_mode,
        => true,
        .def_func => !std.mem.startsWith(u8, token.lexeme, "●"), // 「関数」はword、`●`はdef_func
        else => false,
    };
}

/// 公式の `word:そう`。lnakoは字句「そう」を値「それ」へ正規化するため、
/// lexemeの先頭で区別する（「それ」は `word:そう` パターンに一致しない）。
fn isSouWord(token: Token) bool {
    if (!isWordToken(token)) return false;
    if (std.mem.eql(u8, token.value, "それ") and std.mem.startsWith(u8, token.lexeme, "そう")) return true;
    return std.mem.eql(u8, token.value, "そう");
}

/// 公式の `t.value === 'そう' || t.value === 'それ'`。
fn isSouOrSore(token: Token) bool {
    return isWordToken(token) and (std.mem.eql(u8, token.value, "それ") or std.mem.eql(u8, token.value, "そう"));
}

fn matchToken(token: Token, matcher: Matcher) bool {
    return switch (matcher) {
        .word => |value| isWordToken(token) and std.mem.eql(u8, token.value, value),
        .word_any => isWordToken(token),
        .sou => isSouWord(token),
        .any => true,
        .kind => |kind| token.kind == kind,
        .kind_value => |kv| token.kind == kv.kind and std.mem.eql(u8, token.value, kv.value),
        .alt => |alternatives| blk: {
            for (alternatives) |alternative| if (matchToken(token, alternative)) break :blk true;
            break :blk false;
        },
    };
}

/// 公式 findTokens と同じく、行内で最初に一致した位置を返す。
fn findSeq(line: []const Token, matchers: []const Matcher) ?usize {
    var index: usize = 0;
    outer: while (index < line.len) : (index += 1) {
        for (matchers, 0..) |matcher, offset| {
            const at = index + offset;
            if (at >= line.len) return null;
            if (!matchToken(line[at], matcher)) continue :outer;
        }
        return index;
    }
    return null;
}

/// 公式 tokenEq と同じく、指定位置からの連続一致を確認する。
fn matchesAt(line: []const Token, start: usize, matchers: []const Matcher) bool {
    for (matchers, 0..) |matcher, offset| {
        const at = start + offset;
        if (at >= line.len) return false;
        if (!matchToken(line[at], matcher)) return false;
    }
    return true;
}

fn transformDncl1Line(line: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    // 行頭の「繰返」は後判定繰り返し。公式は行全体を2トークンへ置き換える。
    if (isWordValue(line.items[0], "繰返")) {
        const repeat = line.items[0];
        line.clearRetainingCapacity();
        try line.append(allocator, synthetic(.keyword_after_test, "後判定", repeat));
        try line.append(allocator, repeat);
    }
    // 「…になるまで(繰り返す|実行する)」→ 後判定条件ループ
    if (findSeq(line.items, &.{ .{ .word = "なる" }, .{ .word = "繰返" } })) |index| {
        if (index > 0) replaceAtohantei(line.items, index);
    }
    if (findSeq(line.items, &.{ .{ .word = "なる" }, .{ .word = "実行" } })) |index| {
        if (index > 0) replaceAtohantei(line.items, index);
    }
    try convertNaiNaraba(line);
    try mergeDisplayDirectives(line);
    try convertSouAfterExecute(line, allocator);
    try mergeWordLoop(line, allocator, "増", "ら", "増繰返");
    try mergeWordLoop(line, allocator, "減", "ら", "減繰返");
    // 「を繰り返す」→ ここまで
    while (findSeq(line.items, &.{.{ .word = "を繰り返" }})) |index| {
        var token = &line.items[index];
        token.kind = .keyword_here_end;
        token.value = "ここまで";
        token.josi = "";
        token.raw_josi = "";
    }
    // 「(変数)のすべての要素/値を値にする」→ 変数=[値]に100を掛
    while (findSeq(line.items, &.{ .{ .word = "すべて" }, .{ .word = "要素" } })) |index| {
        if (index < 1 or index + 2 >= line.items.len) break;
        try replaceAllElementV1(line, allocator, index);
    }
    while (findSeq(line.items, &.{ .{ .word = "すべて" }, .{ .word = "値" } })) |index| {
        if (index < 1 or index + 2 >= line.items.len) break;
        try replaceAllElementV1(line, allocator, index);
    }
    try splitGrowShrinkSuffix(line, allocator);
}

fn transformDncl2Line(line: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    try convertNaiNaraba(line);
    // 「そうでなければ」「そうでなく」→ 違えば（「それ」でも同じ）
    for (line.items) |*token| {
        if (isSouOrSore(token.*) and
            (std.mem.eql(u8, token.josi, "でなければ") or std.mem.eql(u8, token.josi, "でなく")))
        {
            token.kind = .keyword_else;
            token.value = "違えば";
            token.josi = "";
            token.raw_josi = "";
        }
    }
    try convertSouAfterExecute(line, allocator);
    // 「そう,なく」→ 違えば（「そう」の助詞が「で」の場合のみ）
    while (findSeq(line.items, &.{ .sou, .{ .word = "なく" } })) |index| {
        if (!std.mem.eql(u8, line.items[index].josi, "で")) break;
        line.items[index].kind = .keyword_else;
        line.items[index].value = "違えば";
        line.items[index].josi = "";
        line.items[index].raw_josi = "";
        _ = line.orderedRemove(index + 1);
    }
    // 「そう,なくもし」→ 違えば,もし
    while (findSeq(line.items, &.{ .sou, .{ .word = "なくもし" } })) |index| {
        line.items[index].kind = .keyword_else;
        line.items[index].value = "違えば";
        line.items[index].josi = "";
        line.items[index].raw_josi = "";
        const moshi = &line.items[index + 1];
        moshi.kind = .keyword_if;
        moshi.value = "もし";
        moshi.josi = "";
        moshi.raw_josi = "";
    }
    try mergeWordLoop(line, allocator, "増", "ら", "増繰返");
    try mergeWordLoop(line, allocator, "減", "ら", "減繰返");
    try mergeWordLoop(line, allocator, "増", "ら繰り返", "増繰返");
    try mergeWordLoop(line, allocator, "減", "ら繰り返", "減繰返");
    try transformDncl2Arrays(line, allocator);
    try mergeDisplayDirectives(line);
    try splitGrowShrinkSuffix(line, allocator);
}

/// 「もし(条件)でないならば」→「もし(条件)でなければ」。公式は行内の最初の1件のみ変換する。
fn convertNaiNaraba(line: *std.ArrayList(Token)) !void {
    if (findSeq(line.items, &.{.{ .word = "ない" }})) |index| {
        if (index >= 1 and std.mem.eql(u8, line.items[index].josi, "ならば")) {
            line.items[index - 1].josi = "でなければ";
            line.items[index - 1].raw_josi = "でなければ";
            _ = line.orderedRemove(index);
        }
    }
}

/// 「二進で表示」→「二進表示」、「改行なしで表示」→「連続無改行表示」。
fn mergeDisplayDirectives(line: *std.ArrayList(Token)) !void {
    while (findSeq(line.items, &.{ .{ .word = "二進" }, .{ .word = "表示" } })) |index| {
        line.items[index].value = "二進表示";
        line.items[index].josi = "";
        _ = line.orderedRemove(index + 1);
    }
    while (findSeq(line.items, &.{ .{ .word = "改行" }, .{ .word = "表示" } })) |index| {
        line.items[index].value = "連続無改行表示";
        line.items[index].josi = "";
        _ = line.orderedRemove(index + 1);
    }
}

/// 「を実行し、そうでなければ」→「違えば」、「を実行し、そうでなくもし…」→「違えば,もし…」。
fn convertSouAfterExecute(line: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    const comma: Matcher = .{ .kind_value = .{ .kind = .comma, .value = "," } };
    while (findSeq(line.items, &.{ .{ .word = "を実行" }, comma, .sou })) |index| {
        const sou = line.items[index + 2];
        if (std.mem.eql(u8, sou.josi, "でなければ")) {
            var else_token = sou;
            else_token.kind = .keyword_else;
            else_token.value = "違えば";
            else_token.josi = "";
            else_token.raw_josi = "";
            try line.replaceRange(allocator, index, 3, &.{else_token});
            continue;
        }
        if (std.mem.eql(u8, sou.josi, "で") and index + 3 < line.items.len and
            std.mem.startsWith(u8, line.items[index + 3].value, "なくもし"))
        {
            var else_token = sou;
            else_token.kind = .keyword_else;
            else_token.value = "違えば";
            else_token.josi = "";
            else_token.raw_josi = "";
            try line.replaceRange(allocator, index, 3, &.{else_token});
            const nakumosi_index = index + 1;
            if (line.items[nakumosi_index].value.len > "なくもし".len) {
                const suffix = line.items[nakumosi_index].value["なくもし".len..];
                var suffix_token = synthetic(.identifier, suffix, line.items[nakumosi_index]);
                if (std.ascii.isDigit(suffix[0])) {
                    suffix_token.kind = .number;
                    suffix_token.number_value = std.fmt.parseFloat(f64, suffix) catch null;
                }
                try line.insert(allocator, nakumosi_index + 1, suffix_token);
                line.items[nakumosi_index].value = "なくもし";
            }
            line.items[nakumosi_index].kind = .keyword_if;
            line.items[nakumosi_index].value = "もし";
            line.items[nakumosi_index].josi = "";
            line.items[nakumosi_index].raw_josi = "";
            continue;
        }
        break;
    }
}

/// 「(増|減)やしながら…」→ 増繰返/減繰返。語「増|減」＋指定語の連続を1語に併合する。
fn mergeWordLoop(line: *std.ArrayList(Token), allocator: std.mem.Allocator, first: []const u8, second: []const u8, merged: []const u8) !void {
    while (findSeq(line.items, &.{ .{ .word = first }, .{ .word = second } })) |index| {
        var token = line.items[index];
        token.kind = .keyword_repeat;
        token.value = merged;
        token.josi = "";
        token.raw_josi = "";
        try line.replaceRange(allocator, index, 2, &.{token});
    }
}

/// 「…になるまで(繰り返す|実行する)」用。行内の最初の「を」「が」をここまでに、
/// 「繰返/実行」を「間」に置き換える。
fn replaceAtohantei(line: []Token, index: usize) void {
    if (findSeq(line, &.{.{ .word = "を" }})) |wo| {
        line[wo].kind = .keyword_here_end;
        line[wo].value = "ここまで";
    }
    if (findSeq(line, &.{.{ .word = "が" }})) |ga| {
        line[ga].kind = .keyword_here_end;
        line[ga].value = "ここまで";
    }
    line[index + 1].kind = .keyword_repeat_while;
    line[index + 1].value = "間";
}

/// DNCL(v1)の「(変数)のすべての(要素|値)を値にする」。
/// 「すべて」の位置niから4トークンを「= [値]に 100を 掛」へ置き換える。
fn replaceAllElementV1(line: *std.ArrayList(Token), allocator: std.mem.Allocator, index: usize) !void {
    const anchor = line.items[index];
    line.items[index - 1].josi = "";
    line.items[index - 1].raw_josi = "";
    var value = line.items[index + 2];
    value.josi = "";
    value.raw_josi = "";
    var close = synthetic(.right_bracket, "]", anchor);
    close.josi = "に";
    var count = syntheticNumber(100, anchor);
    count.josi = "を";
    const replacement = [_]Token{
        synthetic(.equal, "=", anchor),
        synthetic(.left_bracket, "[", anchor),
        value,
        close,
        count,
        synthetic(.identifier, "掛", anchor),
    };
    try line.replaceRange(allocator, index, @min(@as(usize, 4), line.items.len - index), &replacement);
}

/// DNCL2の配列初期化3パターン。いずれも「変数 = 掛([値],30)」へ変換する。
fn transformDncl2Arrays(line: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    const array_word: Matcher = .{ .alt = &.{ .{ .word = "配列" }, .{ .word = "配列変数" } } };
    const element_word: Matcher = .{ .alt = &.{ .{ .word = "要素" }, .{ .word = "値" } } };
    const value_token: Matcher = .{ .alt = &.{ .{ .kind = .number }, .{ .kind = .string }, .word_any } };
    var index: usize = 0;
    while (index < line.items.len) : (index += 1) {
        // 「配列(変数) 変数 のすべての(要素|値)に 値 を代入する」
        if (matchesAt(line.items, index, &.{ array_word, .word_any, .{ .word = "すべて" }, element_word, .any, .{ .word = "代入" } })) {
            var variable = line.items[index + 1];
            variable.josi = "";
            variable.raw_josi = "";
            var value = line.items[index + 4];
            value.josi = "";
            value.raw_josi = "";
            try line.replaceRange(allocator, index, 6, &arrayInitReplacement(variable, value, line.items[index]));
            index += 6; // 公式のskip相当
            continue;
        }
        // 「変数 のすべての(要素|値)を 値 にする」
        if (matchesAt(line.items, index, &.{ .word_any, .{ .word = "すべて" }, element_word, value_token, .{ .word = "する" } })) {
            var variable = line.items[index];
            variable.josi = "";
            variable.raw_josi = "";
            var value = line.items[index + 3];
            value.josi = "";
            value.raw_josi = "";
            try line.replaceRange(allocator, index, 5, &arrayInitReplacement(variable, value, line.items[index]));
            continue;
        }
        // 「配列変数 変数 を初期化する」
        if (matchesAt(line.items, index, &.{ .{ .alt = &.{ .{ .word = "配列変数" }, .{ .word = "配列" } } }, .word_any, .{ .word = "初期化" } })) {
            var variable = line.items[index + 1];
            variable.josi = "";
            variable.raw_josi = "";
            const anchor = line.items[index];
            const replacement = [_]Token{
                variable,
                synthetic(.equal, "=", anchor),
                synthetic(.identifier, "掛", anchor),
                synthetic(.left_paren, "(", anchor),
                synthetic(.left_bracket, "[", anchor),
                syntheticNumber(0, anchor),
                synthetic(.right_bracket, "]", anchor),
                synthetic(.comma, ",", anchor),
                syntheticNumber(30, anchor),
                synthetic(.right_paren, ")", anchor),
            };
            try line.replaceRange(allocator, index, 3, &replacement);
            continue;
        }
    }
}

fn arrayInitReplacement(variable: Token, value: Token, anchor: Token) [10]Token {
    return .{
        variable,
        synthetic(.equal, "=", anchor),
        synthetic(.identifier, "掛", anchor),
        synthetic(.left_paren, "(", anchor),
        synthetic(.left_bracket, "[", anchor),
        value,
        synthetic(.right_bracket, "]", anchor),
        synthetic(.comma, ",", anchor),
        syntheticNumber(30, anchor),
        synthetic(.right_paren, ")", anchor),
    };
}

/// 「…増」「…減」で終わる2文字以上の語を「…だけ 増|減」へ分割する。
fn splitGrowShrinkSuffix(line: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    var index: usize = 0;
    while (index < line.items.len) : (index += 1) {
        const token = &line.items[index];
        if (isWordToken(token.*) and token.value.len > "増".len and
            (std.mem.endsWith(u8, token.value, "増") or std.mem.endsWith(u8, token.value, "減")))
        {
            const suffix = token.value[token.value.len - "増".len ..];
            token.value = token.value[0 .. token.value.len - "増".len];
            token.josi = "だけ";
            token.raw_josi = "だけ";
            try line.insert(allocator, index + 1, synthetic(.identifier, suffix, token.*));
        }
    }
}

/// 公式 DNCL_SIMPLES の単純置換を行末尾まで全トークンへ適用する。
fn applyDnclSimpleReplacements(tokens: []Token, is_v2: bool) void {
    for (tokens) |*token| {
        if (token.kind == .assign_arrow and std.mem.eql(u8, token.value, "←")) {
            token.kind = .equal;
            token.value = "=";
        } else if (token.kind == .divide and std.mem.eql(u8, token.value, "÷")) {
            token.kind = .integer_divide;
            token.value = "÷÷";
        } else if (token.kind == .left_brace) {
            token.kind = .left_bracket;
            token.value = "[";
        } else if (token.kind == .right_brace) {
            token.kind = .right_bracket;
            token.value = "]";
        } else if (is_v2 and isWordToken(token.*) and std.mem.eql(u8, token.value, "not")) {
            token.kind = .not;
            token.value = "!";
        } else if (isWordToken(token.*) and std.mem.eql(u8, token.value, "乱数")) {
            token.value = "乱数範囲";
        } else if (isWordToken(token.*) and std.mem.eql(u8, token.value, "表示")) {
            token.value = "連続表示";
        } else if (!is_v2 and isWordToken(token.*) and std.mem.eql(u8, token.value, "を実行")) {
            token.kind = .keyword_here_end;
            token.value = "ここまで";
        } else if (is_v2 and isWordToken(token.*) and std.mem.eql(u8, token.value, "と定義")) {
            token.kind = .keyword_here_end;
            token.value = "ここまで";
        }
    }
}

fn isWordValue(token: Token, value: []const u8) bool {
    return isWordToken(token) and std.mem.eql(u8, token.value, value);
}

/// 公式 `nako_indent_inline.mts` の `isSkipWord` に対応する判定。
/// インデント構文で行頭に現れる「違えば」や「エラーならば」の直前には
/// 『ここまで』を挿入しない。公式と同じく `エラー` の直後の助詞が
/// 「ならば」のときだけを対象にし、「エラーなら」等は閉じる。
fn isSkipWord(token: Token) bool {
    if (token.kind == .keyword_else) return true;
    if (token.kind == .keyword_error and std.mem.eql(u8, token.josi, "ならば")) return true;
    return false;
}

fn transformExplicitIndent(tokens: *std.ArrayList(Token), allocator: std.mem.Allocator) Error!void {
    for (tokens.items) |token| if (token.kind == .keyword_here_end) return error.ExplicitEndInIndentMode;

    var output: std.ArrayList(Token) = .empty;
    var blocks: std.ArrayList(Block) = .empty;
    var last_indent: usize = 0;
    var nesting: usize = 0;
    var start: usize = 0;
    while (start < tokens.items.len) {
        const end = lineEnd(tokens.items, start);
        const line = tokens.items[start..end];
        const first_index = firstMeaningful(line);
        if (first_index) |index| {
            const first = line[index];
            if (nesting == 0) {
                const current = first.indent;
                while (blocks.items.len > 0 and blocks.items[blocks.items.len - 1].body_indent > current) {
                    const block = blocks.pop().?;
                    if (!(isSkipWord(first) and block.parent_indent == current)) {
                        try appendEnd(&output, allocator, lastToken(output.items));
                    }
                }
                last_indent = if (blocks.items.len > 0) blocks.items[blocks.items.len - 1].body_indent else 0;
                if (current > last_indent) {
                    try blocks.append(allocator, .{ .body_indent = current, .parent_indent = last_indent });
                    last_indent = current;
                }
            }
        }
        try output.appendSlice(allocator, line);
        updateNesting(line, &nesting);
        start = end;
    }
    const anchor = lastToken(output.items);
    while (blocks.pop()) |_| try appendEnd(&output, allocator, anchor);
    tokens.* = output;
}

fn removeCollectionEols(tokens: *std.ArrayList(Token), allocator: std.mem.Allocator) !void {
    // 1回の走査でコレクション内のeolを取り除いた列を作る。orderedRemoveを
    // eolごとに呼ぶと、残り全体のmemmoveでO(eols*tokens)になる。
    var output: std.ArrayList(Token) = .empty;
    var nesting: usize = 0;
    var collection_indent: usize = 0;
    var reset_on_eol = false;
    for (tokens.items) |token_const| {
        var token = token_const;
        if (token.kind == .left_brace or token.kind == .left_bracket) {
            if (nesting == 0) collection_indent = token.indent;
            nesting += 1;
            token.indent = collection_indent;
            try output.append(allocator, token);
            continue;
        }
        if (token.kind == .right_brace or token.kind == .right_bracket) {
            if (nesting > 0) nesting -= 1;
            if (nesting == 0) reset_on_eol = true;
            try output.append(allocator, token);
            continue;
        }
        if (nesting > 0) token.indent = collection_indent;
        if (token.kind == .eol and nesting > 0) continue;
        if (token.kind == .eol and reset_on_eol) {
            token.indent = collection_indent;
            reset_on_eol = false;
        }
        try output.append(allocator, token);
    }
    tokens.* = output;
}

fn transformInlineIndent(tokens: *std.ArrayList(Token), allocator: std.mem.Allocator) Error!void {
    var output: std.ArrayList(Token) = .empty;
    var blocks: std.ArrayList(usize) = .empty;
    var nesting: usize = 0;
    var start: usize = 0;
    while (start < tokens.items.len) {
        const end = lineEnd(tokens.items, start);
        const line = tokens.items[start..end];
        const first_index = firstMeaningful(line);
        if (first_index) |index| {
            const first = line[index];
            if (nesting == 0) {
                while (blocks.items.len > 0 and blocks.items[blocks.items.len - 1] >= first.indent) {
                    const block_indent = blocks.pop().?;
                    if (!(isSkipWord(first) and block_indent == first.indent)) {
                        try appendEnd(&output, allocator, first);
                    }
                }
            }
        }

        const last_index = lastMeaningful(line);
        const opens_block = nesting == 0 and last_index != null and line[last_index.?].kind == .colon;
        for (line, 0..) |token, index| {
            if (opens_block and index == last_index.?) continue;
            try output.append(allocator, token);
        }
        updateNesting(line, &nesting);
        if (opens_block) try blocks.append(allocator, line[last_index.?].indent);
        start = end;
    }
    const anchor = lastToken(output.items);
    while (blocks.pop()) |_| try appendEnd(&output, allocator, anchor);
    tokens.* = output;
}

const Block = struct { body_indent: usize, parent_indent: usize };

fn lineEnd(tokens: []const Token, start: usize) usize {
    var end = start;
    while (end < tokens.len) : (end += 1) if (tokens[end].kind == .eol) return end + 1;
    return tokens.len;
}

fn firstMeaningful(line: []const Token) ?usize {
    for (line, 0..) |token, index| if (token.kind != .eol) return index;
    return null;
}

fn lastMeaningful(line: []const Token) ?usize {
    var index = line.len;
    while (index > 0) {
        index -= 1;
        if (line[index].kind != .eol) return index;
    }
    return null;
}

fn updateNesting(line: []const Token, nesting: *usize) void {
    for (line) |token| switch (token.kind) {
        .left_brace, .left_bracket => nesting.* += 1,
        .right_brace, .right_bracket => if (nesting.* > 0) {
            nesting.* -= 1;
        },
        else => {},
    };
}

fn appendEnd(output: *std.ArrayList(Token), allocator: std.mem.Allocator, anchor: Token) !void {
    var end = synthetic(.keyword_here_end, "ここまで", anchor);
    end.indent = anchor.indent;
    try output.append(allocator, end);
    try output.append(allocator, synthetic(.eol, "", anchor));
}

fn synthetic(kind: Kind, value: []const u8, anchor: Token) Token {
    return .{
        .kind = kind,
        .lexeme = "",
        .value = value,
        .indent = anchor.indent,
        .span = .{
            .start = anchor.span.start,
            .end = anchor.span.start,
            .source_start = anchor.span.source_start,
            .source_end = anchor.span.source_start,
            .line = anchor.span.line,
            .column = anchor.span.column,
        },
    };
}

fn syntheticNumber(value: u32, anchor: Token) Token {
    var token = synthetic(.number, if (value == 0) "0" else if (value == 30) "30" else "100", anchor);
    token.number_value = @floatFromInt(value);
    return token;
}

fn lastToken(tokens: []const Token) Token {
    if (tokens.len > 0) return tokens[tokens.len - 1];
    return .{
        .kind = .eol,
        .lexeme = "",
        .value = "",
        .span = .{ .start = 0, .end = 0, .source_start = 0, .source_end = 0, .line = 0, .column = 1 },
    };
}

test "明示インデント構文へここまでを挿入する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "!インデント構文\nもし1=1ならば\n　　1を表示\n2を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var found_end = false;
    for (stream.tokens) |token| if (token.kind == .keyword_here_end) {
        found_end = true;
        break;
    };
    try std.testing.expect(found_end);
}

test "インラインインデントのコロンをここまでへ変換する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "もし1=1ならば:\n　　1を表示\n2を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var colon_count: usize = 0;
    var end_count: usize = 0;
    for (stream.tokens) |token| {
        if (token.kind == .colon) colon_count += 1;
        if (token.kind == .keyword_here_end) end_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), colon_count);
    try std.testing.expectEqual(@as(usize, 1), end_count);
}

fn countEndsBeforeError(tokens: []const Token) usize {
    var count: usize = 0;
    for (tokens) |token| {
        if (token.kind == .keyword_error) break;
        if (token.kind == .keyword_here_end) count += 1;
    }
    return count;
}

/// `keyword_error` ごとに、それ以前に出力された `keyword_here_end` の個数を counts へ記録する。
fn errorEndCounts(tokens: []const Token, counts: []usize) usize {
    var ends: usize = 0;
    var errors: usize = 0;
    for (tokens) |token| {
        if (token.kind == .keyword_error) {
            if (errors < counts.len) counts[errors] = ends;
            errors += 1;
        } else if (token.kind == .keyword_here_end) {
            ends += 1;
        }
    }
    return errors;
}

fn totalEnds(tokens: []const Token) usize {
    var count: usize = 0;
    for (tokens) |token| {
        if (token.kind == .keyword_here_end) count += 1;
    }
    return count;
}

test "インラインインデントでエラーならばの直前へ余分なここまでを挿入しない" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "エラー監視：\n　[1,2,3]を反復：\n　　対象を表示\nエラーならば：\n　「えらーだよ」と表示\n");
    defer stream.deinit();
    try apply(&stream);
    // 内側の『反復』を閉じる1個だけを挿入し、親の『エラー監視』は閉じない。
    try std.testing.expectEqual(@as(usize, 1), countEndsBeforeError(stream.tokens));
}

test "明示インデント構文でエラーならばの直前へ余分なここまでを挿入しない" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "!インデント構文\nエラー監視\n　[1,2,3]を反復\n　　対象を表示\nエラーならば\n　「えらーだよ」と表示\n");
    defer stream.deinit();
    try apply(&stream);
    try std.testing.expectEqual(@as(usize, 1), countEndsBeforeError(stream.tokens));
}

test "インラインインデントでエラーならは公式どおりここまでを挿入する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "エラー監視：\n　「故意」のエラー発生\nエラーなら：\n　「handled」を表示\n");
    defer stream.deinit();
    try apply(&stream);
    // 公式は『エラー』の直後の助詞が『ならば』のときだけ閉じない。
    // 『エラーなら』は『エラー監視』本体を閉じる1個を挿入する。
    try std.testing.expectEqual(@as(usize, 1), countEndsBeforeError(stream.tokens));
}

test "インラインインデントのエラー監視で複数段のブロックをここまでで閉じる" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "エラー監視：\n　3回：\n　　2回：\n　　　「x」と表示\nエラーならば：\n　「y」と表示\n");
    defer stream.deinit();
    try apply(&stream);
    // 『3回』と『2回』を閉じる2個を挿入し、『エラー監視』は閉じない。
    try std.testing.expectEqual(@as(usize, 2), countEndsBeforeError(stream.tokens));
}

test "エラー監視の本体内の違えばをここまでで閉じない" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "エラー監視：\n　もし1=0ならば：\n　　「true」と表示\n　違えば：\n　　「false」と表示\nエラーならば：\n　「handled」を表示\n");
    defer stream.deinit();
    try apply(&stream);
    // 『もし/違えば』のブロックを閉じる1個だけ。『エラー監視』は閉じない。
    try std.testing.expectEqual(@as(usize, 1), countEndsBeforeError(stream.tokens));
}

test "入れ子のエラー監視では内側のブロックだけここまでで閉じる" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "エラー監視：\n　エラー監視：\n　　「内側」のエラー発生\n　エラーならば：\n　　「内側ハンドラ」を表示\nエラーならば：\n　「外側ハンドラ」を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var counts = @as([2]usize, @splat(0));
    // 内側の『エラーならば』の前は0個。外側の『エラーならば』の前は内側を閉じる1個。
    try std.testing.expectEqual(@as(usize, 2), errorEndCounts(stream.tokens, &counts));
    try std.testing.expectEqual(@as(usize, 0), counts[0]);
    try std.testing.expectEqual(@as(usize, 1), counts[1]);
    try std.testing.expectEqual(@as(usize, 2), totalEnds(stream.tokens));
}

test "明示インデント構文の入れ子のエラー監視では内側のブロックだけここまでで閉じる" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "!インデント構文\nエラー監視\n　エラー監視\n　　「内側」のエラー発生\n　エラーならば\n　　「内側ハンドラ」を表示\nエラーならば\n　「外側ハンドラ」を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var counts = @as([2]usize, @splat(0));
    try std.testing.expectEqual(@as(usize, 2), errorEndCounts(stream.tokens, &counts));
    try std.testing.expectEqual(@as(usize, 0), counts[0]);
    try std.testing.expectEqual(@as(usize, 1), counts[1]);
    try std.testing.expectEqual(@as(usize, 2), totalEnds(stream.tokens));
}

test "違えばの直前へここまでを挿入しない既存動作を維持する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "もし1=0ならば:\n　　1を表示\n違えば:\n　　2を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var end_before_else: usize = 0;
    for (stream.tokens) |token| {
        if (token.kind == .keyword_else) break;
        if (token.kind == .keyword_here_end) end_before_else += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), end_before_else);
}

test "DNCLの代入・整数除算・配列括弧を変換する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "!DNCLモード\nA←{{7÷2}}\n");
    defer stream.deinit();
    try apply(&stream);
    try std.testing.expect(stream.mode.dncl);
    var equal_count: usize = 0;
    var integer_divide_count: usize = 0;
    for (stream.tokens) |token| {
        if (token.kind == .equal) equal_count += 1;
        if (token.kind == .integer_divide) integer_divide_count += 1;
        try std.testing.expect(token.kind != .left_brace and token.kind != .right_brace);
    }
    try std.testing.expectEqual(@as(usize, 1), equal_count);
    try std.testing.expectEqual(@as(usize, 1), integer_divide_count);
}

test "DNCL2の配列初期化を30要素の式へ変換する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "!DNCL2\n配列 Hindo のすべての要素に 10 を代入する\n");
    defer stream.deinit();
    try apply(&stream);
    var has_multiply = false;
    var has_count = false;
    for (stream.tokens) |token| {
        if (token.kind == .identifier and std.mem.eql(u8, token.value, "掛")) has_multiply = true;
        if (token.kind == .number and token.number_value != null and token.number_value.? == 30) has_count = true;
    }
    try std.testing.expect(has_multiply);
    try std.testing.expect(has_count);
}

test "展開あり文字列の埋め込み式を文字列連結へ変換する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "A=30\n「ab{A+1}cd｛A｝」を表示\n");
    defer stream.deinit();
    try apply(&stream);
    var strings: usize = 0;
    var concats: usize = 0;
    var additions: usize = 0;
    var embedded_identifier_column: ?usize = null;
    for (stream.tokens) |token| {
        try std.testing.expect(token.kind != .string_template);
        if (token.kind == .string) strings += 1;
        if (token.kind == .bit_and) concats += 1;
        if (token.kind == .plus) additions += 1;
        if (token.kind == .identifier and std.mem.eql(u8, token.value, "A") and token.span.line == 1 and embedded_identifier_column == null) {
            embedded_identifier_column = token.span.column;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), strings);
    try std.testing.expectEqual(@as(usize, 4), concats);
    try std.testing.expectEqual(@as(usize, 1), additions);
    try std.testing.expectEqual(@as(?usize, 5), embedded_identifier_column);
}

test "閉じ中括弧のない文字列テンプレートを拒否する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "「A{B」を表示\n");
    defer stream.deinit();
    try std.testing.expectError(error.UnterminatedStringTemplate, apply(&stream));
}

test "展開式の先頭BOMは本文として拒否する" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "A=1\n「{" ++ source_mod.utf8_bom ++ "A}」を表示\n");
    defer stream.deinit();
    try std.testing.expectError(error.UnexpectedCharacter, apply(&stream));
}

test "は助詞の代入に合成等号を後置し位置を助詞の手前で切る" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "Aは1\nBCは2\n");
    defer stream.deinit();
    try apply(&stream);
    var index: usize = 0;
    var assignments: usize = 0;
    while (index < stream.tokens.len) : (index += 1) {
        const token = stream.tokens[index];
        if (token.kind != .identifier) continue;
        // `Aは1` は識別子・等号・数値の順に並び、等号は助詞の位置を指す。
        const next = stream.tokens[@min(index + 1, stream.tokens.len - 1)];
        if (next.kind != .equal) continue;
        assignments += 1;
        try std.testing.expectEqualStrings("", token.josi);
        try std.testing.expectEqualStrings("", token.raw_josi);
        try std.testing.expectEqual(token.span.end, next.span.start);
        try std.testing.expectEqualStrings("=", next.value);
    }
    try std.testing.expectEqual(@as(usize, 2), assignments);
}

test "コレクション内の改行を取り除き要素の字下げを開き括弧に揃える" {
    var stream = try lexer_mod.tokenize(std.testing.allocator, "A=[\n  1,\n  2\n]\nB=[\n1]\n");
    defer stream.deinit();
    try apply(&stream);
    var eols: usize = 0;
    var inside = false;
    for (stream.tokens) |token| {
        if (token.kind == .left_bracket) {
            inside = true;
            continue;
        }
        if (token.kind == .right_bracket) {
            inside = false;
            continue;
        }
        if (token.kind == .eol and inside) eols += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), eols);
    // コレクション内の要素は開き括弧と同じ字下げになる（公式のsplitTokens相当）。
    // 字下げ0の`[`の内側なので、Aの2要素とBの1要素はすべて0になる。
    var number_indents: usize = 0;
    for (stream.tokens) |token| {
        if (token.kind != .number) continue;
        number_indents += 1;
        try std.testing.expectEqual(@as(usize, 0), token.indent);
    }
    try std.testing.expectEqual(@as(usize, 3), number_indents);
}

test {
    _ = @import("syntax_transform_forever_test.zig");
}

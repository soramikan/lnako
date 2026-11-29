const std = @import("std");
const ast = @import("../ast.zig");
const token_mod = @import("../token.zig");
const parser_mod = @import("../parser.zig");
const builder = @import("builder.zig");
const expressions = @import("expressions.zig");
const helpers = @import("helpers.zig");
const builtin_josi = @import("../builtin_josi.zig");
const builtin_commands = @import("../builtin_commands.zig");

const Parser = parser_mod.Parser;
const ParseFailure = parser_mod.ParseFailure;
const Token = token_mod.Token;
const isSequenceJosi = helpers.isSequenceJosi;
const isImplicitCallbackJosi = helpers.isImplicitCallbackJosi;
const isConditionalJosi = helpers.isConditionalJosi;
const isTargetJosi = helpers.isTargetJosi;
const isValueJosi = helpers.isValueJosi;
const isDefineTargetJosi = helpers.isDefineTargetJosi;
const isDefineValueJosi = helpers.isDefineValueJosi;
const isIncrementTargetPath = helpers.isIncrementTargetPath;

/// 現在位置の識別子を命令名として解決する。命令・制御構文へ確定した場合は
/// そのノードを返し、識別子が引数として扱われる場合は`null`を返す
/// （呼出し元は文の解析を継続する）。
pub fn resolveCommandName(
    self: *Parser,
    start: Token,
    arguments: *std.ArrayList(*ast.Node),
    chained_calls: *std.ArrayList(*ast.Node),
) ParseFailure!?*ast.Node {
    // 助詞付きの既知命令名は、公式`yCallFunc`と同じく命令として呼び出し、
    // 結果を次の命令の引数にする（`「abc」の要素数を表示`）。長い連鎖でも
    // プロセススタックを消費しないよう、再帰せず反復して解決する。
    // 同じループヘッダー内で後続の命令を解決する間は、最初に見つけた
    // ループの語までの走査結果を再利用する（長い演算連鎖で再走査しない）。
    var in_loop_header = false;
    command_loop: while (true) {
        if (!in_loop_header and self.isChainedBuiltinCommand(self.peek())) {
            in_loop_header = !self.provisional_for_imports and self.atLoopKeywordAfterCommand(1);
            if (!in_loop_header) {
                while (self.isChainedBuiltinCommand(self.peek())) _ = try self.callChainedBuiltinCommand(arguments);
            }
        }
        // 助詞付きの識別子の直後に別の命令名が続く場合、手前は命令ではなく
        // 引数として扱う。例: `201でHを簡易HTTPサーバヘッダ出力`。
        // 「して」などの連文助詞と「には」のコールバック構文は従来どおり
        // その位置の識別子を命令として確定する。条件助詞（`ならば`等）は
        // 命令呼出しを条件文へ昇格させるため、引数として扱わない。
        if (!self.isChainedBuiltinCommand(self.peek()) and self.peek().josi.len > 0 and
            !isSequenceJosi(self.peek().josi) and
            !isImplicitCallbackJosi(self.peek().josi) and
            !isConditionalJosi(self.peek().josi) and
            self.peekAhead(1).kind == .identifier)
        {
            return null;
        }
        // ループの語の直前にある未知の識別子も命令ではなく引数とする。
        // 公式はfunclist外の名をwordとしてスタックへ積むため、`AをBで反復`の
        // Bは命令呼出しではなく反復の変数になる。`1からNで3まで繰り返す`のように
        // 識別子とループの語の間に別の引数が挟まる場合も同じく引数として扱う
        // （公式のyForが助詞でスタックから取り出すため）。
        // 「して」などの連文助詞・「には」のコールバック・条件助詞は文として
        // 確定する構文なので、従来どおり直後のループ語のみを見る。
        if (!self.isKnownCommandName(self.peek().value)) {
            const josi = self.peek().josi;
            const loop_follows = self.atLoopKeywordAhead(1) or
                (josi.len > 0 and !isSequenceJosi(josi) and
                    !isImplicitCallbackJosi(josi) and !isConditionalJosi(josi) and
                    self.atForLoopKeywordAhead(false));
            if (loop_follows) return null;
        }
        // 配列添字・プロパティ・@参照の直後に助詞が続く場合、識別子は命令名ではなく値として続行する。
        // 例: `1をA[0]に代入`, `1をA$fooに代入`。
        const next_kind = self.peekAhead(1).kind;
        if (next_kind == .left_bracket or next_kind == .at or next_kind == .property) return null;
        // 公式はfunclistにない語を値としてスタックへ積む。助詞付きの未知語を
        // 命令へ昇格すると、`「しんぶんし」でCから「ん」を文字検索`の`Cから`の
        // ような変数引数が未定義関数呼出しになる。連文・条件・コールバック助詞や、
        // 丁寧表現など命令名の末尾になり得る助詞は従来どおり命令として扱う。
        if (!self.isKnownCommandName(self.peek().value) and
            !isJapaneseCommandName(self.peek().value) and
            isValueParticleJosi(self.peek().josi))
        {
            // 取り込み先で定義される関数は、このファイルの構文解析時点では
            // funclistに無い。公式`yReturn`は直前に呼び出されたfunc tokenの
            // 結果を戻り値にするため、`2を倍算で戻る`の`倍算`を値として固定せず、
            // 実引数を付けた呼出し候補（wordノード）として残す。意味解析で
            // 関数へ解決できれば呼出し、変数なら通常の語として扱われる。
            const josi = self.peek().josi;
            if (self.peekAhead(1).kind == .keyword_return and
                (std.mem.eql(u8, josi, "で") or std.mem.eql(u8, josi, "を")))
            {
                const command = self.advance();
                const candidate = try builder.makeNodeWithChildren(self, .word, command, try arguments.toOwnedSlice(self.allocator));
                candidate.value = command.value;
                candidate.end_span = command.span;
                // 候補が変数・未定義名に解決した場合、保持した実引数を捨てずに
                // 意味解析で『戻』文の未解決引数として診断する。
                candidate.pending_return_arguments = true;
                arguments.* = .empty;
                try arguments.*.append(self.allocator, candidate);
                return null;
            }
            return null;
        }
        // この命令呼出しがループの引数スタックへ残るか。助詞なしの命令は直後の
        // 演算子が、助詞付きの命令はそのままループの語まで続く場合だけ残る。
        // ループを含まない文は従来どおり式解析・既存の連鎖経路へ流す。
        const command_token = self.peek();
        // 暫定解析でヘッダーと分かった後は、保留し続ける引数を再走査しない。
        const loop_slots = if (in_loop_header and self.provisional_for_imports)
            null
        else
            loopCommandSlots(self, command_token, arguments.items);
        const loop_header = in_loop_header or (loop_slots != null and
            (command_token.josi.len > 0 or helpers.operatorInfo(next_kind) != null) and
            self.atLoopKeywordAfterCommand(1));
        // 助詞なし識別子の直後が『(』ならC風呼出しの式。公式`yCallFunc`の括弧呼出しは
        // 括弧内の引数だけを使い、直前のスタックを消費しない（`5をF(1)`は『5を』が
        // 未解決の単語になる）。命令として確定せず式の解析へ委ねる
        // （`範囲をF(1)ずつ増繰返す`の`F(1)`は増分の式になる）。
        // 二項演算子が続く場合も同様で、`AからA+2まで繰り返す`の`A+2`のように
        // 式の一部として扱う。ループ引数になる既知命令の直後の演算子だけは、
        // 公式`yCall`が`yGetArgOperator`で呼出し結果へ適用する（`Aの要素数-1回`）。
        if (command_token.josi.len == 0 and
            (next_kind == .left_paren or helpers.operatorInfo(next_kind) != null))
        {
            if (next_kind == .left_paren) return null;
            if (!self.isKnownCommandName(command_token.value) or !loop_header) return null;
        }
        if ((self.identifierValue("増") or self.identifierValue("減")) and self.peekAhead(1).kind == .keyword_repeat) {
            const loop_arguments = self.rangeArguments(arguments, chained_calls);
            return try self.parseFor(start, loop_arguments);
        }
        const push_for_loop = loop_header and
            !isSequenceJosi(command_token.josi) and !isConditionalJosi(command_token.josi);
        const command = self.advance();
        if (std.mem.eql(u8, command.value, "実行速度優先") or std.mem.eql(u8, command.value, "パフォーマンスモニタ適用")) {
            const option = if (arguments.items.len > 0) arguments.items[arguments.items.len - 1] else try builder.nop(self, start);
            if (chained_calls.items.len > 0) {
                const statement = try self.parseScopedMode(start, command, option);
                try chained_calls.append(self.allocator, statement);
                return try builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
            }
            return try self.parseScopedMode(start, command, option);
        }
        if (std.mem.eql(u8, command.value, "条件分岐")) {
            const condition = if (arguments.items.len > 0) arguments.items[arguments.items.len - 1] else return self.fail(.invalid_control_statement, "『条件分岐』の値が必要です", command);
            if (chained_calls.items.len > 0) {
                const statement = try self.parseSwitch(start, condition);
                try chained_calls.append(self.allocator, statement);
                return try builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
            }
            return try self.parseSwitch(start, condition);
        }
        if (try self.parseJapaneseCommand(start, command, arguments.items)) |statement| {
            if (chained_calls.items.len > 0) {
                try chained_calls.append(self.allocator, statement);
                return try builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
            }
            return statement;
        }
        if (isImplicitCallbackJosi(command.josi)) {
            const statement = try self.parseImplicitCallbackCall(command, arguments.items);
            if (chained_calls.items.len > 0) {
                try chained_calls.append(self.allocator, statement);
                return try builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
            }
            return statement;
        }
        // 助詞なし命令名の直後が『(』ならC風呼出し。公式`yCallFunc`の括弧呼出しは
        // 括弧内の引数だけを使い、直前のスタックを消費しない（`5をF(1)`では
        // 『5を』が未解決の単語になる）。保留中の引数は呼出しへ渡さず残し、
        // `範囲をF(1)ずつ増繰返す`では範囲が繰り返しの引数になる。
        // 助詞呼出しは公式`yCallFunc`と同じく、命令の助詞スロットに一致する値だけを
        // 末尾側から取り出し、ループの変数・開始値・終了値などは保留したままにする。
        var no_arguments: [0]*ast.Node = .{};
        // 暫定解析では取り込み先の同名関数の助詞がまだ分からない。
        // 組み込みの助詞表で引数を分けず、ループの仮の構文木に全て残す。
        const call_arguments: []*ast.Node = if ((push_for_loop and self.provisional_for_imports) or
            (command.josi.len == 0 and self.at(.left_paren)))
            no_arguments[0..]
        else if (push_for_loop and loop_slots != null)
            try takeCommandArguments(self, loop_slots.?, arguments)
        else
            try arguments.toOwnedSlice(self.allocator);
        const call = try self.makeCommandCall(command, call_arguments);
        // 『戻る』の直前の助詞付き呼出しは、公式`yReturn`の`popStack(['で','を'])`
        // と同じく呼出し結果を戻り値にする（`「abc」の要素数で戻る`は3を返す）。
        // 連文の途中でも、先行呼出しは連文ノード群として保持したまま最後の
        // 呼出しを戻り値へ渡す（`keyword_return`側の分岐がブロックを組み立てる）。
        // ただし条件助詞（`ならば`等）は条件文へ昇格するため、呼出しを返して
        // `parseStatement`の`parseIfThen`へ委ねる（`等しいならば戻る`は条件文）。
        if (command.josi.len > 0 and !isConditionalJosi(command.josi) and self.at(.keyword_return)) {
            arguments.* = .empty;
            try arguments.*.append(self.allocator, call);
            return null;
        }
        // 公式`yCallFunc`は助詞付き呼出しの結果をスタックへ積み、`yCall`が続く
        // 演算子を`yGetArgOperator`で適用する。ループの引数になる呼出しも同じく
        // 積み、次の命令・制御構文へ渡す。連文（『して』等）と条件助詞は文の
        // 区切りなので従来の分岐に委ねる。
        const operator_follows = helpers.operatorInfo(self.peek().kind) != null;
        if (push_for_loop) {
            in_loop_header = true;
            // この呼出しから先は、先行する助詞呼出しの深さだけを引き継ぐ。
            // 通常の式解析で取り込んだ既存の引数はAST全体の深さ検査に委ねる。
            var depth: u16 = 1;
            for (call_arguments) |arg| depth = @max(depth, arg.loop_argument_chain_depth + 1);
            if (self.nesting_depth + depth > parser_mod.max_parse_nesting_depth)
                return self.fail(.nesting_too_deep, "式や命令の入れ子が深すぎます", self.peek());
            call.loop_argument_chain_depth = depth;
            const result = if (operator_follows) try expressions.parseOperatorTail(self, call, 0) else call;
            if (result != call) result.loop_argument_chain_depth = try self.loopArgumentDepth(result);
            try arguments.append(self.allocator, result);
            // 呼出し結果を引数に取る既知命令が続く場合も、公式と同じく
            // スタックへ積んだまま次の命令を解決する（`Aの要素数-1を表示`）。
            if (self.at(.identifier) and self.isKnownCommandName(self.peek().value))
                continue :command_loop;
            return null;
        }
        // 助詞付きの関数呼出しの直後にループの語が続く場合、公式`yCall`は
        // 呼出しをスタックに積んだまま制御構文へ渡す（`Aが5以下の間`は
        // `以下(A,5)`を条件とする`間`になる）。呼出しを引数として保持し、
        // 文の解析を続けて制御構文の分岐へ委ねる。
        if (command.josi.len > 0 and chained_calls.items.len == 0 and self.atForLoopKeywordAhead(isSequenceJosi(command.josi))) {
            arguments.* = .empty;
            try arguments.*.append(self.allocator, call);
            return null;
        }
        if (isSequenceJosi(command.josi)) {
            try chained_calls.append(self.allocator, call);
            arguments.* = .empty;
            try arguments.*.append(self.allocator, try self.implicitIt(command));
            return null;
        }
        if (chained_calls.items.len > 0) {
            try chained_calls.append(self.allocator, call);
            return try builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
        }
        return call;
    }
}

/// 連文（『して』等）で積み上げた呼出しがある文をblockへまとめて返す。
/// 公式は`して`で文を終わらせて後続を別の文として並べるため、戻る・
/// 繰り返し・取り込みなどの確定文も連鎖の一部として残す必要がある。
pub fn finishChained(self: *Parser, start: Token, chained_calls: *std.ArrayList(*ast.Node), statement: *ast.Node) ParseFailure!*ast.Node {
    if (chained_calls.items.len == 0) return statement;
    try chained_calls.append(self.allocator, statement);
    return builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
}

/// 連文継続用にarguments先頭へ挿入した暗黙の『それ』を、範囲引数を
/// 先頭から読む『繰り返す』のために除外する。回数・条件・反復は末尾の
/// 引数だけを使うため影響しないが、範囲繰り返しは先頭から順に
/// ループ変数・開始値・終了値を読むため、マーカーを残すと一つずれて
/// 消費される。暗黙マーカーは生成元フラグ`is_implicit_it`でのみ判定する。
/// ユーザーが書いた`それ`・`(それ)`は同じ助詞情報を持つ値として残る。
pub fn rangeArguments(self: *Parser, arguments: *std.ArrayList(*ast.Node), chained_calls: *std.ArrayList(*ast.Node)) []const *ast.Node {
    _ = self;
    if (chained_calls.items.len > 0 and arguments.items.len > 0 and
        helpers.isImplicitItMarker(arguments.items[0]))
    {
        return arguments.items[1..];
    }
    return arguments.items;
}

/// 公式の`func token`相当（既知の命令名）かどうか。
pub fn isBuiltinCommandName(self: *Parser, value: []const u8) bool {
    for (self.builtin_commands) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

fn isUserFunctionName(self: *Parser, value: []const u8) bool {
    for (self.user_functions) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

/// 公式の`func token`として解決できる名前かどうか。公式は組み込み命令に
/// 加えて、ソース内で定義された関数と取り込み先の公開関数も`func token`に
/// する（取り込み後の結合トークン列を`preDefineFunc`が走査するため）。
pub fn isKnownCommandName(self: *Parser, value: []const u8) bool {
    return self.isBuiltinCommandName(value) or isUserFunctionName(self, value) or
        isImportedFunctionName(self, value);
}

fn isImportedFunctionName(self: *Parser, value: []const u8) bool {
    for (self.imported_commands) |name| {
        if (std.mem.eql(u8, name, value)) return !isShadowedCommand(self, value);
    }
    return false;
}

fn isShadowedCommand(self: *Parser, value: []const u8) bool {
    var scope = self.command_scope;
    while (scope) |current| : (scope = current.parent) {
        if (current.names.contains(value)) return true;
    }
    return false;
}

fn hasVisibleParameter(self: *Parser, value: []const u8) bool {
    var scope = self.command_scope;
    while (scope) |current| : (scope = current.parent) {
        for (current.parameters) |parameter| {
            if (std.mem.eql(u8, parameter.name, value)) return true;
        }
    }
    return false;
}

pub fn isOnlyImportedFunctionName(self: *Parser, value: []const u8) bool {
    return isImportedFunctionName(self, value) and
        !self.isBuiltinCommandName(value) and !isUserFunctionName(self, value);
}

/// 助詞付きでも命令として解決する文法上の命令名。これらは
/// `parseJapaneseCommand`などが助詞とは別に構文を判定する。
fn isJapaneseCommandName(value: []const u8) bool {
    const names = [_][]const u8{ "代入", "定", "増", "減", "条件分岐", "実行速度優先", "パフォーマンスモニタ適用" };
    for (names) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

/// 値の後ろに付く助詞か。未知の語にこの助詞が付く場合、公式は命令ではなく
/// 値をスタックへ積む。連文・条件・コールバック助詞と、命令名の末尾として
/// 現れる丁寧表現・定義助詞は除外する。
fn isValueParticleJosi(josi: []const u8) bool {
    if (josi.len == 0 or isSequenceJosi(josi) or isImplicitCallbackJosi(josi) or isConditionalJosi(josi)) return false;
    const command_suffixes = [_][]const u8{ "とは", "です", "します", "でした", "である", "こと", "にゃん" };
    for (command_suffixes) |suffix| if (std.mem.eql(u8, josi, suffix)) return false;
    return true;
}

/// 現在位置の識別子が「助詞付きの既知命令名」で、直後にも識別子が続くか。
/// 公式`yCallFunc`はこの位置の命令を呼び出し、結果を次の命令の引数にする。
pub fn isChainedBuiltinCommand(self: *Parser, token: Token) bool {
    if (token.kind != .identifier) return false;
    // 条件助詞（`ならば`等）は連鎖呼出しの引数にならない。
    // 公式の字句解析は『ならば』を独立トークンとして式を切断するため、
    // `XならばY`は常に『もし』省略形の条件文になる（`等しいならばAを戻る`
    // の`等しい`を引数チェーンへ入れない）。
    if (token.josi.len == 0 or isSequenceJosi(token.josi) or isImplicitCallbackJosi(token.josi) or
        isConditionalJosi(token.josi)) return false;
    if (self.peekAhead(1).kind != .identifier) return false;
    return self.isBuiltinCommandName(token.value);
}

/// 公式`yCallFunc`は命令の助詞スロットに一致する引数だけをスタックから
/// 取り出し、一致しない引数は外側の呼出しへ残す。`範囲`は
/// `AからBの範囲`（第1引数『から』・第2引数『の|までの』）の2引数を取る。
/// `Aの2から5までの範囲を参照`では『Aの』を内側の範囲へ渡さず、外側の
/// 『参照』の第1引数として残す（Issue #297。公式yCallFuncのpopStack相当）。
const RangeSelection = struct {
    from: ?usize,
    to: ?usize,
};

/// 範囲の助詞スロット（`から`／`の`・`までの`）に一致する引数だけを選ぶ。
/// 片端が省略されていても見つかったスロットだけを消費し、残りは外側の
/// 呼出しへ渡す（公式yCallFuncのpopStack相当）。
fn selectRangeArguments(arguments: []const *ast.Node) RangeSelection {
    var to_index: ?usize = null;
    var index = arguments.len;
    while (index > 0) {
        index -= 1;
        const josi = arguments[index].josi;
        if (std.mem.eql(u8, josi, "の") or std.mem.eql(u8, josi, "までの")) {
            to_index = index;
            break;
        }
    }
    var from_index: ?usize = null;
    index = arguments.len;
    while (index > 0) {
        index -= 1;
        if (to_index != null and index == to_index.?) continue;
        if (std.mem.eql(u8, arguments[index].josi, "から")) {
            from_index = index;
            break;
        }
    }
    return .{ .from = from_index, .to = to_index };
}

pub const RangeCallParts = struct {
    call_arguments: []*ast.Node,
    remaining: []const *ast.Node,
};

/// 範囲の実引数を公式のスロット順`[開始, 終了]`へ組み立て、消費しなかった
/// 外側の引数を元の順序のまま返す。省略したスロットは公式`yCallFunc`と
/// 同じく変数『それ』で補完する。
pub fn rangeCallParts(self: *Parser, command: Token, items: []*ast.Node) ParseFailure!?RangeCallParts {
    if (!std.mem.eql(u8, command.value, "範囲") or
        !self.isBuiltinCommandName(command.value) or
        self.has_exported_range_function or hasVisibleParameter(self, command.value) or
        isUserFunctionName(self, command.value)) return null;

    const selection = selectRangeArguments(items);
    // 一致する助詞がないときも外側の実引数は全て残す。範囲自身の2引数の
    // 省略可否と『それ』補完は、通常の助詞呼出しと同じく意味解析へ委ねる。
    if (selection.from == null and selection.to == null)
        return .{ .call_arguments = &.{}, .remaining = items };
    var consumed: usize = 0;
    if (selection.from != null) consumed += 1;
    if (selection.to != null) consumed += 1;
    const call_arguments = try self.allocator.alloc(*ast.Node, 2);
    call_arguments[0] = if (selection.from) |from| items[from] else try self.implicitIt(command);
    call_arguments[1] = if (selection.to) |to| items[to] else try self.implicitIt(command);
    const remaining = try self.allocator.alloc(*ast.Node, items.len - consumed);
    var position: usize = 0;
    for (items, 0..) |item, index| {
        if (selection.from != null and index == selection.from.?) continue;
        if (selection.to != null and index == selection.to.?) continue;
        remaining[position] = item;
        position += 1;
    }
    return .{ .call_arguments = call_arguments, .remaining = remaining };
}

/// スロットが既知なら、助詞が一つも一致しなくても不足分を「それ」で補完できる。
fn loopCommandSlots(self: *Parser, command: Token, arguments: []const *ast.Node) ?builtin_josi.BuiltinJosi {
    if (!self.isBuiltinCommandName(command.value) or isUserFunctionName(self, command.value) or
        isShadowedCommand(self, command.value) or isImportedFunctionName(self, command.value) or
        hasVisibleParameter(self, command.value)) return null;
    if (self.has_exported_range_function and std.mem.eql(u8, command.value, "範囲")) return null;
    const spec = builtin_josi.findJosi(command.value) orelse {
        // 標準命令でスロット表に載らないのは仮引数を持たない命令だけ。
        if (self.provisional_for_imports or !builtin_commands.isKnown(command.value)) return null;
        return .{ .name = command.value, .slot_starts = &.{}, .josi = &.{}, .is_variable = false };
    };
    // 暫定解析での一致はループ引数となる呼出しの先読みにだけ使う。
    // 『Aの配列複製を反復』も従来の未解決語の診断を維持する。
    if (self.provisional_for_imports or std.mem.eql(u8, command.value, "配列複製")) {
        for (arguments) |argument| {
            if (josiSlotMatches(spec.josi, argument.josi)) return spec;
        }
        return null;
    }
    return spec;
}

/// 公式`yCallFunc`と同じ助詞スロット順で、保留中の引数から呼出しへ渡す値だけを
/// 選ぶ。各スロットは末尾側から一致する値を1つ取り出し（複数異表記は同じ
/// スロット）、スロットへ割り当てられない値は`arguments`へ残す。ループの
/// 変数・開始値・終了値・増分は呼出しの助詞と一致しないため外側へ残り、
/// 直後の`parseFor`などが従来どおり助詞で取り出せる。
/// 保留中の全引数がスロットへ収まる場合は公式の並びと一致するので、
/// 意味解析の助詞照合を変えないよう元の順序をそのまま返す。
fn takeCommandArguments(self: *Parser, spec: builtin_josi.BuiltinJosi, arguments: *std.ArrayList(*ast.Node)) ParseFailure![]*ast.Node {
    const slot_count = spec.slot_starts.len;
    if (slot_count == 0) return &.{};
    const fixed_count = if (spec.is_variable) slot_count - 1 else slot_count;
    const variable_josi = if (spec.is_variable) spec.josi[spec.slot_starts[fixed_count]..] else &.{};
    const assigned = try self.allocator.alloc(?usize, fixed_count);
    defer self.allocator.free(assigned);
    @memset(assigned, null);

    // 可変長スロットに入る値を除き、固定スロットだけを末尾側から照合する。
    // 引数の添字を記録しておけば、選ばれなかった引数を複製せずに済む。
    var slot = fixed_count;
    while (slot > 0) {
        slot -= 1;
        const start = spec.slot_starts[slot];
        const end = if (slot + 1 < slot_count) spec.slot_starts[slot + 1] else spec.josi.len;
        var index = arguments.items.len;
        while (index > 0) {
            index -= 1;
            const josi = arguments.items[index].josi;
            if (!josiSlotMatches(spec.josi[start..end], josi) or josiSlotMatches(variable_josi, josi)) continue;
            if (std.mem.indexOfScalar(?usize, assigned, index) != null) continue;
            assigned[slot] = index;
            break;
        }
    }

    var selected: std.ArrayList(*ast.Node) = .empty;
    defer selected.deinit(self.allocator);
    for (assigned) |item| {
        if (item) |index| try selected.append(self.allocator, arguments.items[index]);
    }
    if (selected.items.len == 0 and !spec.is_variable) return &.{};

    // 可変長の値は元の順序のまま追加し、残る引数も同じ走査で前詰めする。
    var remaining: usize = 0;
    for (arguments.items, 0..) |argument, index| {
        if (std.mem.indexOfScalar(?usize, assigned, index) != null) continue;
        if (josiSlotMatches(variable_josi, argument.josi)) {
            try selected.append(self.allocator, argument);
        } else {
            arguments.items[remaining] = argument;
            remaining += 1;
        }
    }
    if (remaining == 0) return arguments.toOwnedSlice(self.allocator);
    arguments.items.len = remaining;
    return selected.toOwnedSlice(self.allocator);
}

/// 助詞スロットの異表記一覧に`josi`が一致するか。空文字列の異表記は
/// 助詞なしの値を表す（公式`popStack('')`）。
fn josiSlotMatches(alternatives: []const []const u8, josi: []const u8) bool {
    for (alternatives) |candidate| {
        if (candidate.len == 0) {
            if (josi.len == 0) return true;
        } else if (std.mem.eql(u8, candidate, josi)) return true;
    }
    return false;
}

/// 現在位置の助詞付き命令を呼び出し、結果を引数リストへ置き換える。
/// 置き換えた場合は`true`を返す。
pub fn callChainedBuiltinCommand(self: *Parser, arguments: *std.ArrayList(*ast.Node)) ParseFailure!bool {
    if (!self.isChainedBuiltinCommand(self.peek())) return false;
    const command = self.advance();
    const items = try arguments.toOwnedSlice(self.allocator);
    const parts = try rangeCallParts(self, command, items);
    const call = try self.makeCommandCall(command, if (parts) |split| split.call_arguments else items);
    arguments.* = .empty;
    if (parts) |split| try arguments.appendSlice(self.allocator, split.remaining);
    try arguments.append(self.allocator, call);
    return true;
}

/// 公式`yCall`相当の助詞シーケンス収集。先頭の値`first`に続けて助詞付きの
/// 値と既知命令名を読み、命令名の手前までに集まった値をその命令の引数として
/// 呼出し式を組み立てる（`Aが3以下`＝`以下(A,3)`、
/// `Dに"a"が辞書キー存在`＝`辞書キー存在(D,"a")`）。
/// 命令の助詞が無い、または連文助詞の場合はそこで呼出しが確定する
/// （公式`yCallFunc`の言い切り相当）。
/// カンマは公式`yValue`の読み飛ばしと同じく透過的に扱う。
/// 戻り値は解決後に残ったノード列で、`first`を先頭に含む。
pub fn collectJosiSequence(self: *Parser, first: *ast.Node) ParseFailure![]*ast.Node {
    var stack: std.ArrayList(*ast.Node) = .empty;
    try stack.append(self.allocator, first);
    while (true) {
        if (self.at(.identifier) and self.isKnownCommandName(self.peek().value)) {
            const command = self.advance();
            const items = try stack.toOwnedSlice(self.allocator);
            stack = .empty;
            const parts = try rangeCallParts(self, command, items);
            const call = try self.makeCommandCall(command, if (parts) |split| split.call_arguments else items);
            if (parts) |split| try stack.appendSlice(self.allocator, split.remaining);
            try stack.append(self.allocator, call);
            // 条件助詞は公式では命令語ではなく独立トークンで、`yIFCond`が
            // 呼出しの終端として消費する。lnakoは直前の命令語へ付くため、
            // ここで呼出し列を打ち切り、同じ行の真節を引数として取り込まない
            // （`もし、Aが30から50の範囲内ならば、「…」と表示。`）。
            if (isConditionalJosi(command.josi)) break;
            // 言い切り・連文の助詞はそこで一度切る（公式`yCallFunc`）。
            // ただし直後に演算子が続くなら、公式`yCall`は呼出し結果へ
            // `yGetArgOperator`を適用してシーケンスを続ける
            // （`Aの要素数+Bの要素数`の後半`要素数`は演算式全体を引数に取る）。
            if (command.josi.len == 0 or isSequenceJosi(command.josi)) {
                if (helpers.operatorInfo(self.peek().kind) == null) break;
                stack.items[stack.items.len - 1] = try expressions.parseOperatorTail(self, call, 0);
            }
            continue;
        }
        if (self.at(.comma)) {
            _ = self.advance();
            continue;
        }
        if (!helpers.canStartExpression(self.peek().kind)) break;
        try stack.append(self.allocator, try expressions.parseExpression(self, 0));
    }
    return stack.toOwnedSlice(self.allocator);
}

/// 公式`yCall`相当の式解析。`collectJosiSequence`の収集結果が単一の値に
/// 解決されるときだけ受理し、残った値があれば文法エラーにする。
pub fn parseJosiCallExpression(self: *Parser, first: *ast.Node) ParseFailure!*ast.Node {
    const stack = try self.collectJosiSequence(first);
    if (stack.len == 1) return stack[0];
    return self.fail(.unexpected_token, "命令呼び出しを構成できません", self.peek());
}

pub fn makeCommandCall(self: *Parser, command: Token, arguments: []*ast.Node) ParseFailure!*ast.Node {
    const call = try builder.makeNodeWithChildren(self, .function_call, command, arguments);
    call.name = command.value;
    call.josi = if (isSequenceJosi(command.josi)) "して" else command.josi;
    call.raw_josi = command.raw_josi;
    call.command_call = true;
    return call;
}

pub fn parseImplicitCallbackCall(self: *Parser, command: Token, arguments: []const *ast.Node) ParseFailure!*ast.Node {
    const callback_arguments: []ast.Argument = if (self.at(.left_paren)) try self.parseArguments() else &.{};
    const saved_command_scope = self.command_scope;
    const command_scope = self.functionCommandScope(command, callback_arguments, true);
    self.command_scope = &command_scope;
    defer self.command_scope = saved_command_scope;
    if (self.at(.eol)) self.skipEols();
    const body = try self.parseBlock(.{ .end = true });
    try self.requireEnd("『には』コールバック");
    const callback = try builder.makeNodeWithChildren(self, .anonymous_function, command, try builder.copyChildren(self, &.{body}));
    callback.arguments = callback_arguments;
    callback.josi = "";
    callback.raw_josi = "";
    // コールバックは引数スタック由来ではなく構文が挿入した合成ノードなので、
    // 呼出しの助詞スロット照合で未解決の単語として数えないよう印を付ける。
    callback.is_implicit_it = true;
    const call = try self.makeCommandCall(command, try builder.prepend(self, callback, arguments));
    call.josi = "して";
    return call;
}

pub fn implicitIt(self: *Parser, token: Token) ParseFailure!*ast.Node {
    const result = try builder.makeNode(self, .word, token);
    result.value = "それ";
    result.josi = "";
    result.raw_josi = "";
    result.is_implicit_it = true;
    return result;
}

pub fn parseJapaneseCommand(self: *Parser, start: Token, command: Token, arguments: []const *ast.Node) ParseFailure!?*ast.Node {
    const is_assign = std.mem.eql(u8, command.value, "代入");
    const is_define = std.mem.eql(u8, command.value, "定");
    const is_increment = std.mem.eql(u8, command.value, "増") or std.mem.eql(u8, command.value, "減");
    if (!is_assign and !is_define and !is_increment) return null;

    if (arguments.len == 0) return self.fail(.invalid_assignment, "代入先と値の指定が必要です", command);

    // 公式ySadameruは値の後ろの `{公開}`/`{非公開}` 属性を受理する。
    const attribute_is_export = if (is_define) try self.parseVariableAttribute(self.export_default) else self.export_default;

    // 「に代入」は「に」が代入先、「を」が値。「に定める」は「を」が定義対象、「に」が値。

    var target_index: ?usize = null;
    var value_index: ?usize = null;
    for (arguments, 0..) |arg, i| {
        const arg_is_target = if (is_define) isDefineTargetJosi(arg.josi) else isTargetJosi(arg.josi);
        const arg_is_value = if (is_define) isDefineValueJosi(arg.josi) else isValueJosi(arg.josi);
        if (arg_is_target) {
            if (target_index == null) target_index = i;
        } else if (arg_is_value) {
            if (value_index == null) value_index = i;
        }
    }

    if (is_assign or is_define) {
        var target: *ast.Node = undefined;
        var value: *ast.Node = undefined;
        if (target_index) |ti| {
            target = arguments[ti];
            // 公式ySadameruは値の助詞が無ければnop（=0）を初期値にする。
            value = if (value_index) |vi| arguments[vi] else if (is_define) try builder.omittedValue(self, command) else if (arguments.len > 1 and ti != 0) arguments[0] else try self.implicitIt(command);
        } else if (value_index) |vi| {
            value = arguments[vi];
            target = if (vi == 0) try self.implicitIt(command) else arguments[0];
        } else {
            target = arguments[0];
            value = if (arguments.len > 1) arguments[1] else try self.implicitIt(command);
        }
        // 公式ySadameruの定義対象は`word`に限る。配列要素・プロパティは
        // 『(定数名)を(値)に定める』の形ではないため文法エラーになる。
        if (is_define and target.kind != .word)
            return self.fail(.invalid_assignment, "『定める』文で定数が見当たりません。『(定数名)を(値)に定める』のように使います。", command);
        if (!is_define and target.kind != .word and target.kind != .array_reference and target.kind != .property_reference)
            return self.fail(.invalid_assignment, "代入先は変数・配列・プロパティである必要があります", command);

        const kind: ast.Kind = if (is_define and target.kind == .word)
            .variable_definition
        else switch (target.kind) {
            .array_reference => .array_assignment,
            .property_reference => .property_assignment,
            else => .assignment,
        };
        const target_children = if (target.kind == .array_reference or target.kind == .property_reference)
            try builder.assignmentPath(self, target)
        else
            target.children;
        const children = if (target_children.len == 0)
            try builder.copyChildren(self, &.{value})
        else
            try builder.prepend(self, value, target_children);
        const result = try builder.makeNodeWithChildren(self, kind, start, children);
        result.name = if (target.kind == .word) target.value else if (target.name.len > 0) target.name else target.value;
        result.josi = "";
        // `Aを1に定める`の宣言も公式ySadameru同様にモジュール変数として
        // 既定公開する。ASTのis_exportは既定falseなので、ここで明示する。
        if (kind == .variable_definition) {
            result.is_export = attribute_is_export;
            // 公式ySadameruは`createVar(word, true, ...)`で定数を作る。
            result.is_const = is_define;
        }
        result.check_array_init = kind == .array_assignment and (self.mode.dncl or self.mode.dncl2);
        return result;
    }

    // 公式yIncDec相当: 『を』助詞の直近引数が増減対象、『だけ』または無助詞の直近引数が増減量。
    // 『に』『から』等の助詞対象や、定数・式・prop[i]形への増減は構文エラー。
    var inc_target_index: ?usize = null;
    var inc_amount_index: ?usize = null;
    for (arguments, 0..) |arg, i| {
        if (std.mem.eql(u8, arg.josi, "を")) {
            inc_target_index = i;
        } else if (std.mem.eql(u8, arg.josi, "だけ") or arg.josi.len == 0) {
            inc_amount_index = i;
        }
    }
    const inc_usage = try std.fmt.allocPrint(self.allocator, "『{s}』文で定数が見当たりません。『(変数名)を(値)だけ{s}』のように使います。", .{ command.value, command.value });
    const inc_target = if (inc_target_index) |ti|
        arguments[ti]
    else
        return self.fail(.invalid_assignment, inc_usage, command);
    if (!isIncrementTargetPath(inc_target))
        return self.fail(.invalid_assignment, inc_usage, command);
    var amount: *ast.Node = undefined;
    if (inc_amount_index) |ai| {
        amount = arguments[ai];
    } else {
        const one = try builder.makeNode(self, .number, command);
        one.value = "1";
        one.number_value = 1;
        amount = one;
    }
    if (std.mem.eql(u8, command.value, "減")) {
        const minus_one = try builder.makeNode(self, .number, command);
        minus_one.value = "-1";
        minus_one.number_value = -1;
        amount = try builder.makeNodeWithChildren(self, .binary_operator, command, try builder.copyChildren(self, &.{ amount, minus_one }));
        amount.operator = "*";
        amount.josi = "";
    }
    if (inc_target.kind == .word) {
        const result = try builder.makeNodeWithChildren(self, .increment, start, try builder.copyChildren(self, &.{amount}));
        result.name = inc_target.value;
        result.josi = "";
        return result;
    }
    // A[i]をN増やす: 公式はコンテナと添字を一度だけ評価し、要素が未定義なら0に初期化する
    const target_path = try builder.assignmentPath(self, inc_target);
    const children = try builder.prepend(self, amount, target_path);
    const result = try builder.makeNodeWithChildren(self, .increment_indexed, start, children);
    result.name = if (inc_target.name.len > 0) inc_target.name else inc_target.value;
    result.josi = "";
    return result;
}

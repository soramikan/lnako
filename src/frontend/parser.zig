const std = @import("std");
const ast = @import("ast.zig");
const builtin_commands = @import("builtin_commands.zig");
const diagnostic = @import("diagnostic.zig");
const lexer = @import("lexer.zig");
const syntax_transform = @import("syntax_transform.zig");
const token_mod = @import("token.zig");

const Token = token_mod.Token;
const Kind = token_mod.Kind;

pub const helpers = @import("parser/helpers.zig");
pub const builder = @import("parser/builder.zig");
const conditions = @import("parser/conditions.zig");
const declarations = @import("parser/declarations.zig");
const loops = @import("parser/loops.zig");
pub const expressions = @import("parser/expressions.zig");
pub const commands = @import("parser/commands.zig");

const isConditionalJosi = helpers.isConditionalJosi;
const isSequenceJosi = helpers.isSequenceJosi;
const isTargetJosi = helpers.isTargetJosi;
const isValueJosi = helpers.isValueJosi;
const isDefineTargetJosi = helpers.isDefineTargetJosi;
const isDefineValueJosi = helpers.isDefineValueJosi;
const isImplicitCallbackJosi = helpers.isImplicitCallbackJosi;
const canStartExpression = helpers.canStartExpression;
const tokenStem = helpers.tokenStem;
const isIncrementTargetPath = helpers.isIncrementTargetPath;
const emptyToken = helpers.emptyToken;

pub const Error = lexer.Error || syntax_transform.Error || std.mem.Allocator.Error;

/// 取り込み先モジュールが残したモードを指定位置以降の文へ適用する。
/// 公式は取り込み先トークン列を取り込み文の位置へ結合して単一パースするため、
/// 取り込み先内のDNCLモード文が後続の取り込み元の文にも効く。
pub const TailMode = struct { position: usize, mode: token_mod.Mode };

/// 取り込み文の位置と、その文をパースした時点のモード。
/// mode はその時点の全モード（初期・文由来・tail適用を含む）、
/// own_mode は tail_modes 適用を除いたモード（初期モード＋文由来の有効化のみ）。
/// 循環取り込みコピーの再解析モードは own_mode 相当でしか再現できないため、
/// 取り込み後に効くtailモードとの区別が必要になる。
pub const ImportMode = struct { position: usize, mode: token_mod.Mode, own_mode: token_mod.Mode };

pub const CommandShadowNames = std.StringHashMapUnmanaged(void);
pub const CommandShadows = struct {
    root: CommandShadowNames = .empty,
    functions: std.AutoHashMapUnmanaged(usize, CommandShadowNames) = .empty,
};
pub const CommandScope = struct {
    names: CommandShadowNames,
    parameters: []const ast.Argument = &.{},
    parent: ?*const CommandScope = null,
};

pub const ParseOptions = struct {
    /// 拡張子やコマンドラインで強制される構文モード（字句変換とパーサ双方に効く）
    forced: token_mod.Mode = .{},
    /// 取り込み文位置のモードを継承するパーサ初期モード。
    /// 字句変換（syntax_transform）には適用しない。公式はconvertDNCLを
    /// ファイル単位で実行するため、取り込み元のモードが効くのはパーサフラグ
    /// （1始まり添字・逆順・自動初期化）だけである。
    initial: ?token_mod.Mode = null,
    /// 各取り込み文の直後に適用する、取り込み先モジュールの終端モード。
    tail_modes: []const TailMode = &.{},
    /// 公式の`func token`に相当する既知の命令名。助詞付きの命令名を、公式
    /// `yCallFunc`と同じく連鎖呼出しとして解決するために使う
    /// （`大文字変換を表示` = `表示(大文字変換(それ))`）。既定は生成済みの
    /// 一覧（`builtin_commands.function_names`）で、空を渡すと連鎖解決しない。
    builtin_commands: []const []const u8 = &builtin_commands.function_names,
    /// 取り込みを含むモジュールグラフで公開された同名関数がある。
    has_exported_range_function: bool = false,
    /// 取り込み先の公開関数名。公式`preDefineFunc`が取り込み後の結合
    /// トークン列から`func`として登録する名前に相当する。
    imported_commands: []const []const u8 = &.{},
    command_shadows: CommandShadows = .{},
    /// 取り込み先を読むための暫定解析。未知の述語や、組み込みと同名の
    /// 関数を含む文から取り込みを収集し、名前の解決後に厳密に再パースする。
    provisional_for_imports: bool = false,
};

/// 式・命令の再帰下降の入れ子の上限。公式も極端に深い入れ子を文法エラー
/// 『Maximum call stack size exceeded』で拒否する（v3.7.24・固定オラクルで
/// `((((1))))`は1,000段成功・2,000段失敗）。上限が無いとパーサ自身の再帰が
/// 深い括弧・ブロックでプロセススタックを使い切るため、位置付き診断へ収束させる。
pub const max_parse_nesting_depth: usize = 1024;

/// ASTの入れ子の上限。連鎖呼出しと左入れ子の演算子（`1+1+...`）はパーサの再帰を
/// 深くしないまま深いASTを作るため、別に測る。公式の実測境界は連鎖・`+`連鎖とも
/// 2,000段成功・3,000段失敗なので、その受理範囲を含む2048を上限にする。
/// 後段の意味解析と中間表現loweringはASTを再帰走査するため、上限を超える入力は
/// プロセスクラッシュではなく位置付き診断へ収束させる。
pub const max_ast_depth: usize = 2048;

pub const ParseResult = struct {
    stream: lexer.TokenStream,
    filename: []const u8,
    root: ?*ast.Node,
    diagnostics: []diagnostic.Diagnostic,
    /// パース終了時点のモード。取り込み元へ継続するモードの計算に使う。
    final_mode: token_mod.Mode = .{},
    /// 各取り込み文の位置とその時点のモード（出現順）。
    import_modes: []const ImportMode = &.{},

    pub fn deinit(self: *ParseResult) void {
        self.stream.deinit();
        self.* = undefined;
    }

    pub fn succeeded(self: ParseResult) bool {
        if (self.root == null) return false;
        for (self.diagnostics) |item| if (item.blocksCompilation()) return false;
        return true;
    }
};

/// 字句解析・構文変換を含めてソース全体を構文解析する。
/// 構文エラーは Zig の error ではなく diagnostics と root=null で返す。
/// 公式処理系が継続する廃止構文は、diagnosticを残したままrootを返す。
/// `ParseOptions`を既定値で解析する便宜API。既定の`builtin_commands`は生成済みの
/// 既知命令名の一覧（`builtin_commands.function_names`）なので、本番経路と同じく
/// 助詞付きの命令名を連鎖呼出しとして解決する（`大文字変換を表示`は
/// `表示(大文字変換(それ))`になる）。連鎖解決を止めたいテストは
/// `parseWithMode`へ空の`builtin_commands`を渡す。
pub fn parse(backing_allocator: std.mem.Allocator, source: []const u8, filename: []const u8) Error!ParseResult {
    return parseWithMode(backing_allocator, source, filename, .{});
}

/// `options.forced` は拡張子やコマンドラインで強制される構文モード（.dncl、--dncl など）。
/// `options.initial` は取り込み元から継承するパーサ初期モード、
/// `options.tail_modes` は取り込み先の終端モードを取り込み文の直後へ適用する。
pub fn parseWithMode(backing_allocator: std.mem.Allocator, source: []const u8, filename: []const u8, options: ParseOptions) Error!ParseResult {
    var stream = try lexer.tokenizeWithMode(backing_allocator, source, options.forced);
    errdefer stream.deinit();
    try syntax_transform.apply(&stream);

    const allocator = stream.arena.allocator();
    const owned_filename = try allocator.dupe(u8, filename);
    const command_scope = CommandScope{ .names = options.command_shadows.root };
    var parser = Parser{
        .allocator = allocator,
        .tokens = stream.tokens,
        .filename = owned_filename,
        // 公式は DNCLモード/DNCL2モード トークンが現れた位置からモードを有効化する
        // （yDNCLMode相当）。ディレクティブ検出による構文変換はファイル全体へ
        // 適用済みだが、添字・自動初期化の意味づけは取り込み元から継承した
        // モード（initial）と強制モード（forced）の両方が効いた状態で開始する。
        .mode = orMode(options.initial orelse .{}, options.forced),
        .own_mode = orMode(options.initial orelse .{}, options.forced),
        .tail_modes = options.tail_modes,
        .builtin_commands = options.builtin_commands,
        .has_exported_range_function = options.has_exported_range_function,
        .imported_commands = options.imported_commands,
        .command_shadows = options.command_shadows,
        .command_scope = &command_scope,
        .provisional_for_imports = options.provisional_for_imports,
        .user_functions = try helpers.collectUserFunctionNames(allocator, stream.tokens),
    };
    var root = parser.parseProgram() catch |err| switch (err) {
        error.ParseFailed => null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    // パーサの再帰では捕まえられない深い左入れ子（`1+1+...`）と連鎖呼出しを、
    // 再帰走査する意味解析・loweringへ渡す前に位置付き診断で止める。
    if (root) |node| {
        if (try parser.exceedAstDepth(node)) |span| {
            try parser.diagnostics.append(allocator, .{
                .code = .nesting_too_deep,
                .message = "式や命令の入れ子が深すぎます",
                .file = owned_filename,
                .span = span,
            });
            root = null;
        }
    }
    const diagnostics = try parser.diagnostics.toOwnedSlice(allocator);
    return .{
        .stream = stream,
        .filename = owned_filename,
        .root = root,
        .diagnostics = diagnostics,
        .final_mode = parser.mode,
        .import_modes = try parser.import_modes.toOwnedSlice(allocator),
    };
}

pub const ParseFailure = error{ ParseFailed, OutOfMemory };

fn orMode(a: token_mod.Mode, b: token_mod.Mode) token_mod.Mode {
    return .{
        .dncl = a.dncl or b.dncl,
        .dncl2 = a.dncl2 or b.dncl2,
        .indent = a.indent or b.indent,
    };
}

const Stop = packed struct {
    end: bool = false,
    else_branch: bool = false,
    error_branch: bool = false,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    filename: []const u8,
    mode: token_mod.Mode,
    /// tail_modes適用を除いたモード累積（初期モード＋モード文の有効化）。
    own_mode: token_mod.Mode,
    tail_modes: []const TailMode = &.{},
    /// 公式の`func token`に相当する既知の命令名（`ParseOptions.builtin_commands`）。
    builtin_commands: []const []const u8 = &.{},
    /// 公式`isExportDefault`相当。`!モジュール公開既定値=「非公開」`で偽になり、
    /// 属性を省略した宣言の公開設定の既定値になる（既定は公開）。
    export_default: bool = true,
    /// ソース内で定義された関数名（公式`NakoLexer.preDefineFunc`相当の先読み）。
    /// 公式はユーザー定義関数も`func token`にするため、助詞付きの単独語を
    /// 命令呼出しとして解決できるようにする。
    user_functions: []const []const u8 = &.{},
    /// 取り込み先の公開関数名（`ParseOptions.imported_commands`）。
    imported_commands: []const []const u8 = &.{},
    command_shadows: CommandShadows = .{},
    command_scope: ?*const CommandScope = null,
    /// 取り込み前の暫定解析か（`ParseOptions.provisional_for_imports`）。
    provisional_for_imports: bool = false,
    has_exported_range_function: bool = false,
    tail_cursor: usize = 0,
    import_modes: std.ArrayList(ImportMode) = .empty,
    index: usize = 0,
    delimited_expression_depth: usize = 0,
    /// 再帰下降の現在の深さ（`max_nesting_depth`と比較する）。
    nesting_depth: usize = 0,
    diagnostics: std.ArrayList(diagnostic.Diagnostic) = .empty,

    /// 再帰下降の一段分を数え、上限を超えたら位置付き診断にする。
    /// 上限が無いとパーサ自身の再帰が深い括弧・ブロックでプロセススタックを使い切る。
    pub fn enterNesting(self: *Parser) ParseFailure!void {
        self.nesting_depth += 1;
        if (self.nesting_depth > max_parse_nesting_depth) return self.fail(.nesting_too_deep, "式や命令の入れ子が深すぎます", self.peek());
    }

    pub fn leaveNesting(self: *Parser) void {
        self.nesting_depth -= 1;
    }

    /// 解析済みのASTの深さを、明示的なスタックで測る（再帰すると検査自体が
    /// プロセススタックを使い切る）。上限を超えたときだけ最深部の位置を返す。
    /// パーサの再帰深さでは捕まえられない左入れ子（`1+1+...`）と連鎖呼出しを、
    /// 後段の意味解析・loweringへ渡す前に止める。
    pub fn exceedAstDepth(self: *Parser, root: *ast.Node) std.mem.Allocator.Error!?ast.Span {
        return switch (try self.scanAstDepth(root, max_ast_depth, false)) {
            .depth => null,
            .exceeded => |span| span,
        };
    }

    /// 助詞呼出しを起点に新たに組み立てた演算の深さを測る。
    /// 呼出しノードは計算済みの深さを使い、そこから解析済みの引数へは降りない。
    pub fn loopArgumentDepth(self: *Parser, root: *ast.Node) ParseFailure!u16 {
        const limit = max_parse_nesting_depth - self.nesting_depth;
        return switch (try self.scanAstDepth(root, limit, true)) {
            .depth => |depth| @intCast(depth),
            .exceeded => self.fail(.nesting_too_deep, "式や命令の入れ子が深すぎます", self.peek()),
        };
    }

    const AstDepth = union(enum) { depth: usize, exceeded: ast.Span };

    fn scanAstDepth(self: *Parser, root: *ast.Node, limit: usize, comptime reuse_loop_depth: bool) std.mem.Allocator.Error!AstDepth {
        const Frame = struct { node: *ast.Node, index: usize = 0 };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, .{ .node = root });
        var max_depth: usize = 0;
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const cached = if (reuse_loop_depth) top.node.loop_argument_chain_depth else 0;
            if (top.index == 0) {
                const depth = stack.items.len - 1 + @max(1, @as(usize, cached));
                if (depth > limit) return .{ .exceeded = top.node.span };
                max_depth = @max(max_depth, depth);
            }
            if (cached != 0 or top.index == top.node.children.len) {
                _ = stack.pop();
                continue;
            }
            const child = top.node.children[top.index];
            top.index += 1;
            try stack.append(self.allocator, .{ .node = child });
        }
        return .{ .depth = max_depth };
    }

    pub fn parseProgram(self: *Parser) ParseFailure!*ast.Node {
        const root = try self.parseBlock(.{});
        if (!self.at(.eof)) return self.fail(.unexpected_token, "プログラム末尾に解釈できないトークンがあります", self.peek());
        return root;
    }

    /// 取り込み先モジュールの終端モードを、取り込み文の直後から適用する。
    /// 公式は取り込み先トークンを結合して単一パースするため、取り込み先内の
    /// DNCLモード文が後続の取り込み元の文にも効く。モードは単調に有効化される
    /// だけなので OR 適用で足りる。取り込み文自身の解析には適用しない
    /// （position は取り込み文の先頭なので `>` で比較する）。
    pub fn applyTailModes(self: *Parser) void {
        while (self.tail_cursor < self.tail_modes.len and
            self.peek().span.start > self.tail_modes[self.tail_cursor].position)
        {
            const tail = self.tail_modes[self.tail_cursor];
            self.mode.dncl = self.mode.dncl or tail.mode.dncl;
            self.mode.dncl2 = self.mode.dncl2 or tail.mode.dncl2;
            self.mode.indent = self.mode.indent or tail.mode.indent;
            self.tail_cursor += 1;
        }
    }

    /// 取り込み文の位置とその時点のモードを記録する。
    /// 取り込み先はこの時点のモードを継承してパースされる（公式の結合ストリーム相当）。
    pub fn recordImportMode(self: *Parser, node: *ast.Node) ParseFailure!void {
        try self.import_modes.append(self.allocator, .{ .position = node.span.start, .mode = self.mode, .own_mode = self.own_mode });
    }

    pub fn parseBlock(self: *Parser, stop: Stop) ParseFailure!*ast.Node {
        const first = self.peek();
        var children: std.ArrayList(*ast.Node) = .empty;
        while (!self.at(.eof) and !self.isStop(stop)) {
            const before = self.index;
            const node = try self.parseStatement();
            try children.append(self.allocator, node);
            if (self.index == before) return self.fail(.unexpected_token, "構文解析を進められません", self.peek());
        }
        return builder.makeNodeWithChildren(self, .block, first, try children.toOwnedSlice(self.allocator));
    }

    pub fn parseStatement(self: *Parser) ParseFailure!*ast.Node {
        // 文の解析は全てここを通るため、入れ子の上限はここで数える。ブロック・
        // 同一行の制御構文（`もし1ならばもし1ならば…`）・ループ本体・スコープ
        // 指定・無名関数は、いずれも`parseStatement`の再帰として深くなる。
        try self.enterNesting();
        defer self.leaveNesting();
        self.applyTailModes();
        const token = self.peek();
        if (self.isImportDirective()) return self.parseImportDirective();
        if (self.isLegacySequentialDirective()) return self.parseLegacySequentialDirective();
        if (self.isLegacyAsyncDirective()) return self.parseLegacyAsyncDirective();
        if (token.kind == .identifier and std.mem.eql(u8, token.value, "それ") and std.mem.eql(u8, token.josi, "は")) return self.parseImplicitResultAssignment();
        return switch (token.kind) {
            .eol => self.parseEol(),
            .keyword_if => self.parseIf(),
            .keyword_after_test => self.parsePostTestLoop(),
            .keyword_error_guard => self.parseTryExcept(),
            .keyword_break => self.simpleStatement(.break_statement),
            .keyword_continue => self.simpleStatement(.continue_statement),
            .def_func => self.parseFunctionDefinition(false),
            .def_test => self.parseFunctionDefinition(true),
            .keyword_let => self.parseDeclaration(false),
            .keyword_const => self.parseDeclaration(true),
            .keyword_import => self.parseImport(),
            .question_display => self.parseDebugDisplay(),
            .keyword_here_end, .keyword_else, .keyword_error => self.fail(.unexpected_token, "対応する構文の開始がありません", token),
            else => blk: {
                if (self.isModeDirective()) break :blk self.parseModeDirective();
                if (self.isTowaDeclaration() or self.canStartAssignment()) break :blk self.parseAssignment();
                const statement = try self.parseCallOrControl();
                // 公式`ySentence`は、命令呼出しの直後に『ならば』が続く場合を
                // 「もし」省略形の条件文として扱う（`Aが5と等しいならば`）。
                // lnakoの字句解析は『ならば』を直前の語の助詞にするため、
                // 文の末尾助詞で判定する。ただし公式が条件文へ昇格させるのは
                // `yCall`が命令呼出しで確定した場合だけなので、公式の`func token`
                // に相当する既知の命令名・ユーザー定義関数の呼出しに限る。
                // 範囲演算子（`1…5`）や単独語は命令呼出しではなく、未定義語
                // （`1を未定義Fならば`）は公式も未解決語として拒否する。
                // C風呼出しは公式も条件文へ入れてから名前解決で失敗するため、
                // 既知名の確認は行わない。
                if (statement.kind == .function_call and isConditionalJosi(statement.josi) and
                    (statement.is_c_style_call or
                        ((statement.command_call or statement.children.len == 0) and
                            (self.isKnownCommandName(statement.name) or
                                (self.provisional_for_imports and statement.command_call)))))
                {
                    break :blk self.parseIfThen(token, try self.finishCondition(statement));
                }
                // 連文の末尾が条件助詞付きの命令呼出しの場合も、公式と同じく
                // 末尾の呼出しを条件文へ昇格させる
                // （`XしてAが1と等しいならば戻る`は`block[X, if(等しい){戻る}]`）。
                if (statement.kind == .block and statement.children.len > 0) {
                    const last = statement.children[statement.children.len - 1];
                    if (last.kind == .function_call and isConditionalJosi(last.josi) and
                        (last.is_c_style_call or
                            ((last.command_call or last.children.len == 0) and
                                (self.isKnownCommandName(last.name) or
                                    (self.provisional_for_imports and last.command_call)))))
                    {
                        const if_node = try self.parseIfThen(token, try self.finishCondition(last));
                        const children = try self.allocator.alloc(*ast.Node, statement.children.len);
                        @memcpy(children[0 .. children.len - 1], statement.children[0 .. statement.children.len - 1]);
                        children[children.len - 1] = if_node;
                        break :blk try builder.makeNodeWithChildren(self, .block, token, children);
                    }
                }
                break :blk statement;
            },
        };
    }

    pub fn parseImplicitResultAssignment(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        const value = try self.parseCallExpression();
        const node = try builder.makeNodeWithChildren(self, .assignment, start, try builder.copyChildren(self, &.{value}));
        node.name = "それ";
        node.josi = "";
        return node;
    }

    pub fn parseEol(self: *Parser) ParseFailure!*ast.Node {
        const token = self.advance();
        return builder.makeNode(self, .eol, token);
    }

    pub fn simpleStatement(self: *Parser, kind: ast.Kind) ParseFailure!*ast.Node {
        const token = self.advance();
        return builder.makeNode(self, kind, token);
    }

    pub fn parseModeDirective(self: *Parser) ParseFailure!*ast.Node {
        const first = self.advance();
        // 公式yDNCLMode相当: この文の位置から配列モードを有効化し、空行を返す。
        if (first.kind == .keyword_dncl_mode) {
            self.mode.dncl = true;
            self.own_mode.dncl = true;
            return builder.makeNode(self, .eol, first);
        }
        if (first.kind == .keyword_dncl2_mode) {
            self.mode.dncl2 = true;
            self.own_mode.dncl2 = true;
            return builder.makeNode(self, .eol, first);
        }
        if (first.kind == .not) {
            const directive = try self.require(.identifier, "『!』の後ろにモード名が必要です");
            if (std.mem.eql(u8, directive.value, "モジュール公開既定値")) {
                _ = try self.require(.equal, "モジュール公開既定値に『=』が必要です");
                const setting = try expressions.parseExpression(self, 0);
                // 公式yExportDefault: 『公開』以外は非公開を既定にする。
                self.export_default = setting.kind == .string and std.mem.eql(u8, setting.value, "公開");
                return builder.makeNode(self, .eol, first);
            }
            const node = try builder.makeNode(self, .run_mode, first);
            node.value = if (std.mem.eql(u8, directive.value, "厳チェック")) "厳しくチェック" else directive.value;
            return node;
        }
        const node = try builder.makeNode(self, .run_mode, first);
        node.value = first.value;
        return node;
    }

    pub fn parseLegacySequentialDirective(self: *Parser) ParseFailure!*ast.Node {
        const directive = self.advance();
        try self.reportLegacyDeprecation(directive, "『逐次実行』構文は廃止されました(https://nadesi.com/v3/doc/go.php?944)。");
        // 公式は廃止語句を消費した後、次のトークンを位置に持つ空文を返す。
        // 実際の改行や後続文は次のparseStatementへ渡して継続する。
        return builder.makeNode(self, .eol, self.peek());
    }

    pub fn parseLegacyAsyncDirective(self: *Parser) ParseFailure!*ast.Node {
        _ = self.advance(); // !
        _ = self.advance(); // 非同期モード
        // 公式のlogger.errorも、!非同期モードを消費した後のpeekを位置に使う。
        try self.reportLegacyDeprecation(self.peek(), "『非同期モード』構文は廃止されました(https://nadesi.com/v3/doc/go.php?1028)。");
        return builder.makeNode(self, .eol, self.peek());
    }

    pub fn reportLegacyDeprecation(self: *Parser, token: Token, message: []const u8) ParseFailure!void {
        self.diagnostics.append(self.allocator, .{
            .severity = .error_severity,
            .code = .legacy_deprecated,
            .message = message,
            .file = self.filename,
            .span = token.span,
        }) catch return error.OutOfMemory;
    }

    pub fn isLegacySequentialDirective(self: *Parser) bool {
        return self.peek().kind == .identifier and std.mem.eql(u8, self.peek().value, "逐次実行");
    }

    pub fn isLegacyAsyncDirective(self: *Parser) bool {
        const token = self.peek();
        const next = self.peekAhead(1);
        return token.kind == .not and next.kind == .keyword_async and
            std.mem.eql(u8, next.value, "非同期モード");
    }

    pub fn isModeDirective(self: *Parser) bool {
        const token = self.peek();
        if (token.kind == .not) {
            const next = self.peekAhead(1);
            return next.kind == .identifier and (std.mem.eql(u8, next.value, "厳チェック") or
                std.mem.eql(u8, next.value, "モジュール公開既定値") or
                std.mem.eql(u8, next.value, "非同期モード"));
        }
        return token.kind == .keyword_mode or token.kind == .keyword_async or
            token.kind == .keyword_dncl_mode or token.kind == .keyword_dncl2_mode or
            (token.kind == .identifier and (std.mem.eql(u8, token.value, "厳チェック") or
                std.mem.eql(u8, token.value, "モジュール公開既定値") or
                std.mem.eql(u8, token.value, "実行速度優先") or
                std.mem.eql(u8, token.value, "パフォーマンスモニタ適用")));
    }

    pub const parseIfCondition = conditions.parseIfCondition;
    const finishCondition = conditions.finishCondition;
    pub const collectJosiSequence = commands.collectJosiSequence;
    pub const parseJosiCallExpression = commands.parseJosiCallExpression;
    pub const parseIf = conditions.parseIf;
    pub const parseIfThen = conditions.parseIfThen;

    pub fn parsePostTestLoop(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        if (self.at(.keyword_repeat)) _ = self.advance();
        if (self.at(.keyword_here_from)) _ = self.advance();
        self.skipEols();
        const body = try self.parseBlock(.{ .end = true });
        if (self.at(.keyword_here_end)) _ = self.advance();
        self.skipCommas();
        var condition: *ast.Node = if (self.at(.eol) or self.at(.eof)) try builder.numberOne(self, start) else try expressions.parseExpression(self, 0);
        if (self.identifierValue("なる") and (std.mem.eql(u8, self.peek().josi, "まで") or std.mem.eql(u8, self.peek().josi, "までの"))) {
            const until = self.advance();
            condition = try builder.unary(self, "not", condition, until);
            condition.josi = "";
            condition.raw_josi = "";
        }
        if (self.at(.keyword_repeat_while)) _ = self.advance();
        return builder.makeNodeWithChildren(self, .post_test_loop, start, try builder.copyChildren(self, &.{ condition, body }));
    }

    pub fn parseTryExcept(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        self.skipEols();
        const body = try self.parseBlock(.{ .error_branch = true });
        if (!self.at(.keyword_error)) return self.fail(.invalid_control_statement, "『エラー監視』に『エラーならば』がありません", self.peek());
        const error_token = self.advance();
        if (!isConditionalJosi(error_token.josi) and self.identifierValue("ならば")) _ = self.advance();
        self.skipEols();
        const handler = try self.parseBlock(.{ .end = true });
        try self.requireEnd("『エラー監視』文");
        return builder.makeNodeWithChildren(self, .try_except, start, try builder.copyChildren(self, &.{ body, handler }));
    }

    pub fn parseFunctionDefinition(self: *Parser, is_test: bool) ParseFailure!*ast.Node {
        const start = self.advance();
        var is_export = true;
        if (self.at(.left_brace)) {
            _ = self.advance();
            const attribute = try self.require(.identifier, "関数属性が必要です");
            if (std.mem.eql(u8, attribute.value, "非公開")) is_export = false;
            if (std.mem.eql(u8, attribute.value, "公開") or std.mem.eql(u8, attribute.value, "エクスポート")) is_export = true;
            _ = try self.require(.right_brace, "関数属性を閉じる『}』が必要です");
        }

        var arguments: []ast.Argument = &.{};
        if (self.at(.left_paren)) arguments = try self.parseArguments();
        const name_token = try self.require(.identifier, "関数名が必要です");
        if (arguments.len == 0 and self.at(.left_paren)) arguments = try self.parseArguments();
        if (name_token.josi.len != 0 and !std.mem.eql(u8, name_token.josi, "とは")) {
            return self.fail(.invalid_function_definition, "関数名の後ろには『とは』が必要です", name_token);
        }

        // 名前付き関数の本体は外側の仮引数を捕捉しない。
        const saved_command_scope = self.command_scope;
        const command_scope = self.functionCommandScope(start, arguments, false);
        self.command_scope = &command_scope;
        defer self.command_scope = saved_command_scope;

        const body = if (self.at(.eol) or self.at(.keyword_here_from)) blk: {
            if (self.at(.keyword_here_from)) _ = self.advance();
            self.skipEols();
            const block = try self.parseBlock(.{ .end = true });
            try self.requireEnd("関数定義");
            break :blk block;
        } else try builder.wrapSingle(self, try self.parseStatement());

        const node = try builder.makeNodeWithChildren(self, if (is_test) .test_definition else .function_definition, start, try builder.copyChildren(self, &.{body}));
        node.name = if (is_test) tokenStem(name_token) else name_token.value;
        node.arguments = arguments;
        node.is_export = is_export;
        return node;
    }

    pub fn parseArguments(self: *Parser) ParseFailure![]ast.Argument {
        _ = try self.require(.left_paren, "引数を始める『(』が必要です");
        // 公式の字句後処理`preDefineFunc`は`|`・カンマ・空白で区切られた
        // 仮引数名の出現をすべて集め、名前ごとに助詞候補をまとめたうえで
        // 初出順の1引数として登録する。`(Aに|Bを|Aへ)`はAの候補[に,へ]と
        // Bの候補[を]になり、Aが2スロットにはならない。
        //
        // 候補は名前ごとの可変長リストへ積み、最後に1回だけ`|`区切りへ
        // 連結する。以前のように候補を追加するたびに累積文字列全体を
        // コピーすると、同じ名前の候補n個でO(n^2)の領域と時間を要する。
        var arguments: std.ArrayList(ast.Argument) = .empty;
        var candidates: std.ArrayList(std.ArrayList([]const u8)) = .empty;
        var slot_by_name: std.StringHashMapUnmanaged(usize) = .empty;
        // `arguments`と候補の内容は呼出し元のarenaへ残す。エラー時は
        // 呼出し元がarenaごと破棄するため、ここでは途中結果を解放しない。
        errdefer slot_by_name.deinit(self.allocator);
        // 公式`preDefineFunc`の`isFuncPointer`相当。`{関数}`は区切りを挟んで
        // 直後の仮引数名へ掛かり、同じ名前の初出にだけ記録される。
        var next_is_function_pointer = false;
        while (!self.at(.right_paren) and !self.at(.eof)) {
            if (self.at(.comma) or self.at(.pipe)) {
                _ = self.advance();
                continue;
            }
            if (self.at(.function_ref)) {
                _ = self.advance();
                next_is_function_pointer = true;
                continue;
            }
            const token = try self.require(.identifier, "引数名が必要です");
            const existing = slot_by_name.get(token.value);
            const slot = existing orelse blk: {
                const index = arguments.items.len;
                try slot_by_name.put(self.allocator, token.value, index);
                try arguments.append(self.allocator, .{ .name = token.value, .josi = "", .span = token.span });
                try candidates.append(self.allocator, .empty);
                break :blk index;
            };
            if (next_is_function_pointer and existing == null) arguments.items[slot].function_pointer = true;
            next_is_function_pointer = false;
            try candidates.items[slot].append(self.allocator, token.josi);
        }
        _ = try self.require(.right_paren, "引数定義を閉じる『)』が必要です");
        for (arguments.items, 0..) |*argument, slot| {
            const choices = &candidates.items[slot];
            var length: usize = if (choices.items.len > 0) choices.items.len - 1 else 0;
            for (choices.items) |choice| length += choice.len;
            const josi = try self.allocator.alloc(u8, length);
            var offset: usize = 0;
            for (choices.items, 0..) |choice, index| {
                if (index > 0) {
                    josi[offset] = '|';
                    offset += 1;
                }
                @memcpy(josi[offset..][0..choice.len], choice);
                offset += choice.len;
            }
            argument.josi = josi;
            choices.deinit(self.allocator);
        }
        slot_by_name.deinit(self.allocator);
        candidates.deinit(self.allocator);
        return arguments.toOwnedSlice(self.allocator);
    }

    /// 宣言文と代入文の解析は `parser/declarations.zig` へ分離する
    /// （`parser.zig`のサイズ上限を保つため）。
    pub const parseDeclaration = declarations.parseDeclaration;
    pub const parseVariableAttribute = declarations.parseVariableAttribute;
    pub const isTowaDeclaration = declarations.isTowaDeclaration;
    pub const parseAssignment = declarations.parseAssignment;
    pub const VariableAttribute = declarations.VariableAttribute;

    /// 繰り返し・反復のループ構文解析は `parser/loops.zig` へ分離する
    /// （`parser.zig`のサイズ上限を保つため）。
    pub const atLoopKeyword = loops.atLoopKeyword;
    pub const atLoopKeywordAhead = loops.atLoopKeywordAhead;
    pub const atForLoopKeywordAhead = loops.atForLoopKeywordAhead;
    pub const atLoopKeywordAfterCommand = loops.atLoopKeywordAfterCommand;
    pub const parseRepeatTimes = loops.parseRepeatTimes;
    pub const parseWhile = loops.parseWhile;
    pub const parseFor = loops.parseFor;
    pub const popJosiArgument = loops.popJosiArgument;
    pub const parseForeach = loops.parseForeach;
    pub const parseLoopBody = loops.parseLoopBody;
    const hasProvisionalLoopHeader = loops.hasProvisionalLoopHeader;
    const parseProvisionalLoop = loops.parseProvisionalLoop;

    /// `取込 <expr>` の文頭形式。
    pub fn parseImport(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        const path = try expressions.parseExpression(self, 0);
        const node = try builder.makeNodeWithChildren(self, .import, start, try builder.copyChildren(self, &.{path}));
        node.value = path.value;
        try self.recordImportMode(node);
        return node;
    }

    pub fn isImportDirective(self: *Parser) bool {
        if (!self.at(.not) or (self.peekAhead(1).kind != .string and self.peekAhead(1).kind != .string_template)) return false;
        var offset: usize = 2;
        while (self.peekAhead(offset).kind != .eol and self.peekAhead(offset).kind != .eof) : (offset += 1) {
            if (self.peekAhead(offset).kind == .keyword_import) return true;
        }
        return false;
    }

    pub fn parseImportDirective(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        const path_token = self.advance();
        const path = try builder.valueNode(self, .string, path_token);
        _ = try self.require(.keyword_import, "取り込み文に『取り込む』が必要です");
        const node = try builder.makeNodeWithChildren(self, .import, start, try builder.copyChildren(self, &.{path}));
        node.value = path.value;
        node.josi = "";
        try self.recordImportMode(node);
        return node;
    }

    pub fn parseDebugDisplay(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        const value = try expressions.parseExpression(self, 0);
        const node = try builder.makeNodeWithChildren(self, .function_call, start, try builder.copyChildren(self, &.{value}));
        node.name = "ハテナ関数実行";
        return node;
    }

    pub fn canStartAssignment(self: *Parser) bool {
        var i = self.index;
        var nesting: usize = 0;
        while (i < self.tokens.len) : (i += 1) {
            const token = self.tokens[i];
            switch (token.kind) {
                .eol, .eof => return false,
                .left_paren, .left_bracket, .left_brace => nesting += 1,
                .right_paren, .right_bracket, .right_brace => if (nesting > 0) {
                    nesting -= 1;
                },
                .equal => if (nesting == 0 and !std.mem.eql(u8, token.lexeme, "==")) return true,
                else => {},
            }
        }
        return false;
    }

    pub fn parseLValue(self: *Parser) ParseFailure!*ast.Node {
        const token = try self.require(.identifier, "代入先の変数名が必要です");
        var base = try builder.valueNode(self, .word, token);
        while (true) {
            if (self.at(.at)) {
                const at_token = self.advance();
                // 公式はprop[i]形（プロパティ参照への添字適用）を受理しない
                if (base.kind == .property_reference) return self.fail(.invalid_array_access, "配列アクセスで指定ミス", at_token);
                const index = try builder.dnclArrayIndex(self, try expressions.parsePrimary(
                    self,
                ));
                base = try builder.reference(self, .array_reference, base, &.{index}, at_token);
                continue;
            }
            if (self.at(.left_bracket)) {
                const open = self.advance();
                if (base.kind == .property_reference) return self.fail(.invalid_array_access, "配列アクセスで指定ミス", open);
                self.delimited_expression_depth += 1;
                defer self.delimited_expression_depth -= 1;
                var indexes: std.ArrayList(*ast.Node) = .empty;
                while (!self.at(.right_bracket) and !self.at(.eof)) {
                    const items = try expressions.parseDelimitedSequence(self);
                    // 添字は単一の値に解決される必要がある（公式`yCalc`の結果相当）。
                    if (items.len != 1) return self.fail(.unexpected_token, "命令呼び出しを構成できません", self.peek());
                    const index = items[0];
                    // 読み出し側と同じく、公式はfunc tokenをカンマ直前では
                    // 値として受理しない（代入側のlet_arrayでも指定ミスになる）。
                    if (index.kind == .word and index.josi.len == 0 and !index.grouped and self.at(.comma)) index.bare_index_word = true;
                    try indexes.append(self.allocator, try builder.dnclArrayIndex(self, index));
                    // 代入側は公式のlet_array同様にカンマ区切りの次元数制限がない
                    if (!self.at(.comma)) break;
                    _ = self.advance();
                }
                const close = try self.require(.right_bracket, "配列添字を閉じる『]』が必要です");
                builder.dnclReverseIndexes(self, indexes.items);
                base = try builder.reference(self, .array_reference, base, try indexes.toOwnedSlice(self.allocator), open);
                base.josi = close.josi;
                continue;
            }
            if (self.at(.property)) {
                const property_token = self.advance();
                const name = self.advance();
                if (name.kind != .identifier and name.kind != .string) return self.fail(.expected_name, "『$』の後ろにプロパティ名が必要です", name);
                const property = try builder.valueNode(self, .string, name);
                base = try builder.reference(self, .property_reference, base, &.{property}, property_token);
                base.josi = name.josi;
                continue;
            }
            break;
        }
        return base;
    }

    pub fn parseCallOrControl(self: *Parser) ParseFailure!*ast.Node {
        const start = self.peek();
        var arguments: std.ArrayList(*ast.Node) = .empty;
        var chained_calls: std.ArrayList(*ast.Node) = .empty;
        while (!self.at(.eol) and !self.at(.eof) and !self.at(.keyword_here_end) and !self.at(.keyword_else)) {
            if (self.at(.identifier) and isImplicitCallbackJosi(self.peek().josi)) {
                const command = self.advance();
                const call = try self.parseImplicitCallbackCall(command, arguments.items);
                if (chained_calls.items.len == 0) return call;
                try chained_calls.append(self.allocator, call);
                return builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
            }
            if (self.at(.keyword_return)) {
                const keyword = self.advance();
                // 公式yReturnはpopStack(['で','を'])を戻り値にし、無ければ
                // nop（=『それ』）を使う。引数を取らない『戻す』も現在の
                // 『それ』を返すため、ここでも暗黙の『それ』を補う。
                const value = if (arguments.items.len > 0) arguments.items[arguments.items.len - 1] else try self.implicitIt(keyword);
                const result = try builder.makeNodeWithChildren(self, .return_statement, start, try builder.copyChildren(self, &.{value}));
                result.josi = "";
                return self.finishChained(start, &chained_calls, result);
            }
            if ((self.at(.keyword_repeat_count) or self.at(.keyword_repeat_while) or self.at(.keyword_foreach)) and
                self.hasProvisionalLoopHeader(arguments.items))
            {
                const keyword = self.advance();
                const loop = try self.parseProvisionalLoop(start, keyword, arguments.items);
                return self.finishChained(start, &chained_calls, loop);
            }
            if (self.at(.keyword_repeat_count)) {
                const keyword = self.advance();
                const count = if (arguments.items.len > 0) arguments.items[arguments.items.len - 1] else try self.implicitIt(keyword);
                // 回数より前に残った実引数は公式の未解決単語と同じく構文エラー
                // （`5を3回繰り返す`の『5を』）。連文が挿入した暗黙『それ』
                // だけは後続命令への足場として残存を許す。
                for (arguments.items[0..arguments.items.len -| 1]) |arg| {
                    if (!helpers.isImplicitItMarker(arg))
                        try self.failUnresolvedWords(arguments.items[0..arguments.items.len -| 1]);
                }
                return self.finishChained(start, &chained_calls, try self.parseRepeatTimes(start, count));
            }
            if (self.at(.keyword_repeat_while)) {
                _ = self.advance();
                if (arguments.items.len == 0) return self.fail(.invalid_control_statement, "『間』の前に条件式が必要です", start);
                // 条件式より前に残った実引数も公式と同じく未解決の単語になる
                // （`NでAが5以下の間`の『Nで』）。
                for (arguments.items[0 .. arguments.items.len - 1]) |arg| {
                    if (!helpers.isImplicitItMarker(arg))
                        try self.failUnresolvedWords(arguments.items[0 .. arguments.items.len - 1]);
                }
                return self.finishChained(start, &chained_calls, try self.parseWhile(start, arguments.items[arguments.items.len - 1]));
            }
            if (self.at(.keyword_repeat)) {
                const loop_arguments = self.rangeArguments(&arguments, &chained_calls);
                return self.finishChained(start, &chained_calls, try self.parseFor(start, loop_arguments));
            }
            if (self.at(.keyword_foreach)) {
                const keyword = self.advance();
                // 公式yForEachは「を」助詞の値を反復対象とし、省略時は「それ」を
                // 使う。「で」助詞の語をループ変数として受け取る
                // （`AをBで反復`/`NでAを反復`）。
                const collection = popJosiArgument(&arguments, "を") orelse try self.implicitIt(keyword);
                var variable: []const u8 = "";
                if (popJosiArgument(&arguments, "で")) |name_argument| {
                    if (name_argument.kind != .word)
                        return self.fail(.invalid_control_statement, "『(変数名)で(配列)を反復』で指定してください。", keyword);
                    variable = name_argument.value;
                }
                const statement = try self.parseForeach(start, collection, variable);
                // `Aを「,」で区切って反復`のような命令の連文は、公式では呼出しが
                // 先行文として実行され結果が「それ」へ残る。残った非マーカーの
                // 引数を先行文として評価するブロックへ包む。連文が挿入した暗黙の
                // 『それ』は先行呼出しの結果そのものなので独立文にしない。
                var result = statement;
                var preceding: std.ArrayList(*ast.Node) = .empty;
                for (arguments.items) |arg| {
                    if (!helpers.isImplicitItMarker(arg))
                        try preceding.append(self.allocator, arg);
                }
                if (preceding.items.len > 0) {
                    try preceding.append(self.allocator, statement);
                    result = try builder.makeNodeWithChildren(self, .block, start, try preceding.toOwnedSlice(self.allocator));
                    result.josi = "";
                    result.raw_josi = "";
                }
                // 繰り返しの前に連文で積んだ呼出し（`「前」と表示して…反復`）を
                // 失わないよう、確定文と同じくfinishChainedで包む。
                return self.finishChained(start, &chained_calls, result);
            }
            if (self.at(.keyword_import)) {
                const command = self.advance();
                if (arguments.items.len == 0) return self.fail(.expected_expression, "取り込み先が必要です", command);
                const path = arguments.items[arguments.items.len - 1];
                const node = try builder.makeNodeWithChildren(self, .import, start, try builder.copyChildren(self, &.{path}));
                node.value = path.value;
                node.josi = "";
                try self.recordImportMode(node);
                return self.finishChained(start, &chained_calls, node);
            }
            if ((self.identifierValue("増") or self.identifierValue("減")) and self.peekAhead(1).kind == .keyword_repeat) {
                const loop_arguments = self.rangeArguments(&arguments, &chained_calls);
                return self.finishChained(start, &chained_calls, try self.parseFor(start, loop_arguments));
            }

            // 助詞付きの既知命令名は、公式`yCallFunc`と同じく命令として呼び出し、
            // 結果を次の命令の引数にする（`大文字変換を表示`）。
            if (self.isChainedBuiltinCommand(self.peek())) {
                if (try self.resolveCommandName(start, &arguments, &chained_calls)) |statement| return statement;
                continue;
            }

            if (chained_calls.items.len > 0 and self.at(.identifier)) {
                // 連文の続きが引数（「に」「を」「へ」等）で始まる場合、
                // その識別子を命令と誤認せず、下のparseExpression経由で引数として処理する。
                // 条件助詞（`ならば`等）は命令として確定し、条件文へ昇格させる。
                const token = self.peek();
                if ((token.josi.len > 0 and !isSequenceJosi(token.josi) and !isImplicitCallbackJosi(token.josi) and
                    !isConditionalJosi(token.josi)) or
                    (token.josi.len == 0 and self.peekAhead(1).kind == .left_paren))
                {
                    // 助詞なし識別子の直後が『(』ならC風呼出しの式。
                    // resolveCommandName側と同じく命令として確定せず、
                    // 式の解析へ委ねる（`1を表示してF(1)`）。
                    // fall through to parseExpression.
                } else {
                    const command = self.advance();
                    const call = try self.makeCommandCall(command, try arguments.toOwnedSlice(self.allocator));
                    try chained_calls.append(self.allocator, call);
                    if (isSequenceJosi(command.josi)) {
                        arguments = .empty;
                        try arguments.append(self.allocator, try self.implicitIt(command));
                        continue;
                    }
                    return builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
                }
            }

            const expression = try expressions.parseExpression(self, 0);
            if (expression.kind == .function_call and self.isTerminator()) {
                // 範囲演算子のような演算子由来の疑似呼出し（助詞呼出しでも
                // C風呼出しでもないfunction_call）は命令呼出しではないため、
                // 文の末尾に来ても公式と同じく『不完全な文です』で拒否する。
                if (expression.children.len > 0 and !expression.command_call and !expression.is_c_style_call) {
                    const leftovers = [_]*ast.Node{expression};
                    return self.failIncompleteStatement(start, &leftovers);
                }
                // 保留中の実引数がある終端呼出しはそのまま返せない。`5をF(1)`の
                // 『5を』は公式では未解決の単語として構文エラーになるため、
                // 残った実引数だけを『不完全な文です』の未解決判定へ通す。
                // 連文が挿入した暗黙の『それ』だけが残る場合は実引数ではない
                // ため、呼出しを連文ブロックの一部として返す
                // （`1を表示してF(1)`は表示とF(1)を順に実行する）。
                var only_implicit_it = true;
                for (arguments.items) |arg| {
                    if (!helpers.isImplicitItMarker(arg)) {
                        only_implicit_it = false;
                        break;
                    }
                }
                if (only_implicit_it) return self.finishChained(start, &chained_calls, expression);
                return self.failIncompleteStatement(start, try self.realArguments(arguments.items));
            }
            try arguments.append(self.allocator, expression);

            // 公式`yCallValue`はcall_valueの直後の『@』『[』『.』をpostfix
            // として続けない（`F()()@0`・`F()()[0]`・`F()().x`はcall_value
            // 未解決の文法エラー）。括弧で括ったcall_valueは通常の値なので
            // postfixを許すため、ここでは非グループのcall_valueだけを対象に
            // 公式と同じ『不完全な文です。『call_value』が解決していません』
            // で拒否する。『@』『.』は式を開始できないため助詞の有無に関わらず
            // 拒否するが、『[』は助詞付きcall_valueの直後では新たな配列
            // リテラル引数の開始になるため（`F()()と[1,2]を連結`）、助詞を
            // 持たないcall_valueの直後だけを拒否対象にする。ただし条件助詞
            // （なら・たら等）は公式では文レベルの条件構文でcall_valueがその
            // 境界で先に失敗するため、『[』は引数として読まれず同じく拒否する
            // （`F()()なら[1]を表示`は公式でも『call_value』未解決）。
            if (expression.kind == .call_value and !expression.grouped and
                (self.at(.at) or self.at(.property) or
                    (self.at(.left_bracket) and
                        (expression.josi.len == 0 or isConditionalJosi(expression.josi)))))
            {
                const leftovers = [_]*ast.Node{expression};
                return self.failIncompleteStatement(start, &leftovers);
            }

            if (self.at(.identifier)) {
                if (try self.resolveCommandName(start, &arguments, &chained_calls)) |statement| return statement;
                continue;
            }
            if (self.isTerminator()) break;
        }

        if (chained_calls.items.len > 0) {
            // 文末まで残った実引数は未解決（`1を表示して5をF(1)`の『5を』は
            // 公式でも未解決の単語として文法エラーになる）。連文が挿入した
            // 暗黙の『それ』マーカーは後続命令へ渡す足場なので残存を許す。
            const leftovers = try self.realArguments(arguments.items);
            if (leftovers.len > 0) return self.failIncompleteStatement(start, leftovers);
            return builder.makeNodeWithChildren(self, .block, start, try chained_calls.toOwnedSlice(self.allocator));
        }
        if (arguments.items.len == 1 and arguments.items[0].kind == .word) {
            const value = arguments.items[0];
            const call = try builder.makeNode(self, .function_call, start);
            call.name = value.value;
            call.josi = value.josi;
            // 裸の命令語の呼出しなので、演算子由来の疑似呼出し（範囲等）と
            // 区別するため命令呼出しフラグを立てる。
            call.command_call = true;
            return call;
        }
        if (arguments.items.len > 0) {
            // 公式`ySentence`は命令呼出しを構成せずに残った値を
            // 『不完全な文です』で拒否する。式文のまま実行系へ流すと
            // `1+1`のような演算式が動的実行へ変換されて再解析を繰り返し
            // 実行上限超過になるため、ここで文法エラーにする。
            // `空白除去して5を`の『空白除去して』のようにfunc tokenの
            // 連鎖呼出しは公式`yCallFunc`で解決済みのため残り語から除く。
            const real = try self.realArguments(arguments.items);
            return self.failIncompleteStatement(start, if (real.len > 0) real else arguments.items);
        }
        return self.fail(.unexpected_token, "命令呼び出しを構成できません", self.peek());
    }

    /// 公式`ySentence`が文末に解決しなかった値を報告する
    /// 『不完全な文です。Xが解決していません』相当の診断を発行する。
    fn failIncompleteStatement(self: *Parser, start: Token, leftovers: []const *ast.Node) ParseFailure {
        var message: std.ArrayList(u8) = .empty;
        try message.appendSlice(self.allocator, "不完全な文です。");
        for (leftovers, 0..) |value, index| {
            if (index > 0) try message.appendSlice(self.allocator, "、");
            try message.appendSlice(self.allocator, try self.incompleteStatementDescription(value));
        }
        try message.appendSlice(self.allocator, "が解決していません");
        return self.fail(.incomplete_statement, message.items, start);
    }

    /// 引数列から連文が挿入した暗黙の『それ』マーカーを除いた実引数だけを
    /// 返す。未解決判定の対象はユーザーが書いた値だけで、マーカーは
    /// 診断の説明へ出さない。
    fn realArguments(self: *Parser, arguments: []const *ast.Node) ParseFailure![]const *ast.Node {
        var real: std.ArrayList(*ast.Node) = .empty;
        for (arguments) |arg| {
            if (!helpers.isImplicitItMarker(arg) and !self.isChainCallArgument(arg)) try real.append(self.allocator, arg);
        }
        return real.items;
    }

    fn incompleteStatementDescription(self: *Parser, value: *ast.Node) ParseFailure![]const u8 {
        return switch (value.kind) {
            .number => if (value.number_value) |number|
                try std.fmt.allocPrint(self.allocator, "数値{d}", .{number})
            else
                try std.fmt.allocPrint(self.allocator, "数値{s}", .{value.value}),
            .bigint => try std.fmt.allocPrint(self.allocator, "数値{s}", .{value.value}),
            .string, .string_template => try std.fmt.allocPrint(self.allocator, "文字列『{s}』", .{value.value}),
            .word, .boolean, .null_value => try std.fmt.allocPrint(self.allocator, "単語『{s}』", .{value.value}),
            .binary_operator, .unary_operator => try std.fmt.allocPrint(self.allocator, "演算子『{s}』", .{value.operator}),
            .function_call => try std.fmt.allocPrint(self.allocator, "関数『{s}』", .{value.name}),
            .call_value => "『call_value』",
            .array_reference, .array_value_reference, .property_reference => try std.fmt.allocPrint(self.allocator, "『{s}』", .{helpers.referenceTypeName(value)}),
            .array_literal => "『json_array』",
            .object_literal => "『json_obj』",
            else => "式",
        };
    }

    /// `XしてY`の連文で引数列へ残った連鎖呼出しかどうか。func tokenは
    /// 公式`yCallFunc`がその場で解決するため残り語にしない。引数側の表現は
    /// `command_call`済みの呼出しノードと、既知命令名の`.word`
    /// （`空白除去して`など）の2形態。変数・未知の語はfunc tokenでは
    /// ないため残り語として報告する。
    fn isChainCallArgument(self: *Parser, arg: *ast.Node) bool {
        if (helpers.isChainedCallResult(arg)) return true;
        return arg.kind == .word and isSequenceJosi(arg.josi) and self.isKnownCommandName(arg.value);
    }

    /// 公式`yEOL`相当の未解決語診断を発行する。命令呼出しや制御構文へ
    /// 渡せなかった実引数を`[desc,desc]`の形で列挙し、位置は公式が検出
    /// する行末トークン（改行なら次の行、`;`なら同じ行）に揃える。
    /// 連文が挿入した暗黙『それ』マーカーは実引数ではないため除く。
    pub fn failUnresolvedWords(self: *Parser, leftovers: []const *ast.Node) ParseFailure!void {
        var message: std.ArrayList(u8) = .empty;
        try message.appendSlice(self.allocator, "未解決の単語があります: [");
        var count: usize = 0;
        for (leftovers) |arg| {
            if (helpers.isImplicitItMarker(arg)) continue;
            if (self.isChainCallArgument(arg)) continue;
            if (count > 0) try message.appendSlice(self.allocator, ",");
            try message.appendSlice(self.allocator, try self.unresolvedWordDescription(arg));
            count += 1;
        }
        try message.appendSlice(self.allocator, "]");
        // 残りが暗黙マーカーだけなら公式はそのまま捨てて実行を続ける。
        if (count == 0) return;
        const terminator = self.statementTerminator();
        var span = terminator.span;
        // 公式の_eolトークンは改行をまたいだ次の行に付く。lnakoのeolは
        // 改行自身の行を指すため、改行区切りだけ+1して公式の行へ揃える。
        if (terminator.kind == .eol and terminator.lexeme.len > 0 and terminator.lexeme[0] == '\n') span.line += 1;
        self.diagnostics.append(self.allocator, .{
            .code = .unresolved_word,
            .message = message.items,
            .file = self.filename,
            .span = span,
        }) catch return error.OutOfMemory;
        return error.ParseFailed;
    }

    /// 現在位置以降で最初に現れる文区切り（eol/eof）のトークンを返す。
    fn statementTerminator(self: *Parser) Token {
        var i = self.index;
        while (i < self.tokens.len and self.tokens[i].kind != .eol and self.tokens[i].kind != .eof) i += 1;
        return self.tokens[@min(i, self.tokens.len - 1)];
    }

    /// 公式`nodeToStr({depth:1})`相当の未解決語の説明を返す。単語は
    /// `ファイル名__語`のモジュール修飾名、命令参照は『関数』、特殊変数は
    /// 修飾なしで表し、末尾へ助詞を付ける。
    fn unresolvedWordDescription(self: *Parser, value: *ast.Node) ParseFailure![]const u8 {
        const base = switch (value.kind) {
            .word, .boolean, .null_value => blk: {
                if (value.kind == .word and self.isKnownCommandName(value.value)) {
                    // ユーザー定義関数はモジュール修飾名で表示される
                    break :blk try std.fmt.allocPrint(self.allocator, "関数『{s}』", .{try self.moduleQualifiedName(value.value, self.isBuiltinCommandName(value.value))});
                }
                break :blk try std.fmt.allocPrint(self.allocator, "単語『{s}』", .{try self.unresolvedWordName(value)});
            },
            .function_call => try std.fmt.allocPrint(self.allocator, "関数『{s}』", .{try self.moduleQualifiedName(value.name, self.isBuiltinCommandName(value.name))}),
            else => try self.incompleteStatementDescription(value),
        };
        return try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, value.josi });
    }

    /// 未解決の単語の表示名。『それ』『そう』『回数』『対象』は公式と
    /// 同じく修飾なし（『そう』は『それ』へ畳む）で、その他は
    /// `ファイル名__語`とする。
    fn unresolvedWordName(self: *Parser, value: *ast.Node) ParseFailure![]const u8 {
        if (std.mem.eql(u8, value.value, "そう")) return "それ";
        for ([_][]const u8{ "それ", "回数", "対象" }) |special|
            if (std.mem.eql(u8, value.value, special)) return special;
        return try self.moduleQualifiedName(value.value, false);
    }

    /// `ファイル名__語`のモジュール修飾名を返す。組み込み命令や既に
    /// 修飾済みの名前はそのまま返す。
    fn moduleQualifiedName(self: *Parser, name: []const u8, unqualified: bool) ParseFailure![]const u8 {
        if (unqualified or std.mem.indexOf(u8, name, "__") != null) return name;
        return try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ std.fs.path.stem(self.filename), name });
    }

    /// 命令名解決・助詞付き命令呼出し・連文の確定文まとめ・日本語命令
    /// （代入/定める/増やす/減らす）の構築は`parser/commands.zig`へ移譲する。
    /// `self.X()`呼出しは公開const経由で従来どおり解決される。
    pub const finishChained = commands.finishChained;
    pub const rangeArguments = commands.rangeArguments;
    pub const resolveCommandName = commands.resolveCommandName;
    pub const isBuiltinCommandName = commands.isBuiltinCommandName;
    pub const isKnownCommandName = commands.isKnownCommandName;

    pub fn functionCommandScope(self: *Parser, start: Token, parameters: []const ast.Argument, captures: bool) CommandScope {
        return .{
            .names = self.command_shadows.functions.get(start.span.source_start) orelse .empty,
            .parameters = parameters,
            .parent = if (captures) self.command_scope else null,
        };
    }
    pub const isChainedBuiltinCommand = commands.isChainedBuiltinCommand;
    pub const rangeCallParts = commands.rangeCallParts;
    pub const callChainedBuiltinCommand = commands.callChainedBuiltinCommand;
    pub const makeCommandCall = commands.makeCommandCall;
    pub const parseImplicitCallbackCall = commands.parseImplicitCallbackCall;
    pub const implicitIt = commands.implicitIt;
    pub const parseJapaneseCommand = commands.parseJapaneseCommand;

    pub fn parseScopedMode(self: *Parser, start: Token, command: Token, option: *ast.Node) ParseFailure!*ast.Node {
        const kind: ast.Kind = if (std.mem.eql(u8, command.value, "実行速度優先")) .speed_mode else .performance_monitor;
        var body: *ast.Node = undefined;
        if (self.at(.keyword_here_from)) _ = self.advance();
        if (self.at(.eol)) {
            self.skipEols();
            body = try self.parseBlock(.{ .end = true });
            try self.requireEnd("実行モード指定");
        } else {
            body = try builder.wrapSingle(self, try self.parseStatement());
        }
        const result = try builder.makeNodeWithChildren(self, kind, start, try builder.copyChildren(self, &.{body}));
        _ = option;
        result.value = "";
        result.josi = "";
        return result;
    }

    pub const parseSwitch = conditions.parseSwitch;

    pub fn parseCallExpression(self: *Parser) ParseFailure!*ast.Node {
        if (self.at(.def_func)) return self.parseAnonymousFunction();
        const value = try expressions.parseExpression(self, 0);
        if (!self.at(.identifier) and (value.josi.len == 0 or !canStartExpression(self.peek().kind))) return value;
        var arguments: std.ArrayList(*ast.Node) = .empty;
        try arguments.append(self.allocator, value);

        // DNCLの「すべての値を0にする」は、公式の変換後に
        // `[0] 100を掛`という助詞付きの連続引数になる。最初の式の
        // 直後が識別子でない場合も、次の命令まで引数式を集める。
        // 識別子の引数は、次の識別子が命令名として続く場合だけ読む。
        const argument_start = self.index;
        while (true) {
            if (self.at(.identifier)) {
                // 助詞付きの既知命令名は、文位置と同じく連鎖呼出しとして解決する
                // （`A=「abc」の大文字変換を文字数`の右辺も同じASTにする）。
                if (try self.callChainedBuiltinCommand(&arguments)) continue;
                if (self.peek().josi.len > 0 and !isConditionalJosi(self.peek().josi) and
                    self.peekAhead(1).kind == .identifier)
                {
                    try arguments.append(self.allocator, try expressions.parseExpression(self, 0));
                    continue;
                }
                break;
            }
            if (self.isTerminator() or arguments.items[arguments.items.len - 1].josi.len == 0 or
                !canStartExpression(self.peek().kind)) break;
            try arguments.append(self.allocator, try expressions.parseExpression(self, 0));
        }
        if (!self.at(.identifier)) {
            self.index = argument_start;
            return value;
        }
        while (self.at(.identifier)) {
            const command = self.advance();
            const call = try builder.makeNodeWithChildren(self, .function_call, command, try arguments.toOwnedSlice(self.allocator));
            call.name = command.value;
            call.josi = command.josi;
            call.command_call = true;
            if (isSequenceJosi(command.josi)) {
                arguments = .empty;
                try arguments.append(self.allocator, call);
                if (!self.isTerminator()) try arguments.append(self.allocator, try expressions.parseExpression(self, 0));
                continue;
            }
            // 言い切りの命令呼出しの直後に演算子が続くなら、公式`yCall`は
            // 呼出し結果へ`yGetArgOperator`を適用してシーケンスを続ける
            // （`C=Aの要素数+Aの要素数`の後半`要素数`は演算式全体を引数に取る）。
            if (helpers.operatorInfo(self.peek().kind) == null) return call;
            arguments = .empty;
            try arguments.append(self.allocator, try expressions.parseOperatorTail(self, call, 0));
            // 演算子の右辺に続く助詞付きの値を引数として集め直し、
            // 次の命令名へ進む。
            while (!self.at(.identifier) and !self.isTerminator() and
                arguments.items[arguments.items.len - 1].josi.len > 0 and
                canStartExpression(self.peek().kind))
            {
                try arguments.append(self.allocator, try expressions.parseExpression(self, 0));
            }
            if (!self.at(.identifier)) return arguments.items[0];
        }
        return arguments.items[0];
    }

    pub fn parseAnonymousFunction(self: *Parser) ParseFailure!*ast.Node {
        const start = self.advance();
        const arguments: []ast.Argument = if (self.at(.left_paren)) try self.parseArguments() else &.{};
        const saved_command_scope = self.command_scope;
        const command_scope = self.functionCommandScope(start, arguments, true);
        self.command_scope = &command_scope;
        defer self.command_scope = saved_command_scope;
        if (self.at(.eol)) self.skipEols();
        const body = try self.parseBlock(.{ .end = true });
        try self.requireEnd("無名関数");
        const node = try builder.makeNodeWithChildren(self, .anonymous_function, start, try builder.copyChildren(self, &.{body}));
        node.arguments = arguments;
        return node;
    }

    pub fn requireEnd(self: *Parser, description: []const u8) ParseFailure!void {
        if (!self.at(.keyword_here_end)) {
            const message = try std.fmt.allocPrint(self.allocator, "{s}の末尾に『ここまで』が必要です", .{description});
            return self.fail(.missing_block_end, message, self.peek());
        }
        _ = self.advance();
    }

    pub fn require(self: *Parser, kind: Kind, message: []const u8) ParseFailure!Token {
        if (!self.at(kind)) return self.fail(.expected_token, message, self.peek());
        return self.advance();
    }

    pub fn fail(self: *Parser, code: diagnostic.Code, message: []const u8, token: Token) ParseFailure {
        self.diagnostics.append(self.allocator, .{
            .code = code,
            .message = message,
            .file = self.filename,
            .span = token.span,
        }) catch return error.OutOfMemory;
        return error.ParseFailed;
    }

    pub fn isStop(self: *Parser, stop: Stop) bool {
        return (stop.end and self.at(.keyword_here_end)) or
            (stop.else_branch and self.at(.keyword_else)) or
            (stop.error_branch and self.at(.keyword_error));
    }

    pub fn isTerminator(self: *Parser) bool {
        return self.at(.eol) or self.at(.eof) or self.at(.right_paren) or self.at(.right_bracket) or
            self.at(.right_brace) or self.at(.keyword_here_end) or self.at(.keyword_else) or self.at(.keyword_error);
    }

    pub fn skipEols(self: *Parser) void {
        while (self.at(.eol)) _ = self.advance();
    }

    pub fn skipCommas(self: *Parser) void {
        while (self.at(.comma)) _ = self.advance();
    }

    pub fn identifierValue(self: *Parser, value: []const u8) bool {
        return self.at(.identifier) and std.mem.eql(u8, self.peek().value, value);
    }

    pub fn at(self: *Parser, kind: Kind) bool {
        return self.peek().kind == kind;
    }

    pub fn advance(self: *Parser) Token {
        const token = self.peek();
        if (self.index < self.tokens.len) self.index += 1;
        return token;
    }

    pub fn peek(self: *Parser) Token {
        if (self.tokens.len == 0) return emptyToken();
        return self.tokens[@min(self.index, self.tokens.len - 1)];
    }

    pub fn peekPrevious(self: *Parser) Token {
        if (self.index == 0 or self.tokens.len == 0) return self.peek();
        return self.tokens[@min(self.index - 1, self.tokens.len - 1)];
    }

    pub fn peekAhead(self: *Parser, distance: usize) Token {
        if (self.tokens.len == 0) return emptyToken();
        return self.tokens[@min(self.index + distance, self.tokens.len - 1)];
    }
};
test {
    _ = @import("parser_test.zig");
    _ = @import("parser_imported_commands_test.zig");
    _ = @import("parser_loop_josi_test.zig");
    _ = @import("func_pointer_parameter_test.zig");
}

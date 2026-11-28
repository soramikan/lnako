/// 助詞スロット表の単一生成先は`frontend`層。`semantic`層の既存consumerは
/// この再公開を通して同じ型・表・検索関数を使う。
const frontend_builtin_josi = @import("../frontend/builtin_josi.zig");

pub const BuiltinJosi = frontend_builtin_josi.BuiltinJosi;
pub const josi_table = frontend_builtin_josi.josi_table;
pub const findJosi = frontend_builtin_josi.findJosi;

//! CORE06 Task4: actual Pi live validation, typed ownership and consumer boundaries.
const std = @import("std");
const sut = @import("tools/pi_args.zig");
const pj = @import("pi_stream_json.zig");
const oh = @import("ohsnap"){};
const A = std.mem.Allocator;
const V = std.json.Value;
const loop = @import("loop.zig");
const p = @import("providers.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const decoder = @import("providers/openai_compat.zig");
const pi_exec = @import("tools/pi_exec.zig");
const todo = @import("tools/todo.zig");
const no_grow = @import("no_grow.zig");
const alloc_layout = @import("testutil/alloc_layout.zig");
comptime {
    _ = @import("c06_held_tools_test.zig");
    _ = @import("tools/pi_exec_unit_test.zig");
}

const fixtures =
    \\[
    \\{"id":"unconstrained","typebox":false,"schema":"{}","input":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]],"projection":"{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"]}","valid":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]},
    \\{"id":"unconstrained","typebox":true,"schema":"{\"~kind\":\"Unknown\"}","input":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]],"projection":"{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"]}","valid":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]},
    \\{"id":"additional","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"tag\":{\"type\":\"string\"}}}","input":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]],[[116,97,103],["string",[121,101,115]]]]],"projection":"{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"],\"tag\":\"yes\"}","valid":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]],[[116,97,103],["string",[121,101,115]]]]]},
    \\{"id":"additional","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"tag\":{\"type\":\"string\",\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]],[[116,97,103],["string",[121,101,115]]]]],"projection":"{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"],\"tag\":\"yes\"}","valid":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]],[[116,97,103],["string",[121,101,115]]]]]},
    \\{"id":"declared-any","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{}}}","input":["object",[[[118],["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]]]],"projection":"{\"v\":{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"]}}","valid":["object",[[[118],["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]]]]},
    \\{"id":"declared-any","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"v\":{\"~kind\":\"Unknown\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]]]],"projection":"{\"v\":{\"1\":1,\"2\":2,\"__proto__\":{\"x\":7},\"s\":\"\\ud800\",\"\\udc00\":\"\ud800\udc00\",\"nan\":null,\"inf\":null,\"ninf\":null,\"zero\":0,\"arr\":[null,null,0,\"\\udc00\"]}}","valid":["object",[[[118],["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]]]]},
    \\{"id":"number-nan","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"number\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-nan","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"number\",\"~kind\":\"Number\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-inf","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"number\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","Infinity"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-inf","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"number\",\"~kind\":\"Number\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","Infinity"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-ninf","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"number\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","-Infinity"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-ninf","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"number\",\"~kind\":\"Number\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","-Infinity"]]]],"projection":"{\"v\":null}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,110,117,108,108,10,125]},
    \\{"id":"number-minus-zero","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"number\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","-0"]]]],"projection":"{\"v\":0}","valid":["object",[[[118],["number","-0"]]]]},
    \\{"id":"number-minus-zero","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"number\",\"~kind\":\"Number\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","-0"]]]],"projection":"{\"v\":0}","valid":["object",[[[118],["number","-0"]]]]},
    \\{"id":"string-nan","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[78,97,78]]]]]},
    \\{"id":"string-nan","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"string\",\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[78,97,78]]]]]},
    \\{"id":"string-inf","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","Infinity"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[73,110,102,105,110,105,116,121]]]]]},
    \\{"id":"string-inf","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"string\",\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","Infinity"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[73,110,102,105,110,105,116,121]]]]]},
    \\{"id":"string-ninf","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","-Infinity"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[45,73,110,102,105,110,105,116,121]]]]]},
    \\{"id":"string-ninf","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"string\",\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","-Infinity"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["string",[45,73,110,102,105,110,105,116,121]]]]]},
    \\{"id":"string-minus-zero","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\"}},\"required\":[\"v\"]}","input":["object",[[[118],["number","-0"]]]],"projection":"{\"v\":0}","valid":["object",[[[118],["string",[48]]]]]},
    \\{"id":"string-minus-zero","typebox":true,"schema":"{\"type\":\"object\",\"required\":[\"v\"],\"properties\":{\"v\":{\"type\":\"string\",\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","-0"]]]],"projection":"{\"v\":0}","valid":["object",[[[118],["string",[48]]]]]},
    \\{"id":"lone-min1","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":1}}}","input":["object",[[[118],["string",[55296]]]]],"projection":"{\"v\":\"\\ud800\"}","valid":["object",[[[118],["string",[55296]]]]]},
    \\{"id":"lone-min1","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"v\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":1,\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["string",[55296]]]]],"projection":"{\"v\":\"\\ud800\"}","valid":["object",[[[118],["string",[55296]]]]]},
    \\{"id":"lone-min2","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\",\"minLength\":2}}}","input":["object",[[[118],["string",[55296]]]]],"projection":"{\"v\":\"\\ud800\"}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,110,111,116,32,104,97,118,101,32,102,101,119,101,114,32,116,104,97,110,32,50,32,99,104,97,114,97,99,116,101,114,115,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,34,92,117,100,56,48,48,34,10,125]},
    \\{"id":"lone-min2","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"v\":{\"type\":\"string\",\"minLength\":2,\"~kind\":\"String\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["string",[55296]]]]],"projection":"{\"v\":\"\\ud800\"}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,118,58,32,109,117,115,116,32,110,111,116,32,104,97,118,101,32,102,101,119,101,114,32,116,104,97,110,32,50,32,99,104,97,114,97,99,116,101,114,115,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,118,34,58,32,34,92,117,100,56,48,48,34,10,125]},
    \\{"id":"optional-null","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"type\":\"string\"},\"x\":{}}}","input":["object",[[[118],["null"]],[[120],["number","NaN"]]]],"projection":"{\"v\":null,\"x\":null}","valid":["object",[[[120],["number","NaN"]]]]},
    \\{"id":"optional-null","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"v\":{\"type\":\"string\",\"~kind\":\"String\"},\"x\":{\"~kind\":\"Unknown\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["null"]],[[120],["number","NaN"]]]],"projection":"{\"v\":null,\"x\":null}","valid":["object",[[[120],["number","NaN"]]]]},
    \\{"id":"root-number-nan","typebox":false,"schema":"{\"type\":\"number\"}","input":["number","NaN"],"projection":"null","valid":["number","NaN"]},
    \\{"id":"root-number-nan","typebox":true,"schema":"{\"type\":\"number\",\"~kind\":\"Number\"}","input":["number","NaN"],"projection":"null","valid":["number","NaN"]},
    \\{"id":"root-string-inf","typebox":false,"schema":"{\"type\":\"string\"}","input":["number","Infinity"],"projection":"null","valid":["string",[73,110,102,105,110,105,116,121]]},
    \\{"id":"root-string-inf","typebox":true,"schema":"{\"type\":\"string\",\"~kind\":\"String\"}","input":["number","Infinity"],"projection":"null","valid":["string",[73,110,102,105,110,105,116,121]]},
    \\{"id":"union-any","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"v\":{\"anyOf\":[{\"type\":\"number\"},{}]}}}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["number","NaN"]]]]},
    \\{"id":"union-any","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"v\":{\"anyOf\":[{\"type\":\"number\",\"~kind\":\"Number\"},{\"~kind\":\"Unknown\"}],\"~kind\":\"Union\"}},\"~kind\":\"Object\"}","input":["object",[[[118],["number","NaN"]]]],"projection":"{\"v\":null}","valid":["object",[[[118],["number","NaN"]]]]},
    \\{"id":"array-any","typebox":false,"schema":"{\"type\":\"array\",\"items\":{}}","input":["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[55296]]]],"projection":"[null,null,0,\"\\ud800\"]","valid":["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[55296]]]]},
    \\{"id":"array-any","typebox":true,"schema":"{\"type\":\"array\",\"items\":{},\"~kind\":\"Array\"}","input":["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[55296]]]],"projection":"[null,null,0,\"\\ud800\"]","valid":["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[55296]]]]},
    \\{"id":"lone-key-error","typebox":false,"schema":"{\"type\":\"object\",\"properties\":{\"\\ud800\":{\"type\":\"number\"}}}","input":["object",[[[55296],["string",[110,111]]]]],"projection":"{\"\\ud800\":\"no\"}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,55296,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,92,117,100,56,48,48,34,58,32,34,110,111,34,10,125]},
    \\{"id":"lone-key-error","typebox":true,"schema":"{\"type\":\"object\",\"required\":[],\"properties\":{\"\\ud800\":{\"type\":\"number\",\"~kind\":\"Number\"}},\"~kind\":\"Object\"}","input":["object",[[[55296],["string",[110,111]]]]],"projection":"{\"\\ud800\":\"no\"}","invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,121,112,101,100,34,58,10,32,32,45,32,55296,58,32,109,117,115,116,32,98,101,32,110,117,109,98,101,114,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,92,117,100,56,48,48,34,58,32,34,110,111,34,10,125]}
    \\]
;

fn units(a: A, v: V) ![]const u8 {
    const u = try a.alloc(u16, v.array.items.len);
    for (u, v.array.items) |*dst, n| dst.* = @intCast(n.integer);
    return std.unicode.wtf16LeToWtf8Alloc(a, u);
}
fn decode(a: A, node: V) anyerror!V {
    const ar = node.array.items;
    const tag = ar[0].string;
    if (std.mem.eql(u8, tag, "null")) return .null;
    if (std.mem.eql(u8, tag, "bool")) return ar[1];
    if (std.mem.eql(u8, tag, "number")) {
        const s = ar[1].string;
        return .{ .float = if (std.mem.eql(u8, s, "NaN")) std.math.nan(f64) else if (std.mem.eql(u8, s, "Infinity")) std.math.inf(f64) else if (std.mem.eql(u8, s, "-Infinity")) -std.math.inf(f64) else try std.fmt.parseFloat(f64, s) };
    }
    if (std.mem.eql(u8, tag, "string")) return .{ .string = try units(a, ar[1]) };
    if (std.mem.eql(u8, tag, "array")) {
        var arr: std.json.Array = .init(a);
        for (ar[1].array.items) |x| try arr.append(try decode(a, x));
        return .{ .array = arr };
    }
    var map: std.json.ObjectMap = .empty;
    for (ar[1].array.items) |x| try map.put(a, try units(a, x.array.items[0]), try decode(a, x.array.items[1]));
    return .{ .object = map };
}
fn adapt(a: A, v: pj.Value) anyerror!V {
    return switch (v) {
        .null => .null,
        .bool => |x| .{ .bool = x },
        .number => |x| .{ .float = x },
        .string => |x| .{ .string = try a.dupe(u8, x) },
        .array => |xs| blk: {
            var arr: std.json.Array = .init(a);
            for (xs) |x| try arr.append(try adapt(a, x));
            break :blk .{ .array = arr };
        },
        .object => |o| blk: {
            var m: std.json.ObjectMap = .empty;
            for (o.keys(), o.values()) |k, x| try m.put(a, try a.dupe(u8, k), try adapt(a, x));
            break :blk .{ .object = m };
        },
    };
}
fn same(a: A, want: V, got: V) anyerror!bool {
    const ar = want.array.items;
    const tag = ar[0].string;
    if (std.mem.eql(u8, tag, "null")) return got == .null;
    if (std.mem.eql(u8, tag, "bool")) return got == .bool and got.bool == ar[1].bool;
    if (std.mem.eql(u8, tag, "string")) return got == .string and std.mem.eql(u8, try units(a, ar[1]), got.string);
    if (std.mem.eql(u8, tag, "number")) {
        if (got != .float) return false;
        const expected = (try decode(a, want)).float;
        return if (std.math.isNan(expected)) std.math.isNan(got.float) else @as(u64, @bitCast(expected)) == @as(u64, @bitCast(got.float));
    }
    if (std.mem.eql(u8, tag, "array")) {
        if (got != .array or got.array.items.len != ar[1].array.items.len) return false;
        for (ar[1].array.items, got.array.items) |w, g| if (!try same(a, w, g)) return false;
        return true;
    }
    if (got != .object or got.object.count() != ar[1].array.items.len) return false;
    for (ar[1].array.items, got.object.keys(), got.object.values()) |w, k, g| {
        if (!std.mem.eql(u8, try units(a, w.array.items[0]), k) or !try same(a, w.array.items[1], g)) return false;
    }
    return true;
}
// RED uses the preceding real prepare implementation with exactly the same typed input.
// GREEN selects the new live admission entry point; no missing-method compile-error RED.
fn prepare(a: A, schema: V, typebox: bool, input: V) !sut.Prepared {
    if (@hasDecl(sut, "prepareLive")) return sut.prepareLive(a, "typed", schema, typebox, input);
    return sut.prepare(a, "typed", schema, typebox, input);
}
test "C06 typed actual Pi 38 schema vectors retain live values and exact diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, a, fixtures, .{});
    var failures: usize = 0;
    for (rows.array.items) |r| {
        var schema = try pj.parseStrict(a, r.object.get("schema").?.string, .{});
        defer schema.deinit();
        const input = try decode(a, r.object.get("input").?);
        var result = prepare(a, try adapt(a, schema.value), r.object.get("typebox").?.bool, input) catch |err| {
            failures += 1;
            std.debug.print("typed {s}/{any}: {s}\n", .{ r.object.get("id").?.string, r.object.get("typebox").?.bool, @errorName(err) });
            continue;
        };
        defer result.deinit();
        const good = if (r.object.get("valid")) |want| result.outcome == .valid and try same(a, want, result.outcome.valid) else result.outcome == .invalid and std.mem.eql(u8, try units(a, r.object.get("invalidUnits").?), result.outcome.invalid);
        if (!good) {
            failures += 1;
            std.debug.print("typed {s}/{any}: wrong result\n", .{ r.object.get("id").?.string, r.object.get("typebox").?.bool });
        }
    }
    std.debug.print("C06 typed actual Pi vectors: 38, mismatches: {d}\n", .{failures});
    try std.testing.expectEqual(@as(usize, 0), failures);
}
test "C06 typed unconstrained live value ownership allocation failures" {
    try typedAlloc(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, typedAlloc, .{});
}
fn typedAlloc(a: A) !void {
    var source = std.heap.ArenaAllocator.init(a);
    var alive = true;
    defer if (alive) source.deinit();
    const sa = source.allocator();
    var map: std.json.ObjectMap = .empty;
    try map.put(sa, try sa.dupe(u8, "nan"), .{ .float = std.math.nan(f64) });
    try map.put(sa, try sa.dupe(u8, "zero"), .{ .float = -0.0 });
    try map.put(sa, try sa.dupe(u8, "s"), .{ .string = try sa.dupe(u8, "\xed\xa0\x80") });
    var result = try prepare(a, .{ .object = .empty }, false, .{ .object = map });
    defer result.deinit();
    source.deinit();
    alive = false;
    try std.testing.expect(result.outcome == .valid);
    const got = result.outcome.valid.object;
    try std.testing.expect(std.math.isNan(got.get("nan").?.float));
    try std.testing.expect(std.math.signbit(got.get("zero").?.float));
    const u = try std.unicode.wtf8ToWtf16LeAlloc(a, got.get("s").?.string);
    defer a.free(u);
    try std.testing.expectEqualSlices(u16, &.{0xd800}, u);
}

const Consumer = struct {
    provider: p.Provider = .{ .vt = &p.Provider.Bind(@This(), start).vt },
    stream: p.Stream = .{ .vt = &p.Stream.Bind(@This(), next, streamDeinit).vt },
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, deinitStore).vt },
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), read, deinitReader).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), execute).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    time_src: loop.TimeSrc = .{ .vt = &loop.TimeSrc.Bind(@This(), clockNow).vt },
    arena: std.heap.ArenaAllocator,
    dec: ?decoder.PiDecoder = null,
    kind: tools.Kind,
    primitive_raw: ?[]const u8 = null,
    native_dispatch: ?*tools.Dispatch = null,
    observed_error: ?bool = null,
    observed_output: ?[]const u8 = null,
    reason: ?p.StopReason = .tool,
    cancel_at_eof: bool = false,
    is_canceled: bool = false,
    released: bool = false,
    starts: usize = 0,
    effects: usize = 0,
    projection_seen: bool = false,
    /// `primitive_rows` / `correction_fixed_rows` raws, and the held probe's
    /// default, are JavaScript value spellings, not wire text. `synthetic`
    /// carries that value to the loop; `synthetic_stop` owes it a stop event.
    synthetic: ?p.Event = null,
    synthetic_stop: bool = false,
    outputs: [1]tools.Output = undefined,

    fn start(self: *@This(), req: p.Request) !*p.Stream {
        self.starts += 1;
        if (self.starts > 1) {
            for (req.msgs) |msg| for (msg.parts) |part| if (part == .tool_call) {
                if (self.primitive_raw == null) {
                    try std.testing.expect(std.mem.indexOf(u8, part.tool_call.args, "[null,null,0]") != null);
                    try std.testing.expect(std.mem.indexOf(u8, part.tool_call.args, "\\ud800") != null);
                } else if (std.mem.eql(u8, self.primitive_raw.?, "NaN")) {
                    try std.testing.expectEqualStrings("null", part.tool_call.args);
                }
                self.projection_seen = true;
            };
            const wire = @import("providers/pi_wire.zig");
            const model = try wire.resolve(self.arena.allocator(), .{ .id = "m", .provider = "openai", .base_url = "https://offline.invalid/v1", .image_input = true });
            const body = try wire.writeBody(self.arena.allocator(), req, &model);
            try std.testing.expect(std.unicode.utf8ValidateSlice(body));
            return &self.stream;
        }
        self.dec = decoder.PiDecoder.init(self.arena.child_allocator, true);
        const raw = self.primitive_raw orelse "{\"path\":\"f\",\"content\":\"\\ud800\",\"extra\":[null,null,0],\"s\":\"\\udc00\",\"todos\":[{\"content\":\"\\ud800\",\"status\":\"pending\"}]}";
        const name = if (self.kind == .plugin) "probe" else @tagName(self.kind);
        if (self.primitive_raw) |primitive| {
            // These fixtures are value-level Pi oracles: they pinned what
            // validateToolArguments/execute do with a JavaScript value
            // (`NaN`, `Infinity`, `-0`, a bare number/string) and recorded its
            // JSON.stringify as "Received arguments". Pi 1.4.0
            // `parseToolCallArguments` is the wire gate: every such spelling is
            // `{}` + argumentsError (pinned by `pi_args_c16_test` and
            // `c06_provider_wiring_test`). A decoder round trip would test the
            // gate, not the row, so hand the loop the value the oracle saw.
            const strict = pj.parseStrict(self.arena.allocator(), primitive, .{ .input_encoding = .wtf8 }) catch null;
            const wire_object = if (strict) |parsed| parsed.value == .object else false;
            if (!wire_object) {
                const parsed = try pj.parseStreamingJson(self.arena.allocator(), primitive, .{ .input_encoding = .wtf8 });
                self.synthetic = .{ .tool_call = .{
                    .id = "live",
                    .name = name,
                    .args = try pj.stringify(self.arena.allocator(), parsed.value, .{}),
                    .pi_args = parsed.value,
                } };
                self.synthetic_stop = true;
                self.dec.?.deinit();
                self.dec = null;
                return &self.stream;
            }
        }
        const data = try std.json.Stringify.valueAlloc(self.arena.allocator(), .{ .choices = .{.{ .delta = .{ .tool_calls = .{.{ .index = 0, .id = "live", .function = .{ .name = name, .arguments = raw } }} }, .finish_reason = "tool_calls" }} }, .{});
        try self.dec.?.feedData(data);
        try self.dec.?.finish();
        return &self.stream;
    }
    fn next(self: *@This()) !?p.Event {
        if (self.synthetic) |ev| {
            self.synthetic = null;
            return ev;
        }
        if (self.synthetic_stop) {
            self.synthetic_stop = false;
            self.released = true;
            if (self.cancel_at_eof) self.is_canceled = true;
            if (self.reason) |reason| return .{ .stop = .{ .reason = reason } };
        }
        if (self.dec) |*d| {
            while (d.next()) |ev| {
                if (ev == .stop) {
                    if (self.reason) |reason| return .{ .stop = .{ .reason = reason } };
                    continue;
                }
                return ev;
            }
            d.deinit();
            self.dec = null;
            self.released = true;
            if (self.cancel_at_eof) self.is_canceled = true;
        }
        return null;
    }
    fn streamDeinit(self: *@This()) void {
        if (self.dec) |*d| {
            d.deinit();
            self.dec = null;
        }
    }
    fn append(self: *@This(), _: []const u8, ev: session.Event) !void {
        if (self.primitive_raw != null and ev.data == .tool_result) {
            self.observed_error = ev.data.tool_result.is_err;
            self.observed_output = try self.arena.allocator().dupe(u8, ev.data.tool_result.output);
        }
    }
    fn replay(self: *@This(), _: []const u8) !*session.Reader {
        return &self.reader;
    }
    fn read(_: *@This()) !?session.Event {
        return null;
    }
    fn deinitStore(_: *@This()) void {}
    fn deinitReader(_: *@This()) void {}
    fn push(_: *@This(), _: loop.ModeEv) !void {}
    fn canceled(self: *@This()) bool {
        return self.is_canceled;
    }
    fn clockNow(_: *@This()) i64 {
        return 1;
    }
    fn execute(self: *@This(), call: tools.Call, sink: *tools.Sink) !tools.Result {
        try std.testing.expect(self.released);
        if (self.primitive_raw) |raw| {
            const value = call.pi_args orelse return error.MissingValidatedTypedValue;
            if (std.mem.eql(u8, raw, "NaN")) {
                try std.testing.expect(value == .float and std.math.isNan(value.float));
            } else try std.testing.expect(value == .object);
            self.effects += 1;
            return self.native_dispatch.?.run(call, sink);
        }
        if (@hasField(tools.Call, "pi_args")) {
            const value = call.pi_args orelse return error.MissingValidatedTypedValue;
            const xs = value.object.get("extra").?.array.items;
            // Pi 1.4.0 wire arguments are strict JSON: the probe sends the
            // projection itself (NaN/Infinity -> null, -0 -> 0) and it stays
            // exactly that through decode, dispatch and the second request.
            try std.testing.expect(xs[0] == .null);
            try std.testing.expect(xs[1] == .null);
            try std.testing.expect(xs[2] == .float and xs[2].float == 0);
            const u = try std.unicode.wtf8ToWtf16LeAlloc(self.arena.allocator(), value.object.get("s").?.string);
            try std.testing.expectEqualSlices(u16, &.{0xdc00}, u);
        } else return error.MissingValidatedTypedValue;
        switch (call.args) {
            .write => |v| try std.testing.expectEqualSlices(u8, "\xed\xa0\x80", v.content),
            .todo_write => |v| try std.testing.expectEqualSlices(u8, "\xed\xa0\x80", v.todos[0].content),
            .plugin => {},
            else => return error.UnexpectedKind,
        }
        self.effects += 1;
        self.outputs[0] = .{ .call_id = call.id, .seq = 0, .at_ms = 0, .stream = .stdout, .chunk = "ok", .truncated = false };
        return .{ .call_id = call.id, .started_at_ms = 0, .ended_at_ms = 0, .out = &self.outputs, .final = .{ .ok = .{ .code = 0 } } };
    }
};

fn consume(a: A, kind: tools.Kind, reason: ?p.StopReason, cancel_at_eof: bool) !void {
    // A block that grows in place changes how many times the body asks for one,
    // and the allocation-failure sweep walks those requests by index: whether an
    // in-place growth succeeds depends on the heap layout, so the arena, the
    // runtime and the loop context get an allocator that declines every resize
    // and remap.
    var fixed = no_grow.NoGrow.init(a);
    const alloc = fixed.allocator();
    var f: Consumer = .{ .arena = std.heap.ArenaAllocator.init(alloc), .kind = kind, .reason = reason, .cancel_at_eof = cancel_at_eof };
    defer f.arena.deinit();
    defer f.streamDeinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "write", "todo_write", "todo_read" } } });
    defer runtime.deinit();
    var entry: tools.Entry = if (kind == .plugin) .{
        .name = "probe",
        .kind = .plugin,
        .spec = .{ .kind = .plugin, .desc = "probe", .params = &.{}, .schema_json = "{\"type\":\"object\",\"properties\":{}}", .out = .{ .max_bytes = 1024, .stream = false }, .timeout_ms = 1000, .destructive = false },
        .dispatch = &f.dispatch,
    } else runtime.registry().byName(@tagName(kind)).?.*;
    entry.dispatch = &f.dispatch;
    var ctx = try loop.LoopCtx.init(.{ .alloc = alloc, .sid = "typed", .prompt = "go", .model = "m", .cwd = "C:/parity", .pi_turns = true, .provider = &f.provider, .store = &f.session_store, .mode = &f.mode_sink, .cancel = &f.cancel_src, .reg = tools.Registry.init(&.{entry}), .max_turns = 2 });
    defer ctx.deinit();
    _ = try ctx.spin();
    const allowed = reason != null and (reason.? == .tool or reason.? == .done) and !cancel_at_eof;
    try std.testing.expectEqual(@as(usize, if (allowed) 1 else 0), f.effects);
    if (allowed) try std.testing.expect(f.projection_seen);
}

test "C06 typed held provider teardown validation dispatch and request projection" {
    for ([_]tools.Kind{ .write, .plugin, .todo_write }) |kind| try consume(std.testing.allocator, kind, .tool, false);
}
test "C06 typed held error cancellation length and stopless EOF drop without effects" {
    for ([_]?p.StopReason{ .err, .canceled, .max_out, null }) |reason| try consume(std.testing.allocator, .plugin, reason, false);
    try consume(std.testing.allocator, .plugin, .tool, true);
}
test "C06 typed held allocation failures free all retained values" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: A) !void {
            try consume(a, .plugin, .tool, false);
        }
    }.run, .{});
}

test "C06 typed held allocation sweep asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the body to have a fixed number of allocation
    // points: a block that grows in place on one heap layout and is copied to
    // a new block on another changes that number, and the sweep then reaches
    // its nominated failure point on one run and not on the next, which it
    // reports as error.NondeterministicMemoryUsage. The number of blocks the
    // swept body asks for must not depend on whether a growth is granted.
    //
    // `expectSameBlockCount` refuses to judge a body with a growth larger than
    // the room a block carries, and this body's request writer doubles a block
    // past that room, so the two counts are compared here: that growth is
    // refused in both runs, and the rest of the body still has to ask for the
    // same blocks either way.
    const args = .{ .plugin, @as(?p.StopReason, .tool), false };
    var grown = try alloc_layout.count(std.testing.allocator, consume, args, .allowed);
    defer grown.traces.deinit(std.testing.allocator);
    var copied = try alloc_layout.count(std.testing.allocator, consume, args, .refused);
    defer copied.traces.deinit(std.testing.allocator);
    try std.testing.expectEqual(grown.err, copied.err);
    try std.testing.expectEqual(grown.blocks, copied.blocks);
}

test "C06 typed edit preparation parses embedded lone units before validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"path\":\"f\",\"edits\":\"[{\\\"oldText\\\":\\\"\\\\ud800\\\",\\\"newText\\\":\\\"x\\\"}]\",\"oldText\":\"\\udc00\",\"newText\":\"\\ud800\",\"extra\":[NaN,Infinity,-0]}";
    var parsed = try pj.parseStreamingJson(a, raw, .{});
    defer parsed.deinit();
    const value = try adapt(a, parsed.value);
    const prepared = if (@hasDecl(pi_exec, "prepareEditValue")) try pi_exec.prepareEditValue(a, value) else blk: {
        const projection = try pj.stringify(a, parsed.value, .{});
        const bytes = try pi_exec.prepareEditArguments(a, projection);
        var result = try pj.parseStrict(a, bytes, .{});
        defer result.deinit();
        break :blk try adapt(a, result.value);
    };
    const edits = prepared.object.get("edits").?;
    try std.testing.expect(edits == .array and edits.array.items.len == 2);
    try std.testing.expectEqualSlices(u8, "\xed\xa0\x80", edits.array.items[0].object.get("oldText").?.string);
    try std.testing.expectEqualSlices(u8, "\xed\xb0\x80", edits.array.items[1].object.get("oldText").?.string);
    try std.testing.expect(std.math.isNan(prepared.object.get("extra").?.array.items[0].float));
}

fn writeState(state: *todo.State, a: A, value: V) !todo.Output {
    if (@hasDecl(todo.State, "writeValue")) return state.writeValue(value);
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(bytes);
    return state.write(bytes);
}
test "C06 typed todo actual state owns UTF16 content and allocation failure is atomic" {
    const a = std.testing.allocator;
    var input_arena = std.heap.ArenaAllocator.init(a);
    var input_alive = true;
    defer if (input_alive) input_arena.deinit();
    const ia = input_arena.allocator();
    var parsed = try pj.parseStrict(a, "{\"todos\":[{\"content\":\"\\ud800\",\"status\":\"pending\"}]}", .{});
    defer parsed.deinit();
    const value = try adapt(ia, parsed.value);
    var failures: usize = 0;
    for (0..1024) |index| {
        var state = todo.State.init(a);
        defer state.deinit();
        var first = try state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
        first.deinit();
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        state.alloc = fa.allocator();
        var result = writeState(&state, ia, value) catch |err| {
            state.alloc = a;
            if (err != error.OutOfMemory) return err;
            failures += 1;
            var kept = try state.read();
            defer kept.deinit();
            try std.testing.expectEqualSlices(u8, "[ ] keep", kept.text);
            continue;
        };
        result.deinit();
        state.alloc = a;
        input_arena.deinit();
        input_alive = false;
        var readback = try state.read();
        defer readback.deinit();
        const got = try std.unicode.wtf8ToWtf16LeAlloc(a, readback.text);
        defer a.free(got);
        try std.testing.expectEqualSlices(u16, &.{ 91, 32, 93, 32, 0xd800 }, got);
        try std.testing.expect(failures > 0);
        return;
    }
    return error.NoSuccessfulAllocationPath;
}

const todo_fixtures =
    \\[
    \\{"id":"todo_write-0","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[55296]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]],[[101,120,116,114,97],["number","NaN"]]]]]]],[[101,120,116,114,97],["number","Infinity"]]]],"valid":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[55296]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]],[[101,120,116,114,97],["number","NaN"]]]]]]],[[101,120,116,114,97],["number","Infinity"]]]]},
    \\{"id":"todo_write-1","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["number","NaN"]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]],"valid":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[78,97,78]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]]},
    \\{"id":"todo_write-2","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["number","Infinity"]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]],"valid":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[73,110,102,105,110,105,116,121]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]]},
    \\{"id":"todo_write-3","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["number","-0"]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]],"valid":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[48]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]]},
    \\{"id":"todo_write-4","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[120]]],[[115,116,97,116,117,115],["string",[98,97,100]]]]]]]]]],"invalidUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,116,111,100,111,115,46,48,46,115,116,97,116,117,115,58,32,109,117,115,116,32,98,101,32,101,113,117,97,108,32,116,111,32,99,111,110,115,116,97,110,116,10,32,32,45,32,116,111,100,111,115,46,48,46,115,116,97,116,117,115,58,32,109,117,115,116,32,98,101,32,101,113,117,97,108,32,116,111,32,99,111,110,115,116,97,110,116,10,32,32,45,32,116,111,100,111,115,46,48,46,115,116,97,116,117,115,58,32,109,117,115,116,32,98,101,32,101,113,117,97,108,32,116,111,32,99,111,110,115,116,97,110,116,10,32,32,45,32,116,111,100,111,115,46,48,46,115,116,97,116,117,115,58,32,109,117,115,116,32,109,97,116,99,104,32,97,32,115,99,104,101,109,97,32,105,110,32,97,110,121,79,102,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,10,32,32,34,116,111,100,111,115,34,58,32,91,10,32,32,32,32,123,10,32,32,32,32,32,32,34,99,111,110,116,101,110,116,34,58,32,34,120,34,44,10,32,32,32,32,32,32,34,115,116,97,116,117,115,34,58,32,34,98,97,100,34,10,32,32,32,32,125,10,32,32,93,10,125]},
    \\{"id":"todo_write-5","name":"todo_write","schema":"{\"type\":\"object\",\"required\":[\"todos\"],\"properties\":{\"todos\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"content\",\"status\"],\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative description of the task.\"},\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"in_progress\"},{\"type\":\"string\",\"const\":\"completed\"}],\"description\":\"Task status.\"}}},\"description\":\"Full replacement list of todos. Pi will overwrite the existing list. Mark exactly one as in_progress at a time. Mark completed as soon as a step finishes \\u2014 don't batch.\"}}}","input":["object",[[[116,111,100,111,115],["array",[]]]]],"valid":["object",[[[116,111,100,111,115],["array",[]]]]]},
    \\{"id":"todo_read-0","name":"todo_read","schema":"{\"type\":\"object\",\"properties\":{}}","input":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]],"valid":["object",[[[49],["number","1"]],[[50],["number","2"]],[[95,95,112,114,111,116,111,95,95],["object",[[[120],["number","7"]]]]],[[115],["string",[55296]]],[[56320],["string",[55296,56320]]],[[110,97,110],["number","NaN"]],[[105,110,102],["number","Infinity"]],[[110,105,110,102],["number","-Infinity"]],[[122,101,114,111],["number","-0"]],[[97,114,114],["array",[["number","NaN"],["number","Infinity"],["number","-0"],["string",[56320]]]]]]]},
    \\{"id":"todo_read-1","name":"todo_read","schema":"{\"type\":\"object\",\"properties\":{}}","input":["object",[]],"valid":["object",[]]}
    \\]
;
const edit_fixtures =
    \\[
    \\{"id":"edit-0","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[91,123,34,111,108,100,84,101,120,116,34,58,34,92,117,100,56,48,48,34,44,34,110,101,119,84,101,120,116,34,58,34,120,34,125,93]]],[[111,108,100,84,101,120,116],["string",[56320]]],[[110,101,119,84,101,120,116],["string",[55296]]],[[101,120,116,114,97],["array",[["number","NaN"],["number","Infinity"],["number","-0"]]]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["array",[["object",[[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[120]]]]],["object",[[[111,108,100,84,101,120,116],["string",[56320]]],[[110,101,119,84,101,120,116],["string",[55296]]]]]]]],[[101,120,116,114,97],["array",[["number","NaN"],["number","Infinity"],["number","-0"]]]]]]},
    \\{"id":"edit-1","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["object",[[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[56320]]]]]],[[101,120,116,114,97],["number","NaN"]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["array",[["object",[[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[56320]]]]]]]],[[101,120,116,114,97],["number","NaN"]]]]},
    \\{"id":"edit-2","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[123,34,111,108,100,84,101,120,116,34,58,34,92,117,100,56,48,48,34,44,34,110,101,119,84,101,120,116,34,58,34,92,117,100,99,48,48,34,125]]],[[101,120,116,114,97],["number","Infinity"]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["array",[["object",[[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[56320]]]]]]]],[[101,120,116,114,97],["number","Infinity"]]]]},
    \\{"id":"edit-3","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[98,97,100]]],[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[56320]]],[[101,120,116,114,97],["number","-0"]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["array",[["object",[[[111,108,100,84,101,120,116],["string",[55296]]],[[110,101,119,84,101,120,116],["string",[56320]]]]]]]],[[101,120,116,114,97],["number","-0"]]]]},
    \\{"id":"edit-4","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[91]]],[[101,120,116,114,97],["number","NaN"]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[91]]],[[101,120,116,114,97],["number","NaN"]]]]},
    \\{"id":"edit-5","input":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["string",[110,117,108,108]]],[[111,108,100,84,101,120,116],["string",[97]]],[[110,101,119,84,101,120,116],["string",[98]]],[[101,120,116,114,97],["number","Infinity"]]]],"prepared":["object",[[[112,97,116,104],["string",[102]]],[[101,100,105,116,115],["array",[["object",[[[111,108,100,84,101,120,116],["string",[97]]],[[110,101,119,84,101,120,116],["string",[98]]]]]]]],[[101,120,116,114,97],["number","Infinity"]]]]}
    \\]
;

test "C06 typed actual Pi eight published todo schema vectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, a, todo_fixtures, .{});
    var failures: usize = 0;
    for (rows.array.items) |r| {
        var schema = try pj.parseStrict(a, r.object.get("schema").?.string, .{});
        defer schema.deinit();
        const input = try decode(a, r.object.get("input").?);
        const name = r.object.get("name").?.string;
        var result = (if (@hasDecl(sut, "prepareLive")) sut.prepareLive(a, name, try adapt(a, schema.value), true, input) else sut.prepare(a, name, try adapt(a, schema.value), true, input)) catch |err| {
            failures += 1;
            std.debug.print("todo {s}: {s}\n", .{ r.object.get("id").?.string, @errorName(err) });
            continue;
        };
        defer result.deinit();
        const good = if (r.object.get("valid")) |want| result.outcome == .valid and try same(a, want, result.outcome.valid) else result.outcome == .invalid and std.mem.eql(u8, try units(a, r.object.get("invalidUnits").?), result.outcome.invalid);
        if (!good) {
            failures += 1;
            std.debug.print("todo {s}: wrong result\n", .{r.object.get("id").?.string});
        }
    }
    std.debug.print("C06 typed actual Pi todo vectors: 8, mismatches: {d}\n", .{failures});
    try std.testing.expectEqual(@as(usize, 0), failures);
}
test "C06 typed actual Pi six edit preparation vectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, a, edit_fixtures, .{});
    var failures: usize = 0;
    for (rows.array.items) |r| {
        const input = try decode(a, r.object.get("input").?);
        const prepared = if (@hasDecl(pi_exec, "prepareEditValue")) try pi_exec.prepareEditValue(a, input) else blk: {
            var w: std.Io.Writer.Allocating = .init(a);
            defer w.deinit();
            try sut.writeJson(&w.writer, input);
            const bytes = try pi_exec.prepareEditArguments(a, w.written());
            var result = try pj.parseStrict(a, bytes, .{});
            defer result.deinit();
            break :blk try adapt(a, result.value);
        };
        if (!try same(a, r.object.get("prepared").?, prepared)) {
            failures += 1;
            std.debug.print("edit {s}: wrong result\n", .{r.object.get("id").?.string});
        }
    }
    std.debug.print("C06 typed actual Pi edit vectors: 6, mismatches: {d}\n", .{failures});
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "C06 typed actual native plugin handler receives value without JSON reparse" {
    const plugin = tools.plugin;
    const a = std.testing.allocator;
    const Http = struct {
        http: plugin.Http = .{ .vt = &plugin.Http.Bind(@This(), fetch).vt },
        calls: usize = 0,
        fn fetch(self: *@This(), alloc: A, _: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
            self.calls += 1;
            return .{ .response = .{ .final_url = null, .status = 200, .content_type = null, .body = try alloc.dupe(u8, "ok") } };
        }
    };
    const Sink = struct {
        sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
        fn push(_: *@This(), _: tools.Event) !void {}
    };
    var http = Http{};
    var sink = Sink{};
    var rt = tools.builtin.Runtime.init(.{ .alloc = a, .plugins = .{ .enabled = @splat(true) }, .plugin_http = &http.http });
    defer rt.deinit();
    var parsed = try pj.parseStreamingJson(a, "{\"url\":\"https://example.com/\",\"extra\":[NaN,Infinity,-0],\"s\":\"\\ud800\"}", .{});
    defer parsed.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sc = try std.json.parseFromSliceLeaky(V, arena.allocator(), plugin.table[0].schema_json, .{});
    var checked = try prepare(a, sc, true, try adapt(arena.allocator(), parsed.value));
    defer checked.deinit();
    try std.testing.expect(checked.outcome == .valid);
    var call: tools.Call = .{ .id = "native-plugin", .kind = .plugin, .args = .{ .plugin = .{ .name = "web_fetch", .args_json = "invalid projection sentinel" } }, .src = .model, .at_ms = 0 };
    if (@hasField(tools.Call, "pi_args")) call.pi_args = checked.outcome.valid;
    const result = try rt.registry().run("web_fetch", call, &sink.sink);
    defer rt.deinitResult(result);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqual(@as(usize, 1), http.calls);
}

test "C06 typed owned ToolCall clone JSON projection and every allocation failure" {
    try ownedCall(std.testing.allocator);
    // Arena and Stringify growth may resize in place according to backing-heap
    // addresses. Refuse resize/remap for a deterministic exhaustive allocation
    // sweep; the normal call above still exercises the ordinary allocator.
    var baseline = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try ownedCall(baseline.allocator());
    for (0..baseline.alloc_index) |index| {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, ownedCall(fa.allocator()));
        try std.testing.expect(fa.has_induced_failure);
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
    }
}

fn ownedCall(a: A) !void {
    const api = @import("providers/api.zig");
    var source = try pj.parseStreamingJson(a, "{\"v\":[NaN,Infinity,-0],\"s\":\"\\ud800\"}", .{});
    var alive = true;
    defer if (alive) source.deinit();
    const original: api.ToolCall = .{ .id = "t", .name = "probe", .args = "{\"v\":[null,null,0],\"s\":\"\\ud800\"}", .pi_args = source.value };
    const copy = try original.clone(a);
    defer copy.deinit(a);
    source.deinit();
    alive = false;
    try std.testing.expect(std.math.isNan(copy.pi_args.?.object.get("v").?.array[0].number));
    try std.testing.expect(std.math.signbit(copy.pi_args.?.object.get("v").?.array[2].number));
    const units16 = try std.unicode.wtf8ToWtf16LeAlloc(a, copy.pi_args.?.object.get("s").?.string);
    defer a.free(units16);
    try std.testing.expectEqualSlices(u16, &.{0xd800}, units16);
    const json = try std.json.Stringify.valueAlloc(a, copy, .{});
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"id":"t","name":"probe","args":"{\"v\":[null,null,0],\"s\":\"\\ud800\"}"}"
    ).expectEqual(json);
}

const primitive_rows =
    \\[
    \\{"name":"todo_write","raw":"NaN","stage":"success","after":"(no todos)","text":"0 todos (0 pending, 0 in progress, 0 completed)"},
    \\{"name":"todo_write","raw":"Infinity","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_write","raw":"-Infinity","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_write","raw":"-0","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]},
    \\{"name":"todo_write","raw":"0","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]},
    \\{"name":"todo_write","raw":"1","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]},
    \\{"name":"todo_write","raw":"true","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]},
    \\{"name":"todo_write","raw":"false","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]},
    \\{"name":"todo_write","raw":"\"\"","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]},
    \\{"name":"todo_write","raw":"\"x\"","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]},
    \\{"name":"todo_write","raw":"null","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_write","raw":"[]","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]},
    \\{"name":"todo_write","raw":"{}","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,119,114,105,116,101,34,58,10,32,32,45,32,116,111,100,111,115,58,32,109,117,115,116,32,104,97,118,101,32,114,101,113,117,105,114,101,100,32,112,114,111,112,101,114,116,105,101,115,32,116,111,100,111,115,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,125]},
    \\{"name":"todo_read","raw":"NaN","stage":"success","after":"[ ] keep","text":"[ ] keep"},
    \\{"name":"todo_read","raw":"Infinity","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_read","raw":"-Infinity","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_read","raw":"-0","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]},
    \\{"name":"todo_read","raw":"0","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]},
    \\{"name":"todo_read","raw":"1","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]},
    \\{"name":"todo_read","raw":"true","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]},
    \\{"name":"todo_read","raw":"false","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]},
    \\{"name":"todo_read","raw":"\"\"","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]},
    \\{"name":"todo_read","raw":"\"x\"","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]},
    \\{"name":"todo_read","raw":"null","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]},
    \\{"name":"todo_read","raw":"[]","stage":"validation","after":"[ ] keep","message":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,116,111,100,111,95,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]},
    \\{"name":"todo_read","raw":"{}","stage":"success","after":"[ ] keep","text":"[ ] keep"}
    \\]
;

fn primitiveRow(a: A, index: usize) !void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, sa, primitive_rows, .{});
    const row = rows.array.items[index].object;
    const kind = std.meta.stringToEnum(tools.Kind, row.get("name").?.string).?;
    var f: Consumer = .{ .arena = std.heap.ArenaAllocator.init(a), .kind = kind, .primitive_raw = row.get("raw").?.string };
    defer f.arena.deinit();
    defer f.streamDeinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{ "todo_write", "todo_read" } } });
    defer runtime.deinit();
    var initial = try runtime.todo_state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
    initial.deinit();
    var entry = runtime.registry().byName(@tagName(kind)).?.*;
    f.native_dispatch = entry.dispatch;
    entry.dispatch = &f.dispatch;
    var ctx = try loop.LoopCtx.init(.{ .alloc = a, .sid = "primitive", .prompt = "go", .model = "m", .cwd = "C:/parity", .pi_turns = true, .provider = &f.provider, .store = &f.session_store, .mode = &f.mode_sink, .cancel = &f.cancel_src, .reg = tools.Registry.init(&.{entry}), .max_turns = 2 });
    defer ctx.deinit();
    _ = try ctx.spin();
    const success = std.mem.eql(u8, row.get("stage").?.string, "success");
    try std.testing.expectEqual(@as(usize, if (success) 1 else 0), f.effects);
    try std.testing.expectEqual(!success, f.observed_error orelse return error.MissingToolResult);
    const expected = if (success) row.get("text").?.string else try units(sa, row.get("message").?);
    try std.testing.expectEqualStrings(expected, f.observed_output orelse return error.MissingToolResult);
    var after = try runtime.todo_state.read();
    defer after.deinit();
    try std.testing.expectEqualStrings(row.get("after").?.string, after.text);
    try std.testing.expect(f.released and f.projection_seen);
}

test "C06 typed primitive root NaN read ignores params through actual loop and todo handler" {
    try primitiveRow(std.testing.allocator, 13);
}
test "C06 typed primitive root NaN write clears list through actual loop and todo handler" {
    try primitiveRow(std.testing.allocator, 0);
}
test "C06 typed primitive remaining 24 actual Pi validation execute controls" {
    for (0..26) |index| if (index != 0 and index != 13) try primitiveRow(std.testing.allocator, index);
    std.debug.print("C06 typed primitive actual Pi controls: 24, mismatches: 0\n", .{});
}
test "C06 typed primitive root NaN held retention and dispatch allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, primitiveRow, .{13});
}
test "C06 typed primitive root NaN state clear allocation failure keeps old list" {
    const a = std.testing.allocator;
    for (0..128) |index| {
        var state = todo.State.init(a);
        defer state.deinit();
        var seed = try state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
        seed.deinit();
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        state.alloc = fa.allocator();
        var result = state.writeValue(.{ .float = std.math.nan(f64) }) catch |err| {
            state.alloc = a;
            if (err != error.OutOfMemory) return err;
            var after = try state.read();
            defer after.deinit();
            try std.testing.expectEqualStrings("[ ] keep", after.text);
            continue;
        };
        result.deinit();
        state.alloc = a;
        var after = try state.read();
        defer after.deinit();
        try std.testing.expectEqualStrings("(no todos)", after.text);
        try std.testing.expect(index > 0);
        return;
    }
    return error.NoSuccessfulAllocationPath;
}

// Actual pinned Node25.9 JSON.stringify output; source oracle stdout SHA256 955058b1e94b42a0a05e8b1c07823db5c21dabc42c2b36d91c82452373ed97e7
const correction_wire_rows =
    \\[{"kind":"write","args":["object",[[[112,97,116,104],["string",[102,55296]]],[[99,111,110,116,101,110,116],["string",[56320]]],[[112,105],["object",[[[115,104,111,119,110],["string",[55296]]],[[97,98,115],["string",[67,58,47,56320]]]]]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"write\",\"args\":{\"write\":{\"path\":\"f\\ud800\",\"content\":\"\\udc00\",\"pi\":{\"shown\":\"\\ud800\",\"abs\":\"C:/\\udc00\"}}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"bash","args":["object",[[[99,109,100],["string",[120,55296]]],[[99,119,100],["string",[67,58,47,56320]]],[[101,110,118],["array",[["object",[[[107,101,121],["string",[107,55296]]],[[118,97,108],["string",[118,56320]]]]]]]],[[112,105,95,116,105,109,101,111,117,116,95,115],["number","NaN"]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"bash\",\"args\":{\"bash\":{\"cmd\":\"x\\ud800\",\"cwd\":\"C:/\\udc00\",\"env\":[{\"key\":\"k\\ud800\",\"val\":\"v\\udc00\"}],\"pi_timeout_s\":null}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"bash","args":["object",[[[99,109,100],["string",[120,55296]]],[[99,119,100],["string",[67,58,47,56320]]],[[101,110,118],["array",[["object",[[[107,101,121],["string",[107,55296]]],[[118,97,108],["string",[118,56320]]]]]]]],[[112,105,95,116,105,109,101,111,117,116,95,115],["number","Infinity"]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"bash\",\"args\":{\"bash\":{\"cmd\":\"x\\ud800\",\"cwd\":\"C:/\\udc00\",\"env\":[{\"key\":\"k\\ud800\",\"val\":\"v\\udc00\"}],\"pi_timeout_s\":null}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"bash","args":["object",[[[99,109,100],["string",[120,55296]]],[[99,119,100],["string",[67,58,47,56320]]],[[101,110,118],["array",[["object",[[[107,101,121],["string",[107,55296]]],[[118,97,108],["string",[118,56320]]]]]]]],[[112,105,95,116,105,109,101,111,117,116,95,115],["number","-Infinity"]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"bash\",\"args\":{\"bash\":{\"cmd\":\"x\\ud800\",\"cwd\":\"C:/\\udc00\",\"env\":[{\"key\":\"k\\ud800\",\"val\":\"v\\udc00\"}],\"pi_timeout_s\":null}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"bash","args":["object",[[[99,109,100],["string",[120,55296]]],[[99,119,100],["string",[67,58,47,56320]]],[[101,110,118],["array",[["object",[[[107,101,121],["string",[107,55296]]],[[118,97,108],["string",[118,56320]]]]]]]],[[112,105,95,116,105,109,101,111,117,116,95,115],["number","-0"]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"bash\",\"args\":{\"bash\":{\"cmd\":\"x\\ud800\",\"cwd\":\"C:/\\udc00\",\"env\":[{\"key\":\"k\\ud800\",\"val\":\"v\\udc00\"}],\"pi_timeout_s\":0}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"todo_write","args":["object",[[[116,111,100,111,115],["array",[["object",[[[99,111,110,116,101,110,116],["string",[55296]]],[[115,116,97,116,117,115],["string",[112,101,110,100,105,110,103]]]]]]]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"todo_write\",\"args\":{\"todo_write\":{\"todos\":[{\"content\":\"\\ud800\",\"status\":\"pending\"}]}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"},{"kind":"read","args":["object",[[[112,97,116,104],["string",[102,55296]]],[[111,102,102,115,101,116],["number","NaN"]],[[108,105,109,105,116],["number","Infinity"]],[[112,105],["object",[[[115,104,111,119,110],["string",[56320]]],[[97,98,115],["string",[67,58,47,55296]]]]]]]],"expected":"{\"start\":{\"call\":{\"id\":\"id\\ud800\",\"kind\":\"read\",\"args\":{\"read\":{\"path\":\"f\\ud800\",\"offset\":null,\"limit\":null,\"pi\":{\"shown\":\"\\udc00\",\"abs\":\"C:/\\ud800\"}}},\"src\":\"model\",\"at_ms\":1,\"cancel\":null,\"context\":{\"cwd\":\"C:/\\ud800\",\"session_id\":\"s\\udc00\",\"pi\":{\"provider\":\"p\\ud800\",\"model\":\"m\\udc00\",\"reasoning_level\":\"off\",\"session_file\":\"C:/\\ud800.jsonl\",\"image_input\":true,\"home\":\"C:/\\udc00\",\"bin_dir\":\"C:/\\ud800/bin\"}}},\"at_ms\":1}}"}]
;

const WireCapture = struct {
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    alloc: A,
    bytes: ?[]u8 = null,
    typed_seen: bool = false,
    powershell_seen: ?bool = null,
    fn push(self: *@This(), ev: tools.Event) !void {
        if (ev == .start) self.bytes = try std.json.Stringify.valueAlloc(self.alloc, ev, .{});
    }
    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) !tools.Result {
        // Serialization must not mutate or consume the live validated carrier.
        if (call.pi_args) |v| {
            try std.testing.expect(v == .float and std.math.isNan(v.float));
            self.typed_seen = true;
        }
        if (call.args == .bash) self.powershell_seen = call.args.bash.pi_powershell;
        return error.WireDispatchReached;
    }
    fn capture(self: *@This(), call: tools.Call) !void {
        const entry: tools.Entry = .{
            .name = @tagName(call.kind),
            .kind = call.kind,
            .spec = .{ .kind = call.kind, .desc = "wire", .params = &.{}, .out = .{ .max_bytes = 1024, .stream = false }, .timeout_ms = 1000, .destructive = false },
            .dispatch = &self.dispatch,
        };
        // Start-event serialization can fail before dispatch. Preserve that error
        // for the allocation checker instead of turning OOM into an assertion.
        _ = tools.Registry.init(&.{entry}).run(entry.name, call, &self.sink) catch |err| switch (err) {
            error.WireDispatchReached => return,
            else => return err,
        };
        return error.WireDispatchNotReached;
    }
};

test "C06 typed correction native Registry start event preserves pre-carrier wire bytes" {
    var f: WireCapture = .{ .alloc = std.testing.allocator };
    defer if (f.bytes) |b| f.alloc.free(b);
    try f.capture(.{ .id = "n", .kind = .write, .args = .{ .write = .{ .path = "f", .content = "x" } }, .src = .model, .at_ms = 1 });
    try std.testing.expectEqualStrings(
        \\{"start":{"call":{"id":"n","kind":"write","args":{"write":{"path":"f","content":"x","pi":null}},"src":"model","at_ms":1,"cancel":null,"context":null},"at_ms":1}}
    , f.bytes.?);
    try std.testing.expect(!f.typed_seen);
}

test "C06 typed correction bash Registry start hides shell carrier and preserves dispatch" {
    for ([_]bool{ false, true }) |pi| {
        for ([_]bool{ false, true }) |powershell| {
            var f: WireCapture = .{ .alloc = std.testing.allocator };
            defer if (f.bytes) |b| f.alloc.free(b);
            try f.capture(.{
                .pi_args = if (pi) V{ .float = std.math.nan(f64) } else null,
                .id = "b",
                .kind = .bash,
                .args = .{ .bash = .{ .cmd = "echo hi", .cwd = "C:/work", .env = &.{.{ .key = "K", .val = "V" }}, .pi_timeout_s = 2.5, .pi_powershell = powershell } },
                .src = .model,
                .at_ms = 1,
            });
            try std.testing.expectEqual(pi, f.typed_seen);
            try std.testing.expectEqual(powershell, f.powershell_seen.?);
            try oh.snap(@src(),
                \\[]u8
                \\  "{"start":{"call":{"id":"b","kind":"bash","args":{"bash":{"cmd":"echo hi","cwd":"C:/work","env":[{"key":"K","val":"V"}],"pi_timeout_s":2.5}},"src":"model","at_ms":1,"cancel":null,"context":null},"at_ms":1}}"
            ).expectEqual(f.bytes.?);
        }
    }
}

fn correctionWireRow(a: A, index: usize) !void {
    for ([_]bool{ false, true }) |powershell| try correctionWireCarrier(a, index, powershell);
}

fn correctionWireCarrier(a: A, index: usize, powershell: bool) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, sa, correction_wire_rows, .{});
    const row = rows.array.items[index].object;
    const kind_text = row.get("kind").?.string;
    var map: std.json.ObjectMap = .empty;
    try map.put(sa, kind_text, try decode(sa, row.get("args").?));
    var args = try std.json.parseFromValueLeaky(tools.Call.Args, sa, .{ .object = map }, .{});
    if (args == .bash) args.bash.pi_powershell = powershell;
    var f: WireCapture = .{ .alloc = a };
    defer if (f.bytes) |b| a.free(b);
    try f.capture(.{
        .pi_args = .{ .float = std.math.nan(f64) },
        .id = "id\xed\xa0\x80",
        .kind = std.meta.stringToEnum(tools.Kind, kind_text).?,
        .args = args,
        .src = .model,
        .at_ms = 1,
        .context = .{ .cwd = "C:/\xed\xa0\x80", .session_id = "s\xed\xb0\x80", .pi = .{
            .provider = "p\xed\xa0\x80",
            .model = "m\xed\xb0\x80",
            .reasoning_level = "off",
            .session_file = "C:/\xed\xa0\x80.jsonl",
            .home = "C:/\xed\xb0\x80",
            .bin_dir = "C:/\xed\xa0\x80/bin",
        } },
    });
    try std.testing.expect(f.typed_seen);
    if (args == .bash) try std.testing.expectEqual(powershell, f.powershell_seen.?);
    try std.testing.expect(std.unicode.utf8ValidateSlice(f.bytes.?));
    try std.testing.expectEqualStrings(row.get("expected").?.string, f.bytes.?);
}

test "C06 typed correction Registry start projects seven actual JS wire values only at serialization" {
    for (0..7) |index| try correctionWireRow(std.testing.allocator, index);
}

test "C06 typed correction Registry start allocation failures retain live value and free bytes" {
    // Arena and Stringify growth must follow the same allocation path on every
    // sweep, regardless of Windows backing-heap addresses or in-place growth.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), correctionWireRow, .{1});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "C06 typed correction Registry start propagates sink OOM before dispatch" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    var f: WireCapture = .{ .alloc = failing.allocator() };
    defer if (f.bytes) |b| f.alloc.free(b);
    try std.testing.expectError(error.OutOfMemory, f.capture(.{
        .pi_args = .{ .float = std.math.nan(f64) },
        .id = "oom",
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = "echo hi", .pi_powershell = true } },
        .src = .model,
        .at_ms = 1,
    }));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(f.bytes == null);
    try std.testing.expect(!f.typed_seen);
    try std.testing.expect(f.powershell_seen == null);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

// Actual pinned Pi validate/execute rows; oracle stdout SHA256 955058b1e94b42a0a05e8b1c07823db5c21dabc42c2b36d91c82452373ed97e7
const correction_fixed_rows =
    \\[{"name":"read","raw":"NaN","stage":"execute","error":{"name":"TypeError","messageUnits":[67,97,110,110,111,116,32,114,101,97,100,32,112,114,111,112,101,114,116,105,101,115,32,111,102,32,117,110,100,101,102,105,110,101,100,32,40,114,101,97,100,105,110,103,32,39,114,101,112,108,97,99,101,39,41]}},{"name":"read","raw":"Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"read","raw":"-Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"read","raw":"-0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"read","raw":"0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"read","raw":"1","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]}},{"name":"read","raw":"true","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]}},{"name":"read","raw":"false","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]}},{"name":"read","raw":"\"\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]}},{"name":"read","raw":"\"x\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]}},{"name":"read","raw":"null","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"read","raw":"[]","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]}},{"name":"read","raw":"{}","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,114,101,97,100,34,58,10,32,32,45,32,112,97,116,104,58,32,109,117,115,116,32,104,97,118,101,32,114,101,113,117,105,114,101,100,32,112,114,111,112,101,114,116,105,101,115,32,112,97,116,104,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,125]}},{"name":"write","raw":"NaN","stage":"execute","error":{"name":"TypeError","messageUnits":[67,97,110,110,111,116,32,114,101,97,100,32,112,114,111,112,101,114,116,105,101,115,32,111,102,32,117,110,100,101,102,105,110,101,100,32,40,114,101,97,100,105,110,103,32,39,114,101,112,108,97,99,101,39,41]}},{"name":"write","raw":"Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"write","raw":"-Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"write","raw":"-0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"write","raw":"0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"write","raw":"1","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]}},{"name":"write","raw":"true","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]}},{"name":"write","raw":"false","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]}},{"name":"write","raw":"\"\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]}},{"name":"write","raw":"\"x\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]}},{"name":"write","raw":"null","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"write","raw":"[]","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]}},{"name":"write","raw":"{}","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,119,114,105,116,101,34,58,10,32,32,45,32,112,97,116,104,58,32,109,117,115,116,32,104,97,118,101,32,114,101,113,117,105,114,101,100,32,112,114,111,112,101,114,116,105,101,115,32,112,97,116,104,44,32,99,111,110,116,101,110,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,125]}},{"name":"edit","raw":"NaN","stage":"execute","error":{"name":"Error","messageUnits":[69,100,105,116,32,116,111,111,108,32,105,110,112,117,116,32,105,115,32,105,110,118,97,108,105,100,46,32,101,100,105,116,115,32,109,117,115,116,32,99,111,110,116,97,105,110,32,97,116,32,108,101,97,115,116,32,111,110,101,32,114,101,112,108,97,99,101,109,101,110,116,46]}},{"name":"edit","raw":"Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"edit","raw":"-Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"edit","raw":"-0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"edit","raw":"0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"edit","raw":"1","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]}},{"name":"edit","raw":"true","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]}},{"name":"edit","raw":"false","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]}},{"name":"edit","raw":"\"\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]}},{"name":"edit","raw":"\"x\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]}},{"name":"edit","raw":"null","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"edit","raw":"[]","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]}},{"name":"edit","raw":"{}","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,101,100,105,116,34,58,10,32,32,45,32,112,97,116,104,58,32,109,117,115,116,32,104,97,118,101,32,114,101,113,117,105,114,101,100,32,112,114,111,112,101,114,116,105,101,115,32,112,97,116,104,44,32,101,100,105,116,115,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,125]}},{"name":"bash","raw":"NaN","stage":"execute","error":{"name":"Error","messageUnits":[109,111,99,107,32,111,112,101,114,97,116,105,111,110,32,100,101,110,105,101,100,58,32,101,120,101,99]}},{"name":"bash","raw":"Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"bash","raw":"-Infinity","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"bash","raw":"-0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"bash","raw":"0","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,48]}},{"name":"bash","raw":"1","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,49]}},{"name":"bash","raw":"true","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,116,114,117,101]}},{"name":"bash","raw":"false","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,102,97,108,115,101]}},{"name":"bash","raw":"\"\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,34]}},{"name":"bash","raw":"\"x\"","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,34,120,34]}},{"name":"bash","raw":"null","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,110,117,108,108]}},{"name":"bash","raw":"[]","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,114,111,111,116,58,32,109,117,115,116,32,98,101,32,111,98,106,101,99,116,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,91,93]}},{"name":"bash","raw":"{}","stage":"validation","error":{"name":"Error","messageUnits":[86,97,108,105,100,97,116,105,111,110,32,102,97,105,108,101,100,32,102,111,114,32,116,111,111,108,32,34,98,97,115,104,34,58,10,32,32,45,32,99,111,109,109,97,110,100,58,32,109,117,115,116,32,104,97,118,101,32,114,101,113,117,105,114,101,100,32,112,114,111,112,101,114,116,105,101,115,32,99,111,109,109,97,110,100,10,10,82,101,99,101,105,118,101,100,32,97,114,103,117,109,101,110,116,115,58,10,123,125]}}]
;

// These aliases use the preceding public Runner signature, so the RED uses the
// actual old API rather than a missing-method compile error.
const BashRunnerFn = @typeInfo(@FieldType(tools.bash.Runner.Vt, "run")).pointer.child;
const BashLaunch = @typeInfo(BashRunnerFn).@"fn".param_types[2].?;
const BashRunResult = @typeInfo(@typeInfo(BashRunnerFn).@"fn".return_type.?).error_union.payload;
const FixedBash = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    runner: tools.bash.Runner = .{ .vt = &tools.bash.Runner.Bind(@This(), exec).vt },
    alloc: A,
    stdin: bool = false,
    launches: usize = 0,
    launch_matches: bool = false,
    fail: bool = true,
    fn run(self: *@This(), call: tools.Call, sink: *tools.Sink) !tools.Result {
        var opts: tools.bash.Opts = .{ .alloc = self.alloc, .max_bytes = 1024, .runner = &self.runner };
        if (@hasField(tools.bash.Opts, "command_probe")) {
            const Env = @import("providers/proc_transport.zig").EnvPair;
            const argv_env = [_]Env{.{ .key = "PATH", .val = "C:\\fixture" }};
            const stdin_env = [_]Env{.{ .key = "PATH", .val = "C:\\Windows\\System32" }};
            // The selected probe is borrowed only during this synchronous run.
            opts.command_probe = if (self.stdin) .{ .env = &stdin_env, .files = &.{"C:\\Windows\\System32\\bash.exe"} } else .{ .env = &argv_env, .files = &.{"C:\\fixture\\bash.exe"} };
            return tools.bash.Handler.init(opts).run(call, sink);
        }
        return tools.bash.Handler.init(opts).run(call, sink);
    }
    fn exec(self: *@This(), handler: tools.bash.Handler, launch: BashLaunch) tools.bash.Err!BashRunResult {
        self.launches += 1;
        if (self.stdin) {
            // The sanitised command decides the mode: a NaN root becomes the
            // text "undefined", which is non-empty, so bash is launched with
            // `-c undefined` even when stdin mode was requested. The `-s`
            // shape stays accepted for an empty command.
            self.launch_matches = launch.argv.len == 2 and std.mem.eql(u8, "-s", launch.argv[1]) and
                (!@hasField(BashLaunch, "stdin") or (launch.stdin != null and launch.stdin.?.len == 0));
            if (!self.launch_matches) {
                self.launch_matches = launch.argv.len == 3 and
                    std.mem.eql(u8, "-c", launch.argv[1]) and
                    std.mem.eql(u8, "undefined", launch.argv[2]);
            }
        } else {
            self.launch_matches = launch.argv.len == 3 and std.mem.eql(u8, "-c", launch.argv[1]) and std.mem.eql(u8, "undefined", launch.argv[2]);
        }
        // This is the injected operation boundary; no actual command executes.
        if (self.fail) return error.Denied;
        const chunk = try handler.alloc.dupe(u8, "safe output");
        errdefer handler.alloc.free(chunk);
        return .{ .stdout = .{ .chunk = chunk, .full_bytes = chunk.len }, .stderr = .{ .chunk = try handler.alloc.alloc(u8, 0), .full_bytes = 0 }, .final = .{ .ok = .{ .code = 0 } } };
    }
};

fn fixedRow(a: A, index: usize, stdin: bool) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky(V, sa, correction_fixed_rows, .{});
    const row = rows.array.items[index].object;
    const kind = std.meta.stringToEnum(tools.Kind, row.get("name").?.string).?;
    const raw = row.get("raw").?.string;
    const nan = std.mem.eql(u8, raw, "NaN");
    var f: Consumer = .{ .arena = std.heap.ArenaAllocator.init(a), .kind = kind, .primitive_raw = raw };
    defer f.arena.deinit();
    defer f.streamDeinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{ "read", "write", "edit", "bash" } } });
    defer runtime.deinit();
    var bash: FixedBash = .{ .alloc = a, .stdin = stdin };
    var entry = runtime.registry().byName(@tagName(kind)).?.*;
    f.native_dispatch = if (kind == .bash) &bash.dispatch else entry.dispatch;
    entry.dispatch = &f.dispatch;
    var ctx = try loop.LoopCtx.init(.{ .alloc = a, .sid = "fixed", .prompt = "go", .model = "m", .cwd = "C:/parity", .pi_turns = true, .provider = &f.provider, .store = &f.session_store, .mode = &f.mode_sink, .cancel = &f.cancel_src, .time = &f.time_src, .reg = tools.Registry.init(&.{entry}), .max_turns = 2 });
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, if (nan) 1 else 0), f.effects);
    try std.testing.expect(f.observed_error orelse return error.MissingToolResult);
    const expected = if (kind == .bash and nan) "tool-failed:Denied" else try units(sa, row.get("error").?.object.get("messageUnits").?);
    try std.testing.expectEqualStrings(expected, f.observed_output orelse return error.MissingToolResult);
    try std.testing.expectEqual(@as(usize, if (kind == .bash and nan) 1 else 0), bash.launches);
    if (kind == .bash and nan) try std.testing.expect(bash.launch_matches);
    try std.testing.expect(f.released and f.projection_seen);
}

test "C06 typed correction accepted root NaN reaches actual read handler" {
    try fixedRow(std.testing.allocator, 0, false);
}
test "C06 typed correction accepted root NaN reaches actual write handler" {
    try fixedRow(std.testing.allocator, 13, false);
}
test "C06 typed correction accepted root NaN reaches actual edit handler" {
    try fixedRow(std.testing.allocator, 26, false);
}
test "C06 typed correction accepted root NaN reaches actual bash launch argv and stdin boundaries" {
    try fixedRow(std.testing.allocator, 39, false);
    try fixedRow(std.testing.allocator, 39, true);
}
test "C06 typed correction forty eight actual Pi fixed primitive validation controls" {
    for (0..52) |i| if (i % 13 != 0) try fixedRow(std.testing.allocator, i, false);
}
test "C06 typed correction fixed handler admission and result allocation failures" {
    // Arena growth can resize in place depending on backing address/layout.
    // Disable backing resize/remap so every growth follows an allocation path;
    // the inner standard checker still fails every allocation and rejects any
    // swallowed OOM or leaked byte. This avoids address-dependent counts.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    inline for (.{ 0, 13, 26, 39 }) |i| std.testing.checkAllAllocationFailures(backing.allocator(), fixedRow, .{ i, false }) catch |err| {
        std.debug.print("fixed handler OOM row {d}: {s}\n", .{ i, @errorName(err) });
        return err;
    };
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "C06 typed correction inherited invalid argument result OOM cleanup" {
    const a = std.testing.allocator;
    var f: Consumer = .{ .arena = std.heap.ArenaAllocator.init(a), .kind = .write };
    defer f.arena.deinit();
    defer f.streamDeinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = a });
    defer runtime.deinit();
    var entry = runtime.registry().byName("write").?.*;
    entry.dispatch = &f.dispatch;
    for (0..128) |index| {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        const alloc = fa.allocator();
        var result = loop.runTool(.{ .alloc = alloc, .sid = "invalid", .prompt = "go", .model = "m", .cwd = "C:/parity", .provider = &f.provider, .store = &f.session_store, .mode = &f.mode_sink, .reg = tools.Registry.init(&.{entry}) }, .{ .id = "bad", .name = "write", .args = "{}" }) catch |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            continue;
        };
        try std.testing.expectEqualStrings("invalid tool arguments for write", result.output);
        result.deinit(alloc);
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        if (!fa.has_induced_failure) return;
    }
    return error.NoSuccessfulAllocationPath;
}

test "C06 typed correction native fixed handlers keep invalid-field behavior" {
    const a = std.testing.allocator;
    var capture: WireCapture = .{ .alloc = a };
    const args = .{
        tools.Call.Args{ .read = .{ .path = "" } },
        tools.Call.Args{ .write = .{ .path = "", .content = "unused" } },
        tools.Call.Args{ .edit = .{ .path = "", .edits = &.{} } },
        tools.Call.Args{ .bash = .{ .cmd = "" } },
    };
    inline for (.{ tools.read.Handler, tools.write.Handler, tools.edit.Handler, tools.bash.Handler }, args) |Handler, value| {
        // Even a carrier cannot switch native context into Pi execution.
        const call: tools.Call = .{ .pi_args = .{ .float = std.math.nan(f64) }, .id = "native", .kind = std.meta.activeTag(value), .args = value, .src = .model, .at_ms = 1 };
        try std.testing.expectError(error.InvalidArgs, Handler.init(.{ .alloc = a, .max_bytes = 1024 }).run(call, &capture.sink));
    }
    try std.testing.expect(capture.bytes == null);
}

fn correctionBashOutput(a: A, stdin: bool) !void {
    var f: FixedBash = .{ .alloc = a, .stdin = stdin, .fail = false };
    var capture: WireCapture = .{ .alloc = a };
    const result = try f.dispatch.run(.{
        .pi_args = .{ .float = std.math.nan(f64) },
        .id = "output",
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = "" } },
        .src = .model,
        .at_ms = 1,
        .context = .{ .cwd = "C:/parity", .session_id = "s", .pi = .{} },
    }, &capture.sink);
    defer tools.shared.deinitResult(a, result);
    try std.testing.expectEqualStrings("safe output", result.out[0].chunk);
    try std.testing.expect(result.final == .ok and result.final.ok.code == 0);
    try std.testing.expect(f.launches == 1 and f.launch_matches);
    try std.testing.expect(capture.bytes == null);
}

test "C06 typed correction bash injected successful output uses shared accumulator" {
    try correctionBashOutput(std.testing.allocator, false);
    try correctionBashOutput(std.testing.allocator, true);
}

test "C06 typed correction bash injected owned output allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, correctionBashOutput, .{false});
}

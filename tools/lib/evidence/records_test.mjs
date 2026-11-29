import assert from "node:assert/strict";
import test from "node:test";
import { classifyFixtureRecords } from "./records.mjs";

test("fixture inventory counts a shared Interpreter/AOT fixture in both routes", () => {
  const records = [
    { id: "native", file: "native-cases.json", aot: true },
    { id: "interpreter", file: "interpreter-cases.json", aot: false },
    { id: "shared", file: "interpreter-cases.json", aot: true },
    { id: "compat-js", file: "compat-js-cases.json", aot: false },
  ];

  assert.deepEqual(classifyFixtureRecords(records), {
    nativeFixtureIds: new Set(["native"]),
    aotFixtureIds: new Set(["native", "shared"]),
    compatJsFixtureIds: new Set(["compat-js"]),
    fixtureInventory: { total: 4, nativeAot: 2, interpreter: 2, compatJs: 1 },
  });
});

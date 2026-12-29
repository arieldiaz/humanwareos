import test from "node:test";
import assert from "node:assert/strict";
import {roles, promote} from "./model-roles.mjs";

const local = {model:"local/a", runtime:"native", permissions:"standard", workspace:"isolated", dataScope:"tier-0", executionMode:"task"};
const policy = {
  agents:{one:{defaultProfile:"a", fallbackProfiles:["b"], workerProfile:"b", smallProfile:"b", smallFallbackProfiles:["a"]}},
  profiles:{a:local, b:{...local, model:"local/b"}}
};
test("promote only the chosen role; retain the former primary as backup", () => {
  const p = structuredClone(policy);
  promote(p, "one.root", "a", "b");
  assert.deepEqual(roles(p).map(r => r.choices.map(c=>c.model)), [["local/b","local/a"],["local/b"],["local/b","local/a"]]);
  assert.throws(()=>promote(p,"one.root","a","b"), /stale/);
  assert.throws(()=>promote(p,"one.worker","b","a"), /Unapproved/);
  promote(p, "one.root", "b", "a");
  assert.deepEqual(p,policy);
});
test("small roles cannot escape account or privacy boundaries", () => {
  for (const change of [{dataScope:"tier-2"}, {authProfile:"a:b"}, {enabled:false}, {model:"local/a"}]) {
    const p = structuredClone(policy);
    delete p.agents.one.fallbackProfiles;
    Object.assign(p.profiles.b,change);
    assert.throws(()=>roles(p));
  }
});

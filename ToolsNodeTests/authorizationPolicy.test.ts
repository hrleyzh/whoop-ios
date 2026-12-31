import assert from "node:assert/strict";
import test from "node:test";

import {
  alarmReadAuthorizationEnvironments,
  alarmWriteAuthorizationEnvironments,
  phoneWriteAuthorizationEnvironments,
  replicaReadAuthorizationEnvironments,
  webReadAuthorizationEnvironments,
} from "../convex/authorizationPolicy.ts";

test("keeps read and write credentials least-privileged", () => {
  assert.deepEqual(replicaReadAuthorizationEnvironments, [
    "WHOOP_REPLICA_TOKEN_SHA256",
  ]);
  assert.deepEqual(phoneWriteAuthorizationEnvironments, [
    "WHOOP_PHONE_UPLOAD_TOKEN_SHA256",
  ]);
  assert.equal(
    new Set<string>(phoneWriteAuthorizationEnvironments).has(
      replicaReadAuthorizationEnvironments[0],
    ),
    false,
  );
});

test("only the alarm token can set an alarm", () => {
  assert.deepEqual(alarmWriteAuthorizationEnvironments, ["WHOOP_ALARM_TOKEN_SHA256"]);
  for (const name of webReadAuthorizationEnvironments) {
    assert.equal(new Set<string>(alarmWriteAuthorizationEnvironments).has(name), false);
    assert.equal(new Set<string>(alarmReadAuthorizationEnvironments).has(name), true);
  }
});

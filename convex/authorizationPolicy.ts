export const replicaReadAuthorizationEnvironments = [
  "WHOOP_REPLICA_TOKEN_SHA256",
] as const;

export const phoneWriteAuthorizationEnvironments = [
  "WHOOP_PHONE_UPLOAD_TOKEN_SHA256",
] as const;

export const webSyncAuthorizationEnvironments = [
  "WHOOP_WEB_SYNC_TOKEN_SHA256",
] as const;

export const webReadAuthorizationEnvironments = [
  "WHOOP_WEB_READ_TOKEN_SHA256",
] as const;

// Setting an alarm is its own permission; the read token cannot do it.
export const alarmWriteAuthorizationEnvironments = [
  "WHOOP_ALARM_TOKEN_SHA256",
] as const;

export const alarmReadAuthorizationEnvironments = [
  ...alarmWriteAuthorizationEnvironments,
  ...webReadAuthorizationEnvironments,
] as const;

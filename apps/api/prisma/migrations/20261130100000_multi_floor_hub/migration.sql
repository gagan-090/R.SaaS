-- Multi-floor main devices (plan feature "multi_floor_hub"). Additive only: existing rows keep working as one main device
-- for the whole branch (floor_id NULL).
-- A main device can serve one floor; one of the branch's main devices is the primary (serves the cloud relay).
ALTER TABLE "devices" ADD COLUMN "floor_id" UUID;
ALTER TABLE "devices" ADD COLUMN "is_primary" BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE "devices" ADD COLUMN "last_known_ips" TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[];
-- Short floor code for the floor's own bill and KOT number series (e.g. F1), given when its first main device registers.
ALTER TABLE "floors" ADD COLUMN "code" TEXT;
-- A waiter's usual floor: when several main devices answer on one Wi-Fi, the device joins this floor's one.
ALTER TABLE "users" ADD COLUMN "assigned_floor_id" UUID;
-- Ordering and origin of hub events (hybrid logical clock string, and the floor of the main device that wrote it).
ALTER TABLE "sync_events" ADD COLUMN "hlc" TEXT;
ALTER TABLE "sync_events" ADD COLUMN "floor_id" UUID;
-- Shared by the branch's main devices only (never sent to phones): signs the pass that lets a phone move to another
-- floor's main device without signing in again, and authenticates main devices syncing with each other on the LAN.
ALTER TABLE "branches" ADD COLUMN "hub_key" TEXT;
-- The main device's own certificate fingerprint, so phones and other main devices can trust it on another floor.
ALTER TABLE "devices" ADD COLUMN "cert_fingerprint" TEXT;

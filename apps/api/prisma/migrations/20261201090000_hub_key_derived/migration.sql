-- The branch key of multi-floor main devices is no longer stored (it was readable wherever branch rows are read):
-- the API derives it from its own secret and this version, which moves whenever a main device is replaced or removed.
ALTER TABLE "branches" DROP COLUMN "hub_key";
ALTER TABLE "branches" ADD COLUMN "hub_key_version" INTEGER NOT NULL DEFAULT 1;

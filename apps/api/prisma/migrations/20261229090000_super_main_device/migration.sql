-- A person the owner made a Super Main Device: after a reset, Wi-Fi change or new phone they sign in with email + PIN and the phone becomes the main device again.
ALTER TABLE "users" ADD COLUMN "super_main_device" BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE "devices" ADD COLUMN "recovered_by_user_id" UUID;

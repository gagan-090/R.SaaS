import { Injectable } from '@nestjs/common';
import { Prisma } from '@prisma/client';
import { createHmac } from 'node:crypto';
import { randomToken, sha256 } from '../common/crypto';
import { AppError, forbidden, notFound, unauthorized } from '../common/errors';
import { HttpStatus } from '@nestjs/common';
import { loadEnv } from '../config/env';
import { DbService } from '../db/db.service';
import { LicenseService } from '../licensing/license.service';
import { effectiveBranding } from '../tenant/branding';
import { InventoryService } from '../inventory/inventory.service';

/** Entities the hub is the single writer for (Kitchen Playbook §05). Anything else is rejected into sync_conflicts. */
export const HUB_ENTITIES = [
  'order', 'order_line', 'order_status', 'table_transfer', 'kitchen_ticket', 'bill', 'bill_adjustment',
  'payment', 'tip_allocation', 'stock_movement', 'shift', 'break', 'audit_event',
] as const;

/** What a main device needs to show the branch's orders and bills (no audit or stock rows). */
export const HISTORY_ENTITIES = ['order', 'order_line', 'kitchen_ticket', 'bill', 'bill_adjustment', 'payment', 'tip_allocation'] as const;

export interface PushEvent {
  eventId: string;
  entity: string;
  entityId: string;
  op: string;
  payload: Record<string, unknown>;
  createdAt: string;
  hlc?: string;
}
export type PushResult = { eventId: string; result: 'accepted' | 'duplicate' | 'rejected'; reason?: string };

export interface LanDevice {
  id: string; name: string; platform: string; pairedAt: string; self: boolean;
  user: { id: string; name: string; roles: string[] } | null; signedInAt: string | null; signedIn: boolean;
}

type Tx = Prisma.TransactionClient;

/**
 * The key a branch's main devices share (device / session passes, LAN sync). Never stored: derived from the API's
 * secret, the branch and its key version, so it is only ever sent in a current main device's pull.
 */
export function hubKeyFor(branchId: string, version: number) {
  return createHmac('sha256', loadEnv().JWT_REFRESH_SECRET).update(`bhojmitra-hub-key|${branchId}|${version}`).digest('base64url');
}

/** A main device was replaced or removed: the branch key changes, so it cannot make passes any more. */
export async function rotateHubKey(tx: Tx, branchId: string) {
  await tx.branch.update({ where: { id: branchId }, data: { hubKeyVersion: { increment: 1 } } });
}
const ACTIVE_HUB = { isHub: true, revokedAt: null } as const;

/** Floor code for a floor's own bill / KOT series: G for a ground floor, else F1, F2 … (unique in the branch). */
export function floorCode(name: string, taken: Set<string>): string {
  if (/ground/i.test(name) && !taken.has('G')) return 'G';
  for (let n = 1; ; n++) if (!taken.has(`F${n}`)) return `F${n}`;
}

export interface DeviceCtx {
  deviceId: string;
  tenantId: string;
  branchId: string;
  recoveredByUserId: string | null;
}

@Injectable()
export class SyncService {
  constructor(private db: DbService, private licenses: LicenseService, private inventory: InventoryService) {}

  /**
   * The branch's primary main device: the one serving every floor (no floor), else the one marked primary, else the
   * longest-serving floor main device. Only it serves the cloud relay.
   */
  async primaryHub(tx: Tx, branchId: string) {
    const hubs = await tx.device.findMany({ where: { branchId, ...ACTIVE_HUB }, orderBy: [{ pairedAt: 'asc' }, { id: 'asc' }] });
    return hubs.find((h) => !h.floorId) ?? hubs.find((h) => h.isPrimary) ?? hubs[0] ?? null;
  }

  /**
   * Makes room for a new main device: the current one of the same floor stops being a main device (no floor = every
   * main device of the branch). Returns whether the new one is the branch's primary.
   */
  async demoteHubs(tx: Tx, branchId: string, floorId: string | null): Promise<boolean> {
    const gone = await tx.device.updateMany({ where: { branchId, ...ACTIVE_HUB, ...(floorId ? { floorId } : {}) }, data: { isHub: false, isPrimary: false, promotion: Prisma.DbNull } });
    if (gone.count) await rotateHubKey(tx, branchId);
    return !floorId || !(await this.primaryHub(tx, branchId));
  }

  /**
   * Which main device the owner is setting up. Without the multi_floor_hub feature (or with one floor) it is the main
   * device of the whole branch, as before. With it and several floors the owner picks a floor (or all floors).
   */
  async hubSlot(tx: Tx, tenantId: string, branchId: string, floorId: string | undefined, allFloors: boolean | undefined) {
    const multi = (await this.licenses.entitlement(tx, tenantId)).features.includes('multi_floor_hub');
    if (floorId && !multi) throw forbidden('feature_not_in_plan', 'One main device per floor is not in your plan');
    const floors = await tx.floor.findMany({ where: { branchId, deleted: false }, orderBy: [{ sortOrder: 'asc' }, { id: 'asc' }] });
    const hubs = await tx.device.findMany({ where: { branchId, ...ACTIVE_HUB } });
    if (!floorId) {
      // the first main device serves every floor; from the second one on, the owner picks its floor
      if (multi && floors.length > 1 && !allFloors && hubs.length > 0) {
        throw new AppError(HttpStatus.CONFLICT, 'floor_required', 'Pick the floor this device is the main device for', {
          floors: floors.map((f) => ({ id: f.id, name: f.name, hubName: hubs.find((h) => h.floorId === f.id)?.name ?? null })),
          allFloorsHub: hubs.find((h) => !h.floorId)?.name ?? null,
        });
      }
      return { floor: null, current: hubs[0] ?? null };
    }
    const floor = floors.find((f) => f.id === floorId);
    if (!floor) throw notFound('Floor');
    if (!floor.code) {
      const code = floorCode(floor.name, new Set(floors.map((f) => f.code).filter((c): c is string => !!c)));
      await tx.floor.update({ where: { id: floor.id }, data: { code } });
      floor.code = code;
    }
    return { floor, current: hubs.find((h) => h.floorId === floorId) ?? null };
  }

  async authenticateDevice(token: string | undefined): Promise<DeviceCtx> {
    if (!token) throw unauthorized('missing_device_token', 'X-Device-Token header required');
    const d = await this.db.platform((tx) => tx.device.findUnique({ where: { deviceTokenHash: sha256(token) } }));
    if (!d || d.revokedAt) throw unauthorized('invalid_device_token', 'Unknown or revoked device');
    const t = await this.db.platform((tx) => tx.restaurantTenant.findUnique({ where: { id: d.tenantId }, select: { status: true } }));
    if (t?.status === 'archived' || t?.status === 'deleted') throw unauthorized('restaurant_closed', 'This restaurant is closed');
    if (d.recoveredByUserId) await this.assertRecoveredActive(d.recoveredByUserId);
    await this.db.tenant(d.tenantId, (tx) => tx.device.update({ where: { id: d.id }, data: { lastSeenAt: new Date() } }));
    return { deviceId: d.id, tenantId: d.tenantId, branchId: d.branchId, recoveredByUserId: d.recoveredByUserId };
  }

  /** Exactly-once storage: event_id is the primary key; a replayed event returns "duplicate" and writes nothing. */
  async push(dev: DeviceCtx, events: PushEvent[]): Promise<PushResult[]> {
    return this.db.tenant(dev.tenantId, async (tx) => {
      const out: PushResult[] = [];
      let inventory: boolean | undefined;
      for (const e of events) {
        const existing = await tx.syncEvent.findUnique({ where: { eventId: e.eventId } });
        const conflict = existing ? null : await tx.syncConflict.findUnique({ where: { eventId: e.eventId } });
        if (existing || conflict) {
          out.push({ eventId: e.eventId, result: existing ? 'duplicate' : 'rejected', reason: conflict?.reason });
          continue;
        }
        const reason = !(HUB_ENTITIES as readonly string[]).includes(e.entity)
          ? `entity "${e.entity}" is not hub-owned`
          : e.payload?.branchId && e.payload.branchId !== dev.branchId
            ? 'event belongs to another branch'
            : null;
        if (reason) {
          await tx.syncConflict.create({
            data: { tenantId: dev.tenantId, branchId: dev.branchId, eventId: e.eventId, reason, payload: e as unknown as Prisma.InputJsonValue },
          });
          out.push({ eventId: e.eventId, result: 'rejected', reason });
          continue;
        }
        await tx.syncEvent.create({
          data: {
            eventId: e.eventId, tenantId: dev.tenantId, branchId: dev.branchId, entity: e.entity, entityId: e.entityId,
            op: e.op, payload: e.payload as Prisma.InputJsonValue, createdAt: new Date(e.createdAt),
            hlc: e.hlc ?? null, floorId: typeof e.payload?.floorId === 'string' && /^[0-9a-f-]{36}$/.test(e.payload.floorId) ? e.payload.floorId : null,
          },
        });
        out.push({ eventId: e.eventId, result: 'accepted' });
        // a paid bill takes its dishes' ingredients out of stock (once per line, whatever the retries)
        if (e.entity === 'bill' && e.payload?.status === 'paid' && e.payload?.order_id) {
          inventory ??= (await this.licenses.entitlement(tx, dev.tenantId)).features.includes('inventory');
          if (inventory) await this.inventory.deductForPaidBill(tx, dev.tenantId, { id: e.entityId, order_id: String(e.payload.order_id) });
        }
      }
      return out;
    });
  }

  /** Config changes since the cursor (a global sequence bumped on every insert/update of cloud-owned config). */
  async pull(dev: DeviceCtx, since: bigint) {
    return this.db.tenant(dev.tenantId, async (tx) => {
      const me = await tx.device.findUnique({ where: { id: dev.deviceId }, select: { promotion: true, floorId: true, isHub: true } });
      const pr = me?.promotion as { requestId: string; lanDeviceId: string; expiresAt: string } | null;
      const promotion = pr && new Date(pr.expiresAt).getTime() > Date.now() ? { requestId: pr.requestId, lanDeviceId: pr.lanDeviceId, expiresAt: pr.expiresAt } : null;
      const gt = { gt: since };
      const [branches, floors, tables, taxRules, categories, items, variants, users, ent, tenant] = await Promise.all([
        tx.branch.findMany({ where: { id: dev.branchId, seq: gt } }),
        tx.floor.findMany({ where: { branchId: dev.branchId, seq: gt } }),
        tx.table.findMany({ where: { branchId: dev.branchId, seq: gt } }),
        tx.taxRule.findMany({ where: { seq: gt } }),
        tx.menuCategory.findMany({ where: { seq: gt, OR: [{ branchId: null }, { branchId: dev.branchId }] } }),
        tx.menuItem.findMany({ where: { seq: gt } }),
        tx.menuVariant.findMany({ where: { seq: gt } }),
        tx.user.findMany({ where: { OR: [{ seq: gt }, { roles: { some: { seq: gt } } }] }, include: { roles: { include: { customRole: true } } } }),
        this.licenses.entitlement(tx, dev.tenantId),
        tx.restaurantTenant.findUniqueOrThrow({ where: { id: dev.tenantId } }),
      ]);
      // which floors this main device writes for (sent whole on every pull: it changes when a floor gets its own)
      const [hubs, primary, allFloors] = await Promise.all([
        tx.device.findMany({ where: { branchId: dev.branchId, ...ACTIVE_HUB }, select: { id: true, name: true, floorId: true, certFingerprint: true, lastKnownIps: true } }),
        this.primaryHub(tx, dev.branchId),
        tx.floor.findMany({ where: { branchId: dev.branchId }, select: { id: true, name: true, code: true } }),
      ]);
      const myFloor = allFloors.find((f) => f.id === me?.floorId);
      // with several main devices: the branch key they share (only to a current main device), and whether staff may
      // move between floors
      const current = !!me?.isHub;
      const multi = current && (hubs.length > 1 || !!me?.floorId);
      const branchRow = await tx.branch.findUniqueOrThrow({ where: { id: dev.branchId }, select: { hubKeyVersion: true, settings: true } });
      const branchKey = multi ? hubKeyFor(dev.branchId, branchRow.hubKeyVersion) : null;
      const hub = {
        isHub: current, name: (await tx.device.findUnique({ where: { id: dev.deviceId }, select: { name: true } }))?.name ?? null,
        branchKey, staffAnyFloor: (branchRow.settings as { staffAnyFloor?: boolean } | null)?.staffAnyFloor !== false,
        deviceId: dev.deviceId, floorId: myFloor?.id ?? null, floorName: myFloor?.name ?? null, floorCode: myFloor?.code ?? null,
        isPrimary: primary?.id === dev.deviceId,
        // every other main device of the branch (also one for all floors): phones may move to it, main devices sync with it
        peers: hubs.filter((h) => current && h.id !== dev.deviceId).map((h) => ({
          hubId: h.id, floorId: h.floorId, floorName: allFloors.find((f) => f.id === h.floorId)?.name ?? null, name: h.name, fingerprint: h.certFingerprint, addresses: h.lastKnownIps,
        })),
        floorHubs: hubs.filter((h) => h.floorId && h.id !== dev.deviceId).map((h) => ({ floorId: h.floorId, name: h.name })),
      };
      // the highest invoice number this branch has used per financial year, so a new or reinstalled main device
      // continues the series instead of starting again at 000001 (invoice numbers never repeat)
      const counters = await tx.$queryRaw<{ code: string; fy: string; last: number }[]>`
        SELECT split_part(payload->>'invoice_no', '/', 1) AS code, split_part(payload->>'invoice_no', '/', 2) AS fy,
               max(split_part(payload->>'invoice_no', '/', 3)::int) AS last
        FROM sync_events
        WHERE branch_id = ${dev.branchId}::uuid AND entity = 'bill' AND payload->>'invoice_no' ~ '^[^/]+/[^/]+/[0-9]{1,9}$'
        GROUP BY 1, 2`;
      const all = [branches, floors, tables, taxRules, categories, items, variants, users].flat() as { seq: bigint }[];
      const cursor = all.reduce((m, r) => (r.seq > m ? r.seq : m), since);
      const strip = <T extends { seq: bigint }>(rows: T[]) => rows.map((r) => ({ ...r, seq: r.seq.toString() }));
      return {
        cursor: cursor.toString(),
        menuVersion: tenant.menuVersion,
        promotion,
        hub,
        tenant: { id: tenant.id, code: tenant.code, name: tenant.name, gstin: tenant.gstin, address: tenant.address, status: tenant.status, branding: effectiveBranding(tenant.branding, ent.features) },
        licenseToken: ent.token,
        invoiceCounters: counters.map((c) => ({ branchCode: c.code, fy: c.fy, lastNumber: Number(c.last) })),
        branches: strip(branches), floors: strip(floors), tables: strip(tables), taxRules: strip(taxRules),
        categories: strip(categories), items: strip(items),
        variants: strip(variants).map((v) => ({ ...v, servingQuantity: v.servingQuantity === null ? null : Number(v.servingQuantity), portionRatio: v.portionRatio === null ? null : Number(v.portionRatio) })),
        users: users
          .filter((u) => u.roles.some((r) => r.branchIds.length === 0 || r.branchIds.includes(dev.branchId)))
          .map((u) => ({
            id: u.id, name: u.name, email: u.email, status: u.status, pinHash: u.pinHash, seq: u.seq.toString(), assignedFloorId: u.assignedFloorId,
            roles: u.roles.map((r) => ({
              role: r.role, extraPermissions: r.extraPermissions,
              ...(r.role === 'custom' ? { permissions: r.customRole && !r.customRole.deleted && ent.features.includes('roles.custom') ? r.customRole.permissions : [] } : {}),
            })),
          })),
      };
    });
  }

  /**
   * Orders, KOTs, bills and payments of this branch as the cloud stored them (every main device's events), oldest first,
   * after the cursor `<receivedAt ISO>|<eventId>`. A main device that took over from another one (or was reinstalled)
   * replays them so the POS shows the branch's whole bill history, and keeps it for offline use.
   */
  async history(dev: DeviceCtx, after: string | undefined, limit = 500) {
    const [t, id] = after ? after.split('|') : [];
    const since = t ? new Date(t) : null;
    return this.db.tenant(dev.tenantId, async (tx) => {
      const rows = await tx.syncEvent.findMany({
        where: {
          branchId: dev.branchId,
          entity: { in: [...HISTORY_ENTITIES] },
          ...(since && id ? { OR: [{ receivedAt: { gt: since } }, { receivedAt: since, eventId: { gt: id } }] } : {}),
        },
        orderBy: [{ receivedAt: 'asc' }, { eventId: 'asc' }],
        take: limit + 1,
      });
      const page = rows.slice(0, limit);
      const last = page.at(-1);
      return {
        events: page.map((e) => ({ eventId: e.eventId, entity: e.entity, entityId: e.entityId, op: e.op, payload: e.payload, createdAt: e.createdAt.toISOString(), hlc: e.hlc })),
        cursor: last ? `${last.receivedAt.toISOString()}|${last.eventId}` : (after ?? null),
        more: rows.length > limit,
      };
    });
  }

  /** The hub's report of its Wi-Fi terminals (and who is signed in on each, itself included) for the console. */
  async reportDevices(dev: DeviceCtx, devices: LanDevice[], addresses?: string[], certFingerprint?: string) {
    await this.db.tenant(dev.tenantId, (tx) =>
      tx.device.update({ where: { id: dev.deviceId }, data: { lanDevices: devices as unknown as Prisma.InputJsonValue, lanReportedAt: new Date(), ...(addresses ? { lastKnownIps: addresses } : {}), ...(certFingerprint ? { certFingerprint } : {}) } }));
    return { ok: true };
  }

  /** The hub made a one-time code for the promotion and handed it to the terminal; only its hash is kept. */
  async promotionCode(dev: DeviceCtx, requestId: string, codeHash: string) {
    await this.db.tenant(dev.tenantId, async (tx) => {
      const d = await tx.device.findUnique({ where: { id: dev.deviceId } });
      const pr = d?.promotion as { requestId: string } | null;
      if (!pr || pr.requestId !== requestId) throw notFound('Promotion');
      await tx.device.update({ where: { id: dev.deviceId }, data: { promotion: { ...pr, codeHash } } });
    });
    return { ok: true };
  }

  /**
   * The terminal claims the main-device role with the code from its hub: a new cloud device (the hub) is created,
   * the old main device stops being the hub, and the terminal gets its cloud token + the branch facts to run the hub.
   */
  /** A main device recovered by a Super Main Device works only while that person is active and keeps the flag. */
  async assertRecoveredActive(recoveredByUserId: string) {
    const sm = await this.db.platform((tx) => tx.user.findUnique({ where: { id: recoveredByUserId }, select: { status: true, superMainDevice: true } }));
    if (!sm || sm.status !== 'active' || !sm.superMainDevice) throw unauthorized('recovery_revoked', 'This main device was revoked: its Super Main Device is no longer active');
  }

  async claimPromotion(code: string, name: string | undefined, platform: 'windows' | 'android' | 'ios') {
    const hash = sha256(code);
    const old = await this.db.platform((tx) => tx.device.findFirst({ where: { revokedAt: null, promotion: { path: ['codeHash'], equals: hash } } }));
    const pr = old?.promotion as { expiresAt: string; name?: string; floorId?: string | null } | null;
    if (!old || !pr || new Date(pr.expiresAt).getTime() < Date.now()) throw unauthorized('invalid_promotion_code', 'This request to become the main device has expired. Ask again from the console.');
    if (old.recoveredByUserId) await this.assertRecoveredActive(old.recoveredByUserId);
    const token = randomToken(32);
    const { dev, branch } = await this.db.tenant(old.tenantId, async (tx) => {
      // the terminal takes the floor the owner picked (older requests: the old main device's floor, or the whole branch)
      const floorId = pr && 'floorId' in pr ? (pr.floorId ?? null) : old.floorId;
      const isPrimary = await this.demoteHubs(tx, old.branchId, floorId);
      await tx.device.update({ where: { id: old.id }, data: { promotion: Prisma.DbNull } });
      const dev = await tx.device.create({
        data: { name: name ?? pr.name ?? 'Main device', platform, branchId: old.branchId, tenantId: old.tenantId, isHub: true, deviceTokenHash: sha256(token), floorId, isPrimary, recoveredByUserId: old.recoveredByUserId },
      });
      return { dev, branch: await tx.branch.findUniqueOrThrow({ where: { id: old.branchId } }) };
    });
    return { deviceId: dev.id, deviceToken: token, branchId: branch.id, branchCode: branch.code, licensePublicKey: loadEnv().LICENSE_PUBLIC_KEY };
  }

  async status(dev: DeviceCtx) {
    return this.db.tenant(dev.tenantId, async (tx) => {
      const [last, total, conflicts] = await Promise.all([
        tx.syncEvent.findFirst({ where: { branchId: dev.branchId }, orderBy: { receivedAt: 'desc' } }),
        tx.syncEvent.count({ where: { branchId: dev.branchId } }),
        tx.syncConflict.count({ where: { branchId: dev.branchId, resolvedBy: null } }),
      ]);
      return { lastPushAt: last?.receivedAt ?? null, storedEvents: total, openConflicts: conflicts };
    });
  }
}

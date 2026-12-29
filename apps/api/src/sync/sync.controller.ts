import { Body, Controller, Get, Headers, HttpCode, HttpStatus, Ip, Post, Query } from '@nestjs/common';
import * as argon2 from 'argon2';
import { ApiBody, ApiTags } from '@nestjs/swagger';
import { z } from 'zod';
import type { Actor, AuditDetails } from '../common/actor';
import { AuditCtx, CurrentActor } from '../common/actor';
import { randomToken, sha256 } from '../common/crypto';
import { Audited, authLimit, Public, RequirePermissions, RequiresFeature } from '../common/decorators';
import { Throttle } from '@nestjs/throttler';
import { AppError, badRequest, forbidden, notFound } from '../common/errors';
import { loadEnv } from '../config/env';
import { apiBody, zbody, ZodPipe } from '../common/validation';
import { DbService } from '../db/db.service';
import { AuditService } from '../common/audit.service';
import { AuthService } from '../auth/auth.service';
import { LicenseService } from '../licensing/license.service';
import { RelayService } from '../relay/relay.service';
import { SyncService } from './sync.service';
import { pinProblem } from '../staff/pin-policy';

const RecoverHubBody = z.object({
  email: z.string().trim().toLowerCase().email(),
  pin: z.string().regex(/^\d{4,8}$/, 'PIN is 4 to 8 digits'),
  name: z.string().trim().min(1).max(60),
  platform: z.enum(['windows', 'android', 'ios']),
});
// a device that is still talking to the cloud counts as online even if the relay has not seen its poll yet
const HUB_LIVE_MS = 3 * 60_000;

const RegisterHubBody = z.object({
  branchId: z.string().uuid().optional(), // optional when the restaurant has exactly one branch (Standard / Professional)
  name: z.string().min(1).max(60),
  platform: z.enum(['windows', 'android', 'ios']),
  // a branch has one main device; to move it, revoke the old one in the console (Devices) or send replace: true
  replace: z.boolean().optional(),
  // plan feature multi_floor_hub: the floor this main device serves (none = every floor), or allFloors: true
  floorId: z.string().uuid().optional(),
  allFloors: z.boolean().optional(),
});
const PushBody = z.object({
  events: z
    .array(
      z.object({
        eventId: z.string().uuid(),
        entity: z.string().min(1).max(40),
        entityId: z.string().min(1).max(64),
        op: z.string().min(1).max(20),
        payload: z.record(z.string(), z.unknown()),
        createdAt: z.string().datetime({ offset: true }),
        hlc: z.string().max(80).optional(),
      }),
    )
    .max(200),
});
const PullQuery = z.object({ since: z.string().regex(/^\d+$/).default('0') });
const DevicesBody = z.object({
  devices: z.array(z.object({
    id: z.string().min(1).max(64), name: z.string().max(120), platform: z.string().max(20), pairedAt: z.string().max(40), self: z.boolean(),
    user: z.object({ id: z.string().max(64), name: z.string().max(120), roles: z.array(z.string().max(40)).max(10) }).nullable(),
    signedInAt: z.string().max(40).nullable(), signedIn: z.boolean(),
  })).max(200),
  certFingerprint: z.string().regex(/^([0-9A-F]{2}:){31}[0-9A-F]{2}$/).optional(),
  addresses: z.array(z.string().regex(/^\d{1,3}(\.\d{1,3}){3}$/)).max(10).optional(),
});
const PromotionCodeBody = z.object({ requestId: z.string().uuid(), codeHash: z.string().regex(/^[0-9a-f]{64}$/) });
const ClaimBody = z.object({ code: z.string().min(16).max(128), name: z.string().trim().min(1).max(60).optional(), platform: z.enum(['windows', 'android', 'ios']) });
const HistoryQuery = z.object({ after: z.string().regex(/^\d{4}-\d\d-\d\dT[\d:.]+Z\|[0-9a-f-]{36}$/).optional() });

@ApiTags('sync')
@Controller()
export class SyncController {
  constructor(private sync: SyncService, private db: DbService, private relay: RelayService, private auth: AuthService, private audit: AuditService, private licenses: LicenseService) {}

  /** IT Admin/Owner registers this branch's hub device; the returned token is shown once and stored only as a hash. */
  @RequirePermissions('device.manage')
  @RequiresFeature('offline.single')
  @Audited('device.hub_registered')
  @Post('devices/register-hub')
  @ApiBody(apiBody(RegisterHubBody))
  async registerHub(@CurrentActor() a: Actor, @Body(zbody(RegisterHubBody)) b: z.infer<typeof RegisterHubBody>, @AuditCtx() audit: AuditDetails) {
    const token = randomToken(32);
    const { dev, branch } = await this.db.tenant(a.tenantId!, async (tx) => {
      const branches = await tx.branch.findMany({ where: b.branchId ? { id: b.branchId } : {} });
      if (!b.branchId && branches.length !== 1) throw badRequest('branch_required', 'This restaurant has several branches; pass branchId');
      const branch = branches[0];
      if (!branch) throw notFound('Branch');
      if (a.branchIds.length && !a.branchIds.includes(branch.id)) throw forbidden('branch_scope', 'Not your branch');
      const { floor, current } = await this.sync.hubSlot(tx, a.tenantId!, branch.id, b.floorId, b.allFloors);
      if (current && !b.replace && floor) {
        throw new AppError(HttpStatus.CONFLICT, 'hub_exists', `${floor.name} already has a main device ("${current.name}"). Connect this device to the same Wi-Fi and sign in with your email and PIN, or make this one the main device for ${floor.name} instead.`, { hubName: current.name });
      }
      if (current && !b.replace) {
        // the first owner device is the main device; later devices join it over the restaurant Wi-Fi with email + PIN
        throw new AppError(HttpStatus.CONFLICT, 'hub_exists', `This restaurant already has a main device ("${current.name}"). Connect this device to the same Wi-Fi as the main device and sign in with your email and PIN. Main device lost or replaced? Remove it in the web console under Devices, then sign in here again with your password.`, { hubName: current.name });
      }
      const isPrimary = await this.sync.demoteHubs(tx, branch.id, floor?.id ?? null);
      const dev = await tx.device.create({
        data: { name: b.name, platform: b.platform, branchId: branch.id, tenantId: a.tenantId!, isHub: true, deviceTokenHash: sha256(token), floorId: floor?.id ?? null, isPrimary },
      });
      return { dev, branch };
    });
    Object.assign(audit, { branchId: branch.id, objectType: 'device', objectId: dev.id, after: { name: b.name, platform: b.platform, isHub: true, floorId: dev.floorId } });
    // The public key is not secret: the hub needs it to verify license tokens offline.
    return { deviceId: dev.id, deviceToken: token, branchId: branch.id, branchCode: branch.code, licensePublicKey: loadEnv().LICENSE_PUBLIC_KEY };
  }

  /**
   * Super Main Device recovery: a person the owner made Super Main Device signs in with email + PIN on a phone and that
   * phone becomes the branch's main device again (after a reset, a Wi-Fi change or a new phone). Refused while the
   * main device is still online, so it never takes the hub from a working one.
   */
  @Public()
  @Throttle(authLimit())
  @Post('devices/recover-hub')
  @HttpCode(201)
  @ApiBody(apiBody(RecoverHubBody))
  async recoverHub(@Body(zbody(RecoverHubBody)) b: z.infer<typeof RecoverHubBody>, @Ip() ip: string, @Headers('user-agent') ua?: string) {
    const meta = { ip, userAgent: ua };
    const user = await this.db.platform((tx) => tx.user.findUnique({ where: { email: b.email }, include: { roles: true, tenant: true } }));
    const deny = async (status: HttpStatus, code: string, msg: string, userId?: string, tenantId?: string): Promise<never> => {
      await this.audit.record({ action: 'auth.login_failed', tenantId, objectType: 'user', objectId: userId, after: { email: b.email, code, method: 'pin', via: 'recover_hub' } }, null, meta);
      throw new AppError(status, code, msg);
    };
    if (!user) {
      await argon2.hash(b.pin).catch(() => undefined); // same timing as a real check
      return deny(HttpStatus.UNAUTHORIZED, 'invalid_credentials', 'Invalid email or PIN');
    }
    if (user.lockedUntil && user.lockedUntil > new Date()) {
      return deny(HttpStatus.UNAUTHORIZED, 'account_locked', 'Too many wrong PINs. Try again in 15 minutes or ask the owner to unlock you.', user.id, user.tenantId);
    }
    const valid = !!user.pinHash && (await argon2.verify(user.pinHash, b.pin).catch(() => false));
    if (!valid) {
      await this.auth.registerFailure({ typ: 'user', id: user.id, tid: user.tenantId });
      return deny(HttpStatus.UNAUTHORIZED, 'invalid_credentials', 'Invalid email or PIN', user.id, user.tenantId);
    }
    if (user.status !== 'active' || user.tenant.status !== 'active' || !user.superMainDevice) {
      return deny(HttpStatus.FORBIDDEN, 'not_super_main', 'Only a Super Main Device can make this phone the main device. Ask the owner.', user.id, user.tenantId);
    }
    if (user.roles.some((r) => r.role === 'owner')) return deny(HttpStatus.FORBIDDEN, 'use_password', 'Owners sign in with email and password', user.id, user.tenantId);
    if (pinProblem(b.pin)) return deny(HttpStatus.FORBIDDEN, 'pin_change_required', 'Your PIN is too simple. Use "Forgot PIN" to choose a new one.', user.id, user.tenantId);
    const ent = await this.db.tenant(user.tenantId, (tx) => this.licenses.entitlement(tx, user.tenantId));
    if (!ent.features.includes('offline.single')) throw forbidden('feature_not_in_plan', 'The main device is not in your plan');
    const scope = user.roles[0]?.branchIds ?? [];
    const token = randomToken(32);
    const r = await this.db.tenant(user.tenantId, async (tx) => {
      const branches = await tx.branch.findMany({ where: scope.length ? { id: { in: scope } } : {} });
      if (branches.length !== 1) throw badRequest('branch_required', 'This restaurant has several branches; ask the owner to set the main device');
      const branch = branches[0]!;
      const hubs = await tx.device.findMany({ where: { branchId: branch.id, isHub: true, revokedAt: null } });
      const live = hubs.some((h) => h.lastSeenAt && Date.now() - h.lastSeenAt.getTime() < HUB_LIVE_MS);
      if (live || this.relay.hubOnline(branch.id)) {
        throw new AppError(HttpStatus.CONFLICT, 'hub_online', 'The main device is still online. Sign in on the restaurant Wi-Fi to join it.');
      }
      if (hubs.length > 1) throw new AppError(HttpStatus.CONFLICT, 'several_main_devices', 'This restaurant has several main devices. Ask the owner to set them up in the web console.');
      const floorId = hubs[0]?.floorId ?? null;
      const isPrimary = await this.sync.demoteHubs(tx, branch.id, floorId);
      const dev = await tx.device.create({
        data: { name: b.name, platform: b.platform, branchId: branch.id, tenantId: user.tenantId, isHub: true, deviceTokenHash: sha256(token), floorId, isPrimary, recoveredByUserId: user.id },
      });
      return { dev, branch };
    });
    await this.audit.record({ action: 'device.hub_recovered', tenantId: user.tenantId, branchId: r.branch.id, objectType: 'device', objectId: r.dev.id, after: { name: b.name, platform: b.platform, isHub: true } }, { type: 'user', id: user.id }, meta);
    await this.auth.clearFailures({ typ: 'user', id: user.id, tid: user.tenantId });
    return { deviceId: r.dev.id, deviceToken: token, branchId: r.branch.id, branchCode: r.branch.code, licensePublicKey: loadEnv().LICENSE_PUBLIC_KEY };
  }

  @Public()
  @Post('sync/push')
  @HttpCode(200)
  @ApiBody(apiBody(PushBody))
  async push(@Headers('x-device-token') token: string | undefined, @Body(zbody(PushBody)) b: z.infer<typeof PushBody>) {
    const dev = await this.sync.authenticateDevice(token);
    const results = await this.sync.push(dev, b.events);
    return { results };
  }

  @Public()
  @Get('sync/pull')
  async pull(@Headers('x-device-token') token: string | undefined, @Query(new ZodPipe(PullQuery)) q: z.infer<typeof PullQuery>) {
    const dev = await this.sync.authenticateDevice(token);
    return this.sync.pull(dev, BigInt(q.since));
  }

  @Public()
  @Get('sync/history')
  async history(@Headers('x-device-token') token: string | undefined, @Query(new ZodPipe(HistoryQuery)) q: z.infer<typeof HistoryQuery>) {
    const dev = await this.sync.authenticateDevice(token);
    return this.sync.history(dev, q.after);
  }

  @Public()
  @Post('sync/devices')
  @HttpCode(200)
  @ApiBody(apiBody(DevicesBody))
  async devices(@Headers('x-device-token') token: string | undefined, @Body(zbody(DevicesBody)) b: z.infer<typeof DevicesBody>) {
    return this.sync.reportDevices(await this.sync.authenticateDevice(token), b.devices, b.addresses, b.certFingerprint);
  }

  @Public()
  @Post('sync/promotion')
  @HttpCode(200)
  @ApiBody(apiBody(PromotionCodeBody))
  async promotionCode(@Headers('x-device-token') token: string | undefined, @Body(zbody(PromotionCodeBody)) b: z.infer<typeof PromotionCodeBody>) {
    return this.sync.promotionCode(await this.sync.authenticateDevice(token), b.requestId, b.codeHash);
  }

  /** A Wi-Fi terminal the owner chose in the console becomes the main device (one-time code from its hub). */
  @Public()
  @Throttle(authLimit())
  @Post('sync/promotion/claim')
  @HttpCode(201)
  @ApiBody(apiBody(ClaimBody))
  async claimPromotion(@Body(zbody(ClaimBody)) b: z.infer<typeof ClaimBody>) {
    return this.sync.claimPromotion(b.code, b.name, b.platform);
  }

  @Public()
  @Get('sync/status')
  async status(@Headers('x-device-token') token: string | undefined) {
    return this.sync.status(await this.sync.authenticateDevice(token));
  }
}

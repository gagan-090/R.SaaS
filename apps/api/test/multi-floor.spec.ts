/** One main device per floor (plan feature multi_floor_hub): the owner picks the floor, each floor has its own series. */
import { floorCode } from '../src/sync/sync.service';
import { TestApp, api, createAdmin, createTestApp, defaultFloor, loginAdmin, onboardRestaurant, uniq } from './helpers';

const PRO = ['tables', 'orders.dinein', 'orders.takeaway', 'menu', 'billing', 'offline.single', 'floors', 'multi_cashier', 'waiter_app', 'lan_hub'];

describe('multi-floor main devices', () => {
  let t: TestApp;
  let sa: string;
  const auth = (tok: string) => ({ Authorization: `Bearer ${tok}` });

  const restaurant = async (flags: string[]) => {
    const code = uniq('mf').replace(/-/g, '_').toLowerCase().slice(0, 30);
    await t.http().post(api('/plans')).set(auth(sa)).send({ code, name: 'Floors', featureFlags: flags, limits: { branches: 1, devicesPerBranch: 20 }, pricePaise: 100, billingCycle: 'monthly' }).expect(201);
    const R = await onboardRestaurant(t, sa, code);
    const ground = await defaultFloor(t, R.ownerToken);
    const first = (await t.http().post(api('/floors')).set(auth(R.ownerToken)).send({ branchId: R.branchId, name: 'First floor' }).expect(201)).body as { id: string };
    const register = (body: object) => t.http().post(api('/devices/register-hub')).set(auth(R.ownerToken)).send({ name: 'POS', platform: 'android', ...body });
    return { R, ground, first, register };
  };
  const pull = async (token: string) => (await t.http().get(api('/sync/pull')).set('X-Device-Token', token).expect(200)).body;

  beforeAll(async () => {
    t = await createTestApp();
    sa = (await loginAdmin(t, await createAdmin(t, ['Super Admin']))).accessToken;
  });
  afterAll(() => t.close());

  it('floor codes: G for the ground floor, then F1, F2 …', () => {
    expect(floorCode('Ground floor', new Set())).toBe('G');
    expect(floorCode('Ground 2', new Set(['G']))).toBe('F1');
    expect(floorCode('Roof', new Set(['G', 'F1']))).toBe('F2');
  });

  it('the owner picks a floor; each floor gets one main device and its own series; only the primary serves the relay', async () => {
    const { R, ground, first, register } = await restaurant([...PRO, 'multi_floor_hub']);
    const g = (await register({ floorId: ground.id, name: 'Ground POS' }).expect(201)).body;
    // with a main device in place, the next one is asked for its floor
    const ask = (await register({}).expect(409)).body;
    expect(ask.code).toBe('floor_required');
    expect(ask.floors).toEqual([expect.objectContaining({ id: ground.id, hubName: 'Ground POS' }), expect.objectContaining({ id: first.id, hubName: null })]);
    const f1 = (await register({ floorId: first.id, name: 'First POS' }).expect(201)).body;
    expect((await register({ floorId: first.id }).expect(409)).body.code).toBe('hub_exists');

    const pg = await pull(g.deviceToken);
    expect(pg.hub).toMatchObject({ floorId: ground.id, floorCode: 'G', isPrimary: true, floorHubs: [{ floorId: first.id, name: 'First POS' }] });
    const pf = await pull(f1.deviceToken);
    expect(pf.hub).toMatchObject({ floorId: first.id, floorCode: 'F1', isPrimary: false, floorHubs: [{ floorId: ground.id }] });

    // the main devices share a branch key (never in the single-device case) and see each other's certificate
    expect(pg.hub.branchKey).toEqual(expect.any(String));
    expect(pf.hub.branchKey).toBe(pg.hub.branchKey);
    expect(pg.hub.staffAnyFloor).toBe(true);
    const fp = Array.from({ length: 32 }, () => 'AB').join(':');
    await t.http().post(api('/sync/devices')).set('X-Device-Token', f1.deviceToken).send({ devices: [], addresses: ['192.168.2.7'], certFingerprint: fp }).expect(200);
    expect((await pull(g.deviceToken)).hub.peers).toEqual([expect.objectContaining({ hubId: f1.deviceId, floorId: first.id, floorName: 'First floor', fingerprint: fp, addresses: ['192.168.2.7'] })]);
    // the owner can keep staff on their own floor
    await t.http().patch(api('/devices/floor-rules')).set(auth(R.ownerToken)).send({ branchId: R.branchId, staffAnyFloor: false }).expect(200);
    expect((await pull(g.deviceToken)).hub.staffAnyFloor).toBe(false);
    expect((await t.http().get(api('/devices/floor-rules')).set(auth(R.ownerToken)).expect(200)).body).toEqual([expect.objectContaining({ staffAnyFloor: false })]);

    // the key is never stored or sent with branch rows
    expect(JSON.stringify(pg.branches)).not.toContain(pg.hub.branchKey);
    expect(pg.branches[0]).not.toHaveProperty('hubKey');

    // one relay per branch: the first floor's main device may not take it
    await t.http().post(api('/relay/hub/poll')).set('X-Device-Token', f1.deviceToken).expect(401);

    // replacing the first floor's main device leaves the ground floor's alone
    const f1b = (await register({ floorId: first.id, replace: true }).expect(201)).body;
    // the replaced main device gets no key, and the key changed for the others
    expect((await pull(f1.deviceToken)).hub).toMatchObject({ branchKey: null, peers: [] });
    expect((await pull(g.deviceToken)).hub.branchKey).not.toBe(pg.hub.branchKey);
    expect((await pull(f1b.deviceToken)).hub).toMatchObject({ floorId: first.id, isPrimary: false });
    expect((await pull(g.deviceToken)).hub.isPrimary).toBe(true);
    await t.http().post(api('/relay/hub/poll')).set('X-Device-Token', f1.deviceToken).expect(401);

    // a waiter's usual floor reaches the main devices
    const staff = (await t.http().get(api('/staff')).set(auth(R.ownerToken)).expect(200)).body as { id: string; role: string }[];
    const owner = staff.find((s) => s.role === 'owner')!;
    await t.http().patch(api(`/staff/${owner.id}`)).set(auth(R.ownerToken)).send({ assignedFloorId: first.id }).expect(200);
    expect((await pull(f1b.deviceToken)).users.find((u: { id: string }) => u.id === owner.id).assignedFloorId).toBe(first.id);
    await t.http().patch(api(`/staff/${owner.id}`)).set(auth(R.ownerToken)).send({ assignedFloorId: '01900000-0000-7000-8000-000000000000' }).expect(404);

    // events carry their clock and floor
    const eventId = '01900000-0000-7000-8000-' + Date.now().toString(16).padStart(12, '0').slice(-12);
    const hlc = '2026-11-30T10:31:22.120Z-0003-abcd1234';
    await t.http().post(api('/sync/push')).set('X-Device-Token', f1b.deviceToken)
      .send({ events: [{ eventId, entity: 'order_status', entityId: eventId, op: 'create', payload: { floorId: first.id }, createdAt: new Date().toISOString(), hlc }] }).expect(200);
    expect(await t.owner.syncEvent.findUnique({ where: { eventId } })).toMatchObject({ hlc, floorId: first.id });
  });

  it('one main device for every floor is still possible (allFloors), and it stays the primary', async () => {
    const { first, register } = await restaurant([...PRO, 'multi_floor_hub']);
    const all = (await register({ allFloors: true }).expect(201)).body;
    const f1 = (await register({ floorId: first.id }).expect(201)).body;
    expect((await pull(all.deviceToken)).hub).toMatchObject({ floorId: null, isPrimary: true, floorHubs: [{ floorId: first.id }] });
    expect((await pull(f1.deviceToken)).hub.isPrimary).toBe(false);
  });

  it('from the console, making a device the main device of one floor keeps the other floor\'s', async () => {
    const { R, ground, first, register } = await restaurant([...PRO, 'multi_floor_hub']);
    const g = (await register({ floorId: ground.id, name: 'Ground POS' }).expect(201)).body;
    // a former main device (its own cloud link) is made the main device again: the owner is asked which floor
    const spare = (await register({ floorId: first.id, name: 'Spare' }).expect(201)).body;
    await register({ floorId: first.id, name: 'Upstairs', replace: true }).expect(201);
    const ask = await t.http().post(api(`/devices/${spare.deviceId}/make-hub`)).set(auth(R.ownerToken)).send({}).expect(409);
    expect(ask.body.code).toBe('floor_required');
    await t.http().post(api(`/devices/${spare.deviceId}/make-hub`)).set(auth(R.ownerToken)).send({ floorId: first.id }).expect(200);
    const hubs = await t.owner.device.findMany({ where: { branchId: R.branchId, isHub: true, revokedAt: null } });
    expect(hubs.map((h) => [h.id, h.floorId]).sort()).toEqual([[g.deviceId, ground.id], [spare.deviceId, first.id]].sort());
    // a main device moves to another floor: the console asks, then only that floor changes hands
    expect((await t.http().post(api(`/devices/${g.deviceId}/make-hub`)).set(auth(R.ownerToken)).send({}).expect(409)).body.code).toBe('floor_required');
    expect((await t.http().post(api(`/devices/${g.deviceId}/make-hub`)).set(auth(R.ownerToken)).send({ floorId: ground.id }).expect(409)).body.code).toBe('already_hub');
    // the ground floor's main device still is one, and knows it
    expect((await pull(g.deviceToken)).hub).toMatchObject({ isHub: true, floorId: ground.id });
  });

  it('without the feature: one main device for the branch, as before', async () => {
    const { first, register } = await restaurant(PRO);
    expect((await register({ floorId: first.id }).expect(403)).body.code).toBe('feature_not_in_plan');
    const hub = (await register({}).expect(201)).body;
    expect((await pull(hub.deviceToken)).hub).toMatchObject({ floorId: null, isPrimary: true, floorHubs: [], peers: [], branchKey: null });
  });
});

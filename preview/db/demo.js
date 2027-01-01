// The invented event used by the local test server and by the preview page. The real database functions, no real people.
export const PASSWORD = 'test1234';
export const PEOPLE = { admin: 'Admin', mgr: 'Event Manager', desk: 'Registration Desk', counter: 'Coupon Counter', stall: 'Food stall (Momo Stall)', tourlead: 'Tour Lead', guide2: 'Tour Guide 2', guide3: 'Tour Guide 3', lead: 'Event Lead (Robo Race)', viewer: 'Viewer', new: 'No job yet' };

export async function makeDemo(PGlite, pgcrypto, read) {
  const db = new PGlite({ extensions: { pgcrypto } });
  // Supabase keeps pgcrypto in its own schema.
  await db.exec('create schema extensions; create extension pgcrypto schema extensions; set search_path = "$user", public, extensions; grant usage on schema extensions to public');
  await db.exec(await read('local_test_auth_stub.sql') + ';create role service_role bypassrls;');
  await db.exec(await read('ALL_IN_ONE_setup.sql'));

  const users = {}, tokens = {}; // email -> {id, password}, access token -> id
  const signUp = async (email, password, name) => {
    const { rows } = await db.query('insert into auth.users(email, raw_user_meta_data) values ($1, $2) returning id', [email, { full_name: name }]);
    users[email] = { id: rows[0].id, password }; return rows[0].id;
  };
  const session = (id) => { const t = crypto.randomUUID(); tokens[t] = id; return { access_token: t, refresh_token: id, expires_in: 3600 }; };
  const rpc = async (uid, fn, args) => {
    if (!/^[a-z_]+$/.test(fn)) throw new Error('bad function');
    const keys = Object.keys(args).filter((k) => /^[a-z_0-9]+$/.test(k));
    return db.transaction(async (tx) => {
      await tx.query("select set_config('request.jwt.uid', $1, true)", [uid || '']);
      await tx.exec(`set local role ${uid ? 'authenticated' : 'anon'}`);
      return (await tx.query(`select ${fn}(${keys.map((k, i) => `${k} => $${i + 1}`).join(', ')}) r`, keys.map((k) => args[k]))).rows[0]?.r;
    });
  };

  const id = {};
  for (const n of Object.keys(PEOPLE)) id[n] = await signUp(n + '@x.test', PASSWORD, 'Test ' + n);
  await db.query('update profiles set is_admin = true where id = $1', [id.admin]);
  const ev = (await db.query('select id from events')).rows[0].id;
  const role = (u, r, label, stall, comps = null) => rpc(id.admin, 'admin_set_role', { p_event: ev, p_user: id[u], p_role: r, p_label: label, p_vendor_name: stall, p_competitions: comps });
  await role('mgr', 'manager', '', null); await role('desk', 'desk', 'Desk 1', null); await role('counter', 'counter', 'Coupon Desk I', null);
  await role('stall', 'vendor', '', 'Momo Stall'); await role('viewer', 'viewer', '', null); await role('lead', 'lead', '', null, ['Robo Race']);
  await role('guide2', 'guide', '', null); await role('guide3', 'guide', '', null); await role('tourlead', 'tour_lead', '', null);
  await db.query("insert into vendors(event_id, name) values ($1, 'Bakery Stall')", [ev]);
  const secret = (await db.query('select value from app_settings')).rows[0].value;
  const guests = [['Test Aarav', 'KEC Student', ['Volunteer', 'Registration Desk'], ['Robo Race']], ['Test Binita', 'Professional'], ['Test Chirag', 'Jam Session'], ['Test Diya', 'KEC Staff', ['Lead', 'Registration Desk', 'Coupon Desk']], ['Test Esha', 'University Student', ['Team Falcon'], ['Robo Race', 'Drone Cup']], ['Test Firoz', 'KEC Alumni', ['Volunteer', 'DIY Stations']], ['Test Gita', 'School Student'], ['Test Hari', 'Guest'], ['Test Ishan', 'KEC Student', ['Team Falcon'], ['Robo Race']]];
  await rpc(null, 'mailer_import', { p_secret: secret, p_event_slug: 'makers-mela-2027', p_rows: guests.map(([n, c, roles = [], competitions = []], i) => ({ roles, competitions, phone: '000000000' + i, ext_key: n, full_name: n, email: n.replace(' ', '.') + '@x.test', category: c })) });
  await rpc(id.admin, 'walk_in_prices_set', { p_event: ev, p_prices: { 'KEC Student': 300, 'University Student': 400, Professional: 500 } }); // invented prices
  await db.query("update attendees set gift = 'NFC tag' where full_name in ('Test Binita', 'Test Hari')");
  // Two people on the volunteer list who signed up and wait for a job.
  await signUp('test.aarav@x.test', PASSWORD, 'Test Aarav'); await signUp('test.firoz@x.test', PASSWORD, 'Firoz');
  const type = (p_kind, p_code, p_name, p_price, p_vendor_name, p_color) => rpc(id.admin, 'add_coupon_type', { p_event: ev, p_kind, p_code, p_name, p_price, p_vendor_name, p_color });
  await type('item', 'VM', 'Veg Momo', 150, 'Momo Stall', '#0f7f7a');
  await type('item', 'CM', 'Chicken Momo', 200, 'Momo Stall', '#e3403a'); await type('item', 'BR', 'Brownie', 80, 'Bakery Stall', '#c8860a');
  for (const p_code of ['VM', 'CM', 'BR']) await rpc(id.mgr, 'create_coupons', { p_event: ev, p_code, p_count: 20 });
  for (const [p_kind, p_count] of [['P2000', 3], ['P1000', 5], ['P500', 10], ['P200', 20], ['X100', 12], ['C300', 4]]) await rpc(id.mgr, 'create_packs', { p_event: ev, p_kind, p_count });
  for (const [p_price, p_count] of [[500, 20], [100, 120], [50, 120], [20, 80], [10, 40]]) await rpc(id.mgr, 'create_money', { p_event: ev, p_price, p_count });
  await rpc(id.mgr, 'tour_make', { p_event: ev, p_first: '11:00', p_last: '15:15', p_break_from: '13:00', p_break_to: '13:30', p_minutes: 30, p_capacity: 10, p_walk_ups: 2, p_guides: [id.guide2, id.guide3] });
  // Known codes, so one printed sheet of samples works on every device. Real codes are random.
  await db.exec("update attendees set token = 'demo-' || ticket_no; update coupons set token = 'demo-' || label, code = 'TEST' where code is not null; update coupon_packs set token = 'demo-' || label, code = 'TEST'");

  /** Answers like Supabase: {code, body}. */
  async function handle(path, b, token) {
    const url = new URL(path, 'http://x'), p = url.pathname;
    try {
      if (p === '/auth/v1/signup') return users[b.email] ? { code: 422, body: { msg: 'User already registered' } } : { code: 200, body: session(await signUp(b.email, b.password, b.data?.full_name)) };
      if (p === '/auth/v1/token') {
        if (url.searchParams.get('grant_type') === 'refresh_token') return { code: 200, body: session(b.refresh_token) };
        const u = users[b.email]; return u && u.password === b.password ? { code: 200, body: session(u.id) } : { code: 400, body: { msg: 'Invalid login credentials' } };
      }
      if (p.startsWith('/rest/v1/rpc/')) { const r = await rpc(tokens[token] || null, p.slice(13), b); return r === undefined || r === '' ? { code: 204 } : { code: 200, body: r }; }
      return { code: 404, body: { message: 'not found' } };
    } catch (e) { return { code: 400, body: { message: e.message } }; }
  }
  return { db, handle };
}

/* Same-origin client for the parish Node/PostgreSQL API. No external database SDK. */
(function () {
  const config = window.PM_CONFIG || {};
  const base = String(config.API_URL || window.location.origin).replace(/\/$/, '');
  const sessionKey = 'parokia.auth.session.v1';
  const apiKey = config.API_PUBLIC_KEY || 'parokia-public';
  let sessionCache;

  function readSession() {
    if (sessionCache !== undefined) return sessionCache;
    try { sessionCache = JSON.parse(localStorage.getItem(sessionKey) || 'null'); }
    catch { sessionCache = null; }
    return sessionCache;
  }
  function saveSession(value) {
    sessionCache = value || null;
    try {
      if (sessionCache) localStorage.setItem(sessionKey, JSON.stringify(sessionCache));
      else localStorage.removeItem(sessionKey);
    } catch { /* The in-memory session still works for this tab. */ }
  }
  async function request(path, options = {}, token) {
    const headers = new Headers(options.headers || {});
    headers.set('apikey', apiKey);
    const active = token === undefined ? readSession() : null;
    const bearer = token || active?.access_token;
    if (bearer) headers.set('Authorization', 'Bearer ' + bearer);
    const response = await fetch(base + path, { ...options, headers, cache: 'no-store' });
    const text = response.status === 204 ? '' : await response.text();
    let data = null;
    if (text) { try { data = JSON.parse(text); } catch { data = text; } }
    const contentRange = response.headers.get('content-range');
    const count = contentRange && /\/(\d+)$/.exec(contentRange);
    if (!response.ok) {
      const error = data && typeof data === 'object' ? data : { message: String(data || response.statusText) };
      return { data: null, error: { ...error, status: response.status, message: error.message || error.msg || error.error_description || response.statusText }, count: count ? Number(count[1]) : null };
    }
    return { data, error: null, count: count ? Number(count[1]) : null };
  }
  function encodePath(path) { return String(path).split('/').map(encodeURIComponent).join('/'); }

  class Query {
    constructor(table) { this.table = table; this.params = new URLSearchParams(); this.method = 'GET'; this.payload = undefined; this.headers = {}; this.prefer = []; this.wantObject = false; this.allowEmpty = false; this.rangeHeader = null; this.done = false; }
    select(columns = '*', options = {}) {
      this.params.set('select', columns);
      if (options.count) this.prefer.push('count=' + options.count);
      if (options.head) this.method = 'HEAD';
      if (this.method !== 'GET' && this.method !== 'HEAD') this.prefer.push('return=representation');
      return this;
    }
    insert(values, options = {}) { this.method = 'POST'; this.payload = values; if (options.defaultToNull === false) this.headers['Prefer'] = 'missing=default'; return this; }
    upsert(values, options = {}) { this.method = 'POST'; this.payload = values; if (options.onConflict) this.params.set('on_conflict', options.onConflict); this.prefer.push(options.ignoreDuplicates ? 'resolution=ignore-duplicates' : 'resolution=merge-duplicates'); return this; }
    update(values) { this.method = 'PATCH'; this.payload = values; return this; }
    delete() { this.method = 'DELETE'; return this; }
    eq(column, value) { return this.filter(column, 'eq', value); }
    neq(column, value) { return this.filter(column, 'neq', value); }
    gt(column, value) { return this.filter(column, 'gt', value); }
    gte(column, value) { return this.filter(column, 'gte', value); }
    lt(column, value) { return this.filter(column, 'lt', value); }
    lte(column, value) { return this.filter(column, 'lte', value); }
    like(column, value) { return this.filter(column, 'like', value); }
    ilike(column, value) { return this.filter(column, 'ilike', value); }
    is(column, value) { return this.filter(column, 'is', value === null ? 'null' : value); }
    in(column, values) { return this.filter(column, 'in', '(' + (values || []).map(v => '"' + String(v).replace(/"/g, '\\"') + '"').join(',') + ')'); }
    not(column, operator, value) { return this.filter(column, 'not.' + operator, value); }
    filter(column, operator, value) { this.params.append(column, operator + '.' + String(value)); return this; }
    match(values) { for (const [key, value] of Object.entries(values || {})) this.eq(key, value); return this; }
    or(filters) { this.params.append('or', '(' + filters + ')'); return this; }
    order(column, options = {}) { this.params.append('order', column + (options.ascending === false ? '.desc' : '.asc') + (options.nullsFirst === true ? '.nullsfirst' : options.nullsFirst === false ? '.nullslast' : '')); return this; }
    limit(value) { this.params.set('limit', String(value)); return this; }
    range(from, to) { this.rangeHeader = String(from) + '-' + String(to); return this; }
    single() { this.wantObject = true; this.allowEmpty = false; return this; }
    maybeSingle() { this.wantObject = true; this.allowEmpty = true; return this; }
    async execute() {
      if (this.done) return this.result;
      this.done = true;
      const headers = { ...this.headers };
      if (this.prefer.length) headers.Prefer = [...new Set(this.prefer)].join(',');
      if (this.wantObject) headers.Accept = 'application/vnd.pgrst.object+json';
      if (this.rangeHeader) headers.Range = this.rangeHeader;
      const suffix = this.params.toString();
      const path = '/rest/v1/' + encodeURIComponent(this.table) + (suffix ? '?' + suffix : '');
      const response = await request(path, { method: this.method, headers, body: this.payload === undefined ? undefined : JSON.stringify(this.payload) });
      if (response.error && this.wantObject && this.allowEmpty && response.error.status === 406) this.result = { data: null, error: null, count: response.count };
      else this.result = response;
      return this.result;
    }
    then(resolve, reject) { return this.execute().then(resolve, reject); }
  }

  const auth = {
    async getSession() {
      let session = readSession();
      if (session?.refresh_token && Number(session.expires_at || 0) <= Math.floor(Date.now() / 1000) + 60) {
        const refreshed = await request('/auth/v1/token?grant_type=refresh_token', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ refresh_token: session.refresh_token }) }, null);
        if (refreshed.error) { saveSession(null); session = null; }
        else { session = refreshed.data; saveSession(session); }
      }
      return { data: { session: session || null }, error: null };
    },
    async signInWithPassword(credentials = {}) {
      const result = await request('/auth/v1/token?grant_type=password', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(credentials) }, null);
      if (!result.error) saveSession(result.data);
      return { data: result.data ? { user: result.data.user, session: result.data } : { user: null, session: null }, error: result.error };
    },
    async getUser(token) {
      const session = token ? null : (await auth.getSession()).data.session;
      const result = await request('/auth/v1/user', {}, token || session?.access_token || null);
      return { data: { user: result.data || null }, error: result.error };
    },
    async signOut() {
      const session = readSession();
      const result = session?.access_token ? await request('/auth/v1/logout', { method: 'POST' }) : { error: null };
      saveSession(null);
      return { error: result.error };
    },
    async updateUser(attributes = {}) {
      const result = await request('/auth/v1/user', { method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(attributes) });
      return { data: result.data || {}, error: result.error };
    },
    async verifyOtp(params = {}) {
      const result = await request('/auth/v1/verify', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(params) });
      return { data: result.data || {}, error: result.error };
    },
  };

  const storage = {
    from(bucket) {
      return {
        async upload(key, file, options = {}) {
          const result = await request('/storage/v1/object/' + encodeURIComponent(bucket) + '/' + encodePath(key), { method: 'POST', headers: { 'Content-Type': options.contentType || file.type || 'application/octet-stream', 'x-upsert': options.upsert ? 'true' : 'false' }, body: file });
          return { data: result.data, error: result.error };
        },
        async createSignedUrl(key, expiresIn = 600) {
          const result = await request('/storage/v1/object/sign/' + encodeURIComponent(bucket) + '/' + encodePath(key) + '?expiresIn=' + encodeURIComponent(expiresIn), { method: 'POST' });
          const signed = result.data?.signedURL || result.data?.signedUrl;
          const signedUrl = signed && new URL(signed, base).href;
          return { data: signedUrl ? { ...result.data, signedUrl, signedURL: signedUrl } : null, error: result.error };
        },
        async remove(keys = []) {
          const result = await request('/storage/v1/object/' + encodeURIComponent(bucket), { method: 'DELETE', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ prefixes: keys }) });
          return { data: result.data, error: result.error };
        },
      };
    },
  };

  window.ParishDB = {
    from(table) { return new Query(table); },
    async rpc(name, args = {}) {
      return request('/rest/v1/rpc/' + encodeURIComponent(name), { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(args) });
    },
    auth,
    storage,
  };
})();

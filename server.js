// cPanel/Passenger entry point. Serves the static app and adapts the existing
// Vercel-style API handlers to a regular Node.js HTTP server.
'use strict';

const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = __dirname;
const ROOT_REAL = fs.realpathSync(ROOT);
const MAX_BODY_BYTES = 12 * 1024 * 1024;

// cPanel keeps credentials in the account home directory, outside the public app.
try {
  const privateConfigPath = path.join(path.dirname(ROOT), '.parokia-db.json');
  const privateConfig = JSON.parse(fs.readFileSync(privateConfigPath, 'utf8'));
  for (const [key, envName] of Object.entries({
    host: 'PGHOST', port: 'PGPORT', database: 'PGDATABASE',
    user: 'PGUSER', password: 'PGPASSWORD', bridgeToken: 'IFASTNET_MCP_BRIDGE_TOKEN',
  })) {
    if (typeof privateConfig[key] === 'string' && privateConfig[key] && !process.env[envName]) {
      process.env[envName] = privateConfig[key];
    }
  }
} catch (error) {
  if (error.code !== 'ENOENT') console.error('Private PostgreSQL config could not be loaded.');
}
try {
  const webConfigPath = path.join(ROOT, 'api', '.parokia-api-db.json');
  const webConfig = JSON.parse(fs.readFileSync(webConfigPath, 'utf8'));
  for (const [key, envName] of Object.entries({ host: 'WEB_PGHOST', port: 'WEB_PGPORT', database: 'WEB_PGDATABASE', user: 'WEB_PGUSER', password: 'WEB_PGPASSWORD', authSecret: 'WEB_AUTH_SECRET' })) {
    if (typeof webConfig[key] === 'string' && webConfig[key] && !process.env[envName]) process.env[envName] = webConfig[key];
  }
} catch (error) {
  if (error.code !== 'ENOENT') console.error('Private web PostgreSQL config could not be loaded.');
}

const API_HANDLERS = new Map([
  ['/api/ai-assistant', require('./api/ai-assistant')],
  ['/api/mcp/db', require('./api/mcp-db.bundle.cjs')],
  ['/api/receipt-sms', require('./api/receipt-sms')],
  ['/api/register', require('./api/register')],
  ['/api/parish-signup', require('./api/parish-signup')],
  ['/api/sms', require('./api/sms')],
]);
const AUTH_HANDLER = require('./api/auth');
const REST_HANDLER = require('./api/postgrest');
const STORAGE_HANDLER = require('./api/storage');
const CONTENT_TYPES = new Map([
  ['.css', 'text/css; charset=utf-8'],
  ['.gif', 'image/gif'],
  ['.html', 'text/html; charset=utf-8'],
  ['.ico', 'image/x-icon'],
  ['.jpeg', 'image/jpeg'],
  ['.jpg', 'image/jpeg'],
  ['.js', 'text/javascript; charset=utf-8'],
  ['.json', 'application/json; charset=utf-8'],
  ['.map', 'application/json; charset=utf-8'],
  ['.png', 'image/png'],
  ['.svg', 'image/svg+xml'],
  ['.txt', 'text/plain; charset=utf-8'],
  ['.webmanifest', 'application/manifest+json'],
  ['.webp', 'image/webp'],
  ['.woff', 'font/woff'],
  ['.woff2', 'font/woff2'],
]);
const BLOCKED_ROOTS = new Set([
  '.git', 'api', 'database', 'docs', 'node_modules',
  'private', 'tests', 'tools',
]);

function baseHeaders(res) {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('X-Frame-Options', 'DENY');
  res.setHeader('Referrer-Policy', 'strict-origin-when-cross-origin');
}

function json(res, status, body) {
  if (res.writableEnded) return;
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', chunk => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(Object.assign(new Error('Ombi limezidi ukubwa unaoruhusiwa.'), { status: 413 }));
        req.resume();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (!chunks.length) return resolve(undefined);
      const text = Buffer.concat(chunks).toString('utf8');
      if ((req.headers['content-type'] || '').includes('application/json')) {
        try { return resolve(JSON.parse(text)); } catch { return resolve(text); }
      }
      resolve(text);
    });
    req.on('error', reject);
  });
}

function readRawBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', chunk => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(Object.assign(new Error('Faili limezidi ukubwa unaoruhusiwa.'), { status: 413 }));
        req.resume();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function handleApi(req, res, pathname) {
  const route = pathname.replace(/\.js$/, '');
  const handler = API_HANDLERS.get(route);
  if (!handler) return json(res, 404, { error: 'API haipatikani.' });
  if (!['GET', 'POST'].includes(req.method)) {
    res.setHeader('Allow', 'GET, POST');
    return json(res, 405, { error: 'Njia hii haipatikani.' });
  }
  try {
    if (req.method === 'POST') req.body = await readBody(req);
    await handler(req, res);
    if (!res.writableEnded) json(res, 500, { error: 'Huduma haikukamilisha ombi.' });
  } catch (error) {
    json(res, error.status || 500, {
      error: error.status === 413 ? error.message : 'Huduma haikupatikana kwa sasa.',
    });
  }
}

function safeFilePath(pathname) {
  let decoded;
  try { decoded = decodeURIComponent(pathname); } catch { return null; }
  const relative = decoded.replace(/^\/+/, '');
  const firstSegment = relative.split('/')[0].toLowerCase();
  const segments = relative.split('/');
  const challengePath = firstSegment === '.well-known' && segments[1] === 'acme-challenge';
  if (!relative || relative.includes(String.fromCharCode(0)) || BLOCKED_ROOTS.has(firstSegment)) return null;
  if (['server.js', 'package.json', 'package-lock.json'].includes(relative.toLowerCase())) return null;
  if (segments.some((segment, index) => segment.startsWith('.') && !(index === 0 && challengePath))) return null;
  if (/\.(?:md|mjs|sql|zip|log)$/i.test(relative)) return null;
  const candidate = path.resolve(ROOT, relative);
  if (candidate !== ROOT && !candidate.startsWith(`${ROOT}${path.sep}`)) return null;
  return candidate;
}

function serveStatic(req, res, pathname) {
  let filePath = pathname === '/' ? path.join(ROOT, 'index.html') : safeFilePath(pathname);
  if (!filePath) return json(res, 404, { error: 'Ukurasa haupatikani.' });

  try {
    if (fs.statSync(filePath).isDirectory()) filePath = path.join(filePath, 'index.html');
    const realPath = fs.realpathSync(filePath);
    if (realPath !== ROOT_REAL && !realPath.startsWith(`${ROOT_REAL}${path.sep}`)) {
      return json(res, 404, { error: 'Ukurasa haupatikani.' });
    }
    const stat = fs.statSync(realPath);
    if (!stat.isFile()) return json(res, 404, { error: 'Ukurasa haupatikani.' });
    const extension = path.extname(realPath).toLowerCase();
    res.statusCode = 200;
    res.setHeader('Content-Type', CONTENT_TYPES.get(extension) || 'application/octet-stream');
    res.setHeader('Cache-Control', extension === '.html' ? 'no-cache' : 'public, max-age=3600');
    if (req.method === 'HEAD') return res.end();
    fs.createReadStream(realPath).on('error', () => {
      if (!res.headersSent) json(res, 500, { error: 'Ukurasa haukupatikana kwa sasa.' });
      else res.destroy();
    }).pipe(res);
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return json(res, 404, { error: 'Ukurasa haupatikani.' });
    json(res, 500, { error: 'Ukurasa haukupatikana kwa sasa.' });
  }
}

const server = http.createServer((req, res) => {
  baseHeaders(res);
  let url;
  try { url = new URL(req.url, 'http://localhost'); }
  catch { return json(res, 400, { error: 'Anwani si sahihi.' }); }

  if (url.pathname === '/api' || url.pathname.startsWith('/api/')) {
    return handleApi(req, res, url.pathname);
  }
  if (url.pathname.startsWith('/auth/v1/')) {
    if (req.method === 'OPTIONS') {
      res.setHeader('Allow', 'GET, POST, PUT, PATCH, OPTIONS');
      return res.end();
    }
    if (['POST','PUT','PATCH'].includes(req.method)) {
      return readBody(req).then(body => { req.body = body; return AUTH_HANDLER(req,res); })
        .catch(error => json(res,error.status||500,{error:{message:error.status?error.message:'Huduma ya akaunti haikupatikana.'}}));
    }
    return AUTH_HANDLER(req,res);
  }
  if (url.pathname.startsWith('/rest/v1/')) {
    if (req.method === 'OPTIONS') {
      res.setHeader('Allow', 'GET, HEAD, POST, PATCH, DELETE, OPTIONS');
      res.setHeader('Access-Control-Allow-Headers', 'authorization, apikey, content-type, prefer, accept, range');
      return res.end();
    }
    if (['POST','PATCH','DELETE'].includes(req.method)) {
      return readBody(req).then(body => { req.body = body; return REST_HANDLER(req,res,url); })
        .catch(error => json(res,error.status||500,{message:error.status?error.message:'Huduma ya database haikupatikana.'}));
    }
    if (!['GET','HEAD'].includes(req.method)) return json(res,405,{message:'Njia hii haipatikani.'});
    return REST_HANDLER(req,res,url);
  }
  if (url.pathname.startsWith('/storage/v1/')) {
    if (!['GET','POST','PUT','DELETE'].includes(req.method)) return json(res,405,{message:'Njia hii haipatikani.'});
    const bodyPromise=['POST','PUT','DELETE'].includes(req.method)
      ? (['POST','PUT'].includes(req.method)&&url.pathname.includes('/object/')&&!url.pathname.includes('/sign/') ? readRawBody(req) : readBody(req))
      : Promise.resolve(undefined);
    return bodyPromise.then(body=>{req.body=body;return STORAGE_HANDLER(req,res,url);})
      .catch(error=>json(res,error.status||500,{message:error.status?error.message:'Huduma ya faili haikupatikana.'}));
  }
  if (!['GET', 'HEAD'].includes(req.method)) {
    res.setHeader('Allow', 'GET, HEAD');
    return json(res, 405, { error: 'Njia hii haipatikani.' });
  }
  serveStatic(req, res, url.pathname);
});

const port = Number(process.env.PORT) || 3000;
require('./api/app-migrations')().then(() => {
  server.listen(port, '0.0.0.0');
}).catch(error => {
  console.error('Parokia startup migration failed:', String(error.code || error.message || 'MIGRATION_ERROR'));
  process.exitCode = 1;
});

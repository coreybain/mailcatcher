// Run from the Webbuildr checkout with node --import tsx. Keep this identity
// database separate from the editor, the relay and other private applications.
import { randomBytes } from 'node:crypto'
import { mkdir, readFile, stat, writeFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { parseEnv } from 'node:util'

const root = resolve('apps/server')
const requireServer = createRequire(join(root, 'package.json'))
const load = path => import(pathToFileURL(join(root, 'src', path + '.ts')))
const project = { id: 'mailcatcher', kind: 'application', name: 'Mailcatcher · Webbuildr' }
const file = home => join(home, 'webbuildr-link.json')

export async function identity(home) {
  if (!home || process.env.DATABASE_URL || process.env.VE_AUTH_STUB || process.env.VE_OAUTH_DOUBLE)
    throw Error('Use a dedicated Mailcatcher identity directory and real Webbuildr authentication.')
  await mkdir(home, { recursive: true, mode: 0o700 })
  if ((await stat(home)).mode & 0o077) throw Error('The identity directory must be private.')
  const { PlatformDb } = await load('db/db')
  const { AccessStore } = await load('access/store')
  const db = await PlatformDb.open(join(home, 'identity.db'))
  return { home, db, access: new AccessStore(db.sql, project.id) }
}

function checkOrigin(origin) {
  const url = new URL(origin)
  if (url.protocol !== 'https:' || url.origin !== origin) throw Error('Use an HTTPS sign-in origin.')
}

export async function initialize({ home, access }, email, origin) {
  checkOrigin(origin)
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email ?? '') || await access.count())
    throw Error('Provide one owner email and an empty identity store.')
  const key = randomBytes(32).toString('base64url')
  await writeFile(file(home), JSON.stringify({ origin, key }), { flag: 'wx', mode: 0o600 })
  await access.add(email.toLowerCase(), null)
  return { origin, key }
}

const escape = value => String(value).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))

export async function signIn({ home, access, db }, upstream, transport) {
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(upstream)) throw Error('Use the loopback relay.')
  const { origin, key } = JSON.parse(await readFile(file(home), 'utf8'))
  checkOrigin(origin)
  const entries = await access.entries()
  if (entries.length !== 1 || entries[0].entry.startsWith('@')) throw Error('Invite one owner.')
  const owner = entries[0].entry
  if (transport !== undefined ? process.env.NODE_ENV !== 'test' : !process.env.RESEND_API_KEY?.trim())
    throw Error('Configure Webbuildr email delivery.')
  const { Outbox } = await load('auth/outbox')
  const { registerAccessRoutes } = await load('access/routes')
  const { gateAnswer, sessionSecretOf } = await load('access/check')
  const { Hono } = requireServer('hono')
  const { bodyLimit } = requireServer('hono/body-limit')
  const outbox = await Outbox.open(db.sql, transport)
  outbox.startLocalDelivery()
  const pages = new Hono()
  registerAccessRoutes({ app: pages, db, project, identity: { outbox } })
  const app = new Hono()
  for (const path of ['/_ve/access', '/_ve/access/code', '/_ve/access/signout'])
    app.on(['GET', 'POST'], path, c => outbox.deliverAfter(() => pages.fetch(c.req.raw)))

  const template = await readFile(new URL('./review.html', import.meta.url), 'utf8')
  const icon = await readFile(new URL('../assets/AppIcon.png', import.meta.url))
  app.get('/signin/icon.png', () => new Response(icon, { headers: { 'Content-Type': 'image/png' } }))
  app.on(['GET', 'POST'], '/signin/', async c => {
    const session = sessionSecretOf(c.req.raw)
    if (!session || await access.session(session) !== owner)
      return c.req.method === 'GET' ? gateAnswer(c.req.raw) : c.text('Sign in again.', 401)
    const id = c.req.query('request') ?? ''
    const page = (body, status = 200) => c.html(template.replace('{{body}}', () => body), status)
    const gone = () => page('<h1>Link unavailable</h1><p>It may have expired or already been approved. Check Mailcatcher before asking for a new code.</p>', 410)
    if (!/^[A-Za-z0-9_-]{22}$/.test(id)) return gone()
    const confirm = c.req.method === 'POST'
    const code = confirm ? (await c.req.parseBody()).code : null
    if (confirm && (typeof code !== 'string' || !/^\d{6}$/.test(code))) return c.text('Invalid code.', 400)
    const result = await fetch(upstream + '/v1/webbuildr/' + id, {
      method: c.req.method, redirect: 'error', signal: AbortSignal.timeout(5000),
      headers: { Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' },
      body: confirm ? JSON.stringify({ code }) : undefined
    })
    if (result.status === 404) return gone()
    if (!result.ok) return c.text('Could not verify the request. Try again.', 503)
    const row = await result.json()
    if (confirm && row.ok) return page('<h1>Device approved</h1><p>Return to Mailcatcher to finish connecting. You can close this tab.</p>')
    if (row.id !== id || !['reader','uploader'].includes(row.role) || !/^\d{6}$/.test(row.code)) return gone()
    const role = row.role === 'reader' ? 'Read recent fleet mail and approve other devices.' : 'Upload retained and new mail from this machine.'
    return page(`<h1>Link <bdi>${escape(row.name)}</bdi>?</h1><p>${role}</p>
      <strong>${row.code}</strong><p>Only approve if you started this request and the same code appears on the device.</p>
      <form method="post"><button name="code" value="${row.code}">Approve ${row.role}</button></form>`)
  })

  const gateway = new Hono()
  gateway.use('*', bodyLimit({ maxSize: 4096 }))
  gateway.all('*', async c => {
    const req = c.req.raw
    if (req.headers.get('host') !== new URL(origin).host) return c.text('Wrong host', 421)
    if (req.method === 'POST') {
      const site = req.headers.get('sec-fetch-site')
      const from = req.headers.get('origin')
      const same = from === origin || (site === 'same-origin' && (!from || from === 'null'))
      if (!same || (site && site !== 'same-origin') || req.headers.get('content-type')?.split(';')[0] !== 'application/x-www-form-urlencoded')
        return c.text('Use the sign-in page.', 403)
    } else if (req.method !== 'GET') return c.text('Method not allowed', 405)
    const headers = new Headers({ host: new URL(origin).host })
    for (const name of ['accept','cookie','content-type','origin','sec-fetch-site','user-agent'])
      if (req.headers.has(name)) headers.set(name, req.headers.get(name))
    const { pathname, search } = new URL(req.url)
    const reply = await app.fetch(new Request(origin + pathname + search, {
      method: req.method, headers, body: req.method === 'POST' ? await req.arrayBuffer() : undefined
    }))
    reply.headers.set('Cache-Control','private, no-store')
    reply.headers.set('Referrer-Policy','no-referrer')
    reply.headers.set('X-Frame-Options','DENY')
    reply.headers.set('X-Content-Type-Options','nosniff')
    reply.headers.set('X-Robots-Tag','noindex, nofollow')
    if (pathname.startsWith('/signin/'))
      reply.headers.set('Content-Security-Policy',"default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
    return reply
  })
  for (const router of [pages,app,gateway]) router.onError((_,c) => c.text('Sign-in unavailable. Try again.',503))
  return { fetch: gateway.fetch, close: () => outbox.close() }
}

if (import.meta.main) {
  process.umask(0o077)
  process.env.VE_DEV_MAIL = '0'
  const env = process.env
  if (process.argv[2] === 'serve' && env.MCATCH_MAIL_FILE) {
    const mail = parseEnv(await readFile(env.MCATCH_MAIL_FILE,'utf8'))
    for (const name of ['RESEND_API_KEY','VE_MAIL_FROM']) if (mail[name]) env[name] = mail[name]
  }
  const context = await identity(env.MCATCH_IDENTITY_HOME)
  try {
    if (process.argv[2] === 'init') {
      await initialize(context, env.MCATCH_OWNER_EMAIL, env.MCATCH_SIGNIN_ORIGIN)
      await context.db.close()
    } else if (process.argv[2] === 'serve') {
      const service = await signIn(context, env.MCATCH_RELAY ?? 'http://127.0.0.1:1081')
      const { serve } = requireServer('@hono/node-server')
      const server = serve({ hostname: '127.0.0.1', port: Number(env.MCATCH_SIGNIN_PORT ?? 1082), fetch: service.fetch })
      const stop = () => server.close(async () => { await service.close(); await context.db.close() })
      process.once('SIGINT', stop)
      process.once('SIGTERM', stop)
    } else throw Error('Choose init or serve.')
  } catch (error) {
    await context.db.close()
    throw error
  }
}

import { spawn } from 'node:child_process'
import { timingSafeEqual } from 'node:crypto'
import { constants, closeSync, fstatSync, openSync, readFileSync, realpathSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { basename, dirname, isAbsolute, resolve, sep } from 'node:path'
import { createInterface } from 'node:readline'
import { pathToFileURL } from 'node:url'

const keyPattern = /^[0-9a-f]{64}$/
const idPattern = /^[a-z0-9][a-z0-9-]{0,39}$/
const uuidPattern = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i
const mounts = ['/Volumes/Rut photo', '/Volumes/Rut video']
const headers = {
  'Cache-Control': 'no-store',
  'Content-Security-Policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'Cross-Origin-Resource-Policy': 'same-origin',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
}
const assets = new Map([
  ['/', ['index.html', 'text/html; charset=utf-8']],
  ['/viewer.css', ['viewer.css', 'text/css; charset=utf-8']],
  ['/viewer.mjs', ['viewer.mjs', 'text/javascript; charset=utf-8']],
].map(([route, [file, type]]) => [route, { type, bytes: readFileSync(new URL(file, import.meta.url)) }]))

function privateConfig(file) {
  const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  try {
    const st = fstatSync(fd)
    if (!st.isFile() || st.uid !== process.getuid() || (st.mode & 0o077) || st.size > 32_768) {
      throw new Error('Use a regular config file owned by you with mode 600.')
    }
    return JSON.parse(readFileSync(fd, 'utf8'))
  } finally { closeSync(fd) }
}

function verifyConfig(config) {
  const { passcode, shoots, port = 4781, remote, fixtureRoot } = config
  if (!keyPattern.test(passcode) || typeof passcode !== 'string') throw new Error('Use a 64-character hex passcode.')
  if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error('Choose an unprivileged loopback port.')
  const local = `http://127.0.0.1:${port}`
  if (remote && (!/^https:\/\/[a-z0-9.-]+\.ts\.net:8443$/.test(remote.origin) ||
      typeof remote.user !== 'string' || !/^[!-~]{1,254}$/.test(remote.user) || remote.user.includes(','))) {
    throw new Error('Remote mode requires the exact HTTPS Serve origin on port 8443 and one Tailscale login.')
  }
  if (fixtureRoot && (remote || typeof fixtureRoot !== 'string' ||
      dirname(fixtureRoot) !== realpathSync(tmpdir()) || !/^tessera-fixture-[A-Za-z0-9]+$/.test(basename(fixtureRoot)))) {
    throw new Error('Fixture mode is loopback-only and needs a tessera-fixture-* folder under your canonical temporary directory.')
  }
  if (!Array.isArray(shoots) || shoots.length < 1 || shoots.length > 12) throw new Error('Configure 1 to 12 shoots.')
  const ids = new Set()
  const sources = shoots.map(({ id, name, path, uuid }) => {
    if (typeof id !== 'string' || !idPattern.test(id) || ids.has(id) ||
        typeof name !== 'string' || !name.trim() || name.length > 100 ||
        typeof path !== 'string' || !isAbsolute(path) || path.length > 1024 ||
        path.split(sep).slice(1).some(part => !part || part.startsWith('.') || part.includes('\0'))) {
      throw new Error('Give each shoot a unique id, a name and an absolute, non-hidden folder path.')
    }
    ids.add(id)
    const volume = fixtureRoot ? null : mounts.find(mount => path.startsWith(`${mount}/`))
    if (fixtureRoot ? !path.startsWith(`${fixtureRoot}/`) : !volume || typeof uuid !== 'string' || !uuidPattern.test(uuid)) {
      throw new Error('Choose a shoot below an approved volume and supply its volume UUID (not an entire volume).')
    }
    return { id, name, path, volume, uuid: volume ? uuid.toLowerCase() : null }
  })
  return { port, remote, origin: new URL(remote?.origin ?? local), passcode, sources }
}

function connectWorker(executable) {
  const child = spawn(executable, [], { stdio: ['pipe', 'pipe', 'ignore'] })
  const queue = []
  let active, timer, stopped = false

  function stop() {
    if (stopped) return
    stopped = true
    clearTimeout(timer)
    child.kill()
    const result = { error: 'offline' }
    active?.resolve(result)
    for (const job of queue.splice(0)) job.resolve(result)
  }
  function next() {
    if (stopped || active) return
    queue.sort((a, b) => a.priority - b.priority)
    active = queue.shift()
    if (!active) return
    timer = setTimeout(stop, 30_000)
    child.stdin.write(`${JSON.stringify(active.request)}\n`)
  }
  child.on('error', stop)
  child.on('exit', stop)
  child.stdin.on('error', stop)
  createInterface({ input: child.stdout }).on('line', line => {
    if (stopped || !active) return
    try {
      const result = JSON.parse(line)
      clearTimeout(timer)
      active.resolve(result)
      active = undefined
      next()
    } catch { stop() }
  })
  return {
    stop,
    ask(request, priority = 0, response) {
      if (stopped) return { error: 'offline' }
      if (queue.length >= 48) return { error: 'busy' }
      return new Promise(resolve => {
        const job = { request, priority, resolve }
        queue.push(job)
        const cancel = () => {
          const index = queue.indexOf(job)
          if (index >= 0) {
            queue.splice(index, 1)
            resolve({ error: 'offline' })
          }
        }
        response?.once('close', cancel)
        next()
      })
    },
  }
}

const errors = {
  not_found: 404, unmounted: 503, too_many_photos: 422, stale: 409, stale_file: 409,
  no_preview: 422, offline: 503, busy: 503,
}

export async function startViewer(configFile, executable) {
  const { port, remote, origin, passcode, sources } = verifyConfig(privateConfig(configFile))
  const secret = Buffer.from(passcode, 'hex')
  const worker = connectWorker(resolve(executable))
  if (!(await worker.ask({ op: 'start', shoots: sources })).ok) throw new Error('Native companion could not start.')
  let misses = 0, windowEnd = 0

  const server = createServer({ maxHeaderSize: 8192, requestTimeout: 8000, headersTimeout: 5000 }, async (req, res) => {
    const send = (code, body, type = 'application/json; charset=utf-8') => {
      if (res.destroyed) return
      const bytes = Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body))
      res.writeHead(code, { ...headers, 'Content-Type': type, 'Content-Length': bytes.length })
      res.end(bytes)
    }
    try {
      if (req.headers.host !== origin.host || (remote && (
        req.headers['x-forwarded-proto'] !== 'https' || req.headers['tailscale-user-login'] !== remote.user
      ))) return send(403, { error: 'forbidden' })
      if (req.headers.origin && req.headers.origin !== origin.origin ||
          ![undefined, 'same-origin', 'none'].includes(req.headers['sec-fetch-site'])) {
        return send(403, { error: 'forbidden' })
      }
      if (!['GET', 'POST'].includes(req.method) || req.headers['transfer-encoding'] ||
          (req.headers['content-length'] && req.headers['content-length'] !== '0')) {
        return send(405, { error: 'method_not_allowed' })
      }

      const url = new URL(req.url, origin)
      if (!req.url.startsWith('/') || req.url.startsWith('//') || url.origin !== origin.origin ||
          url.pathname !== req.url.split('?')[0]) return send(400, { error: 'invalid' })
      const route = url.pathname
      if (req.method === 'GET' && assets.has(route)) {
        const { bytes, type } = assets.get(route)
        return send(200, bytes, type)
      }

      const candidate = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization ?? '')?.[1]
      if (!candidate || !timingSafeEqual(secret, Buffer.from(candidate, 'hex'))) {
        if (Date.now() >= windowEnd) { misses = 0; windowEnd = Date.now() + 60_000 }
        return send(candidate && ++misses > 12 ? 429 : 401, { error: 'locked' })
      }
      if (req.method === 'POST' && req.headers.origin !== origin.origin) {
        return send(403, { error: 'forbidden' })
      }

      const respond = result => send(result.error ? errors[result.error] ?? 500 : 200, result)
      if (req.method === 'GET' && route === '/api/shoots') {
        const result = await worker.ask({ op: 'status' }, 0, res)
        return respond(result.error ? result : {
          shoots: sources.map(({ id, name }) => ({ id, name, available: result.available[id] === true })),
        })
      }

      const match = /^\/api\/shoots\/([a-z0-9-]+)\/(photos|refresh)(?:\/([a-f0-9-]{36})\/(\d{1,5})\/(thumb|loupe))?$/.exec(route)
      if (!match || !sources.some(({ id }) => id === match[1])) return send(404, { error: 'not_found' })
      const [, shoot, action, revision, index, size] = match
      if (revision && action === 'photos' && req.method === 'GET' && uuidPattern.test(revision)) {
        const prefetch = url.searchParams.get('prefetch') === '1'
        const result = await worker.ask({
          op: 'preview', shoot, revision, index: Number(index), size: size === 'thumb' ? 384 : 2048,
        }, size === 'thumb' ? 3 : prefetch ? 2 : 1, res)
        if (result.jpeg) return send(200, Buffer.from(result.jpeg, 'base64'), 'image/jpeg')
        return respond(result)
      }
      if (revision || (req.method === 'POST' ? action !== 'refresh' : action !== 'photos')) {
        return send(404, { error: 'not_found' })
      }
      const offset = url.searchParams.get('offset') ?? '0'
      const snapshot = url.searchParams.get('revision')
      if (!/^\d{1,5}$/.test(offset) || (snapshot && !uuidPattern.test(snapshot)) ||
          (action === 'refresh' && (offset !== '0' || snapshot))) {
        return send(400, { error: 'invalid' })
      }
      return respond(await worker.ask({
        op: 'list', shoot, offset: Number(offset), revision: snapshot, refresh: action === 'refresh',
      }, 0, res))
    } catch {
      if (!res.headersSent) send(500, { error: 'offline' })
      else res.destroy()
    }
  })
  server.maxConnections = 80
  server.on('close', worker.stop)
  try {
    await new Promise((resolve, reject) => server.once('error', reject).listen(port, '127.0.0.1', resolve))
  } catch (error) { worker.stop(); throw error }
  return server
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , config, native] = process.argv
  try {
    if (!config || !native) throw new Error('Usage: node server.mjs CONFIG.json NATIVE_EXECUTABLE')
    const server = await startViewer(config, native)
    console.log(`Tessera companion bound to http://127.0.0.1:${server.address().port} only.`)
    for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, () => {
      server.close()
      server.closeAllConnections()
    })
  } catch (error) {
    console.error(error instanceof SyntaxError ? 'Invalid config JSON.' : error.message)
    process.exitCode = 1
  }
}

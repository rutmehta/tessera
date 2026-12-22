import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { copyFile, mkdir, mkdtemp, readFile, readdir, rename, link, rm, symlink, writeFile, realpath } from 'node:fs/promises'
import { request as http, createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import { once } from 'node:events'
import { test } from 'node:test'
import { startViewer } from './server.mjs'

const native = process.env.TESSERA_REMOTE_NATIVE
const jpeg = new URL('../../crates/raw-decode/tests/fixtures/solid-512.jpg', import.meta.url)

async function port() {
  const listener = createServer().listen(0, '127.0.0.1')
  await once(listener, 'listening')
  const { port } = listener.address()
  await new Promise(resolve => listener.close(resolve))
  return port
}

async function fixture(t) {
  const root = await mkdtemp(join(await realpath(tmpdir()), 'tessera-fixture-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  return root
}

function client(port, credentials) {
  return (path, headers = {}, method = 'GET') => new Promise((resolve, reject) => {
    const req = http({
      host: '127.0.0.1', port, path, method,
      headers: { ...credentials, ...headers },
    }, res => {
      const chunks = []
      res.on('data', chunk => chunks.push(chunk))
      res.on('error', reject)
      res.on('end', () => {
        const bytes = Buffer.concat(chunks)
        const json = res.headers['content-type']?.startsWith('application/json') ? JSON.parse(bytes) : undefined
        resolve({ status: res.statusCode, headers: res.headers, bytes, json })
      })
    })
    req.on('error', reject)
    req.end()
  })
}

test('only configured shoot previews are returned, and never outlive their source', async t => {
  assert.ok(native, 'Set TESSERA_REMOTE_NATIVE to the CI-built companion')
  const root = await fixture(t)
  const shoot = join(root, 'shoot')
  const blank = join(root, 'empty')
  const missing = join(root, 'unmounted')
  await mkdir(shoot)
  await mkdir(blank)
  await copyFile(jpeg, join(root, 'outside.jpg'))
  await symlink(join(root, 'outside.jpg'), join(shoot, 'link.jpg'))
  await link(join(root, 'outside.jpg'), join(shoot, 'hardlink.jpg'))
  await symlink(root, join(shoot, 'elsewhere'))
  await writeFile(join(shoot, 'camera-sidecar.xmp'), 'unchanged')
  await writeFile(join(shoot, 'broken.jpg'), 'not an image')
  await mkdir(join(shoot, 'nested'))
  await copyFile(jpeg, join(shoot, 'nested', 'nested.jpg'))
  for (let i = 1; i <= 197; i++) await copyFile(jpeg, join(shoot, `Test-${i}.jpg`))
  const names = (await readdir(shoot)).sort()
  const config = join(root, 'viewer.json')
  const key = randomBytes(32).toString('hex')
  const configData = {
    passcode: key, port: await port(), fixtureRoot: root,
    shoots: [{ id: 'shoot', name: 'Test shoot', path: shoot },
      { id: 'empty', name: 'Empty', path: blank }, { id: 'unmounted', name: 'Unmounted', path: missing }],
  }
  await writeFile(config, JSON.stringify(configData), { mode: 0o600 })
  const server = await startViewer(config, native)
  t.after(() => { server.close(); server.closeAllConnections() })
  assert.equal(server.address().address, '127.0.0.1')
  const media = client(configData.port, { Authorization: `Bearer ${key}` })
  const anonymous = client(configData.port)
  assert.equal((await anonymous('/')).status, 200)
  assert.equal((await anonymous('/api/shoots')).status, 401)
  assert.equal((await anonymous('/api/shoots/shoot/photos')).status, 401)
  assert.equal((await media('/api/shoots', { Host: 'unexpected.invalid' })).status, 403)
  assert.equal((await media('/api/shoots', { Origin: 'https://unexpected.invalid' })).status, 403)
  assert.equal((await media('/api/shoots', { 'Sec-Fetch-Site': 'same-site' })).status, 403)
  assert.equal((await media('/api/shoots/other/photos')).status, 404)
  assert.equal((await media('/api/shoots/shoot/photos/../../')).status, 400)

  const status = await media('/api/shoots')
  assert.deepEqual(status.json.shoots.map(x => x.available), [true, true, false])
  assert.ok(!status.bytes.includes(root))
  assert.equal((await media('/api/shoots/unmounted/photos')).json.error, 'unmounted')
  assert.equal((await media('/api/shoots/empty/photos')).json.total, 0)
  const route = '/api/shoots/shoot/photos'
  const listing = (await media(route)).json
  const { revision, total, photos } = listing
  assert.equal(total, 198)
  assert.equal(photos.length, 96)
  assert.equal(photos[1].name, 'Test-1.jpg')
  assert.equal((await media(`${route}?offset=192&revision=${revision}`)).json.photos.length, 6)
  assert.equal((await media(`${route}/${revision}/0/loupe`)).json.error, 'no_preview')
  const imageRoute = `${route}/${revision}/1/loupe`
  assert.equal((await anonymous(imageRoute)).status, 401)
  const first = await media(imageRoute)
  assert.equal(first.status, 200)
  assert.equal(first.headers['content-type'], 'image/jpeg')
  assert.equal(first.headers['cache-control'], 'no-store')
  assert.equal(first.bytes.readUInt16BE(), 0xffd8)
  assert.deepEqual((await media(imageRoute)).bytes, first.bytes)
  assert.deepEqual((await readdir(shoot)).sort(), names)
  assert.deepEqual(await readFile(join(shoot, 'Test-1.jpg')), await readFile(jpeg))
  assert.equal(await readFile(join(shoot, 'camera-sidecar.xmp'), 'utf8'), 'unchanged')

  await rename(join(shoot, 'Test-1.jpg'), join(root, 'old.jpg'))
  await symlink(join(root, 'outside.jpg'), join(shoot, 'Test-1.jpg'))
  assert.equal((await media(imageRoute)).json.error, 'stale_file')
  const refresh = '/api/shoots/shoot/refresh'
  assert.equal((await media(refresh, {}, 'POST')).status, 403)
  const newList = await media(refresh, { Origin: `http://127.0.0.1:${configData.port}` }, 'POST')
  assert.equal(newList.status, 200)
  assert.equal(newList.json.total, 197)
  assert.equal((await media(imageRoute)).json.error, 'stale')
  await rename(shoot, join(root, 'disconnected'))
  await mkdir(shoot)
  await copyFile(jpeg, join(shoot, 'not-the-approved-shoot.jpg'))
  assert.equal((await media(route)).json.error, 'unmounted')
  assert.equal((await media('/api/shoots')).json.shoots[0].available, false)
})

test('remote mode needs both proxy identity and a viewer passcode, even without mounted media', async t => {
  const root = await fixture(t)
  const config = join(root, 'viewer.json')
  const key = randomBytes(32).toString('hex')
  const p = await port()
  const remote = { origin: 'https://mini.example.ts.net:8443', user: 'owner@example.net' }
  await writeFile(config, JSON.stringify({
    port: p, passcode: key, remote,
    shoots: [{ name: 'Not inspected', id: 'approved-shoot', path: '/Volumes/Rut photo/Not Used',
      uuid: '00000000-0000-0000-0000-000000000001' }],
  }), { mode: 0o600 })
  const server = await startViewer(config, native)
  t.after(() => { server.close(); server.closeAllConnections() })
  const transport = { Host: 'mini.example.ts.net:8443', 'X-Forwarded-Proto': 'https', 'Tailscale-User-Login': remote.user }
  const authorized = client(p, { ...transport, Authorization: `Bearer ${key}` })
  const proxyOnly = client(p, transport)
  const local = client(p, { Authorization: `Bearer ${key}` })
  assert.equal((await local('/')).status, 403)
  assert.equal((await authorized('/api/shoots', { 'Tailscale-User-Login': 'other@example.net' })).status, 403)
  assert.equal((await authorized('/api/shoots', { 'X-Forwarded-Proto': 'http' })).status, 403)
  assert.equal((await authorized('/api/shoots', { 'Sec-Fetch-Site': 'same-site' })).status, 403)
  assert.equal((await proxyOnly('/api/shoots')).status, 401)
  assert.equal((await authorized('/')).status, 200)
  await assert.rejects(startViewer(await makeConfig({ fixtureRoot: root }), native), /loopback-only/)
  await assert.rejects(startViewer(await makeConfig({ shoots: [{ id: 'x', name: 'Other', path: '/Volumes/different/photo' }] }), native), /approved volume/)

  async function makeConfig(overrides) {
    const path = join(root, `config-${randomBytes(4).toString('hex')}.json`)
    await writeFile(path, JSON.stringify({ port: p, remote, passcode: key, ...overrides }), { mode: 0o600 })
    return path
  }
})

test('native cache validates the opened source and returns only JPEG derivatives from RAW', async t => {
  const root = await fixture(t)
  await copyFile(jpeg, join(root, 'Test.jpg'))
  await copyFile(new URL('../../crates/raw-decode/tests/fixtures/linear-gradient.dng', import.meta.url), join(root, 'Tiny.dng'))
  const child = spawn(native, [], { stdio: ['pipe', 'pipe', 'inherit'] })
  t.after(() => child.kill())
  const reader = createInterface({ input: child.stdout })
  async function ask(command) {
    const line = once(reader, 'line')
    child.stdin.write(`${JSON.stringify(command)}\n`)
    return JSON.parse((await line)[0])
  }
  await ask({ op: 'start', shoots: [{ id: 'test', path: root }] })
  const { revision, photos } = await ask({ op: 'list', shoot: 'test', offset: 0 })
  assert.deepEqual(photos.map(x => x.kind), ['JPEG', 'RAW'])
  const preview = { op: 'preview', shoot: 'test', revision, index: 0, size: 384 }
  assert.equal((await ask(preview)).cached, false)
  assert.equal((await ask(preview)).cached, true)
  await writeFile(join(root, 'Test.jpg'), 'overwritten on the Mac')
  assert.equal((await ask(preview)).error, 'no_preview')
  const raw = await ask({ ...preview, index: 1 })
  if (raw.jpeg) assert.equal(Buffer.from(raw.jpeg, 'base64').readUInt16BE(), 0xffd8)
  else assert.equal(raw.error, 'no_preview')
})

import assert from 'node:assert/strict'
import { execFile, spawn } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { copyFile, mkdir, mkdtemp, readFile, readdir, rename, link, rm, symlink, writeFile, realpath } from 'node:fs/promises'
import { request as http, createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import { once } from 'node:events'
import { test } from 'node:test'
import { promisify } from 'node:util'
import { startViewer } from './server.mjs'

const native = process.env.TESSERA_REMOTE_NATIVE
const jpeg = new URL('../../crates/raw-decode/tests/fixtures/solid-512.jpg', import.meta.url)
const exec = promisify(execFile)
const fakeUUID = '00000000-0000-0000-0000-000000000001'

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
  const remote = { origin: 'https://host.example-tailnet.ts.net:9443', user: 'owner@example.invalid' }
  const grant = {
    name: 'Not mounted', id: 'approved-shoot', kind: 'archive',
    volume: `/Volumes/Tessera-Unmounted-${randomBytes(8).toString('hex')}`, folder: 'Selected Shoot', uuid: fakeUUID,
  }
  await writeFile(config, JSON.stringify({
    port: p, passcode: key, remote, shoots: [grant],
  }), { mode: 0o600 })
  const server = await startViewer(config, native)
  t.after(() => { server.close(); server.closeAllConnections() })
  const transport = { Host: new URL(remote.origin).host, 'X-Forwarded-Proto': 'https', 'Tailscale-User-Login': remote.user }
  const authorized = client(p, { ...transport, Authorization: `Bearer ${key}` })
  const proxyOnly = client(p, transport)
  const local = client(p, { Authorization: `Bearer ${key}` })
  assert.equal((await local('/')).status, 403)
  assert.equal((await authorized('/api/shoots', { 'Tailscale-User-Login': 'other@example.net' })).status, 403)
  assert.equal((await authorized('/api/shoots', { 'X-Forwarded-Proto': 'http' })).status, 403)
  assert.equal((await authorized('/api/shoots', { 'Sec-Fetch-Site': 'same-site' })).status, 403)
  assert.equal((await authorized('/api/shoots', { Host: transport.Host.replace('9443', '8443') })).status, 403)
  assert.equal((await authorized('/api/shoots', { Origin: remote.origin.replace('9443', '8443') })).status, 403)
  assert.equal((await proxyOnly('/api/shoots')).status, 401)
  assert.equal((await authorized('/')).status, 200)
  assert.equal((await authorized('/api/shoots')).json.shoots[0].available, false)
  const refresh = '/api/shoots/approved-shoot/refresh'
  assert.equal((await authorized(refresh, {}, 'POST')).status, 403)
  assert.equal((await authorized(refresh, { Origin: remote.origin }, 'POST')).json.error, 'unmounted')
  await assert.rejects(startViewer(await makeConfig({ fixtureRoot: root }), native), /loopback-only/)
  for (const origin of [
    'http://host.example-tailnet.ts.net:9443', 'https://host.example-tailnet.ts.net',
    'https://host.example-tailnet.ts.net:443', 'https://host.example-tailnet.ts.net:9443/path',
    'https://host.example-tailnet.ts.net:9443#fragment', 'https://host.example-tailnet.ts.net:09443',
    'https://host.example-tailnet.ts.net.evil.invalid:9443', 'https://user@host.example-tailnet.ts.net:9443',
  ]) {
    await assert.rejects(startViewer(await makeConfig({ remote: { ...remote, origin } }), native), /exact HTTPS/)
  }
  for (const relaxed of [
    { folder: '' }, { folder: '../Selected' }, { folder: '/Selected' }, { volume: '/Volumes/One/Two' },
    { volume: '/private/tmp' }, { uuid: '' }, { path: '/Volumes/Arbitrary/Selected' },
  ]) {
    await assert.rejects(startViewer(await makeConfig({ shoots: [{ ...grant, ...relaxed }] }), native), /exact relative folder/)
  }
  for (const folder of ['DCIM', 'DCIM/100CAM/Another', 'Movies/100CAM']) {
    await assert.rejects(startViewer(await makeConfig({ shoots: [{ ...grant, kind: 'card', folder }] }), native), /exactly one DCIM child/)
  }

  async function makeConfig(overrides) {
    const path = join(root, `config-${randomBytes(4).toString('hex')}.json`)
    await writeFile(path, JSON.stringify({ port: p, remote, passcode: key, shoots: [grant], ...overrides }), { mode: 0o600 })
    return path
  }
})

test('authenticated sample mode serves only bundled photos and cleans up its temporary shoot', async t => {
  const root = await fixture(t)
  const config = join(root, 'viewer.json')
  const key = randomBytes(32).toString('hex')
  const p = await port()
  const remote = { origin: 'https://host.example-tailnet.ts.net:9443', user: 'owner@example.invalid' }
  const configData = { port: p, passcode: key, remote, sample: true }
  for (const extra of [{ fixtureRoot: root }, { shoots: [{ path: root }] }, { path: root }]) {
    await writeFile(config, JSON.stringify({ ...configData, ...extra }), { mode: 0o600 })
    await assert.rejects(startViewer(config, native), /only the bundled/)
  }
  await writeFile(config, JSON.stringify(configData), { mode: 0o600 })
  const tmpBefore = process.env.TMPDIR
  let server
  try {
    process.env.TMPDIR = root
    server = await startViewer(config, native)
  } finally {
    if (tmpBefore === undefined) delete process.env.TMPDIR
    else process.env.TMPDIR = tmpBefore
  }
  try {
    const [sampleDir] = (await readdir(root)).filter(name => name.startsWith('tessera-sample-'))
    assert.ok(sampleDir)
    await copyFile(jpeg, join(root, sampleDir, 'Not a bundled sample.jpg'))

    const transport = { Host: new URL(remote.origin).host, 'X-Forwarded-Proto': 'https', 'Tailscale-User-Login': remote.user }
    const allowed = client(p, { ...transport, Authorization: `Bearer ${key}` })
    const noPasscode = client(p, transport)
    const route = '/api/shoots/public-samples/photos'
    const catalog = await allowed('/api/shoots')
    assert.deepEqual(catalog.json.shoots, [{ id: 'public-samples', name: 'Public CC0 samples', available: true }])
    const { revision, photos } = (await allowed(route)).json
    assert.deepEqual(photos.map(x => x.name), ['01 Harbour.jpg', '02 Twilight trees.jpg', '03 Still life.jpg', '04 Colour study.jpg'])
    const image = `${route}/${revision}/0/loupe`
    assert.equal((await noPasscode(image)).status, 401)
    assert.equal((await allowed(image, { 'Tailscale-User-Login': 'another@example.invalid' })).status, 403)
    assert.equal((await allowed(`${route}/${revision}/4/loupe`)).status, 409)
    assert.equal((await allowed(image)).bytes.readUInt16BE(), 0xffd8)
  } finally {
    await new Promise(resolve => {
      server.close(resolve)
      server.closeAllConnections()
    })
  }
  assert.deepEqual(await readdir(root), ['viewer.json'])
})

test('an exact DCIM card grant rejects a different mounted volume with the same name', { timeout: 120_000 }, async t => {
  const root = await fixture(t)
  const folder = 'DCIM/100TESS'
  const source = join(root, 'source')
  const label = `Tessera-Card-${randomBytes(6).toString('hex')}`
  const volume = `/Volumes/${label}`
  const config = join(root, 'viewer.json')
  const key = randomBytes(32).toString('hex')
  const p = await port()
  let attached = false, server
  async function attach(disk) {
    await exec('/usr/bin/hdiutil', ['attach', '-readonly', '-nobrowse', '-noautoopen', '-mountpoint', volume, disk])
    attached = true
    const { stdout } = await exec('/usr/sbin/diskutil', ['info', '-plist', volume])
    const uuid = /<key>VolumeUUID<\/key>\s*<string>([^<]+)<\/string>/.exec(stdout)?.[1]
    assert.ok(uuid, 'A disposable disk image should have a volume UUID')
    return uuid
  }
  async function detach() {
    await exec('/usr/bin/hdiutil', ['detach', volume])
    attached = false
  }
  async function stop() {
    if (!server) return
    const current = server
    server = undefined
    await new Promise(resolve => {
      current.close(resolve)
      current.closeAllConnections()
    })
  }

  await mkdir(join(source, folder), { recursive: true })
  await copyFile(jpeg, join(source, folder, 'DSC_0001.JPG'))
  await symlink('100TESS', join(source, 'DCIM', '101LINK'))
  const disks = []
  for (const name of ['original', 'replacement']) {
    const disk = join(root, `${name}.dmg`)
    await exec('/usr/bin/hdiutil', ['create', '-srcfolder', source, '-volname', label, '-fs', 'HFS+', '-format', 'UDRO', disk])
    disks.push(disk)
  }

  try {
    const uuid = await attach(disks[0])
    const grant = { id: 'card-shoot', name: 'Card shoot', kind: 'card', volume, uuid, folder }
    await writeFile(config, JSON.stringify({
      port: p, passcode: key, shoots: [grant, { ...grant, id: 'link', folder: 'DCIM/101LINK' }],
    }), { mode: 0o600 })
    server = await startViewer(config, native)
    const access = client(p, { Authorization: `Bearer ${key}` })
    assert.deepEqual((await access('/api/shoots')).json.shoots.map(s => s.available), [true, false])
    const route = '/api/shoots/card-shoot/photos'
    const { revision, photos } = (await access(route)).json
    assert.deepEqual(photos, [{ name: 'DSC_0001.JPG', kind: 'JPEG' }])
    const preview = `${route}/${revision}/0/loupe`
    assert.equal((await access(preview)).status, 200)
    assert.equal((await access('/api/shoots/link/photos')).json.error, 'unmounted')
    await detach()
    assert.equal((await access(preview)).json.error, 'unmounted')
    assert.notEqual(await attach(disks[1]), uuid)
    assert.equal((await access(route)).json.error, 'unmounted')
    await stop()
    server = await startViewer(config, native)
    assert.equal((await access(route)).json.error, 'unmounted')
  } finally {
    await stop()
    if (attached) await detach()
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

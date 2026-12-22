const $ = id => document.getElementById(id)
const gate = $('gate'), workspace = $('workspace'), login = $('login'), field = $('passcode')
const shootsNav = $('shoots'), toggle = $('shoot-toggle'), gallery = $('gallery'), grid = $('grid')
const loupe = $('loupe'), stage = $('stage'), large = $('large'), zoom = $('zoom')
const messages = {
  locked: 'That passcode didn’t match.',
  forbidden: 'This browser isn’t permitted to access the viewer.',
  too_many_photos: 'This shoot is too large. Choose a smaller folder on the Mac.',
  unmounted: 'This shoot isn’t mounted. Reconnect its drive on the Mac, then refresh. A remounted drive may need a companion restart.',
  stale: 'This shoot was refreshed in another view. Refresh the grid to continue.',
  stale_file: 'This photo moved or changed. Refresh the grid to see the current shoot.',
  no_preview: 'No compatible preview is available for this file.',
  offline: 'Can’t reach the Mac companion. Check your connection and try again.',
  busy: 'The Mac companion is busy. Try again in a moment.',
}
const count = new Intl.NumberFormat()
const pageSize = 96
let token = '', shoots = [], shoot, page, active = -1, locationBefore, openedPage
let gridWork, loupeWork, statusWork, credentials = 0
let actual = false, largeURL, touchStart, stepping = false
const neighbors = new Map()

function node(tag, cls, text) {
  const element = document.createElement(tag)
  if (cls) element.className = cls
  if (text !== undefined) element.textContent = text
  return element
}

async function request(route, { signal, method = 'GET' } = {}) {
  try {
    const response = await fetch(route, {
      method, signal, credentials: 'omit', cache: 'no-store', headers: { Authorization: `Bearer ${token}` },
    })
    if (!response.ok) {
      const payload = await response.json()
      throw new Error(payload.error)
    }
    return response.headers.get('content-type') === 'image/jpeg' ? await response.blob() : await response.json()
  } catch (error) {
    if (signal?.aborted) throw error
    if (error.message in messages) throw error
    throw new Error('offline')
  }
}

function note(text = '') {
  $('gallery-notice').textContent = text
  $('gallery-notice').hidden = !text
}

function state(text = '') {
  $('gallery-state').textContent = text
  $('gallery-state').hidden = !text
}

function paintShoots() {
  const existing = new Map(Array.from(shootsNav.children, child => [child.dataset.id, child]))
  for (const item of shoots) {
    let button = existing.get(item.id)
    if (!button) {
      button = node('button', 'shoot')
      button.type = 'button'
      button.dataset.id = item.id
      const icon = node('span', 'folder-icon')
      icon.setAttribute('aria-hidden', 'true')
      const label = node('span')
      label.append(node('span', 'shoot-title'), node('span', 'shoot-status'))
      button.append(icon, label)
      button.addEventListener('click', () => choose(item.id))
      shootsNav.append(button)
    }
    button.querySelector('.shoot-title').textContent = item.name
    button.querySelector('.shoot-status').textContent = item.available ? 'On the Mac' : 'Drive unavailable'
    button.classList.toggle('offline', !item.available)
    if (shoot === item.id) button.setAttribute('aria-current', 'true')
    else button.removeAttribute('aria-current')
  }
}

async function checkStatus() {
  if (!token || document.hidden || statusWork) return
  const work = new AbortController()
  statusWork = work
  try {
    const { shoots: result } = await request('/api/shoots', { signal: work.signal })
    if (work.signal.aborted) return
    const current = result.find(item => item.id === shoot)
    const previouslyAvailable = shoots.find(item => item.id === shoot)?.available
    shoots = result
    paintShoots()
    if (current && !current.available && previouslyAvailable) {
      hideGrid()
      closeLoupe(false)
      state(messages.unmounted)
      $('shoot-meta').textContent = 'Drive unavailable'
    } else if (current?.available && !previouslyAvailable) {
      note('Drive is back. Refresh to see this shoot.')
    }
  } catch (error) {
    if (!work.signal.aborted) note(messages[error.message])
  } finally { if (statusWork === work) statusWork = undefined }
}

login.addEventListener('submit', async event => {
  event.preventDefault()
  const key = field.value.trim()
  field.value = ''
  if (!/^[0-9a-f]{64}$/.test(key)) {
    $('login-message').textContent = 'Enter the 64-character viewer passcode.'
    field.focus()
    return
  }
  const attempt = ++credentials
  const button = login.querySelector('button')
  token = key
  button.disabled = true
  $('login-message').textContent = 'Connecting to the Mac…'
  try {
    const result = await request('/api/shoots')
    if (attempt !== credentials) return
    shoots = result.shoots
    gate.hidden = true
    workspace.hidden = false
    paintShoots()
    choose((shoots.find(item => item.available) ?? shoots[0]).id)
  } catch (error) {
    if (attempt !== credentials) return
    token = ''
    $('login-message').textContent = messages[error.message]
    field.focus()
  } finally { button.disabled = false }
})

$('lock').addEventListener('click', () => {
  credentials++
  statusWork?.abort()
  hideGrid()
  closeLoupe(false)
  token = ''
  shoot = undefined
  shoots = []
  shootsNav.replaceChildren()
  $('shoot-title').textContent = 'Shoots'
  $('shoot-meta').textContent = ''
  toggle.firstChild.textContent = 'Choose a shoot '
  note()
  state()
  workspace.hidden = true
  gate.hidden = false
  $('login-message').textContent = ''
  field.focus()
})

toggle.addEventListener('click', () => toggle.setAttribute('aria-expanded', String(toggle.getAttribute('aria-expanded') !== 'true')))
setInterval(checkStatus, 12_000)
window.addEventListener('online', checkStatus)
window.addEventListener('offline', () => { if (token) note(messages.offline) })
document.addEventListener('visibilitychange', checkStatus)

function choose(id) {
  if (!token) return
  shoot = id
  const label = shoots.find(item => item.id === id).name
  paintShoots()
  toggle.firstChild.textContent = `${label} `
  toggle.setAttribute('aria-expanded', 'false')
  $('shoot-title').textContent = label
  $('shoot-title').focus({ preventScroll: true })
  $('refresh').hidden = false
  openPage(0)
}

function hideGrid() {
  gridWork?.abort()
  grid.replaceChildren()
  grid.hidden = true
  $('pages').hidden = true
  page = undefined
}

async function openPage(offset, { revision, refresh = false, keepLoupe = false } = {}) {
  hideGrid()
  const work = new AbortController()
  gridWork = work
  const id = shoot
  const query = new URLSearchParams({ offset })
  if (revision) query.set('revision', revision)
  if (!keepLoupe) gallery.scrollTop = 0
  note()
  state('Finding photos…')
  $('shoot-meta').textContent = ''
  try {
    const path = refresh ? 'refresh' : 'photos'
    const result = await request(`/api/shoots/${id}/${path}?${query}`, {
      signal: work.signal, method: refresh ? 'POST' : 'GET',
    })
    if (work.signal.aborted) return false
    page = { ...result, offset }
    $('shoot-meta').textContent = `${count.format(page.total)} ${page.total === 1 ? 'photo' : 'photos'} · Previews only`
    state(page.total ? '' : 'No supported photos in this shoot.')
    if (!page.total) return true
    paintGrid(work)
    return true
  } catch (error) {
    if (work.signal.aborted) return false
    if (error.message === 'unmounted') {
      const item = shoots.find(item => item.id === id)
      if (item) item.available = false
      paintShoots()
      $('shoot-meta').textContent = 'Drive unavailable'
    }
    state(messages[error.message] ?? messages.offline)
    return false
  }
}

$('refresh').addEventListener('click', async () => {
  await openPage(0, { refresh: true })
  checkStatus()
})

function photoURL(revision, index, size) {
  return `/api/shoots/${shoot}/photos/${revision}/${index}/${size}`
}

function paintGrid(work) {
  const { photos, offset, revision, total } = page
  const ready = new Map(), urls = new Set()
  let running = 0
  const observer = new IntersectionObserver(entries => {
    for (const { target, isIntersecting } of entries) {
      if (isIntersecting) ready.set(target, Number(target.dataset.index))
      else ready.delete(target)
    }
    pump()
  }, { root: gallery, rootMargin: '160px 0px' })

  work.signal.addEventListener('abort', () => {
    observer.disconnect()
    for (const url of urls) URL.revokeObjectURL(url)
  }, { once: true })

  function pump() {
    if (work.signal.aborted || loupe.open) return
    while (running < 4 && ready.size) {
      const [target, index] = ready.entries().next().value
      ready.delete(target)
      observer.unobserve(target)
      running++
      fetchThumb(target, index).finally(() => { running--; pump() })
    }
  }

  async function fetchThumb(target, index) {
    const status = target.querySelector('.thumb-status')
    try {
      const blob = await request(photoURL(revision, index, 'thumb'), { signal: work.signal })
      if (work.signal.aborted) return
      const url = URL.createObjectURL(blob)
      urls.add(url)
      const image = node('img')
      image.alt = ''
      image.decoding = 'async'
      image.addEventListener('error', () => {
        URL.revokeObjectURL(url)
        urls.delete(url)
        image.remove()
        status.hidden = false
        status.textContent = 'No preview'
      }, { once: true })
      image.src = url
      target.querySelector('.thumb').append(image)
      status.hidden = true
    } catch (error) {
      if (work.signal.aborted) return
      status.textContent = error.message === 'no_preview' ? 'No preview' : 'Preview unavailable'
      if (['offline', 'busy', 'unmounted', 'stale'].includes(error.message)) note(messages[error.message])
    }
  }

  const rows = document.createDocumentFragment()
  photos.forEach(({ name, kind }, i) => {
    const index = offset + i
    const row = node('li')
    const button = node('button', 'tile')
    button.type = 'button'
    button.dataset.index = index
    button.setAttribute('aria-label', `Open ${name}`)
    const thumb = node('span', 'thumb')
    const status = node('span', 'thumb-status', 'Loading preview…')
    status.setAttribute('aria-hidden', 'true')
    thumb.append(status)
    const info = node('span', 'tile-info')
    info.append(node('span', 'file', name), node('span', 'kind', kind))
    button.append(thumb, info)
    button.addEventListener('click', () => {
      locationBefore = gallery.scrollTop
      openedPage = page.offset
      loupe.showModal()
      loadPhoto(index)
    })
    row.append(button)
    rows.append(row)
    observer.observe(button)
  })
  grid.append(rows)
  grid.hidden = false
  loupe.addEventListener('close', pump, { signal: work.signal })
  $('pages').hidden = total <= pageSize
  $('page-prev').disabled = !offset
  $('page-next').disabled = offset + pageSize >= total
  $('page-count').textContent = `${count.format(offset + 1)}–${count.format(offset + photos.length)} of ${count.format(total)}`
}

for (const [id, change] of [['page-prev', -pageSize], ['page-next', pageSize]]) {
  $(id).addEventListener('click', async () => {
    if (await openPage(page.offset + change, { revision: page.revision })) $('shoot-title').focus({ preventScroll: true })
  })
}

function setZoom(value) {
  actual = value
  stage.classList.toggle('zoomed', value)
  stage.tabIndex = value ? 0 : -1
  zoom.setAttribute('aria-pressed', String(value))
  zoom.textContent = value ? 'Fit' : '100%'
  stage.scrollLeft = value ? (stage.scrollWidth - stage.clientWidth) / 2 : 0
  stage.scrollTop = value ? (stage.scrollHeight - stage.clientHeight) / 2 : 0
}

function clearLarge() {
  if (largeURL) URL.revokeObjectURL(largeURL)
  largeURL = undefined
  large.removeAttribute('src')
  large.hidden = true
  large.alt = ''
  $('active-name').textContent = ''
  $('active-meta').textContent = ''
  $('position').textContent = ''
  $('loupe-message').textContent = ''
  zoom.disabled = true
}

function loadPhoto(index) {
  loupeWork?.abort()
  const work = new AbortController()
  loupeWork = work
  const { name, kind } = page.photos[index - page.offset]
  const { revision, total } = page
  active = index
  setZoom(false)
  clearLarge()
  $('active-name').textContent = name
  $('active-meta').textContent = `${kind} · Preview`
  $('position').textContent = `${count.format(index + 1)} / ${count.format(total)}`
  $('previous').disabled = index === 0
  $('next').disabled = index >= total - 1
  $('loupe-message').textContent = 'Loading photo…'
  show()

  async function show() {
    const key = `${revision}/${index}`
    try {
      const blob = neighbors.get(key) ?? await request(photoURL(revision, index, 'loupe'), { signal: work.signal })
      if (work.signal.aborted) return
      largeURL = URL.createObjectURL(blob)
      large.alt = name
      large.src = largeURL
      await large.decode()
      if (work.signal.aborted) return
      large.hidden = false
      zoom.disabled = false
      $('loupe-message').textContent = ''
      neighbors.clear()
      for (const adjacent of [index + 1, index - 1]) {
        if (adjacent < 0 || adjacent >= total) continue
        request(`${photoURL(revision, adjacent, 'loupe')}?prefetch=1`, { signal: work.signal })
          .then(preview => { if (!work.signal.aborted) neighbors.set(`${revision}/${adjacent}`, preview) })
          .catch(() => {})
      }
    } catch (error) {
      if (!work.signal.aborted) $('loupe-message').textContent = messages[error.message] ?? messages.no_preview
    }
  }
}

async function step(delta) {
  if (!loupe.open || stepping || !page || active < 0) return
  const target = active + delta
  if (target < 0 || target >= page.total) return
  if (target < page.offset || target >= page.offset + page.photos.length) {
    stepping = true
    const loaded = await openPage(Math.floor(target / pageSize) * pageSize, { revision: page.revision, keepLoupe: true })
    stepping = false
    if (!loaded || !loupe.open) {
      closeLoupe()
      return
    }
  }
  loadPhoto(target)
}

function closeLoupe(restore = true) {
  if (!loupe.open) return
  const last = active
  loupeWork?.abort()
  clearLarge()
  neighbors.clear()
  active = -1
  touchStart = undefined
  loupe.close()
  if (!restore || !page) return
  const tile = grid.querySelector(`button[data-index="${last}"]`)
  if (!tile) return
  tile.focus({ preventScroll: true })
  if (page.offset === openedPage) {
    gallery.scrollTop = locationBefore
    const tileRect = tile.getBoundingClientRect(), galleryRect = gallery.getBoundingClientRect()
    if (tileRect.bottom < galleryRect.top || tileRect.top > galleryRect.bottom) tile.scrollIntoView({ block: 'nearest' })
  } else tile.scrollIntoView({ block: 'center' })
}

$('back').addEventListener('click', () => closeLoupe())
loupe.addEventListener('cancel', event => { event.preventDefault(); closeLoupe() })
$('previous').addEventListener('click', () => step(-1))
$('next').addEventListener('click', () => step(1))
zoom.addEventListener('click', () => setZoom(!actual))
loupe.addEventListener('keydown', event => {
  const delta = event.key === 'ArrowRight' ? 1 : event.key === 'ArrowLeft' ? -1 : 0
  if (delta && !actual) { event.preventDefault(); step(delta) }
})

stage.addEventListener('pointerdown', event => {
  if (actual || event.pointerType === 'mouse' || !event.isPrimary) return
  touchStart = [event.pointerId, event.clientX, event.clientY]
})
stage.addEventListener('pointercancel', () => { touchStart = undefined })
stage.addEventListener('pointerup', event => {
  if (!touchStart || touchStart[0] !== event.pointerId) return
  const dx = event.clientX - touchStart[1], dy = event.clientY - touchStart[2]
  touchStart = undefined
  if (Math.abs(dx) > 48 && Math.abs(dx) > 1.4 * Math.abs(dy)) step(dx > 0 ? -1 : 1)
})

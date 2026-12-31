#!/usr/bin/env node
// Trusted evaluator installed outside the checkout, next to Playwright and pages.json.
// Record a reviewed build once. Compare every sample with its own reference, including holdouts.
const fs = require('node:fs')
const path = require('node:path')
const crypto = require('node:crypto')
const { execFileSync } = require('node:child_process')
const { chromium } = require('playwright')
const config = require('./pages.json')
const phase = process.argv[2]
const referencePath = path.join(__dirname, 'reference.json')
const origin = new URL(config.origin).origin
const hash = value => crypto.createHash('sha256').update(JSON.stringify(value)).digest('hex')
const fail = message => { throw Error(message) }

function choosePages() {
  const all = [...config.search, ...config.holdout]
  if (!config.search.length || !config.holdout.length || new Set(all).size !== all.length) fail('Use separate search and holdout pages')
  if (all.some(route => new URL(route, origin).pathname !== route || route.includes('?'))) fail('Use absolute page paths')
  if (phase === 'record') return all
  if (!['search', 'holdout'].includes(phase)) fail('Expected record, search or holdout')
  const pages = config[phase]
  const pair = Number(process.env.TAKO_CLIMB_PAIR)
  if (![0, 1, 2].includes(pair) || pages.length > 3) fail('Expected a sample index and up to three pages per set')
  return [pages[pair % pages.length]]
}

function build() {
  if (phase === 'record' || process.argv[3] === '--prebuilt') return fs.realpathSync('dist')
  const { TAKO_CLIMB_TREE: tree, TAKO_CLIMB_CACHE: cache } = process.env
  if (!cache || !/^[a-f0-9]{40,64}$/.test(tree)) fail('Missing run cache or tree ID')
  const output = path.join(cache, tree)
  if (fs.existsSync(output)) return fs.realpathSync(output)
  fs.mkdirSync(cache, { recursive: true, mode: 0o700 })
  if (!config.build?.length) fail('Configure build commands first')
  for (const [program, ...args] of config.build) {
    // Keep the evaluator's JSON channel separate from compiler output.
    execFileSync(program, args, { stdio: ['ignore', 'ignore', 'inherit'], timeout: 550000 })
  }
  if (fs.lstatSync('dist').isSymbolicLink() || !fs.statSync('dist').isDirectory()) fail('Missing dist folder')
  fs.renameSync('dist', output)
  return fs.realpathSync(output)
}

function localFile(root, url) {
  if (url.origin !== origin) return null
  const input = path.resolve(root, '.' + decodeURIComponent(url.pathname))
  if (input !== root && !input.startsWith(root + path.sep)) return null
  for (const file of [input, path.join(input, 'index.html'), input + '.html']) {
    if (!fs.existsSync(file) || !fs.statSync(file).isFile()) continue
    const target = fs.realpathSync(file)
    if (target.startsWith(root + path.sep)) return target
  }
  return null
}

async function measure(browser, root, route) {
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true,
    deviceScaleFactor: 2, serviceWorkers: 'block', offline: true })
  const page = await context.newPage()
  const missing = []
  await context.route('**/*', async request => {
    const url = new URL(request.request().url())
    const file = localFile(root, url)
    if (file) return request.fulfill({ path: file })
    if (url.origin === origin && ['image', 'font', 'script', 'stylesheet'].includes(request.request().resourceType())) missing.push(url.pathname)
    return request.abort()
  })
  const cdp = await context.newCDPSession(page)
  await cdp.send('Emulation.setCPUThrottlingRate', { rate: 4 })
  await page.goto(origin + route, { waitUntil: 'load', timeout: 30000 })
  if (page.url() !== origin + route) fail('Unexpected mobile page navigation')
  const doc = localFile(root, new URL(route, origin))
  const sample = await inspect(cdp, fs.readFileSync(doc, 'utf8'))
  if (page.url() !== origin + route) fail('The page changed during the measurement')
  const server = sample.server
  const flags = {
    assets: missing.length === 0, lcp: sample.lcp > 0, layout: sample.layout,
    headings: sample.h1 === 1 && sample.words.length > 100,
    seo: sample.canonical === origin + route && !/\b(noindex|none)\b/i.test(sample.robots + ' ' + server.robots)
      && server.canonicals.length === 1 && server.canonicals[0] === sample.canonical
      && server.headings.length === 1 && !!server.title,
    controlNames: sample.unlabeled === 0, hasLinks: sample.links.length > 0,
  }
  const fingerprint = { body: hash(sample.words), links: hash(sample.links), metadata: hash(sample.metadata),
    indexing: hash([server, sample.robots, sample.canonical]), labels: hash(sample.controls) }
  await context.close()
  return { flags, fingerprint, score: sample.lcp }
}

// A page can write window properties or replace JS APIs. Use a separate Chromium
// world for the observer and DOM checks, and pass the source HTML as data.
async function inspect(cdp, html) {
  const { frameTree } = await cdp.send('Page.getFrameTree')
  const { executionContextId } = await cdp.send('Page.createIsolatedWorld',
    { frameId: frameTree.frame.id, worldName: 'tako-measurement' })
  const { result, exceptionDetails } = await cdp.send('Runtime.callFunctionOn', {
    executionContextId, functionDeclaration: pageFacts.toString(), arguments: [{ value: html }],
    awaitPromise: true, returnByValue: true,
  })
  if (exceptionDetails || !result.value) fail('Could not measure this page in Chromium')
  return result.value
}

async function pageFacts(html) {
  let lcp = 0
  const observer = new PerformanceObserver(list => {
    for (const entry of list.getEntries()) lcp = entry.startTime
  })
  observer.observe({ type: 'largest-contentful-paint', buffered: true })
  await document.fonts.ready
  await new Promise(resolve => setTimeout(resolve, 1600))
  observer.disconnect()
  // Hydration can hide a regression in the markup crawlers get on first load.
  const metadata = doc => [
    doc.title, doc.documentElement.lang,
    [...doc.querySelectorAll('meta[name=description i]')].map(e => e.content),
    [...doc.querySelectorAll('link[hreflang]')].map(e => [e.hreflang, e.getAttribute('href')]),
    [...doc.querySelectorAll('script[type="application/ld+json" i]')].map(e => e.textContent),
  ]
  const parsed = new DOMParser().parseFromString(html, 'text/html')
  const directives = doc => [...doc.querySelectorAll('meta[name=robots i],meta[name=googlebot i]')]
    .map(e => e.content).join(' ')
  const markup = metadata(parsed)
  parsed.body.querySelectorAll('script, style, template').forEach(node => node.remove())
  const server = {
    robots: directives(parsed), metadata: markup, words: parsed.body.textContent.replace(/\s+/g, ' ').trim(),
    links: [...parsed.querySelectorAll('a[href]')].map(a => a.getAttribute('href')).sort(),
    canonicals: [...parsed.querySelectorAll('link[rel~=canonical i]')].map(link => link.getAttribute('href')),
    title: parsed.title, headings: [...parsed.querySelectorAll('h1')].map(h => h.textContent.trim()),
  }
  const all = selector => [...document.querySelectorAll(selector)]
  const controls = all('button, a[href], input:not([type=hidden])').filter(e =>
    e.checkVisibility({ visibilityProperty: true }) && !e.closest('[inert], [aria-hidden=true]'))
    .map(e => e.getAttribute('aria-label') || e.innerText?.trim() || e.title || e.querySelector('img')?.alt
      || e.labels?.[0]?.innerText || e.getAttribute('aria-labelledby') || '')
  return {
    lcp, server, layout: document.documentElement.scrollWidth <= innerWidth + 1,
    h1: all('h1').length, words: document.body.innerText.replace(/\s+/g, ' ').trim(),
    canonical: all('link[rel~=canonical i]').length === 1 ? document.querySelector('link[rel~=canonical i]').href : null,
    robots: directives(document), metadata: metadata(document),
    links: all('a[href]').map(e => e.href).sort(), controls,
    unlabeled: controls.filter(label => !label).length + all('img:not([alt])').length,
  }
}

async function main() {
  const pages = choosePages()
  const root = build()
  const reference = phase === 'record' ? {} : JSON.parse(fs.readFileSync(referencePath, 'utf8'))
  const browser = await chromium.launch({ headless: true, channel: config.channel })
  try {
    for (const route of pages) {
      const { flags, fingerprint, score } = await measure(browser, root, route)
      if (phase === 'record') {
        if (!Object.values(flags).every(Boolean)) fail(route + ' failed baseline checks ' + JSON.stringify(flags))
        reference[route] = fingerprint
        continue
      }
      if (!reference[route]) fail('Missing page reference')
      for (const key of Object.keys(fingerprint)) flags[key] = fingerprint[key] === reference[route][key]
      console.log(JSON.stringify({ score, guardrails: flags }))
    }
    if (phase === 'record') {
      const data = JSON.stringify(reference, null, 2)
      if (process.argv[3] === '--stdout') process.stdout.write(data)
      else fs.writeFileSync(referencePath, data, { flag: 'wx', mode: 0o600 })
    }
  } finally { await browser.close() }
}
main().catch(error => { console.error(error.message.slice(0, 500)); process.exitCode = 1 })

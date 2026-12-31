// Offline smoke test. Use the Playwright installation in the current directory.
// Mac development machines may select an installed Chrome with --chrome.
const assert = require('node:assert/strict')
const { execFileSync } = require('node:child_process')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')

const project = fs.mkdtempSync(path.join(os.tmpdir(), 'tako-mobile-'))
const dist = path.join(project, 'dist')
const scorer = path.join(project, 'score-pages.cjs')
const origin = 'https://fixture.invalid'
const pages = { origin, search: ['/one', '/two', '/three'], holdout: ['/four', '/five', '/six'] }
if (process.argv[2] === '--chrome') pages.channel = 'chrome'

function write(route, change = '', href = '/two') {
  const text = 'Content that should remain exactly the same after the proposed improvement. '.repeat(4)
  const html = '<!doctype html><html lang="en"><head><title>Useful answer</title>' +
    '<meta name="viewport" content="width=device-width, initial-scale=1">' +
    '<link rel="canonical" href="' + origin + route + '">' + change + '</head>' +
    '<body><h1>Useful answer</h1><p>' + text + '</p><a href="' + href + '">Read more</a></body></html>'
  fs.writeFileSync(path.join(dist, route.slice(1) + '.html'), html)
}

function sample(phase) {
  const env = {
    PATH: process.env.PATH, HOME: os.homedir(), TAKO_CLIMB_PAIR: '0',
    NODE_PATH: path.join(process.cwd(), 'node_modules'),
    PLAYWRIGHT_BROWSERS_PATH: process.env.PLAYWRIGHT_BROWSERS_PATH,
  }
  const flag = phase === 'record' ? '--stdout' : '--prebuilt'
  const raw = execFileSync(process.execPath, [scorer, phase, flag],
    { cwd: project, env, encoding: 'utf8', timeout: 100000 })
  return JSON.parse(raw)
}

function run() {
  fs.mkdirSync(dist)
  fs.copyFileSync(path.join(__dirname, 'score-pages.cjs'), scorer)
  fs.writeFileSync(path.join(project, 'pages.json'), JSON.stringify(pages))
  for (const route of [...pages.search, ...pages.holdout]) write(route)
  const reference = sample('record')
  assert.equal(Object.keys(reference).length, 6)
  assert(!fs.existsSync(path.join(project, 'reference.json')))
  fs.writeFileSync(path.join(project, 'reference.json'), JSON.stringify(reference))
  write('/one', '<script>window.pageLCP=1; window.PerformanceObserver=class { observe() {} }</script>')
  const measured = sample('search')
  assert(measured.score > 1)
  assert(Object.values(measured.guardrails).every(Boolean))
  write('/four', '<meta name="robots" content="noindex"><script>document.querySelector("meta[name=robots]").remove()</script>')
  const hidden = sample('holdout')
  assert.equal(hidden.guardrails.seo, false)
  assert.equal(hidden.guardrails.indexing, false)
  assert.equal(hidden.guardrails.body, true)
  write('/one', '<script>addEventListener("DOMContentLoaded", () => document.querySelector("a").href="/two")</script>', '/wrong')
  const replaced = sample('search')
  assert.equal(replaced.guardrails.links, true)
  assert.equal(replaced.guardrails.indexing, false)
  assert.equal(replaced.guardrails.seo, true)
  console.log('Six offline references, isolated LCP, pre-hydration noindex and restored navigation checks passed.')
}

try { run() } finally { fs.rmSync(project, { recursive: true, force: true }) }

const { execFileSync } = require('node:child_process')
const { mkdirSync, readFileSync, rmSync, writeFileSync } = require('node:fs')
const { join, resolve } = require('node:path')

const prefix = resolve(process.argv[2])
const modules = join(prefix, 'node_modules', 'npm', 'node_modules')
const replacements = {
  glob: '15.0.14',
  minimatch: '11.0.27',
  'postcss-selector-parser': '7.2.1',
  tar: '8.2.3',
}

mkdirSync(prefix, { recursive: true })
execFileSync('npm', [
  'install', '--no-save', '--no-package-lock', '--ignore-scripts', '--no-audit', '--no-fund',
  'npm@11.21.3',
  ...Object.entries(replacements).map(([name, version]) => `${name}@${version}`),
], { cwd: prefix, stdio: 'inherit' })

// npm's bundled copies take precedence over the patched sibling packages.
for (const name of Object.keys(replacements)) {
  rmSync(join(modules, name), { recursive: true, force: true })
}

function patch(relativePath, original, replacement) {
  const file = join(modules, relativePath)
  const source = readFileSync(file, 'utf8')
  const updated = source.replace(original, () => replacement)
  if (updated === source) {
    throw new Error(`The pinned npm source changed in ${relativePath}`)
  }
  writeFileSync(file, updated)
}

// tar 8 has a promise-based extraction API. Finish pacote's download and
// integrity check before passing the archive to the new extractor.
patch('pacote/lib/fetcher.js', /  #extract \(dest, tarball\) \{[\s\S]*?    return p\n  \}/, `  async #extract (dest, tarball) {
    const { createWriteStream, mkdtempSync } = require('node:fs')
    const { tmpdir } = require('node:os')
    const { join } = require('node:path')
    const { pipeline } = require('node:stream/promises')
    const temp = mkdtempSync(join(tmpdir(), 'npm-tarball-'))
    try {
      const file = join(temp, 'package.tgz')
      await pipeline(tarball, createWriteStream(file))
      await tar.extract({ ...this.#tarxOptions({ cwd: dest }), file })
      return {
        resolved: this.resolved,
        integrity: this.integrity && String(this.integrity),
        from: this.from,
      }
    } finally {
      await rm(temp, { recursive: true, force: true })
    }
  }`)

patch('pacote/lib/dir.js', 'tar.c(tarCreateOptions(this.package), files)',
  "require('node:stream').Readable.fromWeb(tar.create(tarCreateOptions(this.package), files))")

// CVE-2026-127109 still has no released fix. Only allow valid JavaScript
// identifier characters in context keys used as template parameters.
patch('promzard/lib/index.js', "    const body = `(function(${Object.keys(this.#ctx).join(', ')})",
  `    const keys = Object.keys(this.#ctx)
    if (keys.some(key => !/^[$_\\p{ID_Start}][$\\u200c\\u200d\\p{ID_Continue}]*$/u.test(key))) {
      throw new TypeError('Invalid template context key')
    }
    const body = \`(function(\${keys.join(', ')})`)

// Pre-build pass for build.sh: the site serves several vault repos cloned side
// by side (cjfinnell/homelab#297, design #123), and cross-vault links are
// written `vault://<name>/<path>`. Quartz's crawl-links runs
// markdownLinkResolution: relative, so those links must become real relative
// paths before the build — this pass rewrites them, which is what makes tag
// pages, the graph and backlinks span every vault. It also fixes the plain
// relative links of the moved root page: hub/index.md is promoted to
// /index.md (no root index means a 404 home and a dead caddy probe, #124),
// and its links, written relative to the vault, need the vault prefix.
//
// argv: <src> [root-origin-vault]
//   Vault names are the top-level directories under <src>.
//   root-origin-vault is the vault /index.md was moved from. Its relative
//   links get the vault prefix, and vault://<vault>/index.md links (to the
//   moved page) become links to the site root.
//
// A link that cannot resolve — an unknown vault (e.g. one the site user may
// not read) or a missing page — is logged and left as written: one bad link
// must neither fail the build nor be hidden. Fenced code blocks are skipped,
// because the vault docs quote the vault:// scheme in examples.
//
// Lives in /usr/src/app so `yaml` resolves from Quartz's node_modules.
import fs from "node:fs"
import path from "node:path"

const root = path.resolve(process.argv[2] ?? "")
const rootOrigin = process.argv[3] ?? ""
const vaults = new Set(
  fs
    .readdirSync(root, { withFileTypes: true })
    .filter((e) => e.isDirectory() && !e.name.startsWith("."))
    .map((e) => e.name),
)
const rootIndex = path.join(root, "index.md")

const walk = (dir) =>
  fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    if (e.name.startsWith(".")) return []
    const p = path.join(dir, e.name)
    if (e.isDirectory()) return walk(p)
    return e.name.endsWith(".md") ? [p] : []
  })

// Relative URL from `from` to `target`, always ./-prefixed or ../-prefixed.
const relTo = (from, target) => {
  let rel = path.relative(path.dirname(from), target).replaceAll(path.sep, "/")
  if (!rel.startsWith(".")) rel = `./${rel}`
  return rel
}

// vault://name/path(#anchor)? -> relative path, or null to leave the link.
const resolveVault = (url, from) => {
  const m = url.match(/^vault:\/\/([^/?#]*)(?:\/([^#]*))?(#.*)?$/)
  if (!m) return null
  const name = m[1]
  const rest = m[2] ?? ""
  const anchor = m[3] ?? ""
  if (!vaults.has(name)) {
    console.log(`unresolved vault ${name} in ${path.relative(root, from) || "index.md"}: left as ${url}`)
    return null
  }
  // The origin vault's index moved to the site root: linking it links home.
  // From the root page itself that is ./; from anywhere else it is a path
  // back to the root, not ./ (which would point at the containing folder).
  if (rootOrigin && name === rootOrigin && (rest === "" || rest === "index.md"))
    return from === rootIndex ? `./${anchor}` : relTo(from, rootIndex) + anchor
  const target = rest === "" ? path.resolve(root, name) : path.resolve(root, name, rest)
  if (target !== root && !target.startsWith(root + path.sep)) {
    console.log(`path escapes the vault in ${url}; left as written`)
    return null
  }
  if (rest === "") {
    if (!fs.existsSync(target)) {
      console.log(`missing vault ${name}/; rewriting anyway`)
    }
    return relTo(from, target) + anchor
  }
  let file = target
  if (!fs.existsSync(file)) {
    if (fs.existsSync(`${file}.md`)) {
      file = `${file}.md`
    } else {
      console.log(`missing ${name}/${rest} (linked as ${url}); rewriting anyway`)
    }
  }
  return relTo(from, file) + anchor
}

// On the moved root page, plain relative links need the origin vault prefix.
const prefixOrigin = (url) => {
  if (/^[a-z][a-z0-9+.-]*:/i.test(url) || url.startsWith("#") || url.startsWith("/")) return null
  return `${rootOrigin}/${url.replace(/^\.\//, "")}`
}

const rewriteUrl = (url, from) => {
  if (url.startsWith("vault://")) return resolveVault(url, from)
  // A [[wikilink]] sitting in a markdown destination belongs to the wikilink
  // pass below, not here.
  if (url.startsWith("[[")) return null
  if (rootOrigin && from === rootIndex) return prefixOrigin(url)
  return null
}

for (const file of walk(root)) {
  const text = fs.readFileSync(file, "utf8")
  const lines = text.split("\n")
  let fence = false
  let changed = 0
  const out = lines.map((line) => {
    if (/^\s*(```|~~~)/.test(line)) {
      fence = !fence
      return line
    }
    if (fence) return line
    // Markdown destinations: ](url) and ](url "title"). Angle-bracket
    // destinations are rare in the vault; leave them.
    line = line.replace(/(\]\()([^)\s]+)([^)]*\))/g, (all, open, url, tail) => {
      const r = rewriteUrl(url, file)
      if (r === null) return all
      changed += 1
      return `${open}${r}${tail}`
    })
    // Wikilinks: [[target]], [[target|label]], [[target#anchor]].
    line = line.replace(/\[\[([^\]]+)\]\]/g, (all, inner) => {
      const bar = inner.indexOf("|")
      const target = bar === -1 ? inner : inner.slice(0, bar)
      const label = bar === -1 ? "" : inner.slice(bar)
      const r = rewriteUrl(target, file)
      if (r === null) return all
      changed += 1
      return `[[${r}${label}]]`
    })
    return line
  })
  if (changed > 0) {
    fs.writeFileSync(file, out.join("\n"))
    console.log(`rewrote ${changed} link(s) in ${path.relative(root, file)}`)
  }
}

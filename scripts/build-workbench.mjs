// Node 24. No package manager or network needed by native builds.
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
const base = new URL('../engine-go/internal/api/workbench/', import.meta.url);
for (const name of readdirSync(base).filter(n => n.endsWith('.ts'))) {
  const src = readFileSync(new URL(name, base), 'utf8').replaceAll('\r\n','\n');
  const dest = new URL(name.replace(/\.ts$/, '.js'), base);
  const js = stripTypeScriptTypes(src);
  if (process.argv.includes('--check')) {
    if (readFileSync(dest, 'utf8').replaceAll('\r\n','\n') !== js) throw Error('Rebuild '+name);
  } else writeFileSync(dest, js);
}

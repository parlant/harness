import { execFileSync, spawn } from 'node:child_process';
import { build, context } from 'esbuild';
import { copyFile, readFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const assetsDir = fileURLToPath(new URL('.', import.meta.url));
const tailwindBin = fileURLToPath(new URL('./node_modules/.bin/tailwindcss', import.meta.url));
const cssIn = fileURLToPath(new URL('./css/app.css', import.meta.url));
const cssOut = fileURLToPath(new URL('../priv/static/app.css', import.meta.url));
const cssArgs = ['-i', cssIn, '-o', cssOut, '--minify'];

function buildCss() {
  execFileSync(tailwindBin, cssArgs, {
    cwd: assetsDir,
    stdio: 'inherit',
  });
}

if (process.argv.includes('--css-only')) {
  buildCss();
  process.exit(0);
}

const outdir = fileURLToPath(new URL('../priv/static/monaco', import.meta.url));
const vs = fileURLToPath(new URL('./node_modules/monaco-editor/esm/vs/', import.meta.url));
// esbuild doesn't remove old hashed chunks; don't serve or ship previous builds.
const watching = process.argv.includes('--watch');
if (!watching) await rm(outdir, {recursive: true, force: true});
const options = {
  absWorkingDir: assetsDir,
  entryPoints: {
    editor: vs + 'editor/editor.main.js',
    // The entry point installs the worker message handler; .start.js only exports a helper.
    'editor.worker': vs + 'editor/editor.worker.js',
    'css.worker': vs + 'languages/features/css/css.worker.js',
    'html.worker': vs + 'languages/features/html/html.worker.js',
    'json.worker': vs + 'languages/features/json/json.worker.js',
    'ts.worker': vs + 'languages/features/typescript/ts.worker.js',
  },
  bundle: true,
  splitting: true,
  format: 'esm',
  target: ['es2022'],
  minify: true,
  outdir,
  loader: {'.ttf': 'file', '.svg': 'file'},
  plugins: [{
    name: 'owner-csp',
    setup(builder) {
      builder.onLoad({filter: /[\\/](domStylesheets|contextview|editor\.main)\.js$/}, async ({path}) => {
        let contents = await readFile(path, 'utf8');
        if (path.endsWith('editor.main.js')) {
          // This browser does not run an LSP or connect to language servers.
          contents = contents.replace(/^import .*monaco-lsp-client.*\nexport \{ index as lsp \};\n/m, '');
        } else {
          const factory = "const style = document.createElement('style');";
          if (!contents.includes(factory)) throw new Error(`Monaco stylesheet factory changed: ${path}`);
          contents = contents.replaceAll(factory, `${factory}
            style.nonce = document.querySelector('meta[name="h-style-nonce"]')?.content || '';`);
        }
        return {contents, loader: 'js'};
      });
    }
  }]
};

if (watching) {
  // Phoenix owns this process. Closing its stdin (including when the BEAM
  // exits) shuts down both Tailwind and esbuild rather than leaving orphans.
  const compiler = await context(options);
  const tailwind = spawn(process.execPath, [tailwindBin, ...cssArgs, '--watch'], {
    cwd: assetsDir, stdio: ['pipe', 'inherit', 'inherit']
  });
  let stopping = false;
  const stop = async (code = 0) => {
    if (stopping) return;
    stopping = true;
    const exited = new Promise(resolve => {
      if (!tailwind.pid || tailwind.exitCode !== null || tailwind.signalCode !== null) return resolve();
      tailwind.once('exit', resolve);
    });
    tailwind.stdin.end();
    tailwind.kill('SIGTERM');
    const deadline = setTimeout(() => tailwind.kill('SIGKILL'), 2000);
    await Promise.all([compiler.dispose(), exited]);
    clearTimeout(deadline);
    process.exit(code);
  };
  tailwind.stdin.on('error', () => {}); // Child failure is handled by exit/error below.
  tailwind.on('error', error => { console.error(error.message); void stop(1); });
  tailwind.on('exit', code => { if (!stopping) void stop(code || 1); });
  process.stdin.on('end', () => void stop());
  process.stdin.resume();
  process.on('SIGTERM', () => void stop());
  process.on('SIGINT', () => void stop());
  await compiler.watch();
  console.log('Watching Tailwind CSS and bundled assets (Phoenix watches web code and static files).');
} else {
  await build(options);
  await copyFile(new URL('./node_modules/monaco-editor/LICENSE', import.meta.url), `${outdir}/LICENSE`);
  await copyFile(new URL('./node_modules/monaco-editor/ThirdPartyNotices.txt', import.meta.url), `${outdir}/ThirdPartyNotices.txt`);
  buildCss();
}

/**
 * dsh-float-balance — host entry.
 *
 * The widget is a PowerShell/WPF program that lives in this package under
 * `widget/`. A DSH profile's node_modules is not a good place to keep user
 * data (config.json, key.dat, history.json all live next to the script), so on
 * first start this entry copies the shipped files into $DSH_HOME and runs the
 * copy from there. One process is kept alive for as long as the plugin is
 * composed; a disposal of the plugin stops it.
 *
 * Windows only: the widget is WPF, so every other platform loads this entry,
 * logs one line and does nothing else.
 */
import { spawn } from 'node:child_process';
import { appendFileSync, copyFileSync, existsSync, mkdirSync, renameSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const name = 'dsh-float-balance';

/** Package root, i.e. the directory that holds cordis.patch.yml. */
const PACKAGE_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SOURCE_WIDGET_DIR = join(PACKAGE_ROOT, 'widget');

/** Shipped every time the plugin starts; anything else in the user copy is left alone. */
const WIDGET_FILES = ['widget.ps1', 'icon-idle.png', 'icon-active.png', 'start-hidden.vbs'];

/** Restart backoff after the widget exits on its own. `length` is the attempt budget. */
const RESTART_DELAYS_MS = [2_000, 5_000, 15_000];

const LOG_ROTATE_BYTES = 512 * 1024;

/**
 * Where DSH keeps its per-user state. The desktop host exports DSH_HOME; a CLI
 * run without it falls back to `~/.dsh`, which is the same default the host uses.
 */
function resolveDshHome() {
  const fromEnv = process.env.DSH_HOME;
  if (typeof fromEnv === 'string' && fromEnv.trim() !== '') return fromEnv.trim();
  return join(homedir(), '.dsh');
}

function stamp() {
  const d = new Date();
  const p = (n, w = 2) => String(n).padStart(w, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function makeLogger(logPath) {
  return (message) => {
    const line = `${stamp()}  ${message}`;
    console.log(`[dsh-float-balance] ${message}`);
    try {
      if (existsSync(logPath) && statSync(logPath).size > LOG_ROTATE_BYTES) {
        renameSync(logPath, `${logPath}.1`);
      }
      appendFileSync(logPath, `${line}\n`, 'utf8');
    } catch {
      // A log line that cannot be written must never take the widget down.
    }
  };
}

/**
 * Copies the shipped widget into <userRoot>/widget. A file is rewritten only when
 * it is missing or differs in size from the packaged one, so an update of the
 * plugin replaces the script while config.json / key.dat / history.json survive.
 */
function installWidget(widgetDir, log) {
  mkdirSync(widgetDir, { recursive: true });
  for (const file of WIDGET_FILES) {
    const from = join(SOURCE_WIDGET_DIR, file);
    const to = join(widgetDir, file);
    if (!existsSync(from)) {
      log(`packaged file missing: ${file}`);
      continue;
    }
    const shipped = statSync(from);
    const current = existsSync(to) ? statSync(to) : undefined;
    if (current !== undefined && current.size === shipped.size) continue;
    copyFileSync(from, to);
    log(`${current === undefined ? 'installed' : 'updated'} ${file}`);
  }
}

export function apply(ctx) {
  const userRoot = join(resolveDshHome(), name);
  const widgetDir = join(userRoot, 'widget');
  const logPath = join(userRoot, 'plugin.log');
  let log;
  try {
    mkdirSync(userRoot, { recursive: true });
    log = makeLogger(logPath);
  } catch {
    log = (message) => console.log(`[${name}] ${message}`);
  }

  if (process.platform !== 'win32') {
    log(`skipped: the widget is a Windows program (platform=${process.platform})`);
    return;
  }

  const state = { stopped: false, child: undefined, timer: undefined, attempts: 0 };

  const start = () => {
    if (state.stopped || state.child !== undefined) return;
    try {
      installWidget(widgetDir, log);
    } catch (error) {
      log(`install failed: ${error instanceof Error ? error.message : String(error)}`);
      return;
    }
    const script = join(widgetDir, 'widget.ps1');
    let child;
    try {
      child = spawn(
        'powershell.exe',
        ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', script],
        { cwd: widgetDir, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] },
      );
    } catch (error) {
      log(`spawn failed: ${error instanceof Error ? error.message : String(error)}`);
      scheduleRestart();
      return;
    }
    state.child = child;
    log(`started widget (pid=${String(child.pid)})`);
    child.stdout?.on('data', (chunk) => {
      const text = String(chunk).trim();
      if (text !== '') log(`widget: ${text}`);
    });
    child.stderr?.on('data', (chunk) => {
      const text = String(chunk).trim();
      if (text !== '') log(`widget error: ${text}`);
    });
    child.once('error', (error) => {
      if (state.child === child) state.child = undefined;
      log(`widget failed to run: ${error.message}`);
      scheduleRestart();
    });
    child.once('exit', (code, signal) => {
      if (state.child === child) state.child = undefined;
      if (state.stopped) return;
      log(`widget exited on its own (code=${String(code)}, signal=${String(signal)})`);
      scheduleRestart();
    });
  };

  const scheduleRestart = () => {
    if (state.stopped) return;
    const delay = RESTART_DELAYS_MS[state.attempts];
    if (delay === undefined) {
      log(`giving up after ${RESTART_DELAYS_MS.length} restarts`);
      return;
    }
    state.attempts += 1;
    log(`restarting in ${delay} ms (attempt ${state.attempts})`);
    state.timer = setTimeout(() => {
      state.timer = undefined;
      start();
    }, delay);
    state.timer.unref?.();
  };

  const stop = () => {
    state.stopped = true;
    if (state.timer !== undefined) {
      clearTimeout(state.timer);
      state.timer = undefined;
    }
    const child = state.child;
    state.child = undefined;
    if (child === undefined || child.exitCode !== null) return;
    log(`stopping widget (pid=${String(child.pid)})`);
    try {
      child.kill();
    } catch (error) {
      log(`stop failed: ${error instanceof Error ? error.message : String(error)}`);
    }
  };

  const activate = () => {
    // A single instance per user copy: if the same folder is already running
    // (someone launched start.bat by hand), the second process exits at once
    // and this entry simply keeps watching it.
    start();
  };

  if (typeof ctx.effect === 'function') {
    ctx.effect(() => {
      activate();
      return stop;
    });
    return;
  }
  activate();
  if (typeof ctx.on === 'function') ctx.on('dispose', stop);
}

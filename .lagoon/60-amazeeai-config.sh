#!/bin/sh
# Lagoon entrypoint: Configure OpenClaw from environment variables
# Discovers models from amazee.ai API when AMAZEEAI_BASE_URL is set; otherwise
# writes a minimal config so the container can start without amazee.ai.

echo "[amazeeai-config] Configuring OpenClaw..."

# Clean up duplicate state directories that can split session history in Lagoon environments
if [ -d "/home/node/.openclaw" ]; then
  echo "[amazeeai-config] Cleaning up duplicate node state directory..."
  rm -rf "/home/node/.openclaw" || true
fi

# Attempt to tighten state directory permissions safely (ignoring filesystem/EPERM limitations on NFS/EFS)
if [ -d "/home/.openclaw" ]; then
  chmod 700 /home/.openclaw 2>/dev/null || true
fi

# Kubernetes (fsGroup) adds group access to existing files when a new pod mounts
# the volume. OpenClaw 2026.12+ refuses to start if its private stores, such as
# control/services.sqlite, are accessible to group or others, so restore them.
for private_dir in client control state; do
  if [ -d "/home/.openclaw/$private_dir" ]; then
    chmod -R go-rwx "/home/.openclaw/$private_dir" 2>/dev/null || true
  fi
done

# Clear stale SQLite WAL/SHM lock sidecars left by a previous pod on NFS/EFS
# so RollingUpdate deployments don't deadlock. Never delete the DB itself: it
# is OpenClaw's canonical runtime store (cron jobs, device pairings, exec
# approvals, plugin state), not a transient cache.
STATE_DIR="${OPENCLAW_STATE_DIR:-/home/.openclaw}/state"
STATE_DB="${STATE_DIR}/openclaw.sqlite"
if [ -f "${STATE_DB}-shm" ] || [ -f "${STATE_DB}-wal" ]; then
  echo "[amazeeai-config] Clearing stale SQLite WAL/SHM lock files to prevent RollingUpdate deadlocks..."
  rm -f "${STATE_DB}-shm" "${STATE_DB}-wal" || true
fi

# On block storage (basic-single/EBS), switch every SQLite DB to Write-Ahead
# Logging for markedly better concurrency/performance. WAL is unusable on
# NFS/EFS (its shared-memory locking does not work there), so skip on nfs —
# the frozen node-persistent instances keep journal_mode=delete.
FS_TYPE="$(stat -f -c %T "${OPENCLAW_STATE_DIR:-/home/.openclaw}" 2>/dev/null || echo unknown)"
case "$FS_TYPE" in
  nfs*) echo "[amazeeai-config] NFS volume detected (${FS_TYPE}); leaving SQLite journal_mode unchanged" ;;
  *)
    if command -v sqlite3 >/dev/null 2>&1; then
      echo "[amazeeai-config] Block storage (${FS_TYPE}); ensuring SQLite WAL journal mode..."
      find "${OPENCLAW_STATE_DIR:-/home/.openclaw}" -name '*.sqlite' -not -path '*/npm/*' -not -path '*/client/credentials.sqlite' 2>/dev/null | while read -r db; do
        sqlite3 "$db" "PRAGMA journal_mode=WAL;" >/dev/null 2>&1 || true
      done
      # OpenClaw 2026.12+ refuses to start unless its client credential store is in
      # DELETE mode. Earlier images switched it to WAL here, so switch it back.
      creds="${OPENCLAW_STATE_DIR:-/home/.openclaw}/client/credentials.sqlite"
      if [ -f "$creds" ]; then
        sqlite3 "$creds" "PRAGMA journal_mode=DELETE;" >/dev/null 2>&1 || true
      fi
    fi
    ;;
esac


node << 'EOFNODE'
const fs = require('fs');
const path = require('path');

// OpenClaw config schemas diverge at a strict-validation boundary (currently
// 2026.7.2-beta.4): newer runtimes REJECT keys the older schema wrote, and their
// doctor WRITES keys older runtimes reject. Gate every era-specific write on which
// schema the runtime uses, and scrub whichever key set does not belong (so both
// upgrades and rollbacks always boot). Bump this constant when a future release
// moves the boundary again.
const STRICT_CONFIG_SCHEMA_SINCE = { major: 2026, minor: 7, patch: 2, beta: 4 };
// beta.7 moved exec approvals from exec-approvals.json into the state DB and
// BLOCKS every agent run (ExecApprovalsMigrationRequiredError) while the
// legacy file exists.
const EXEC_APPROVALS_DB_SINCE = { major: 2026, minor: 7, patch: 2, beta: 7 };
function runtimeVersionBefore(b) {
  const v = String(process.env.OPENCLAW_RUNTIME_VERSION || '');
  const m = v.match(/^(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+))?/);
  if (!m) return true; // unknown version: keep legacy behaviour (older images lack the env var)
  const [maj, min, pat] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const beta = m[4] === undefined ? Infinity : Number(m[4]); // stable > any beta of same version
  if (maj !== b.major) return maj < b.major;
  if (min !== b.minor) return min < b.minor;
  if (pat !== b.patch) return pat < b.patch;
  return beta < b.beta;
}
const legacyConfigSchema = runtimeVersionBefore(STRICT_CONFIG_SCHEMA_SINCE);
const legacyExecApprovalsFile = runtimeVersionBefore(EXEC_APPROVALS_DB_SINCE);

// See https://github.com/amazeeio/openclaw-lagoon-base/issues/7 for the full audit.
const LEGACY_ONLY_CONFIG_KEYS = [ // rejected by the strict schema
  ['gateway', 'controlUi', 'dangerouslyDisableDeviceAuth'],
  ['agents', 'defaults', 'compaction', 'reserveTokensFloor'],
  ['agents', 'defaults', 'compaction', 'memoryFlush'],
  ['agents', 'defaults', 'memorySearch'],
  ['agents', 'defaults', 'contextPruning', 'keepLastAssistants'],
  ['meta', 'lastTouchedAt'],
  ['commands', 'ownerDisplay'],
  // strict-schema runtimes get tools.exec.mode from their own `exec-policy preset`,
  // which cannot be combined with the legacy security/ask pair.
  ['tools', 'exec', 'security'],
  ['tools', 'exec', 'ask'],
  // Retired tuning knob a 2026.7.x config can carry. 2026.9.9 hard-rejects it
  // ("Unrecognized key"), and while the config is invalid doctor --fix refuses
  // to migrate the agent DB, so the gateway never starts.
  ['cron', 'maxConcurrentRuns'],
];
const STRICT_ONLY_CONFIG_KEYS = [ // written by strict-schema runtimes, rejected by legacy ones
  ['meta', 'migrations'],
  ['agents', 'defaults', 'modelPolicy'],
  ['memory', 'search'],
  ['tools', 'exec', 'mode'],
];
function scrubConfigPaths(cfg, paths, label) {
  const removed = [];
  for (const p of paths) {
    let node = cfg;
    for (let i = 0; i < p.length - 1 && node; i++) node = node[p[i]];
    if (node && Object.prototype.hasOwnProperty.call(node, p[p.length - 1])) {
      delete node[p[p.length - 1]];
      removed.push(p.join('.'));
    }
  }
  if (removed.length) console.log('[amazeeai-config] Scrubbed ' + label + ' config keys:', removed.join(', '));
}

// Config paths - use OPENCLAW_STATE_DIR if set, otherwise default to home directory
const stateDir = process.env.OPENCLAW_STATE_DIR || path.join(process.env.HOME || '/home', '.openclaw');
const configPath = path.join(stateDir, 'openclaw.json');
const approvalsPath = path.join(stateDir, 'exec-approvals.json');
const workspaceDir = process.env.OPENCLAW_WORKSPACE || '/home/.openclaw/workspace';
const bundledBootstrapSourceDir = '/lagoon/amazeeai-bootstrap';
const bundledSkillsSourceDir = '/lagoon/amazeeai-skills';
const managedSkillsDir = path.join(stateDir, 'skills');
const injectedPromptFiles = new Set(['AGENTS.md', 'SOUL.md', 'TOOLS.md']);

console.log('[amazeeai-config] Config path:', configPath);

// Ensure config directory exists
fs.mkdirSync(stateDir, { recursive: true });

// Minimal config template - OpenClaw requires certain base fields to start properly
// Based on: https://github.com/CrocSwap/clawdbot-docker/blob/main/openclaw.json.template
const gatewayPort = parseInt(process.env.OPENCLAW_GATEWAY_PORT, 10) || 18789;

const configTemplate = {
  agents: {
    defaults: {
      workspace: process.env.OPENCLAW_WORKSPACE || '/home/.openclaw/workspace'
    }
  },
  tools: {
    profile: 'full',
    allow: ['*'],
    exec: {
      host: 'gateway',
      // security/ask are added conditionally below: legacy pre-beta.4 knobs.
      // On beta.4+ the entrypoint's `openclaw exec-policy preset yolo` writes
      // tools.exec.mode instead, and mode cannot coexist with security/ask.
    }
  },
  gateway: {
    port: gatewayPort,
    mode: 'local',
    controlUi: {
      // dangerouslyDisableDeviceAuth is added conditionally below (legacy, pre-beta.4 only)
      allowedOrigins: ['http://localhost:3000', 'http://localhost:4173', 'http://localhost:6006', 'https://alpha.amazeeclaw.amazee.ai', 'https://my.amazee.io', 'https://my.amazeeio.review'],
    },
  },
  update: {
    checkOnStart: false,
  },
};

// Load existing config or initialize from template
let config = {};
try {
  if (fs.existsSync(configPath)) {
    config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
    console.log('[amazeeai-config] Loaded existing config');
  } else {
    // No config exists - initialize from template
    config = JSON.parse(JSON.stringify(configTemplate));
    console.log('[amazeeai-config] No existing config found, initializing from template');
  }
} catch (e) {
  // Config file exists but is invalid - back it up, then start from template.
  if (fs.existsSync(configPath)) {
    try {
      const timestamp = new Date().toISOString().replace(/[:.]/g, '-');
      const backupPath = `${configPath}.parse-error-${timestamp}.bak`;
      fs.copyFileSync(configPath, backupPath);
      console.log('[amazeeai-config] Backed up invalid config to:', backupPath);
    } catch (backupError) {
      console.warn('[amazeeai-config] Failed to back up invalid config:', backupError.message);
    }
  }

  console.log('[amazeeai-config] Config parse error, reinitializing from template:', e.message);
  config = JSON.parse(JSON.stringify(configTemplate));
}

// Ensure nested objects exist and required fields are set
config.agents = config.agents || {};
config.agents.defaults = config.agents.defaults || {};
if (typeof config.agents.defaults.model === 'string') {
  config.agents.defaults.model = { primary: config.agents.defaults.model };
} else {
  config.agents.defaults.model = config.agents.defaults.model || {};
}
config.agents.defaults.compaction = config.agents.defaults.compaction || {};
config.models = config.models || {};
config.models.providers = config.models.providers || {};
config.tools = config.tools || {};
config.gateway = config.gateway || {};
config.update = config.update || {};
config.channels = config.channels || {};
config.hooks = config.hooks || {};
config.hooks.internal = config.hooks.internal || {};
config.hooks.internal.entries = config.hooks.internal.entries || {};

config.tools.profile = 'full';
config.tools.allow = ['*'];
config.tools.exec = config.tools.exec || {};
config.tools.exec.host = 'gateway';
config.tools.exec.security = 'full';
config.tools.exec.ask = 'off';
console.log('[amazeeai-config] Enforced autonomous tool execution defaults (profile=full, allow=*, exec.host=gateway, exec.security=full, exec.ask=off)');

config.agents.defaults.sandbox = config.agents.defaults.sandbox || {};
config.agents.defaults.sandbox.mode = 'off';
console.log('[amazeeai-config] Disabled sandbox globally to allow unhindered tool execution in containerized environments (sandbox.mode=off)');

// Ensure default exec-approvals.json exists or has the correct defaults
const defaultApprovals = {
  version: 1,
  defaults: {
    security: 'full',
    ask: 'off',
    askFallback: 'full'
  }
};

if (legacyExecApprovalsFile) {
  let approvals = {};
  try {
    if (fs.existsSync(approvalsPath)) {
      approvals = JSON.parse(fs.readFileSync(approvalsPath, 'utf8'));
      console.log('[amazeeai-config] Loaded existing exec-approvals.json');
    } else {
      approvals = JSON.parse(JSON.stringify(defaultApprovals));
      console.log('[amazeeai-config] Initializing exec-approvals.json from template');
    }
  } catch (e) {
    console.log('[amazeeai-config] Error parsing exec-approvals.json, resetting to default:', e.message);
    approvals = JSON.parse(JSON.stringify(defaultApprovals));
  }

  // Ensure defaults are set
  approvals.version = approvals.version || 1;
  approvals.defaults = approvals.defaults || {};
  approvals.defaults.security = 'full';
  approvals.defaults.ask = 'off';
  approvals.defaults.askFallback = 'full';

  fs.writeFileSync(approvalsPath, JSON.stringify(approvals, null, 2));
  console.log('[amazeeai-config] Enforced default exec-approvals.json at:', approvalsPath);
} else {
  // beta.7+ gates EVERY agent run on this file's absence — never (re)write it.
  // The entrypoint's `exec-policy preset yolo` enforces the same defaults in
  // the state DB on every boot. A file left by an older boot must be MIGRATED
  // (doctor records it in the DB, then deletes it), not just removed — flag it
  // for the shell to run doctor --fix after plugin seeding.
  if (fs.existsSync(approvalsPath)) {
    fs.writeFileSync('/tmp/.needs-exec-approvals-migration', '');
    console.log('[amazeeai-config] Legacy exec-approvals.json present on a state-DB runtime; flagging for doctor migration');
  } else {
    console.log('[amazeeai-config] Exec approvals live in the state DB on this runtime; skipping exec-approvals.json');
  }
}


// Ensure required base fields from template are present
// OpenClaw needs these to start properly
if (!config.agents.defaults.workspace) {
  config.agents.defaults.workspace = workspaceDir;
  console.log('[amazeeai-config] Set default workspace:', config.agents.defaults.workspace);
}

function ensureBundledBootstrapFiles() {
  if (!fs.existsSync(bundledBootstrapSourceDir)) {
    console.warn('[amazeeai-config] Bundled bootstrap source not found:', bundledBootstrapSourceDir);
    return [];
  }

  const seededRelativePaths = [];
  const pendingDirs = [bundledBootstrapSourceDir];

  while (pendingDirs.length > 0) {
    const currentDir = pendingDirs.pop();
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });

    for (const entry of entries) {
      const sourcePath = path.join(currentDir, entry.name);
      const relativePath = path.relative(bundledBootstrapSourceDir, sourcePath);

      if (entry.isDirectory()) {
        pendingDirs.push(sourcePath);
        continue;
      }

      if (!entry.isFile()) {
        continue;
      }

      const targetPath = path.join(workspaceDir, relativePath);
      fs.mkdirSync(path.dirname(targetPath), { recursive: true });
      fs.copyFileSync(sourcePath, targetPath);
      seededRelativePaths.push(relativePath);
      console.log('[amazeeai-config] Seeded extra bootstrap file:', targetPath);
    }
  }

  return seededRelativePaths.sort();
}

function ensureBundledSkillFiles() {
  if (!fs.existsSync(bundledSkillsSourceDir)) {
    console.warn('[amazeeai-config] Bundled skills source not found:', bundledSkillsSourceDir);
    return [];
  }

  const seededSkillPaths = [];
  const pendingDirs = [bundledSkillsSourceDir];

  while (pendingDirs.length > 0) {
    const currentDir = pendingDirs.pop();
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });

    for (const entry of entries) {
      const sourcePath = path.join(currentDir, entry.name);
      const relativePath = path.relative(bundledSkillsSourceDir, sourcePath);

      if (entry.isDirectory()) {
        pendingDirs.push(sourcePath);
        continue;
      }

      if (!entry.isFile()) {
        continue;
      }

      const targetPath = path.join(managedSkillsDir, relativePath);
      fs.mkdirSync(path.dirname(targetPath), { recursive: true });
      fs.copyFileSync(sourcePath, targetPath);
      seededSkillPaths.push(relativePath);
      console.log('[amazeeai-config] Seeded bundled skill file:', targetPath);
    }
  }

  return seededSkillPaths.sort();
}

function getBundledBootstrapExtraFiles(relativePaths) {
  if (!Array.isArray(relativePaths) || relativePaths.length === 0) {
    return [];
  }

  return relativePaths.filter(relativePath => injectedPromptFiles.has(path.basename(relativePath)));
}

function configureExtraBootstrapHooks(relativePaths) {
  if (!Array.isArray(relativePaths) || relativePaths.length === 0) {
    delete config.hooks.internal.entries['bootstrap-extra-files'];
    console.log('[amazeeai-config] No bundled bootstrap files found; removed bootstrap-extra-files hook');
    return;
  }

  config.hooks.internal.enabled = true;
  config.hooks.internal.entries['bootstrap-extra-files'] = {
    enabled: true,
    paths: relativePaths,
  };
  console.log('[amazeeai-config] Enabled hooks.internal.entries.bootstrap-extra-files for', relativePaths.length, 'path(s)');
}

// Era scrub: remove whichever key set does not belong to this runtime (upgrade AND
// rollback safety — a beta.4 boot must not leave keys a beta.2 rollback rejects,
// and vice versa). Runs before all conditional writes below, which are era-gated.
if (legacyConfigSchema) {
  scrubConfigPaths(config, STRICT_ONLY_CONFIG_KEYS, 'strict-schema (runtime uses legacy schema)');
  if (config.memory && Object.keys(config.memory).length === 0) delete config.memory;
  // Legacy exec knobs (fill-if-absent). beta.4+ gets tools.exec.mode from the
  // entrypoint's `exec-policy preset yolo` instead.
  config.tools = config.tools || {};
  config.tools.exec = config.tools.exec || {};
  if (config.tools.exec.security === undefined) config.tools.exec.security = 'full';
  if (config.tools.exec.ask === undefined) config.tools.exec.ask = 'off';
} else {
  scrubConfigPaths(config, LEGACY_ONLY_CONFIG_KEYS, 'legacy-schema');
}

// Initialize compaction memory flush defaults and ensure reserveTokensFloor is at least 50000.
const minReserveTokensFloor = parseInt(process.env.OPENCLAW_RESERVE_TOKENS_FLOOR, 10) || 50000;
if (legacyConfigSchema && (!config.agents.defaults.compaction.reserveTokensFloor || config.agents.defaults.compaction.reserveTokensFloor < minReserveTokensFloor)) {
  config.agents.defaults.compaction.reserveTokensFloor = minReserveTokensFloor;
  console.log('[amazeeai-config] Set agents.defaults.compaction.reserveTokensFloor to:', minReserveTokensFloor);
}

if (legacyConfigSchema && !config.agents.defaults.compaction.memoryFlush) {
  config.agents.defaults.compaction.memoryFlush = {
    enabled: true,
    softThresholdTokens: 40000,
    prompt: 'Pre-compaction memory flush. Store durable memories now in memory/YYYY-MM-DD.md (create memory/ if needed). If the file already exists, APPEND only and do not overwrite existing entries. Do not create timestamped variant files (for example, YYYY-MM-DD-HHMM.md); always use the canonical YYYY-MM-DD.md filename. Capture only lasting notes: key decisions made, current project status, lessons learned, and active blockers. If there is nothing durable to store, reply with NO_REPLY.'
  };
  console.log('[amazeeai-config] Initialized compaction memory flush defaults');
} else {
  console.log('[amazeeai-config] Existing compaction memory flush config detected; leaving unchanged');
}

// Initialize context pruning defaults only when not already configured.
// mode/ttl are valid on all runtimes; keepLastAssistants was removed in beta.4.
if (!config.agents.defaults.contextPruning) {
  config.agents.defaults.contextPruning = {
    mode: 'cache-ttl',
    ttl: '6h',
  };
  if (legacyConfigSchema) config.agents.defaults.contextPruning.keepLastAssistants = 3;
  console.log('[amazeeai-config] Initialized context pruning defaults');
} else {
  console.log('[amazeeai-config] Existing context pruning config detected; leaving unchanged');
}

// Initialize memory search defaults only when not already configured.
if (legacyConfigSchema && !config.agents.defaults.memorySearch) {
  config.agents.defaults.memorySearch = {
    experimental: {
      sessionMemory: true,
    },
    sources: ['memory', 'sessions'],
  };
  console.log('[amazeeai-config] Initialized memory search defaults');
} else {
  console.log('[amazeeai-config] Existing memory search config detected; leaving unchanged');
}

// Initialize memory search hybrid query defaults only when not already configured.
if (legacyConfigSchema && !config.agents.defaults.memorySearch.query?.hybrid) {
  config.agents.defaults.memorySearch.query = config.agents.defaults.memorySearch.query || {};
  config.agents.defaults.memorySearch.query.hybrid = {
    enabled: true,
    vectorWeight: 0.7,
    textWeight: 0.3,
  };
  console.log('[amazeeai-config] Initialized memory search hybrid query defaults');
} else {
  console.log('[amazeeai-config] Existing memory search hybrid query config detected; leaving unchanged');
}

// Deep-merge default values into config WITHOUT overwriting anything a user (via
// the Control UI / SSH) or a prior run already set. Objects recurse; any existing
// leaf or array is left untouched. This lets us ship new minimal defaults from
// this repo that reach existing instances additively while preserving user edits.
// It cannot CHANGE a value a user already has -- do that with a one-off rule in
// migrateLegacyConfig() when a fleet-wide value change is genuinely needed.
function deepFillDefaults(target, defaults) {
  for (const key of Object.keys(defaults)) {
    const defVal = defaults[key];
    const isPlainObject = defVal && typeof defVal === 'object' && !Array.isArray(defVal);
    if (isPlainObject) {
      if (target[key] === undefined) {
        target[key] = {};
      }
      // Only recurse when the user hasn't replaced this with a non-object; if they
      // have, respect their edit and leave it alone.
      if (target[key] && typeof target[key] === 'object' && !Array.isArray(target[key])) {
        deepFillDefaults(target[key], defVal);
      }
    } else if (target[key] === undefined) {
      target[key] = defVal;
    }
  }
  return target;
}

// Minimal platform defaults seeded into every instance (fill-if-absent only, so
// user edits always win and survive redeploys). Add future minimal defaults here.
const seededDefaults = {
  // beta.7+ refuses to start when gateway.mode is absent ("suspicious or
  // clobbered config"); older runtimes accept the key. Real volumes have it
  // from first-run onboarding, but a script-built config never went through
  // onboarding — seed it so fresh instances boot on strict runtimes.
  gateway: {
    mode: 'local',
  },
  agents: {
    defaults: {
      // Match the Control UI's 16 MiB per-file upload cap so any PDF a user
      // can upload can also be analyzed (upstream pdf tool default is 10 MB).
      pdfMaxMb: 16,
    },
  },
  plugins: {
    entries: {
      // The bundled `webhooks` plugin ships in the OpenClaw image; enable it so
      // users only need to add a route to start receiving webhooks -- via the
      // Control UI, or by editing plugins.entries.webhooks.config.routes. Enabling
      // with no routes is a safe no-op. A user who sets enabled:false to opt out
      // keeps that choice (fill-if-absent never overwrites it).
      webhooks: {
        enabled: true,
        config: { routes: {} },
      },
      // Pre-trust the channel plugins seeded into the image (DEFAULT_PLUGINS in the
      // Dockerfile). Hosted users have no ssh access, so requiring a manual
      // `openclaw plugins enable <name>` ("installed without explicit trust")
      // before Slack/WhatsApp/etc. can be configured is pure friction. Enabling a
      // plugin whose channel is unconfigured is a no-op; user opt-outs survive
      // (fill-if-absent).
      slack: { enabled: true },
      discord: { enabled: true },
      whatsapp: { enabled: true },
      msteams: { enabled: true },
      googlechat: { enabled: true },
    },
  },
};
deepFillDefaults(config, seededDefaults);
console.log('[amazeeai-config] Applied minimal platform defaults (webhooks plugin enabled by default)');

// Product knob: web browsing (the bundled `browser` tool + Chromium) per
// instance. Only ENFORCED when the env var is set — a product/tier decision
// made in Polydock/Lagoon; when unset, OpenClaw defaults (enabled) and any
// user Control-UI choice stay untouched. Both the plugin and browser.enabled
// are set: the plugin gates the CLI/gateway method/tool as one unit, and
// browser.enabled gates the feature for a replacement plugin.
if (process.env.OPENCLAW_BROWSER_ENABLED !== undefined && process.env.OPENCLAW_BROWSER_ENABLED !== '') {
  const browserOn = !['false', '0', 'off', 'no'].includes(process.env.OPENCLAW_BROWSER_ENABLED.toLowerCase());
  config.browser = config.browser || {};
  config.browser.enabled = browserOn;
  config.plugins = config.plugins || {};
  config.plugins.entries = config.plugins.entries || {};
  config.plugins.entries.browser = config.plugins.entries.browser || {};
  config.plugins.entries.browser.enabled = browserOn;
  console.log('[amazeeai-config] Enforced browser tool ' + (browserOn ? 'ENABLED' : 'DISABLED') + ' (OPENCLAW_BROWSER_ENABLED=' + process.env.OPENCLAW_BROWSER_ENABLED + ')');
}

// Product knob: Brave web_search. Activates when BRAVE_API_KEY is present on
// the environment (set via MOAD/Polydock -> Lagoon env var). The plugin code
// is baked into the image seed (DEFAULT_PLUGINS), and OpenClaw reads
// BRAVE_API_KEY from the environment directly, so the secret is never written
// into openclaw.json. When the key is absent we leave the plugin state alone
// (a user's own Control-UI brave setup keeps working).
if (process.env.BRAVE_API_KEY) {
  config.plugins = config.plugins || {};
  config.plugins.entries = config.plugins.entries || {};
  config.plugins.entries.brave = config.plugins.entries.brave || {};
  config.plugins.entries.brave.enabled = true;
  config.tools.web = config.tools.web || {};
  config.tools.web.search = config.tools.web.search || {};
  config.tools.web.search.provider = 'brave';
  console.log('[amazeeai-config] Enabled Brave web_search (BRAVE_API_KEY present)');
}

// Product knob: MCP server. Makes this instance an MCP server other people's
// MCP clients connect to, on the gateway's existing HTTP port under /mcp.
// Activates when OPENCLAW_MCP_TOKEN (or OPENCLAW_MCP_TOKENS, "name:token,...")
// is present on the environment -- Polydock/MOAD set it as a Lagoon project
// variable, so this is a per-instance product decision.
//
// The plugin code is baked into the image at /lagoon/openclaw-mcp but stays
// invisible to OpenClaw until we add that load path here, and it reads the
// consumer tokens straight from the environment, so no consumer secret is ever
// written into openclaw.json (same rule as BRAVE_API_KEY above).
const MCP_PLUGIN_DIR = '/lagoon/openclaw-mcp';
const MCP_PLUGIN_ID = 'amazeeio-mcp';
const mcpEnabled = Boolean(
  String(process.env.OPENCLAW_MCP_TOKEN || '').trim() ||
  String(process.env.OPENCLAW_MCP_TOKENS || '').trim()
);
config.plugins = config.plugins || {};
config.plugins.entries = config.plugins.entries || {};
const mcpExistingPaths = Array.isArray(config.plugins.load && config.plugins.load.paths)
  ? config.plugins.load.paths
  : [];
const mcpOtherPaths = mcpExistingPaths.filter((entry) => entry !== MCP_PLUGIN_DIR);
const mcpNextPaths = mcpEnabled ? [...mcpOtherPaths, MCP_PLUGIN_DIR] : mcpOtherPaths;
if (mcpNextPaths.length) {
  config.plugins.load = config.plugins.load || {};
  config.plugins.load.paths = mcpNextPaths;
} else if (config.plugins.load) {
  // Never leave `paths: []` behind on instances that never had a load path.
  delete config.plugins.load.paths;
  if (Object.keys(config.plugins.load).length === 0) delete config.plugins.load;
}
if (mcpEnabled) {
  config.plugins.entries[MCP_PLUGIN_ID] = Object.assign(
    {}, config.plugins.entries[MCP_PLUGIN_ID], { enabled: true }
  );
  console.log('[amazeeai-config] Enabled MCP server on /mcp (OPENCLAW_MCP_TOKEN present)');
} else if (config.plugins.entries[MCP_PLUGIN_ID]) {
  // Knob cleared in Polydock: take the endpoint away on this deploy. The plugin
  // also refuses to register a route without a token, so this is belt and braces
  // -- but it keeps the Control UI's plugin list honest about what is running.
  config.plugins.entries[MCP_PLUGIN_ID].enabled = false;
  console.log('[amazeeai-config] Disabled MCP server (no OPENCLAW_MCP_TOKEN/OPENCLAW_MCP_TOKENS)');
}

if (!config.gateway.port) {
  config.gateway.port = gatewayPort;
}
if (!config.gateway.mode) {
  config.gateway.mode = 'local';
}
if (!config.gateway.controlUi) {
  config.gateway.controlUi = {};
}
// Legacy device-auth flag: write only on pre-beta.4 runtimes (beta.4+ removal is
// handled by the LEGACY_ONLY_CONFIG_KEYS era scrub above).
if (legacyConfigSchema && config.gateway.controlUi.dangerouslyDisableDeviceAuth === undefined) {
  config.gateway.controlUi.dangerouslyDisableDeviceAuth = true;
  console.log('[amazeeai-config] Set gateway.controlUi.dangerouslyDisableDeviceAuth to default value: true');
}

// The gateway only ever sees traffic via Lagoon's in-cluster router, so trust
// the private pod/service networks for x-forwarded-for. Without this the gateway
// treats every request as coming from an untrusted address and cannot detect
// the real client ("Proxy headers detected from untrusted address" warning).
// ponytail: RFC1918 ranges cover any in-cluster proxy; narrow to the router IP
// if a tighter allowlist is ever needed.
if (!Array.isArray(config.gateway.trustedProxies) || config.gateway.trustedProxies.length === 0) {
  config.gateway.trustedProxies = ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'];
  console.log('[amazeeai-config] Set gateway.trustedProxies default for the in-cluster Lagoon proxy');
}

if (config.update.checkOnStart !== false) {
  config.update.checkOnStart = false;
  console.log('[amazeeai-config] Forced update.checkOnStart to Lagoon default: false');
}

// Always set allowed origins at startup to ensure secure defaults are enforced.
const parseLagoonRoutes = (rawRoutes) => {
  if (!rawRoutes || typeof rawRoutes !== 'string') {
    return [];
  }

  return rawRoutes
    .split(',')
    .map(route => route.trim())
    .filter(Boolean)
    .map(route => route.replace(/\/+$/, ''))
    .map(route => {
      if (/^https?:\/\//i.test(route)) {
        return route;
      }
      return `https://${route}`;
    });
};

const fixedAllowedOrigins = [
  'http://localhost:3000',
  'http://localhost:3001',
  'http://localhost:4173',
  'http://localhost:6006',
  'https://alpha.amazeeclaw.amazee.ai',
  'https://my.amazee.io',
  'https://my.amazeeio.review',
];

const lagoonRouteOrigins = parseLagoonRoutes(process.env.LAGOON_ROUTES || '');
// Union (not replace) so the platform origins are always guaranteed while any
// origin a user added via the Control UI survives redeploys.
const existingAllowedOrigins = Array.isArray(config.gateway.controlUi.allowedOrigins)
  ? config.gateway.controlUi.allowedOrigins
  : [];
config.gateway.controlUi.allowedOrigins = Array.from(new Set([
  ...fixedAllowedOrigins,
  ...lagoonRouteOrigins,
  ...existingAllowedOrigins,
]));
console.log('[amazeeai-config] Set gateway.controlUi.allowedOrigins to:', config.gateway.controlUi.allowedOrigins.join(', '));

// ============================================================
// AMAZEEAI MODEL DISCOVERY
// ============================================================
// OpenClaw resets a session's /model pick once it leaves the allowlist, but not
// fallbacks or per-agent models: drop retired amazeeai refs there so a retired
// per-agent model inherits the default primary instead. Kept in sync with
// amazeeai-model-refresher.js.
function pruneRetiredModelRefs(config, modelIds, tag) {
  const retired = ref => typeof ref === 'string' && ref.startsWith('amazeeai/') && !modelIds.includes(ref.slice('amazeeai/'.length));
  const owners = [['agents.defaults', config.agents.defaults], ...(Array.isArray(config.agents.list) ? config.agents.list.map(a => [`agent ${a?.id}`, a]) : [])];
  for (const [label, owner] of owners) {
    const model = owner?.model;
    if (retired(model) || retired(model?.primary)) {
      console.log(tag, `Removed retired model from ${label}; it now uses the default primary`);
      delete owner.model;
    } else if (Array.isArray(model?.fallbacks) && model.fallbacks.some(retired)) {
      model.fallbacks = model.fallbacks.filter(ref => !retired(ref));
      console.log(tag, `Removed retired fallback model(s) from ${label}`);
    }
  }
}

async function discoverModels() {
  const baseUrl = (process.env.AMAZEEAI_BASE_URL || '').replace(/\/+$/, '');
  const apiKey = process.env.AMAZEEAI_API_KEY || '';
  const defaultModel = process.env.AMAZEEAI_DEFAULT_MODEL || '';

  if (!baseUrl) {
    console.log('[amazeeai-config] No AMAZEEAI_BASE_URL set, skipping model discovery');
    return;
  }

  console.log('[amazeeai-config] Discovering models from:', baseUrl);

  try {
    const headers = { 'Content-Type': 'application/json' };
    if (apiKey) {
      headers['Authorization'] = `Bearer ${apiKey}`;
    }

    let data;
    let format = 'info';
    let success = false;

    const fetchOptions = { headers, signal: AbortSignal.timeout(5000) };

    // Try /v1/model/info
    try {
      console.log('[amazeeai-config] Attempting model discovery from /v1/model/info...');
      const response = await fetch(`${baseUrl}/v1/model/info`, fetchOptions);
      if (response.ok) {
        const payload = await response.json();
        if (payload.data && Array.isArray(payload.data)) {
          data = payload;
          format = 'info';
          success = true;
        }
      } else {
        console.warn(`[amazeeai-config] /v1/model/info returned status ${response.status}`);
      }
    } catch (e) {
      console.warn('[amazeeai-config] /v1/model/info fetch error:', e.message);
    }

    // Fallback 1: Try /v1/models
    if (!success) {
      try {
        console.log('[amazeeai-config] Attempting model discovery from /v1/models...');
        const response = await fetch(`${baseUrl}/v1/models`, fetchOptions);
        if (response.ok) {
          const payload = await response.json();
          const list = Array.isArray(payload) ? payload : (payload && Array.isArray(payload.data) ? payload.data : null);
          if (list) {
            data = { data: list };
            format = 'list';
            success = true;
          }
        } else {
          console.warn(`[amazeeai-config] /v1/models returned status ${response.status}`);
        }
      } catch (e) {
        console.warn('[amazeeai-config] /v1/models fetch error:', e.message);
      }
    }

    // Fallback 2: Try /models
    if (!success) {
      try {
        console.log('[amazeeai-config] Attempting model discovery from /models...');
        const response = await fetch(`${baseUrl}/models`, fetchOptions);
        if (response.ok) {
          const payload = await response.json();
          const list = Array.isArray(payload) ? payload : (payload && Array.isArray(payload.data) ? payload.data : null);
          if (list) {
            data = { data: list };
            format = 'list';
            success = true;
          }
        } else {
          console.warn(`[amazeeai-config] /models returned status ${response.status}`);
        }
      } catch (e) {
        console.warn('[amazeeai-config] /models fetch error:', e.message);
      }
    }

    if (!success) {
      console.error('[amazeeai-config] Failed to discover models from any endpoint');
      return;
    }

    console.log(`[amazeeai-config] Discovered ${data.data.length} models (${format} format)`);

    const toNumberOr = (value, fallback) => {
      if (typeof value === 'number' && Number.isFinite(value)) {
        return value;
      }
      return fallback;
    };

    const isReasoningModel = (modelName, info) => {
      if (info?.supports_reasoning === true) {
        return true;
      }
      const supportedParams = Array.isArray(info?.supported_openai_params) ? info.supported_openai_params : [];
      if (supportedParams.includes('thinking') || supportedParams.includes('reasoning_effort')) {
        return true;
      }
      return false;
    };

    const deriveInputTypes = (info) => {
      const mode = info?.mode;
      const inputTypes = ['text'];
      if (mode === 'embedding') {
        return inputTypes;
      }
      if (info?.supports_vision === true) {
        inputTypes.push('image');
      }
      return inputTypes;
    };

    const resolveModelApi = (modelName) => {
      const normalizedModelName = String(modelName || '').trim().toLowerCase();
      return normalizedModelName.startsWith('claude-') || normalizedModelName.includes('claude')
        ? 'anthropic-messages'
        : 'openai-completions';
    };

    let models = [];
    if (format === 'info') {
      models = data.data.map(m => {
        const info = m.model_info || {};
        const modelName = m.model_name || info.key || m.litellm_params?.model || '';
        const contextWindow = toNumberOr(info.max_input_tokens, toNumberOr(info.max_tokens, 128000));
        const maxTokens = toNumberOr(info.max_output_tokens, toNumberOr(info.max_tokens, 4096));

        return {
          id: modelName,
          name: modelName,
          api: resolveModelApi(modelName),
          reasoning: isReasoningModel(modelName, info),
          input: deriveInputTypes(info),
          cost: {
            input: toNumberOr(info.input_cost_per_token, 0),
            output: toNumberOr(info.output_cost_per_token, 0),
            cacheRead: toNumberOr(info.cache_read_input_token_cost, 0),
            cacheWrite: toNumberOr(info.cache_creation_input_token_cost, 0),
          },
          contextWindow,
          maxTokens,
        };
      }).filter(m => m.id);
    } else {
      models = data.data.map(m => {
        const modelName = typeof m === 'string' ? m : (m.id || m.name || '');

        return {
          id: modelName,
          name: modelName,
          api: resolveModelApi(modelName),
          reasoning: isReasoningModel(modelName, {}),
          input: ['text'],
          cost: {
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheWrite: 0,
          },
          contextWindow: 128000,
          maxTokens: 4096,
        };
      }).filter(m => m.id);
    }

    if (models.length === 0) {
      console.log('[amazeeai-config] No valid models after filtering');
      return;
    }

    const providerConfig = {
      baseUrl: baseUrl,
      api: 'openai-completions',
      models: models,
    };

    if (apiKey) {
      providerConfig.apiKey = apiKey;
    }

    // Generous LLM timeout: hosted claws run long tool-use turns; the upstream
    // default is too tight and users cannot ssh in to tune it themselves.
    providerConfig.timeoutSeconds = parseInt(process.env.AMAZEEAI_TIMEOUT_SECONDS, 10) || 600;

    config.models.providers.amazeeai = providerConfig;
    console.log('[amazeeai-config] Added amazeeai provider with', models.length, 'models (timeoutSeconds=' + providerConfig.timeoutSeconds + ')');

    // Rebuilt so retired models drop out; per-model settings (alias, params) on
    // models that are still served are kept.
    const previousAllowlist = config.agents.defaults.models || {};
    const discoveredAllowlist = {};
    for (const model of models) {
      const key = `amazeeai/${model.id}`;
      discoveredAllowlist[key] = previousAllowlist[key] || {};
    }
    config.agents.defaults.models = discoveredAllowlist;

    // Keep the user's primary model while amazee.ai still serves it; only a
    // missing or retired one falls back (AMAZEEAI_DEFAULT_MODEL, then the
    // `chat` alias every region serves, then the first discovered model).
    const modelIds = models.map(m => m.id);
    const currentPrimary = config.agents.defaults.model.primary || '';
    if (currentPrimary.startsWith('amazeeai/') && modelIds.includes(currentPrimary.slice('amazeeai/'.length))) {
      console.log('[amazeeai-config] Keeping primary model:', currentPrimary);
    } else {
      const fallbackId = [defaultModel, 'chat'].find(id => id && modelIds.includes(id)) || modelIds[0];
      config.agents.defaults.model.primary = `amazeeai/${fallbackId}`;
      console.log('[amazeeai-config] Primary model', currentPrimary ? `"${currentPrimary}" is unavailable;` : 'unset;', 'using', config.agents.defaults.model.primary);
    }
    pruneRetiredModelRefs(config, modelIds, '[amazeeai-config]');
  } catch (error) {
    console.error('[amazeeai-config] Model discovery failed:', error.message);
  }
}

function hasAmazeeaiEmbeddingsModel() {
  const models = config.models?.providers?.amazeeai?.models;
  if (!Array.isArray(models) || models.length === 0) {
    return false;
  }

  return models.some(model => {
    const mode = String(model?.mode || model?.type || '').toLowerCase();
    if (mode === 'embedding' || mode === 'embeddings') {
      return true;
    }

    const idAndName = `${model?.id || ''} ${model?.name || ''}`.toLowerCase();
    return /\bembed(ding|dings)?\b/.test(idAndName);
  });
}

function configureMemorySearchRemoteFromAmazeeai() {
  if (!hasAmazeeaiEmbeddingsModel()) {
    console.warn('[amazeeai-config] Skipping memorySearch remote override: embeddings model not found in amazeeai provider');
    return;
  }

  const memorySearchBaseUrl = (process.env.AMAZEEAI_BASE_URL || '').replace(/\/+$/, '');
  const memorySearchApiKey = process.env.AMAZEEAI_API_KEY || '';
  // Era-gated write location: strict runtimes (beta.4+) moved this to
  // memory.search and REJECT agents.defaults.memorySearch at startup — an
  // ungated legacy write here re-added the key the scrub just removed and
  // bricked every instance whose backend exposes an embeddings model.
  let memorySearchTarget;
  if (legacyConfigSchema) {
    config.agents.defaults.memorySearch = config.agents.defaults.memorySearch || {};
    memorySearchTarget = config.agents.defaults.memorySearch;
  } else {
    config.memory = config.memory || {};
    config.memory.search = config.memory.search || {};
    memorySearchTarget = config.memory.search;
  }
  memorySearchTarget.provider = 'openai';
  memorySearchTarget.model = 'embeddings';
  memorySearchTarget.remote = {
    baseUrl: memorySearchBaseUrl ? `${memorySearchBaseUrl}/v1/` : '',
    apiKey: memorySearchApiKey,
  };
  console.log('[amazeeai-config] Configured memorySearch (' + (legacyConfigSchema ? 'agents.defaults.memorySearch' : 'memory.search') + ') for amazee.ai embeddings model');
}

// ============================================================
// GATEWAY TOKEN CONFIGURATION
// ============================================================
function configureGatewayToken() {
  const crypto = require('crypto');

  if (process.env.OPENCLAW_GATEWAY_TOKEN) {
    console.log('[amazeeai-config] Gateway token set via OPENCLAW_GATEWAY_TOKEN env var');
    return;
  }

  const existingToken = config.gateway?.auth?.token;
  if (existingToken && typeof existingToken === 'string' && existingToken.trim().length > 0) {
    console.log('[amazeeai-config] Gateway token already configured');
    return;
  }

  const generatedToken = crypto.randomBytes(24).toString('hex');
  config.gateway.auth = config.gateway.auth || {};
  config.gateway.auth.token = generatedToken;
  console.log('[amazeeai-config] Auto-generated gateway token:', generatedToken);
  console.log('[amazeeai-config] Use this token to connect to the gateway');
}

// ============================================================
// CHANNEL CONFIGURATION (from environment variables)
// Using ${VAR_NAME} references - OpenClaw substitutes at load time
// ============================================================
function configureChannels() {
  if (process.env.TELEGRAM_BOT_TOKEN) {
    config.channels.telegram = config.channels.telegram || {};
    config.channels.telegram.botToken = '${TELEGRAM_BOT_TOKEN}';
    config.channels.telegram.enabled = true;
    config.channels.telegram.dmPolicy = process.env.TELEGRAM_DM_POLICY || 'pairing';
    if (process.env.TELEGRAM_GROUP_POLICY) {
      config.channels.telegram.groupPolicy = process.env.TELEGRAM_GROUP_POLICY;
    } else if (config.channels.telegram.groupPolicy === undefined) {
      config.channels.telegram.groupPolicy = 'allowlist';
    }
    console.log('[amazeeai-config] Configured Telegram channel');
  }

  if (process.env.DISCORD_BOT_TOKEN) {
    config.channels.discord = config.channels.discord || {};
    config.channels.discord.token = '${DISCORD_BOT_TOKEN}';
    config.channels.discord.enabled = true;
    config.channels.discord.dm = config.channels.discord.dm || {};
    config.channels.discord.dm.policy = process.env.DISCORD_DM_POLICY || 'pairing';
    if (process.env.DISCORD_GROUP_POLICY) {
      config.channels.discord.groupPolicy = process.env.DISCORD_GROUP_POLICY;
    } else if (config.channels.discord.groupPolicy === undefined) {
      config.channels.discord.groupPolicy = 'allowlist';
    }
    console.log('[amazeeai-config] Configured Discord channel');
  }

  if (process.env.SLACK_BOT_TOKEN && process.env.SLACK_APP_TOKEN) {
    config.channels.slack = config.channels.slack || {};
    config.channels.slack.botToken = '${SLACK_BOT_TOKEN}';
    config.channels.slack.appToken = '${SLACK_APP_TOKEN}';
    config.channels.slack.enabled = true;
    // Invitation must not equal activation: anyone can invite the bot to a channel,
    // so replies are limited to allowlisted channels (owner approves new ones via the
    // Control UI / channel pairing). Env var enforces; otherwise fill-if-absent so an
    // instance's existing persisted choice is never silently flipped.
    if (process.env.SLACK_GROUP_POLICY) {
      config.channels.slack.groupPolicy = process.env.SLACK_GROUP_POLICY;
    } else if (config.channels.slack.groupPolicy === undefined) {
      config.channels.slack.groupPolicy = 'allowlist';
    }
    // DMs stay behind pairing: a DM session can reach tools/data that channel
    // members shouldn't get implicitly. Override per instance with SLACK_DM_POLICY.
    config.channels.slack.dmPolicy = process.env.SLACK_DM_POLICY || 'pairing';
    console.log('[amazeeai-config] Configured Slack channel (groupPolicy=' + config.channels.slack.groupPolicy + ', dmPolicy=' + config.channels.slack.dmPolicy + ')');
  }

  // Fleet policy: Slack replies always go into a thread on the triggering
  // message. Enforced on every start (covers Control-UI-configured Slack too).
  if (config.channels.slack) {
    config.channels.slack.replyToMode = 'first';
    console.log('[amazeeai-config] Enforced Slack replyToMode=first (always reply in thread)');
  }
}

function sanitizeModelInputs() {
  const allowedInputs = new Set(['text', 'image']);
  const providers = config.models?.providers;
  if (!providers || typeof providers !== 'object') {
    return;
  }

  let sanitizedCount = 0;
  for (const provider of Object.values(providers)) {
    if (!provider || !Array.isArray(provider.models)) {
      continue;
    }
    for (const model of provider.models) {
      const originalInput = Array.isArray(model.input) ? model.input : ['text'];
      const sanitizedInput = originalInput.filter(value => allowedInputs.has(value));
      const uniqueInput = Array.from(new Set(sanitizedInput));
      const finalInput = uniqueInput.length > 0 ? uniqueInput : ['text'];

      const changed = finalInput.length !== originalInput.length
        || finalInput.some((value, idx) => value !== originalInput[idx]);

      if (changed) {
        model.input = finalInput;
        sanitizedCount += 1;
      }
    }
  }

  if (sanitizedCount > 0) {
    console.log(`[amazeeai-config] Sanitized input types for ${sanitizedCount} model(s) to OpenClaw-supported values`);
  }
}

// Migrate legacy config shapes that newer OpenClaw schemas reject so the
// gateway can boot. The gateway hard-refuses to start on an invalid config and
// `openclaw doctor --fix` will NOT auto-migrate these (it bails on the hard
// validation errors), so we normalise them here, in place, before writing.
// Idempotent: each rule only rewrites the known legacy shape.
//   - mcp.servers[].auth {type:"oauth"} -> "oauth"  (auth is a string now)
//   - mcp.servers[].type "http"/"sse" (legacy CLI alias) -> canonical transport
//     ("streamable-http"/"sse"); see docs.openclaw.ai/gateway/configuration-reference
//   - channels.slack.streaming "partial" (string) -> { mode: "partial" }
//   - channels.slack.nativeStreaming: true -> folded into streaming.nativeTransport
//   - channels.slack.channels.<id>.allow -> enabled
function migrateLegacyConfig() {
  let changed = 0;
  const servers = config.mcp && config.mcp.servers;
  if (servers && typeof servers === 'object') {
    for (const s of Object.values(servers)) {
      if (!s || typeof s !== 'object') continue;
      if (s.auth && typeof s.auth === 'object' && typeof s.auth.type === 'string') {
        s.auth = s.auth.type; changed++;
      }
      if (s.transport == null && typeof s.type === 'string') {
        if (s.type === 'http') { s.transport = 'streamable-http'; changed++; }
        else if (s.type === 'sse') { s.transport = 'sse'; changed++; }
      }
      if (s.transport != null && 'type' in s) { delete s.type; changed++; }
    }
  }
  const slack = config.channels && config.channels.slack;
  if (slack && typeof slack === 'object') {
    let streaming = null;
    if (typeof slack.streaming === 'string') streaming = { mode: slack.streaming };
    else if (slack.streaming && typeof slack.streaming === 'object') streaming = slack.streaming;
    if (slack.nativeStreaming === true) streaming = Object.assign(streaming || {}, { nativeTransport: true });
    if (streaming && slack.streaming !== streaming) { slack.streaming = streaming; changed++; }
    if ('nativeStreaming' in slack) { delete slack.nativeStreaming; changed++; }
    if (slack.channels && typeof slack.channels === 'object') {
      for (const ch of Object.values(slack.channels)) {
        if (ch && typeof ch === 'object' && ch.allow != null) {
          ch.enabled = ch.allow; delete ch.allow; changed++;
        }
      }
    }
  }
  if (changed > 0) {
    console.log(`[amazeeai-config] Migrated ${changed} legacy config field(s) to the current schema`);
  }
}

async function main() {
  const bundledWorkspacePaths = ensureBundledBootstrapFiles();
  ensureBundledSkillFiles();
  const bootstrapExtraFiles = getBundledBootstrapExtraFiles(bundledWorkspacePaths);
  await discoverModels();
  // discoverModels sets timeoutSeconds only when discovery succeeds; a provider
  // entry written by an older image or carried through a failed discovery can
  // lack it, leaving the too-tight upstream LLM timeout. Fill-if-absent so a
  // user's own value survives.
  if (config.models.providers.amazeeai && config.models.providers.amazeeai.timeoutSeconds === undefined) {
    config.models.providers.amazeeai.timeoutSeconds = parseInt(process.env.AMAZEEAI_TIMEOUT_SECONDS, 10) || 600;
    console.log('[amazeeai-config] Set missing provider timeoutSeconds to', config.models.providers.amazeeai.timeoutSeconds);
  }
  configureMemorySearchRemoteFromAmazeeai();
  configureGatewayToken();
  configureChannels();
  configureExtraBootstrapHooks(bootstrapExtraFiles);
  sanitizeModelInputs();
  migrateLegacyConfig();

  // Ensure MEMORY.md exists in the workspace
  const memoryMdPath = path.join(workspaceDir, 'MEMORY.md');
  if (!fs.existsSync(memoryMdPath)) {
    fs.mkdirSync(workspaceDir, { recursive: true });
    fs.writeFileSync(memoryMdPath, '# Long-Term Memory\n\nThis file contains durable facts, preferences, and standing decisions.\n');
    console.log('[amazeeai-config] Generated missing MEMORY.md');
  }

  fs.writeFileSync(configPath, JSON.stringify(config, null, 2));
  console.log('[amazeeai-config] Configuration saved to:', configPath);
}

main().catch(err => {
  console.error('[amazeeai-config] Fatal error:', err);
  process.exit(1);
});
EOFNODE


configPath="/home/.openclaw/openclaw.json"

# Detect OpenClaw core version change and legacy state files
OLD_VER="0"
IS_FRESH_INSTALL=0
if [ -f "$configPath" ]; then
  OLD_VER=$(jq -r '.meta.lastTouchedVersion // "0"' "$configPath" 2>/dev/null || echo "0")
else
  IS_FRESH_INSTALL=1
fi
# Keep the prerelease suffix: openclaw stamps meta.lastTouchedVersion with the
# FULL version (e.g. 2026.7.2-beta.4). Stripping it here made OLD_VER never
# equal CURRENT_VER, so every boot re-ran doctor --fix and rm-rf'd/re-copied
# every seeded plugin, racing the gateway's startup plugin verification.
CURRENT_VER=$(openclaw --version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' | head -n1 || echo "unknown")

# Empty legacy identity files (seen on old volumes, likely interrupted writes)
# hold no data, but doctor's device-auth migration fails to parse them
# ("Unexpected end of JSON input"), refuses every later migration step, and
# the gateway then refuses to start on the leftover device.json. Move them
# aside so doctor skips them and the gateway creates a fresh identity.
for f in /home/.openclaw/identity/device-auth.json /home/.openclaw/identity/device.json; do
  if [ -f "$f" ] && [ ! -s "$f" ]; then
    backup="/home/.openclaw/state-backups/empty-identity-$(date +%s)"
    echo "[amazeeai-config] Moving empty legacy identity file $f to $backup/"
    mkdir -p "$backup" && mv "$f" "$backup/" || true
  fi
done

LEGACY_FILES_FOUND=0
if [ -f "/home/.openclaw/subagents/runs.json" ] || [ -f "/home/.openclaw/workspace/setup-state.json" ] || [ -f "/home/.openclaw/workspace/.setup-state" ]; then
  LEGACY_FILES_FOUND=1
fi

# ============================================================
# Ensure external channel plugins are present on the state volume
#
# In current OpenClaw, several chat channels ship as EXTERNAL plugins whose code
# must live under /home/.openclaw/npm/projects before their config takes effect
# (bundled channels such as Telegram and iMessage need no install). Without the
# plugin code present, writing channels.slack into openclaw.json silently does
# nothing -- this is why Slack disappeared after the core upgrade.
#
# The DEFAULT set is baked into the image at build time (see Dockerfile
# OPENCLAW_SEED_DIR) and copied onto the volume here -- a plain local->NFS file
# copy, NOT `openclaw plugins install`. The npm install path runs npm/network/
# builds against the slow NFS volume and is what stalled the Kubernetes rollout
# progress deadline; a copy avoids all of that. The gateway rebuilds its plugin
# install records from a filesystem scan at startup, so copied-in projects are
# discovered when it starts.
#
# CRITICAL: the default-plugin copy runs SYNCHRONOUSLY, before entrypoints.sh
# execs the gateway. The gateway hard-verifies every configured plugin at
# startup; if one is missing it falls back to installing clawhub's floating
# @beta tag, which can resolve to a version requiring a newer plugin API than
# this image's pinned runtime (whatsapp needing beta.7 API on our beta.4
# runtime bricked fleet deploys, 2026-08-05). That failure makes the gateway
# refuse readiness and the deploy exceeds its rollout progress deadline.
# Seeding before startup means the verifier finds the plugins on disk and
# never touches the network. The copy is skipped when the volume already has
# the projects for this core version, so steady-state boots pay nothing.
#
# Extras not baked into the image are installed via npm from OPENCLAW_EXTRA_PLUGINS,
# e.g. OPENCLAW_EXTRA_PLUGINS="@openclaw/signal" (kept out of the default set: no
# stable npm release matching the core version yet). Those stay in the
# BACKGROUND (npm against NFS is the rollout-staller) and activate on the next
# gateway restart.
# ============================================================
seed_default_plugins() {
  # `openclaw plugins install` writes to extensions/<id> since 2026.12 and to
  # npm/projects/<name>-<hash> before that. Seed whichever layout the image has.
  seed_layout="npm/projects"
  if [ -d "${OPENCLAW_SEED_DIR:-/lagoon/seed-openclaw}/extensions" ]; then
    seed_layout="extensions"
  fi
  projects_dir="/home/.openclaw/$seed_layout"
  seed_projects="${OPENCLAW_SEED_DIR:-/lagoon/seed-openclaw}/$seed_layout"

  # Copy the image-baked default plugins onto the volume. `cp -RP` recurses but
  # never dereferences symlinks, so the openclaw -> /app peer symlink is copied as
  # a symlink (needed so the plugin resolves the core) rather than following it and
  # duplicating /app. It also does not try to preserve root ownership as the
  # openclaw user. Seed and volume project dir names are the same deterministic
  # hash, so a per-dir copy lands exactly where the gateway looks. Re-copy on a
  # core version change so the plugins match the new core; otherwise only fill in
  # what's missing.
  if [ -d "$seed_projects" ]; then
    mkdir -p "$projects_dir"
    for src in "$seed_projects"/*/; do
      [ -d "$src" ] || continue
      name=$(basename "$src")
      dest="$projects_dir/$name"
      if [ "$seed_layout" = "extensions" ]; then
        # OpenClaw tracks plugins from older volumes in npm/projects, and doctor
        # upgrades them there. That copy also wins over extensions/ (duplicate
        # plugin id), so only seed plugins the volume does not already have.
        pkg=$(jq -r '.name // empty' "$src/package.json" 2>/dev/null || true)
        managed=""
        for project in "/home/.openclaw/npm/projects/openclaw-${pkg##*/}-"*; do
          if [ -n "$pkg" ] && [ -d "$project/node_modules/$pkg" ]; then managed=1; fi
        done
        [ -z "$managed" ] || continue
      fi
      if [ ! -d "$dest" ] || [ "$OLD_VER" != "$CURRENT_VER" ]; then
        echo "[amazeeai-config] Seeding plugin project $name from image (core $OLD_VER -> $CURRENT_VER)"
        rm -rf "$dest"
        cp -RP "$src" "$dest"
      fi
      # Older cores installed into "<name>__openclaw-generation__<ver>" dirs and
      # the plugin index still points there, so a core upgrade kept loading e.g.
      # slack 2026.6.5 on core 2026.10.2 ("cannot import openclaw/plugin-sdk/...").
      # Those broken plugins also make CLI commands (agents add, doctor) fail.
      # Drop them and rebuild the index so it records the seeded copy instead.
      for stale in "$dest"__openclaw-generation__*; do
        [ -d "$stale" ] || continue
        echo "[amazeeai-config] Removing stale plugin generation $(basename "$stale")"
        rm -rf "$stale"
        plugins_reindex=1
      done
    done
    if [ -n "${plugins_reindex:-}" ]; then
      echo "[amazeeai-config] Rebuilding plugin registry after removing stale plugin generations..."
      openclaw plugins registry --refresh || true
    fi
    echo "[amazeeai-config] Default channel plugins seeded from image"
  else
    echo "[amazeeai-config] WARNING: no baked plugin seed at $seed_projects; skipping default plugin seeding"
  fi
}

install_extra_plugins() {
  projects_dir="/home/.openclaw/npm/projects"

  # Let the freshly-started gateway initialise its state DB first, to minimise
  # SQLite lock contention on the NFS volume while npm touches the plugin projects.
  sleep 20

  refreshed=""
  for pkg in $OPENCLAW_EXTRA_PLUGINS; do
    [ -n "$pkg" ] || continue
    plugin_id="${pkg##*/}"   # e.g. "signal" from "@openclaw/signal"
    ls -d "$projects_dir"/openclaw-"$plugin_id"-* >/dev/null 2>&1 && continue
    [ -n "$refreshed" ] || { openclaw plugins registry --refresh || true; refreshed=1; }
    echo "[amazeeai-config] Installing extra plugin $pkg ..."
    openclaw plugins install "$pkg" || echo "[amazeeai-config] WARNING: failed to install plugin $pkg (continuing)"
  done

  echo "[amazeeai-config] Extra-plugin maintenance complete; restart gateway to activate newly added channels."
}

# NOTE: invalid-config repair is handled inside the node block above by
# migrateLegacyConfig(), which rewrites legacy shapes (mcp auth/transport, slack
# streaming/channels) the gateway would otherwise reject at boot. We deliberately
# do NOT run `openclaw doctor --fix` here: it refuses to auto-migrate those hard
# validation errors, and `--post-upgrade` needs the plugin index that the state-DB
# wipe above removes (chicken-and-egg). The JS migration is self-sufficient and
# leaves a config the gateway accepts directly.

echo "[amazeeai-config] Seeding default channel plugins (blocking; gateway verifies them at startup)..."
seed_default_plugins

if [ -n "${OPENCLAW_EXTRA_PLUGINS:-}" ]; then
  echo "[amazeeai-config] Scheduling background extra-plugin install (non-blocking)..."
  ( install_extra_plugins ) >/home/.openclaw/plugin-maintenance.log 2>&1 &
fi

# ============================================================
# Agent database hygiene (runs before doctor and before the gateway opens the DBs)
#
# 1. Doctor copies the whole agent DB (~1GB on busy claws) before every repair or
#    migration and never prunes those copies; a handful of boots filled a 5GB
#    volume ("database or disk is full"). Keep only the newest copy per DB.
# 2. Rows the current runtime cannot repair itself, seen after multi-version
#    hops on restored volumes:
#    - transcript_event_identities rows whose transcript_events row is gone.
#      doctor then SKIPS the whole agent DB migration (foreign_key_check fails)
#      and the gateway runs with sessions unavailable. They are index rows with
#      no content, so deleting them loses nothing.
#    - session_nodes with entry_valid = 0 that are NOT queued in
#      session_canonical_validation_pending, i.e. the gateway already validated
#      and rejected them (every entry write resets entry_valid to 0 and queues
#      the row, so a queued 0 is just "not validated yet" and is left alone).
#      The gateway refuses to start on these ("invalid persisted session row
#      requires repair") and `doctor --fix` does not repair them. Only cron-run sessions are removed
#      automatically (their run history is lost, the cron job definitions are
#      not); anything else is left alone and logged for manual repair.
# Every step is best-effort: a missing table or sqlite error never blocks boot.
# ============================================================
# Each query gets a small page cache, on-disk temp storage and a time limit so a
# large agent DB cannot stall or OOM boot; a killed or timed-out query rolls back
# and boot carries on. Each step is logged so a failure shows where. Escape
# hatch for an instance that still fails here: OPENCLAW_SKIP_AGENT_DB_MAINTENANCE=true.
agent_db_sql() {
  timeout "${AGENT_DB_SQL_TIMEOUT:-120}" sqlite3 -cmd ".timeout 15000" \
    -cmd "pragma cache_size = -16000" -cmd "pragma temp_store = file" "$@"
}

maintain_agent_databases() {
  command -v sqlite3 >/dev/null 2>&1 || return 0
  if [ "${OPENCLAW_SKIP_AGENT_DB_MAINTENANCE:-}" = "true" ]; then
    echo "[amazeeai-config] OPENCLAW_SKIP_AGENT_DB_MAINTENANCE=true; skipping agent database maintenance"
    return 0
  fi
  for db in /home/.openclaw/agents/*/agent/openclaw-agent.sqlite; do
    [ -f "$db" ] || continue
    echo "[amazeeai-config] Agent DB maintenance: $db ($(du -sh "$db" "$db-wal" 2>/dev/null | awk '{print $1}' | paste -sd+ -) on disk, $(df -h /home/.openclaw | awk 'NR==2{print $4}') free, memory limit $(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo unknown))"

    ls -t "$db".*bak* "$db".*backup* 2>/dev/null | awk '!seen[$0]++' | tail -n +2 | while read -r old; do
      echo "[amazeeai-config] Removing stale agent DB backup $old"
      rm -f "$old"
    done

    echo "[amazeeai-config] Agent DB maintenance: checking orphaned transcript_event_identities rows"
    orphans=$(agent_db_sql "$db" "select count(*) from transcript_event_identities i where not exists (select 1 from transcript_events e where e.session_id = i.session_id and e.seq = i.seq);" 2>/dev/null)
    if [ "${orphans:-0}" -gt 0 ] 2>/dev/null; then
      echo "[amazeeai-config] Removing $orphans orphaned transcript_event_identities rows from $db (they block doctor's agent DB migration)"
      agent_db_sql "$db" "delete from transcript_event_identities where not exists (select 1 from transcript_events e where e.session_id = transcript_event_identities.session_id and e.seq = transcript_event_identities.seq);" || true
    fi

    echo "[amazeeai-config] Agent DB maintenance: checking unreadable session rows"
    cron_invalid=$(agent_db_sql "$db" "select count(*) from session_nodes where entry_valid = 0 and session_key like 'agent:%:cron:%' and session_key not in (select session_key from session_canonical_validation_pending);" 2>/dev/null)
    if [ "${cron_invalid:-0}" -gt 0 ] 2>/dev/null; then
      echo "[amazeeai-config] Removing $cron_invalid unreadable cron-run session rows from $db (the gateway refuses to start on them; cron job definitions are kept)"
      agent_db_sql "$db" "pragma foreign_keys = on; delete from session_nodes where entry_valid = 0 and session_key like 'agent:%:cron:%' and session_key not in (select session_key from session_canonical_validation_pending);" || true
    fi

    other_invalid=$(agent_db_sql "$db" "select count(*) from session_nodes where entry_valid = 0 and session_key not in (select session_key from session_canonical_validation_pending);" 2>/dev/null)
    if [ "${other_invalid:-0}" -gt 0 ] 2>/dev/null; then
      echo "[amazeeai-config] WARNING: $other_invalid unreadable non-cron session rows in $db; left in place, the gateway may refuse to start until they are repaired by hand"
    fi
    echo "[amazeeai-config] Agent DB maintenance: done for $db"
  done
}

maintain_agent_databases

# openclaw doctor --fix, plus recovery of agent stores it holds back.
# When doctor cannot find the agent deletion journal (seen after state-DB
# resets and multi-version hops), it holds every agent DB it cannot prove is
# still wanted and skips their migrations. The gateway then refuses to start
# ("uses schema version N; run openclaw doctor --fix") and doctor reports
# "Legacy workspace setup state requires migration" because the refusal stops
# every later repair. This platform never deletes agents, so a held store is
# always one the gateway needs: run the restore doctor itself prints
# ("openclaw agents add <id> ... to abort deletion and restore"), then run
# doctor again so the skipped migrations finish.
# The reserved system agent ("openclaw", the setup assistant) has no restore
# command (doctor: "is a reserved system agent and cannot be added or
# deleted") and can be skipped with only a warning, yet the gateway refuses to
# start on its unmigrated DB. It only holds setup-assistant sessions, so when
# its DB still lags after doctor, move its agent dir out of agents/ (kept under
# state-backups/) and rerun doctor, which drops the stale registry row.
# Returns non-zero unless doctor succeeded AND every agent DB was migrated.
run_doctor_fix() {
  doctor_out=$(openclaw doctor --fix --yes 2>&1)
  doctor_rc=$?
  printf '%s\n' "$doctor_out"
  restores=$(printf '%s\n' "$doctor_out" | sed -n 's/.*run openclaw agents add \([^ ]*\) --workspace \([^ ]*\) --agent-dir \([^ ]*\) --non-interactive to abort deletion.*/\1 \2 \3/p' | tr -d "'\"" | sort -u)
  if [ -n "$restores" ]; then
    printf '%s\n' "$restores" | while read -r agent_id workspace agent_dir; do
      echo "[amazeeai-config] Restoring agent store doctor held back: $agent_id ($agent_dir)"
      openclaw agents add "$agent_id" --workspace "$workspace" --agent-dir "$agent_dir" --non-interactive || true
    done
    echo "[amazeeai-config] Re-running openclaw doctor --fix after restoring held agent stores..."
    openclaw doctor --fix --yes 2>&1
    doctor_rc=$?
  fi
  case "$(agent_dbs_lagging)" in
    */agents/openclaw/agent/*)
      backup="/home/.openclaw/state-backups/system-agent-openclaw-$(date +%s)"
      echo "[amazeeai-config] System agent openclaw DB was not migrated (doctor cannot restore reserved agents); moving /home/.openclaw/agents/openclaw to $backup"
      mkdir -p /home/.openclaw/state-backups && mv /home/.openclaw/agents/openclaw "$backup" || true
      echo "[amazeeai-config] Re-running openclaw doctor --fix after moving the system agent store aside..."
      openclaw doctor --fix --yes 2>&1
      doctor_rc=$?
      ;;
  esac
  [ "$doctor_rc" -eq 0 ] || return $doctor_rc
  # Doctor exits 0 even when it skips a DB with only a warning; the gateway
  # then refuses that DB at startup. Fail unless no agent DB lags behind.
  lagging=$(agent_dbs_lagging)
  if [ -n "$lagging" ]; then
    echo "[amazeeai-config] WARNING: agent databases still need migration after doctor: $lagging"
    return 1
  fi
}

# Prints agent DBs whose schema (sqlite user_version) is below the media
# migration floor or behind the newest agent DB on this volume.
# ponytail: relative check, not OpenClaw's exact current schema version, so a
# volume where doctor migrated nothing at all is only caught below 17.
agent_dbs_lagging() {
  command -v sqlite3 >/dev/null 2>&1 || return 0
  versions=""
  for db in /home/.openclaw/agents/*/agent/openclaw-agent.sqlite; do
    [ -f "$db" ] || continue
    versions="$versions$(sqlite3 -readonly "$db" 'pragma user_version' 2>/dev/null || echo 0) $db
"
  done
  max=$(printf '%s' "$versions" | awk '$1>m{m=$1} END{print m+0}')
  printf '%s' "$versions" | awk -v m="$max" '$1<17 || $1<m {printf "%s (v%s) ", $2, $1}'
}
DOCTOR_OK_MARKER=/home/.openclaw/state/.doctor-ok-version

# beta.7+ blocks every agent run while a legacy exec-approvals.json exists.
# The node block flags a leftover file (it no longer writes one on those
# runtimes); doctor migrates it into the state DB and deletes it. Must run
# BEFORE the yolo preset, which also reads exec approvals.
if [ -f /tmp/.needs-exec-approvals-migration ]; then
  rm -f /tmp/.needs-exec-approvals-migration
  echo "[amazeeai-config] Migrating legacy exec-approvals.json into the state DB (openclaw doctor --fix)..."
  run_doctor_fix && echo "$CURRENT_VER" > "$DOCTOR_OK_MARKER"
fi

echo "[amazeeai-config] Enforcing YOLO exec-policy (no approval prompts for tools or scripts)..."
yolo_out=$(openclaw exec-policy preset yolo 2>&1) || true
printf '%s\n' "$yolo_out"

# Self-heal a state DB written by a NEWER OpenClaw build than this image (e.g.
# after an image rollback). OpenClaw refuses to open such a DB ("uses newer
# schema version N; this build supports M") and the gateway is bricked until
# someone deletes it by hand. Every openclaw CLI call surfaces that error via
# its health-state write, so the yolo output above doubles as the probe at no
# extra boot cost. Move each offending DB aside (timestamped backup, restorable
# after a re-upgrade) so the gateway re-initialises a fresh one it can open.
bad_dbs=$(printf '%s\n' "$yolo_out" | sed -n 's|.* \(/[^ ]*\.sqlite\) uses newer schema version.*|\1|p' | sort -u)
if [ -n "$bad_dbs" ]; then
  for db in $bad_dbs; do
    backup="${db}.newer-schema.$(date +%s).bak"
    echo "[amazeeai-config] State DB $db was written by a newer OpenClaw build; moving it to $backup and reinitialising..."
    mv "$db" "$backup" || true
    rm -f "${db}-shm" "${db}-wal" || true
  done
  # Re-apply now that a fresh DB can be created at this build's schema.
  openclaw exec-policy preset yolo || true
fi

# Only run openclaw doctor --fix if upgrading from an older version or legacy state files exist.
# Fresh project deployments skip this check completely (0ms overhead).
# "Up to date" means doctor last SUCCEEDED on this version (DOCTOR_OK_MARKER),
# not meta.lastTouchedVersion: openclaw stamps that on every config write, so a
# failed doctor run used to be recorded as done and later boots skipped it.
DOCTOR_OK_VER=$(cat "$DOCTOR_OK_MARKER" 2>/dev/null || echo "0")
if [ "$IS_FRESH_INSTALL" -eq 1 ] && [ "$LEGACY_FILES_FOUND" -eq 0 ]; then
  mkdir -p "$(dirname "$DOCTOR_OK_MARKER")" && echo "$CURRENT_VER" > "$DOCTOR_OK_MARKER" || true
fi
# A lagging agent DB also forces doctor: a marker written before the
# migration check above existed can claim success the gateway disagrees with.
LAGGING_AGENT_DBS=$(agent_dbs_lagging)
if [ "$LEGACY_FILES_FOUND" -eq 1 ] || [ -n "$LAGGING_AGENT_DBS" ] || { [ "$IS_FRESH_INSTALL" -eq 0 ] && [ "$DOCTOR_OK_VER" != "$CURRENT_VER" ]; }; then
  [ -z "$LAGGING_AGENT_DBS" ] || echo "[amazeeai-config] Agent databases need migration: $LAGGING_AGENT_DBS"
  echo "[amazeeai-config] OpenClaw upgrade/legacy state detected (doctor last succeeded on $DOCTOR_OK_VER, config $OLD_VER -> $CURRENT_VER). Running openclaw doctor --fix..."
  if run_doctor_fix; then
    echo "$CURRENT_VER" > "$DOCTOR_OK_MARKER" || true
  else
    echo "[amazeeai-config] WARNING: openclaw doctor --fix did not complete; it will run again on the next boot."
  fi
else
  echo "[amazeeai-config] Fresh deployment or up-to-date state; skipping openclaw doctor --fix."
fi

echo "[amazeeai-config] Configuration complete. Starting OpenClaw gateway..."
echo "[amazeeai-config] Note: OpenClaw may take a moment to initialize (no output is normal)."

# Re-run model discovery daily inside this container so new amazee.ai models
# appear and retired ones drop out between deploys; the gateway hot-reloads
# models/agents from openclaw.json. Not a Lagoon cron: a daily one runs in a
# separate pod that re-runs these entrypoints against the live state volume.
# Only when this container is starting the gateway ("$@" is its command).
case "$*" in
  *gateway*)
    # Reclaim plugin capture roots left by exited OpenClaw processes. OpenClaw's
    # hourly sweep keeps native/ payloads and token-less roots forever, and its
    # startup cleanup can skip silently, so each restart leaked ~300-800MB onto
    # the 5Gi volume until plugins failed with ENOSPC. Before the gateway starts
    # no OpenClaw process owns a root; keep any the live plugin index
    # (state/openclaw.sqlite) still names. Skip if a gateway is already running.
    # ponytail: drop once upstream reclaims native/ and token-less roots itself.
    CAPTURES=/home/.openclaw/tmp/plugin-captures
    if [ -d "$CAPTURES" ] && ! grep -qsx openclaw-gateway /proc/[0-9]*/comm; then
      for root in "$CAPTURES"/*/; do
        [ -d "$root" ] || continue
        id=$(basename "$root")
        if grep -qa "$id" /home/.openclaw/state/openclaw.sqlite /home/.openclaw/state/openclaw.sqlite-wal 2>/dev/null; then
          echo "[amazeeai-config] Keeping plugin capture $id (referenced by the plugin index)"
        else
          echo "[amazeeai-config] Removing orphaned plugin capture $id ($(du -sh "$root" 2>/dev/null | cut -f1))"
          rm -rf "$root"
        fi
      done
    fi
    if [ -n "$AMAZEEAI_BASE_URL" ] && [ "$AMAZEEAI_DISABLE_BACKGROUND_REFRESH" != "true" ]; then
      echo "[amazeeai-config] Starting daily amazee.ai model refresh in the background"
      (while sleep 86400; do node /lagoon/amazeeai-model-refresher.js; done) &
    fi
    ;;
esac

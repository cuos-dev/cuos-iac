// SPDX-License-Identifier: Apache-2.0
// Fleet Agent MVP
import fs from 'fs';
import crypto from 'crypto';
import { WebSocket } from 'ws';
import net from 'net';

// ---- Configuration Loading ----
const SYSTEM_JSON = process.env.CUOS_SYSTEM_JSON || '/system.json';
function loadSystemConfig() {
  try {
    return JSON.parse(fs.readFileSync(SYSTEM_JSON, 'utf8'));
  } catch {
    return {}; // fallback
  }
}
let systemConfig = loadSystemConfig();

const fleetEnabled = systemConfig.enable_fleet ?? true;
if (!fleetEnabled) {
  console.log('Fleet disabled via system.json');
  process.exit(0);
}

const fleetServerUrl = systemConfig.fleet_server_url || process.env.FLEET_SERVER_URL;
const fleetSecret = systemConfig.fleet_secret || process.env.FLEET_SECRET || 'changeme';
const tags = systemConfig.fleet_tags || [];
// For the server to show. A token in it is none of its business.
const repoUrl = (systemConfig.iac_repo_url || '')
  .replace(/^([a-z+]+:\/\/).*\?.*@.*$/i, '$1<hidden>')
  .replace(/^([a-z+]+:\/\/)(?:.*@)?([^?]*).*$/i, '$1$2');
const repoBranch = systemConfig.iac_repo_branch || 'main';
const heartbeatIntervalSec = systemConfig.heartbeat_interval_sec || 30;

if (!fleetServerUrl) {
  console.error('No fleet_server_url configured');
  await new Promise((resolve)=>setTimeout(resolve, 3000*1000));
  process.exit(1);
}

// ---- UUID persistence ----
const UUID_FILE = process.env.FLEET_UUID_FILE || '/data/state_fleet_uuid';
let uuid;
try {
  if (fs.existsSync(UUID_FILE)) uuid = fs.readFileSync(UUID_FILE, 'utf8').trim();
} catch {}
if (!uuid) {
  uuid = systemConfig.fleet_uuid;
}
if (!uuid) {
  uuid = crypto.randomUUID();
  try { fs.writeFileSync(UUID_FILE, uuid); } catch {}
}

// ---- iacApi (Unix socket) ----
const SOCKET_PATH = process.env.IAC_SOCKET_PATH || '/socket/cuos-iac.sock';
function iacApi(app_command, data = {}) {
  return new Promise((resolve, reject) => {
    const client = net.createConnection(SOCKET_PATH);
    client.on('connect', () => {
      client.write(JSON.stringify({ app_command, ...data }) + '\n');
    });
    let response = '';
    client.on('data', chunk => { response += chunk.toString(); });
    client.on('end', () => {
      try { resolve(JSON.parse(response)); } catch { resolve(response.trim()); }
    });
    client.on('error', reject);
  });
}

// The secret is part of the path, and the configured URL can carry one too:
// only protocol and host may be logged.
const wsUrl = fleetServerUrl.replace(/\/$/, '') + `/ws/${fleetSecret}`;
let logUrl;
try {
  const { protocol, host } = new URL(wsUrl);
  logUrl = `${protocol}//${host}`;
} catch {
  // Not left to WebSocket: its exception quotes the whole URL.
  console.error('fleet_server_url is not a valid URL');
  process.exit(1);
}

let backoffMs = 5000;
const MAX_BACKOFF = 180000;
let ws;

function connect() {
  console.log('Connecting to', logUrl);
  ws = new WebSocket(wsUrl);
  ws.on('open', async () => {
    backoffMs = 5000; // reset
    const hostname = systemConfig.hostname || systemConfig.system_name || systemConfig["iac_repo_subdir"] || "unknown";
    let cuosVersion = null;
    try { cuosVersion = await iacApi('cuos:version'); } catch {}
    ws.send(JSON.stringify({
      type: 'client_hello',
      uuid,
      hostname,
      cuos_version: cuosVersion,
      tags,
      repo_url: repoUrl,
      repo_branch: repoBranch,
      protocol_version: 1
    }));
    startHeartbeat();
  });
  ws.on('message', (data) => {
    let msg; try { msg = JSON.parse(data); } catch { return; }
    if (msg.type === 'update_trigger') {
      handleUpdateTrigger(msg);
    }
  });
  ws.on('close', scheduleReconnect);
  ws.on('error', (err) => {
    console.error('WS error', err.message);
  });
}

let heartbeatTimer;
let metricsTimer;
function startHeartbeat() {
  clearInterval(heartbeatTimer);
  clearInterval(metricsTimer);
  heartbeatTimer = setInterval(() => {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify({ type: 'heartbeat', uuid }));
    }
  }, heartbeatIntervalSec * 1000);
  // Metrics push einmal pro Minute
  metricsTimer = setInterval(collectAndSendMetrics, 60 * 1000);
  // Sofort initial einmal senden
  collectAndSendMetrics();
}

function scheduleReconnect() {
  clearInterval(heartbeatTimer);
  clearInterval(metricsTimer);
  console.log('Disconnected, reconnect in', backoffMs / 1000, 's');
  setTimeout(() => {
    backoffMs = Math.min(backoffMs * 2, MAX_BACKOFF);
    connect();
  }, backoffMs);
}

async function handleUpdateTrigger(msg) {
  console.log('Received update trigger');
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  ws.send(JSON.stringify({ type: 'update_status', uuid, phase: 'start' }));
  let success = false;
  let error;
  try {
    // Use cuos API to trigger update similar to WebUI (app update)
    const resp = await iacApi('update');
    // Assume empty string or object means success (adjust later if richer status returned)
    success = resp !== null && resp !== undefined;
  } catch (e) {
    error = e.message;
  }
  ws.send(JSON.stringify({
    type: 'update_status',
    uuid,
    phase: 'finished',
    success,
    error
  }));
}

async function collectAndSendMetrics() {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  // Reload config optionally (in case tags/version changed)
  systemConfig = loadSystemConfig();
  let stateData = {};
  let resourcesData = {};
  let appStateData = {};
  try { stateData = await iacApi('cuos:state'); } catch {}
  try { resourcesData = await iacApi('cuos:resources'); } catch {}
  try { appStateData = await iacApi('state'); } catch {}
  // Derived percentages
  if (resourcesData.mem_used_mb && resourcesData.mem_total_mb) {
    resourcesData.ram_percent = Math.round((resourcesData.mem_used_mb / resourcesData.mem_total_mb) * 100);
  }
  if (resourcesData.disk_used_mb && resourcesData.disk_total_mb) {
    resourcesData.disk_percent = Math.round((resourcesData.disk_used_mb / resourcesData.disk_total_mb) * 100);
  }
  const payload = {
    type: 'metrics',
    uuid,
    state: {
      state: stateData.state,
      version: stateData.version,
      start_date: stateData.start_date,
      last_update_date: stateData.last_update_date,
      last_update_check: stateData.last_update_check,
      partition: stateData.partition,
      update_state: stateData.update_state
    },
    resources: {
      cpu_usage: resourcesData.cpu_usage,
      cpu_cores: resourcesData.cpu_cores,
      ram_percent: resourcesData.ram_percent,
      mem_used_mb: resourcesData.mem_used_mb,
      mem_total_mb: resourcesData.mem_total_mb,
      disk_percent: resourcesData.disk_percent,
      disk_used_mb: resourcesData.disk_used_mb,
      disk_total_mb: resourcesData.disk_total_mb,
      virt_type: resourcesData.virt_type,
      network: resourcesData.network,
      default_route_ip: resourcesData.default_route_ip,
      dns_servers: resourcesData.dns_servers,
      ntp_servers: resourcesData.ntp_servers,
      ntp_service_active: resourcesData.ntp_service_active,
      ntp_synchronizede: resourcesData.ntp_synchronizede,
      routes: resourcesData.routes
    },
    app_state: appStateData
  };
  try {
    ws.send(JSON.stringify(payload));
  } catch (e) {
    console.error('Failed to send metrics', e.message);
  }
}

connect();


import { contextBridge, ipcRenderer } from 'electron';

const on = (channel: string) => (fn: (payload: any) => void) => {
  ipcRenderer.on(channel, (_event, payload) => fn(payload));
};

contextBridge.exposeInMainWorld('warp', {
  // Main window
  getState: () => ipcRenderer.invoke('get-state'),
  setSettings: (patch: object) => ipcRenderer.invoke('set-settings', patch),
  startHosting: () => ipcRenderer.invoke('start-hosting'),
  stopHosting: () => ipcRenderer.invoke('stop-hosting'),
  newPairingCode: () => ipcRenderer.invoke('new-pairing-code'),
  forgetDevice: (id: string) => ipcRenderer.invoke('forget-device', id),
  forgetHost: (id: string) => ipcRenderer.invoke('forget-host', id),
  openPermission: (which: string) => ipcRenderer.invoke('open-permission', which),
  relaunch: () => ipcRenderer.invoke('relaunch'),
  connect: (request: object) => ipcRenderer.invoke('connect', request),
  disconnect: () => ipcRenderer.invoke('disconnect'),
  wakeHost: (hostId: string) => ipcRenderer.invoke('wake-host', hostId),
  checkForUpdates: () => ipcRenderer.invoke('check-for-updates'),
  installUpdate: () => ipcRenderer.invoke('install-update'),
  openReleases: () => ipcRenderer.invoke('open-releases'),
  onHostState: on('host-state'),
  onClientState: on('client-state'),
  onHosts: on('hosts'),
  onUpdateState: on('update-state'),
  onSettings: on('settings'),

  // Viewer windows
  viewerDisconnect: () => ipcRenderer.send('viewer-disconnect'),
  viewerSetting: (patch: object) => ipcRenderer.send('viewer-setting', patch),
  onViewerSetting: on('viewer-setting'),

  // The session bar that accompanies the native Windows viewer
  barHide: () => ipcRenderer.send('bar-hide'),
  onBarOpen: on('bar-open'),
  onViewerStats: on('viewer-stats'),
});

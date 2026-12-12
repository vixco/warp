export interface MonitorSpec { w: number; h: number; hz: number; x: number; y: number; primary: boolean }

export interface PublicSettings {
  launchAtLogin: boolean;
  responsive: boolean;
  quality: number;
  audio: boolean;
  mic: boolean;
  muteHost: boolean;
  swapCtrlCmd: boolean;
  nativeViewer: boolean;
  steadyWifi: boolean;
  port: number;
}

export interface HostState {
  available: boolean;
  hosting: boolean;
  name: string;
  ip: string;
  port: number;
  code: string;
  client: { id: string; name: string; monitors: number } | null;
  error: string;
  permissions: { screen: boolean; accessibility: boolean };
  micDevice: string | null;
  devices: { id: string; name: string; lastSeen: number }[];
}

export interface HostEntry {
  hostId: string;
  name: string;
  ip: string;
  port: number;
  online: boolean;
  paired: boolean;
  canWake: boolean;
  outdated: boolean;
}

export interface ClientState { connected: boolean; hostName?: string; reason?: string }

export type UpdateState =
  | { status: 'idle' | 'checking' | 'current' | 'unsupported' }
  | { status: 'downloading'; version: string; percent: number }
  | { status: 'ready'; version: string }
  | { status: 'error'; message: string };

export interface AppState {
  platform: string;
  version: string;
  deviceName: string;
  settings: PublicSettings;
  host: HostState;
  client: ClientState;
  hosts: HostEntry[];
  update: UpdateState;
  monitors: MonitorSpec[];
}

export interface ConnectResult { ok: boolean; error?: string; message?: string; hostName?: string }

export interface WarpApi {
  getState(): Promise<AppState>;
  setSettings(patch: Partial<PublicSettings>): Promise<PublicSettings>;
  startHosting(): Promise<{ ok: boolean; error?: string }>;
  stopHosting(): Promise<void>;
  newPairingCode(): Promise<void>;
  forgetDevice(id: string): Promise<void>;
  forgetHost(id: string): Promise<void>;
  openPermission(which: 'screen' | 'accessibility'): Promise<void>;
  relaunch(): Promise<void>;
  connect(request: { hostId?: string; ip: string; port?: number; code?: string }): Promise<ConnectResult>;
  disconnect(): Promise<void>;
  wakeHost(hostId: string): Promise<{ ok: boolean; error?: string }>;
  checkForUpdates(): Promise<UpdateState>;
  installUpdate(): Promise<void>;
  openReleases(): Promise<void>;
  onHostState(fn: (state: HostState) => void): void;
  onClientState(fn: (state: ClientState) => void): void;
  onHosts(fn: (hosts: HostEntry[]) => void): void;
  onUpdateState(fn: (state: UpdateState) => void): void;
  onSettings(fn: (settings: PublicSettings) => void): void;
  viewerDisconnect(): void;
  viewerSetting(patch: { responsive?: boolean; swapCtrlCmd?: boolean }): void;
  onViewerSetting(fn: (patch: { responsive?: boolean; swapCtrlCmd?: boolean }) => void): void;
  barHide(): void;
  onBarOpen(fn: (open: boolean) => void): void;
  onViewerStats(fn: (stats: { fps?: number; delay?: number; mbps?: number }) => void): void;
}

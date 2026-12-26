export interface Permissions { view: boolean; control: boolean; commands: boolean; clipboard: boolean; files: boolean }
export interface Display { id: number; name: string; x: number; y: number; width: number; height: number; primary: boolean }
export interface TerminalInfo { id: number; title: string }
export interface HostState {
  permissions: Permissions; displays: Display[]; terminals: TerminalInfo[]; screenAllowed: boolean; inputAllowed: boolean;
}
/** A computer this device has been allowed to use. */
export interface Paired { id: string; name: string; os: string; addr: string; token: string; lastUsed: number }
/** A device on the owner's tailnet. */
export interface Listed { id?: string; name: string; os: string; addr: string; online: boolean; tandem: boolean; /** One of your devices that may use each other. */ linked?: boolean; /** The device that gave this list. */ here?: boolean; current?: boolean }
export type InputEvent =
  | { k: "move"; x: number; y: number }
  | { k: "down" | "up"; b: 0 | 1 | 2; x: number; y: number }
  | { k: "scroll"; dx: number; dy: number }
  | { k: "key"; c: string; d: boolean }
  | { k: "text"; s: string };

export type PolicyTier = "allow" | "ask" | "view_only" | "deny";

export type CoordinateSpace = "window_points" | "image_px" | "screen_points";

export type ScreenshotMode = "inline" | "file" | "none";

export interface RectDTO {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface PointDTO {
  x: number;
  y: number;
}

export interface SizeDTO {
  width: number;
  height: number;
}

export interface WindowInfoDTO {
  window_id: number;
  pid: number;
  bundle_id: string;
  app_name: string;
  title: string;
  bounds_screen: RectDTO;
  layer: number;
  alpha: number;
  is_minimized: boolean;
  is_on_screen: boolean;
  is_active_app: boolean;
  policy_tier: PolicyTier;
}

export interface AXNodeDTO {
  ref_id?: string | null;
  role: string;
  subrole?: string | null;
  title?: string | null;
  description?: string | null;
  value?: string | null;
  placeholder?: string | null;
  identifier?: string | null;
  enabled: boolean;
  focused: boolean;
  selected?: boolean | null;
  expanded?: boolean | null;
  actions: string[];
  rect?: RectDTO | null;
  depth: number;
  children?: AXNodeDTO[] | null;
}

export interface ScreenshotDTO {
  mode: string;
  mime_type: string;
  width_px: number;
  height_px: number;
  path?: string | null;
  base64_data?: string | null;
}

export interface CoordinateTransformDTO {
  window_bounds_screen: RectDTO;
  window_size_points: SizeDTO;
  display_backing_scale: number;
  image_size_px: { width: number; height: number };
  px_per_point: PointDTO;
  element_rect_space: CoordinateSpace;
  default_input_space: CoordinateSpace;
}

export interface WindowStateDTO {
  snapshot_id: string;
  captured_at: string;
  window: WindowInfoDTO;
  coordinate_space: CoordinateTransformDTO;
  tree: AXNodeDTO[];
  interactive_ref_count: number;
  total_emitted_nodes: number;
  truncated: boolean;
  electron_accessibility_activated: boolean;
  screenshot?: ScreenshotDTO | null;
}

export interface HealthCheckDTO {
  status: string;
  daemon_pid: number;
  daemon_version: string;
  macos_version: string;
  uptime_seconds: number;
  bundle_id: string;
  bundle_path: string;
  socket_path: string;
  paused: boolean;
  permissions: {
    accessibility: boolean;
    screen_recording: boolean;
  };
  skylight: Record<string, boolean | number>;
  policy: {
    policy_path: string;
    policy_file_exists: boolean;
    default_tier: PolicyTier;
    require_ask_for_foreground: boolean;
  };
}

export interface ActionResultDTO {
  success: boolean;
  tier_used: string;
  action: string;
  window_id: number;
  target_bundle_id: string;
  ref_id?: string | null;
  point_screen?: PointDTO | null;
  details?: string | null;
}

export interface PolicyDocument {
  version: number;
  default_tier: PolicyTier;
  require_ask_for_foreground: boolean;
  rules: {
    deny: string[];
    view_only: string[];
    ask: string[];
    allow: string[];
  };
}

export interface JsonRpcErrorData {
  error_code?: string;
  bundle_id?: string;
  tier?: string;
  recoverable?: boolean;
  hint?: string;
}

export interface JsonRpcErrorObject {
  code: number;
  message: string;
  data?: JsonRpcErrorData;
}

export class DaemonClientError extends Error {
  public readonly code: number;
  public readonly errorCode: string;
  public readonly recoverable: boolean;
  public readonly hint?: string;
  public readonly bundleId?: string;
  public readonly tier?: string;

  constructor(opts: {
    code: number;
    errorCode: string;
    message: string;
    recoverable?: boolean;
    hint?: string;
    bundleId?: string;
    tier?: string;
  }) {
    super(opts.message);
    this.name = "DaemonClientError";
    this.code = opts.code;
    this.errorCode = opts.errorCode;
    this.recoverable = opts.recoverable ?? false;
    this.hint = opts.hint;
    this.bundleId = opts.bundleId;
    this.tier = opts.tier;
  }

  public toActionableMessage(): string {
    switch (this.errorCode) {
      case "TCC_ACCESSIBILITY_MISSING":
        return [
          `[TCC_ACCESSIBILITY_MISSING] ${this.message}`,
          `Remediation: Open macOS System Settings > Privacy & Security > Accessibility ` +
            `(x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility) ` +
            `and toggle 'AGComputerUseDaemon' ON.`,
        ].join("\n");

      case "TCC_SCREEN_CAPTURE_MISSING":
        return [
          `[TCC_SCREEN_CAPTURE_MISSING] ${this.message}`,
          `Remediation: Open macOS System Settings > Privacy & Security > Screen & System Audio Recording ` +
            `(x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture), ` +
            `toggle 'AGComputerUseDaemon' ON, and restart the daemon — or call get_window_state with screenshot_mode: "none".`,
        ].join("\n");

      default: {
        const prefix = `[${this.errorCode}] ${this.message}`;
        return this.hint ? `${prefix}\nHint: ${this.hint}` : prefix;
      }
    }
  }
}

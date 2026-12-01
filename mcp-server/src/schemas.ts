import { z } from "zod";
import type { ScreenshotMode } from "./types.js";

export const CoordinateSpaceSchema = z.enum([
  "window_points",
  "image_px",
  "screen_points",
]);

export const ScreenshotModeSchema = z.enum(["inline", "file", "none"]);

export const ModifierKeySchema = z.enum(["cmd", "shift", "alt", "ctrl"]);

export const RefIdSchema = z
  .string()
  .regex(/^e[0-9]+$/, "Expected ephemeral element handle like 'e1', 'e2', ...");

export function resolveDefaultScreenshotMode(
  env: NodeJS.ProcessEnv = process.env
): ScreenshotMode {
  const raw = env.AG_CU_SCREENSHOT_MODE?.trim().toLowerCase();
  if (raw === "inline" || raw === "file" || raw === "none") {
    return raw;
  }
  return "file";
}

// 1. health_check
export const HealthCheckInputSchema = z.object({}).strict();

// 2. list_windows
export const ListWindowsInputSchema = z
  .object({
    app: z
      .string()
      .optional()
      .describe("Optional case-insensitive filter by bundle_id or app name substring."),
    include_minimized: z.boolean().default(true),
    include_utility: z.boolean().default(false),
  })
  .strict();

// 3. get_window_state
export const GetWindowStateInputSchema = z
  .object({
    window_id: z.number().int().positive().describe("CGWindowID from list_windows."),
    screenshot_mode: ScreenshotModeSchema.optional().describe(
      "Screenshot delivery mode: 'file' (save <=1280px JPEG to temp dir and return file path), 'inline' (MCP ImageContent base64), or 'none' (AX tree only). Defaults to AG_CU_SCREENSHOT_MODE or 'file'."
    ),
    max_nodes: z.number().int().min(20).max(500).default(250),
    filter_role: z
      .string()
      .optional()
      .describe("Optional AXRole filter (e.g., 'AXButton', 'AXTextField')."),
  })
  .strict();

// 4. act_element
export const ActElementInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    ref_id: RefIdSchema.optional().describe(
      "Ephemeral handle from get_window_state (e.g., 'e5')."
    ),
    element_id: RefIdSchema.optional().describe(
      "Alias for ref_id (ephemeral handle from get_window_state)."
    ),
    snapshot_id: z
      .string()
      .min(1)
      .optional()
      .describe("Optional snapshot_id from get_window_state; defaults to latest snapshot."),
    action: z.enum([
      "press",
      "confirm",
      "set_value",
      "focus",
      "show_menu",
      "increment",
      "decrement",
    ]),
    value: z
      .string()
      .max(20_000)
      .optional()
      .describe("Text value required when action is 'set_value'."),
    submit: z
      .boolean()
      .default(false)
      .describe("When true with 'set_value', sends AXConfirm/Return after setting text."),
    allow_foreground: z
      .boolean()
      .default(false)
      .describe("Permit Tier 3 brief focus/cursor borrow-and-restore only if Tier 1 & Tier 2 fail."),
  })
  .strict()
  .superRefine((val, ctx) => {
    if (!val.ref_id && !val.element_id) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ["ref_id"],
        message: "Either 'ref_id' or 'element_id' (e.g., 'e1') is required.",
      });
    }
    if (val.action === "set_value" && typeof val.value !== "string") {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ["value"],
        message: "Parameter 'value' is required when action is 'set_value'.",
      });
    }
  });

// 5. bg_click
export const BgClickInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    x: z.number().finite(),
    y: z.number().finite(),
    coord_space: CoordinateSpaceSchema.default("window_points"),
    button: z.enum(["left", "right", "middle"]).default("left"),
    click_count: z.number().int().min(1).max(3).default(1),
    modifiers: z.array(ModifierKeySchema).default([]),
    allow_foreground: z.boolean().default(false),
  })
  .strict();

// 6. bg_type
export const BgTypeInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    text: z.string().min(1).max(10_000),
    ref_id: RefIdSchema.optional().describe(
      "Optional target text element handle to focus/populate first."
    ),
    element_id: RefIdSchema.optional().describe("Alias for ref_id."),
    snapshot_id: z.string().min(1).optional(),
    clear_existing: z.boolean().default(false),
    submit: z.boolean().default(false),
    allow_foreground: z.boolean().default(false),
  })
  .strict();

// 7. bg_key
export const BgKeyInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    key: z
      .string()
      .min(1)
      .max(32)
      .describe("Key name (e.g., 'enter', 'escape', 'tab', 'up', 'down', 's', 'k')."),
    modifiers: z.array(ModifierKeySchema).default([]),
    repeat: z.number().int().min(1).max(20).default(1),
    allow_foreground: z.boolean().default(false),
  })
  .strict();

// 8. bg_scroll
export const BgScrollInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    x: z.number().finite(),
    y: z.number().finite(),
    coord_space: CoordinateSpaceSchema.default("window_points"),
    delta_x: z.number().finite().min(-50_000).max(50_000).default(0),
    delta_y: z
      .number()
      .finite()
      .min(-50_000)
      .max(50_000)
      .describe("Vertical scroll in points (positive scrolls down page, negative scrolls up)."),
    allow_foreground: z.boolean().default(false),
  })
  .strict();

// 9. manage_window
export const ManageWindowInputSchema = z
  .object({
    window_id: z.number().int().positive(),
    operation: z.enum([
      "move",
      "resize",
      "set_bounds",
      "minimize",
      "unminimize",
      "close",
      "activate",
    ]),
    x: z.number().finite().min(-50_000).max(50_000).optional(),
    y: z.number().finite().min(-50_000).max(50_000).optional(),
    width: z.number().finite().min(100).max(20_000).optional(),
    height: z.number().finite().min(80).max(20_000).optional(),
    allow_foreground: z.boolean().default(false),
  })
  .strict()
  .superRefine((val, ctx) => {
    if ((val.operation === "move" || val.operation === "set_bounds") && (val.x === undefined || val.y === undefined)) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ["x"],
        message: `Parameters 'x' and 'y' are required when operation is '${val.operation}'.`,
      });
    }
    if (
      (val.operation === "resize" || val.operation === "set_bounds") &&
      (val.width === undefined || val.height === undefined)
    ) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ["width"],
        message: `Parameters 'width' and 'height' are required when operation is '${val.operation}'.`,
      });
    }
  });

export interface ToolDescriptor {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
}

export const MCP_TOOL_DESCRIPTORS: ToolDescriptor[] = [
  {
    name: "health_check",
    description:
      "Check AGComputerUseDaemon status, macOS TCC permissions (Accessibility + Screen Recording), SkyLight background input capabilities, and active security policy.",
    inputSchema: {
      type: "object",
      properties: {},
      additionalProperties: false,
    },
  },
  {
    name: "list_windows",
    description:
      "List open macOS application windows across monitors with window_id, bundle_id, title, Quartz screen bounds, minimized state, and security policy_tier.",
    inputSchema: {
      type: "object",
      properties: {
        app: {
          type: "string",
          description: "Optional case-insensitive filter by bundle_id or app name substring.",
        },
        include_minimized: { type: "boolean", default: true },
        include_utility: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "get_window_state",
    description:
      "Extract a pruned interactive Accessibility (AX) tree with ephemeral handles (e1, e2, ...), multi-monitor/Retina coordinate transform metadata, and an optional single-window <=1280px JPEG screenshot without stealing focus.",
    inputSchema: {
      type: "object",
      required: ["window_id"],
      properties: {
        window_id: { type: "integer", description: "CGWindowID from list_windows." },
        screenshot_mode: {
          type: "string",
          enum: ["inline", "file", "none"],
          description:
            "Screenshot delivery mode: 'file' saves JPEG to temp cache and returns file path (default unless AG_CU_SCREENSHOT_MODE overrides), 'inline' returns MCP ImageContent base64, 'none' returns AX tree only.",
        },
        max_nodes: { type: "integer", minimum: 20, maximum: 500, default: 250 },
        filter_role: {
          type: "string",
          description: "Optional AXRole filter (e.g., 'AXButton', 'AXTextField').",
        },
      },
      additionalProperties: false,
    },
  },
  {
    name: "act_element",
    description:
      "Perform a background semantic action (press, confirm, set_value, focus, show_menu, increment, decrement) on an ephemeral element handle (ref_id e1, e2, ...) from get_window_state.",
    inputSchema: {
      type: "object",
      required: ["window_id", "action"],
      properties: {
        window_id: { type: "integer" },
        ref_id: {
          type: "string",
          pattern: "^e[0-9]+$",
          description: "Ephemeral handle from get_window_state (e.g., 'e5').",
        },
        element_id: {
          type: "string",
          pattern: "^e[0-9]+$",
          description: "Alias for ref_id.",
        },
        snapshot_id: { type: "string" },
        action: {
          type: "string",
          enum: [
            "press",
            "confirm",
            "set_value",
            "focus",
            "show_menu",
            "increment",
            "decrement",
          ],
        },
        value: {
          type: "string",
          description: "Required when action is 'set_value' (supports full Unicode/CJK).",
        },
        submit: { type: "boolean", default: false },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "bg_click",
    description:
      "Send a background mouse click at (x, y) inside window_id without moving the physical mouse cursor or raising the window.",
    inputSchema: {
      type: "object",
      required: ["window_id", "x", "y"],
      properties: {
        window_id: { type: "integer" },
        x: { type: "number" },
        y: { type: "number" },
        coord_space: {
          type: "string",
          enum: ["window_points", "image_px", "screen_points"],
          default: "window_points",
        },
        button: { type: "string", enum: ["left", "right", "middle"], default: "left" },
        click_count: { type: "integer", minimum: 1, maximum: 3, default: 1 },
        modifiers: {
          type: "array",
          items: { type: "string", enum: ["cmd", "shift", "alt", "ctrl"] },
          default: [],
        },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "bg_type",
    description:
      "Type Unicode/CJK text into window_id (optionally targeting ref_id first) in the background without stealing focus.",
    inputSchema: {
      type: "object",
      required: ["window_id", "text"],
      properties: {
        window_id: { type: "integer" },
        text: { type: "string", minLength: 1, maxLength: 10000 },
        ref_id: { type: "string", pattern: "^e[0-9]+$" },
        element_id: { type: "string", pattern: "^e[0-9]+$" },
        snapshot_id: { type: "string" },
        clear_existing: { type: "boolean", default: false },
        submit: { type: "boolean", default: false },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "bg_key",
    description:
      "Send a background keyboard key or shortcut chord (e.g., key='s', modifiers=['cmd']) to window_id.",
    inputSchema: {
      type: "object",
      required: ["window_id", "key"],
      properties: {
        window_id: { type: "integer" },
        key: { type: "string" },
        modifiers: {
          type: "array",
          items: { type: "string", enum: ["cmd", "shift", "alt", "ctrl"] },
          default: [],
        },
        repeat: { type: "integer", minimum: 1, maximum: 20, default: 1 },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "bg_scroll",
    description:
      "Send background scroll wheel events at (x, y) inside window_id without moving the physical cursor.",
    inputSchema: {
      type: "object",
      required: ["window_id", "x", "y", "delta_y"],
      properties: {
        window_id: { type: "integer" },
        x: { type: "number" },
        y: { type: "number" },
        coord_space: {
          type: "string",
          enum: ["window_points", "image_px", "screen_points"],
          default: "window_points",
        },
        delta_x: { type: "number", minimum: -50000, maximum: 50000, default: 0 },
        delta_y: {
          type: "number",
          minimum: -50000,
          maximum: 50000,
          description: "Positive scrolls down into content; negative scrolls up.",
        },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
  {
    name: "manage_window",
    description:
      "Move, resize, set_bounds, minimize, unminimize, close, or activate (requires allow_foreground=true) an application window.",
    inputSchema: {
      type: "object",
      required: ["window_id", "operation"],
      properties: {
        window_id: { type: "integer" },
        operation: {
          type: "string",
          enum: [
            "move",
            "resize",
            "set_bounds",
            "minimize",
            "unminimize",
            "close",
            "activate",
          ],
        },
        x: { type: "number", minimum: -50000, maximum: 50000 },
        y: { type: "number", minimum: -50000, maximum: 50000 },
        width: { type: "number", minimum: 100, maximum: 20000 },
        height: { type: "number", minimum: 80, maximum: 20000 },
        allow_foreground: { type: "boolean", default: false },
      },
      additionalProperties: false,
    },
  },
];

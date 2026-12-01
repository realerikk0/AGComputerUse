import type { AXNodeDTO, WindowStateDTO } from "./types.js";

const SENSITIVE_LABEL_REGEX =
  /\b(password|passcode|passphrase|secret|api[_ -]?key|access[_ -]?token|auth[_ -]?token|private[_ -]?key|totp|2fa|cvv|pin)\b/i;

const SECRET_TOKEN_PATTERNS: RegExp[] = [
  /\bBearer\s+[A-Za-z0-9._~+/=-]{16,}\b/gi,
  /\bsk-[A-Za-z0-9_-]{16,}\b/g,
  /\bgh[pousr]_[A-Za-z0-9]{20,}\b/g,
  /\bAIza[0-9A-Za-z_-]{30,}\b/g,
  /\bAKIA[0-9A-Z]{16}\b/g,
];

const TEXT_INPUT_ROLES = new Set([
  "AXTextField",
  "AXTextArea",
  "AXSearchField",
  "AXComboBox",
  "AXSecureTextField",
]);

export function redactStringSecrets(input: string): string {
  let out = input;
  for (const pattern of SECRET_TOKEN_PATTERNS) {
    out = out.replace(pattern, "[REDACTED_TOKEN]");
  }
  return out;
}

export function sanitizeAXNode(node: AXNodeDTO): AXNodeDTO {
  const isSecureRole =
    node.role === "AXSecureTextField" || node.subrole === "AXSecureTextField";

  const combinedLabels = [
    node.title ?? "",
    node.description ?? "",
    node.placeholder ?? "",
    node.identifier ?? "",
  ].join(" ");

  const isLabeledSensitiveInput =
    TEXT_INPUT_ROLES.has(node.role) && SENSITIVE_LABEL_REGEX.test(combinedLabels);

  let sanitizedValue = node.value;
  if (isSecureRole) {
    sanitizedValue = "[REDACTED_SECURE_FIELD]";
  } else if (isLabeledSensitiveInput && sanitizedValue && sanitizedValue.length > 0) {
    sanitizedValue = "[REDACTED_SENSITIVE_FIELD]";
  } else if (typeof sanitizedValue === "string") {
    sanitizedValue = redactStringSecrets(sanitizedValue);
  }

  return {
    ...node,
    title: typeof node.title === "string" ? redactStringSecrets(node.title) : node.title,
    description:
      typeof node.description === "string"
        ? redactStringSecrets(node.description)
        : node.description,
    placeholder:
      typeof node.placeholder === "string"
        ? redactStringSecrets(node.placeholder)
        : node.placeholder,
    identifier:
      typeof node.identifier === "string"
        ? redactStringSecrets(node.identifier)
        : node.identifier,
    value: sanitizedValue,
    children: node.children ? node.children.map(sanitizeAXNode) : node.children,
  };
}

export function sanitizeWindowState(state: WindowStateDTO): WindowStateDTO {
  return {
    ...state,
    window: {
      ...state.window,
      title: redactStringSecrets(state.window.title),
    },
    tree: state.tree.map(sanitizeAXNode),
  };
}

export function sanitizeToolArgsForLog(
  toolName: string,
  args: Record<string, unknown>
): Record<string, unknown> {
  const clone: Record<string, unknown> = { ...args };
  if (toolName === "bg_type" && typeof clone.text === "string") {
    clone.text = `[REDACTED_${clone.text.length}_CHARS]`;
  }
  if (toolName === "act_element" && typeof clone.value === "string") {
    clone.value = `[REDACTED_${clone.value.length}_CHARS]`;
  }
  return clone;
}

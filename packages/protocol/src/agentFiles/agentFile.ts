import { z } from 'zod';

import {
  deriveAccountScopedLookupId,
  openAccountScopedBlobCiphertext,
  sealAccountScopedBlobCiphertext,
  type AccountScopedCryptoMaterial,
} from '../crypto/accountScopedCipher.js';

/**
 * The files coding agents keep about their user (memory notes, global instructions, the shared
 * profile), kept the same on every machine of the account that syncs them. Each file is one row of
 * the account's UserKVStore: `agentfile/<id>`, with an id derived from the path under the account
 * key, so the relay learns neither project names nor content. Paths are relative to the home
 * directory and always use `/`.
 */
const AGENT_FILE_KV_ROOT = 'agentfile/';
const AGENT_FILE_KV_KEY = /^agentfile\/[0-9a-f]{32}$/;

/**
 * Listing prefixes that together cover every file. One `GET /v1/kv` returns at most 1000 rows and
 * has no cursor, and one account's memory alone is past that.
 */
export const AGENT_FILE_KV_LISTING_PREFIXES: readonly string[] = [...'0123456789abcdef'].map((digit) => AGENT_FILE_KV_ROOT + digit);

/**
 * What may be synced. It is an allowlist checked on both sides (what a machine sends and what it
 * writes), because the same directories hold transcripts, settings and credentials.
 */
const AGENT_FILE_PATHS: readonly RegExp[] = [
  /^\.claude\/projects\/[^/]+\/memory\/(?:[^/]+\/)*[^/]+\.md$/,
  /^\.claude\/CLAUDE\.md$/,
  /^\.codex\/AGENTS\.md$/,
  /^\.agents\/profile\/(?:[^/]+\/)*[^/]+$/,
];

export function isAgentFilePath(path: string): boolean {
  // eslint-disable-next-line no-control-regex
  if (/[\\\u0000-\u001f]/.test(path)) return false;
  const segments = path.split('/');
  if (segments.some((segment) => segment === '' || segment === '.' || segment === '..')) return false;
  if (segments[segments.length - 1] === '.DS_Store') return false;
  return AGENT_FILE_PATHS.some((pattern) => pattern.test(path));
}

export function isAgentFileKvKey(key: string): boolean {
  return AGENT_FILE_KV_KEY.test(key);
}

export function agentFileKvKey(material: AccountScopedCryptoMaterial, path: string): string {
  return AGENT_FILE_KV_ROOT + deriveAccountScopedLookupId({ kind: 'agent_file', material, value: path });
}

const AgentFileV1Schema = z.object({
  v: z.literal(1),
  path: z.string().refine(isAgentFilePath),
  content: z.string(),
  modifiedAt: z.number(),
}).strip();

export type AgentFile = Readonly<{ path: string; content: string; /** Unix ms. */ modifiedAt: number }>;

export function sealAgentFile(params: Readonly<{
  material: AccountScopedCryptoMaterial;
  file: AgentFile;
  randomBytes: (length: number) => Uint8Array;
}>): string {
  return sealAccountScopedBlobCiphertext({
    kind: 'agent_file',
    material: params.material,
    payload: AgentFileV1Schema.parse({ v: 1, ...params.file }),
    randomBytes: params.randomBytes,
  });
}

/** The file a row holds; null when it can't be read, may not be synced, or belongs under another key. */
export function openAgentFile(params: Readonly<{
  material: AccountScopedCryptoMaterial;
  key: string;
  ciphertext: string;
}>): AgentFile | null {
  const opened = openAccountScopedBlobCiphertext({ kind: 'agent_file', material: params.material, ciphertext: params.ciphertext });
  const parsed = opened ? AgentFileV1Schema.safeParse(opened.value) : null;
  if (!parsed?.success || agentFileKvKey(params.material, parsed.data.path) !== params.key) return null;
  const { path, content, modifiedAt } = parsed.data;
  return { path, content, modifiedAt };
}

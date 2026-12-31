import { MessageComposeRequestV1Schema, type MessageComposeResultV1 } from '@happier-dev/protocol';
import { RPC_METHODS } from '@happier-dev/protocol/rpc';

import { composeMessageWithClaude } from '@/backends/claude/messageCompose/composeMessageWithClaude';
import { logger } from '@/ui/logger';
import type { RpcHandlerManager } from '../rpc/RpcHandlerManager';

export function registerMachineMessageComposeRpcHandlers(params: Readonly<{
  rpcHandlerManager: RpcHandlerManager;
}>): void {
  params.rpcHandlerManager.registerHandler(RPC_METHODS.DAEMON_MESSAGE_COMPOSE, async (raw: unknown): Promise<MessageComposeResultV1> => {
    const request = MessageComposeRequestV1Schema.safeParse(raw);
    if (!request.success) return { v: 1, ok: false, errorCode: 'invalid_parameters', error: 'invalid_parameters' };
    try {
      const text = await composeMessageWithClaude(request.data);
      if (text) return { v: 1, ok: true, text };
      logger.warn('[MESSAGE COMPOSE] The model answered nothing');
      return { v: 1, ok: false, errorCode: 'compose_failed', error: 'The model answered nothing' };
    } catch (error) {
      // Never the draft or the change: they're the user's private message.
      const message = error instanceof Error ? error.message : String(error);
      logger.warn(`[MESSAGE COMPOSE] The model failed: ${message}`);
      return { v: 1, ok: false, errorCode: 'compose_failed', error: message };
    }
  });
}

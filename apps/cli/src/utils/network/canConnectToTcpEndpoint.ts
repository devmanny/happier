import { createConnection } from 'node:net';

export type TcpProbeParams = Readonly<{
  host: string;
  port: number;
  timeoutMs: number;
  /** Gives up at once, releasing the connection attempt. */
  signal?: AbortSignal;
}>;

/** Whether something accepts a TCP connection there within `timeoutMs`; the connection is closed. */
export async function canConnectToTcpEndpoint(params: TcpProbeParams): Promise<boolean> {
  if (params.signal?.aborted) return false;
  return await new Promise<boolean>((resolve) => {
    let done = false;
    const socket = createConnection({ host: params.host, port: params.port });
    const abandon = () => finish(false);
    const finish = (value: boolean) => {
      if (done) return;
      done = true;
      params.signal?.removeEventListener('abort', abandon);
      socket.destroy();
      resolve(value);
    };
    params.signal?.addEventListener('abort', abandon, { once: true });
    socket.setTimeout(params.timeoutMs, abandon);
    socket.once('connect', () => finish(true));
    socket.once('error', abandon);
  });
}

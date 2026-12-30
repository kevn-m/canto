declare module "*.cer" {
  const data: ArrayBuffer;
  export default data;
}

declare module "cloudflare:workers" {
  export class DurableObject<Env = unknown> {
    constructor(ctx: DurableObjectState, env: Env);
    protected ctx: DurableObjectState;
    protected env: Env;
  }
}

interface DurableObjectState {
  storage: {
    kv: {
      get<T>(key: string): T | undefined;
      put(key: string, value: unknown): void;
    };
    setAlarm(time: number): Promise<void>;
    deleteAll(): Promise<void>;
  };
}

interface D1PreparedStatement {
  bind(...values: unknown[]): D1PreparedStatement;
  first<T>(): Promise<T | null>;
  run(): Promise<unknown>;
}

interface D1Database {
  prepare(sql: string): D1PreparedStatement;
  batch(statements: D1PreparedStatement[]): Promise<unknown>;
}

import { DurableObject } from "cloudflare:workers";

interface Usage {
  day: string;
  characters: number;
}

const DAY_MS = 86_400_000;

export class DailyUsage extends DurableObject {
  // Storage calls are synchronous so two requests can't both read the old count.
  async reserve(characters: number, limit: number, now: number): Promise<boolean> {
    const day = new Date(now).toISOString().slice(0, 10);
    const saved = this.ctx.storage.kv.get<Usage>("usage");
    const used = saved?.day === day ? saved.characters : 0;
    if (used + characters > limit) return false;

    this.ctx.storage.kv.put("usage", { day, characters: used + characters });
    if (used === 0) {
      await this.ctx.storage.setAlarm((Math.floor(now / DAY_MS) + 1) * DAY_MS);
    }
    return true;
  }

  // The privacy policy promises the count is erased daily.
  async alarm(): Promise<void> {
    await this.ctx.storage.deleteAll();
  }
}

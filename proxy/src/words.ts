const DAY_MS = 86_400_000;
const TRANSLATION_LIFETIME_MS = 30 * DAY_MS;
const COUNT_LIFETIME_MS = 365 * DAY_MS;
const CACHE_READ_TIMEOUT_MS = 500;

// Phrases, numbers and email addresses can be private, so they are never stored.
export const isStorable = (query: string) => /^\p{L}[\p{L}'’-]*$/u.test(query);

const monthOf = (time: number) => new Date(time).toISOString().slice(0, 7);

export async function cachedTranslation(
  db: D1Database,
  english: string,
  now: number,
): Promise<string | undefined> {
  const read = async () =>
    db
      .prepare("SELECT characters FROM translations WHERE english = ? AND created_at > ?")
      .bind(english, now - TRANSLATION_LIFETIME_MS)
      .first<{ characters: string }>();
  const row = await logged(() => withTimeout(read(), CACHE_READ_TIMEOUT_MS));
  return row?.characters;
}

export async function saveTranslation(
  db: D1Database,
  english: string,
  characters: string,
  now: number,
): Promise<void> {
  await logged(() =>
    db
      .prepare("INSERT OR REPLACE INTO translations (english, characters, created_at) VALUES (?, ?, ?)")
      .bind(english, characters, now)
      .run(),
  );
}

export async function countLookup(
  db: D1Database,
  english: string,
  sandbox: boolean,
  now: number,
): Promise<void> {
  await logged(() =>
    db
      .prepare(
        `INSERT INTO word_counts (word, month, sandbox, lookups) VALUES (?, ?, ?, 1)
         ON CONFLICT (word, month, sandbox) DO UPDATE SET lookups = lookups + 1`,
      )
      .bind(english.toLowerCase(), monthOf(now), sandbox ? 1 : 0)
      .run(),
  );
}

export async function deleteExpired(db: D1Database, now: number): Promise<void> {
  await db.batch([
    db.prepare("DELETE FROM translations WHERE created_at <= ?").bind(now - TRANSLATION_LIFETIME_MS),
    db.prepare("DELETE FROM word_counts WHERE month < ?").bind(monthOf(now - COUNT_LIFETIME_MS)),
  ]);
}

// A database failure must never cost a subscriber their Pick.
async function logged<T>(work: () => Promise<T>): Promise<T | undefined> {
  try {
    return await work();
  } catch {
    console.log("translate_proxy_words_error");
    return undefined;
  }
}

async function withTimeout<T>(work: Promise<T>, milliseconds: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout>;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error("timeout")), milliseconds);
  });
  return Promise.race([work, timeout]).finally(() => clearTimeout(timer));
}

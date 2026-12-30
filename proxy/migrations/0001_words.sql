CREATE TABLE translations (
  english TEXT PRIMARY KEY,
  characters TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE word_counts (
  word TEXT NOT NULL,
  month TEXT NOT NULL,
  sandbox INTEGER NOT NULL,
  lookups INTEGER NOT NULL,
  PRIMARY KEY (word, month, sandbox)
);

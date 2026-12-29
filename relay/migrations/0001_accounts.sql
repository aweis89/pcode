-- `id` is GitHub's number for the user: a login can change hands.
CREATE TABLE accounts (
  id INTEGER PRIMARY KEY,
  login TEXT NOT NULL,
  created INTEGER NOT NULL,
  blocked INTEGER NOT NULL DEFAULT 0
);

-- The Macs that signed in, by public key.
CREATE TABLE macs (
  key TEXT PRIMARY KEY,
  account INTEGER NOT NULL,
  added INTEGER NOT NULL
);
CREATE INDEX macs_of_account ON macs (account, added);

-- What passed through on each day (UTC).
CREATE TABLE usage (
  account INTEGER NOT NULL,
  day TEXT NOT NULL,
  messages INTEGER NOT NULL,
  bytes INTEGER NOT NULL,
  PRIMARY KEY (account, day)
);
